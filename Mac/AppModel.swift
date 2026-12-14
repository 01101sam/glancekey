import AppKit
import AppCore
import IOKit.ps
import IOKit.pwr_mgt
import Network
import OSLog
import Security
import ServiceManagement
import SystemConfiguration

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    struct LogEntry: Identifiable {
        let id = UUID()
        let date = Date()
        let text: String
        let isError: Bool
    }

    struct RequestError: Error {
        let status: Int
        let message: String
    }

    /// Whether sudo waits for the iPhone (turned on from the menu or scripts/enable-mac-sudo.sh), from `Approvers.path`.
    enum SudoApprovals: Equatable {
        case off
        /// Off, but sudo_local still has the line: macOS only lets Terminal change /etc/pam.d (`removeSudoLine`).
        case lineLeftOver
        case on
        /// A paired iPhone isn't in approvers.json yet.
        case outdated(String)
        /// An iPhone you removed is still in approvers.json, so it can still approve sudo.
        case stale(String)
        /// sudo still runs the checker of another version of this app.
        case otherVersion
    }

    private enum Defaults {
        static let machineId = "machineId"
        static let devices = "pairedDevices"
        static let keepAwake = "keepAwakeOnPower"
        static let didSetUpLoginItem = "didSetUpLoginItem"
        static let fillsPasswordDialogs = "fillsPasswordDialogs"
        static let approvalWait = "approvalWait"
    }

    private static let agentSecretService = Brand.keychainService("agent-secret")

    let machineId: String
    let machineName = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
    let relay = Brand.relay

    @Published private(set) var devices: [PairedDevice]
    @Published private(set) var relayState = RelayConnection.State.offline("Starting…")
    @Published private(set) var hasPassword = PasswordStore.exists
    /// The iPhones listed next to the saved password (see `PasswordStore`); nil while there's no such list.
    /// A paired iPhone missing from it can't unlock or approve anything until it's paired again.
    @Published private(set) var trustedDeviceIds = AppModel.readTrustedDeviceIds()
    /// Paired iPhones the menu asks you to confirm (`trust`), after you saved the password and the list next to the
    /// old one couldn't be checked. Kept only while the app runs: UserDefaults could be changed by other programs.
    @Published private(set) var devicesToConfirm: Set<String> = []
    @Published private(set) var hasEventAccess = ScreenController.hasEventAccess
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published private(set) var invite: PairingInvite?
    @Published private(set) var pairingExpiresAt: Date?
    @Published private(set) var log: [LogEntry] = []
    @Published private(set) var sudoApprovals = SudoApprovals.off
    @Published var keepAwakeOnPower: Bool {
        didSet {
            UserDefaults.standard.set(keepAwakeOnPower, forKey: Defaults.keepAwake)
            updateSleepAssertion()
        }
    }
    /// Ask the iPhone when a system password dialog appears, and fill in the password once it approves.
    @Published var fillsPasswordDialogs: Bool {
        didSet { UserDefaults.standard.set(fillsPasswordDialogs, forKey: Defaults.fillsPasswordDialogs) }
    }
    /// How long sudo and password dialogs wait for the iPhone (`ApprovalWait`). This Mac is the source of truth; the
    /// iPhone can change it with a signed command. It never decides an approval: the checker verifies those itself.
    @Published var approvalWait: Int {
        didSet { UserDefaults.standard.set(approvalWait, forKey: Defaults.approvalWait) }
    }

    var needsAttention: Bool { !hasPassword || !hasEventAccess || devices.isEmpty || relayState != .connected }

    private let authenticator: Authenticator
    private let pathMonitor = NWPathMonitor()
    private var connection: RelayConnection?
    private var controlSocket: ControlSocket?
    private var approvals: [String: PendingApproval] = [:]
    private var dialogRequest: DialogRequest?
    /// The dialog already asked about, so one you denied or let expire doesn't ask again.
    private var askedDialog: AXUIElement?
    private var timer: Timer?
    private var dialogTimer: Timer?
    private var cardTimer: Timer?
    private var dialogObservers: [pid_t: AXObserver] = [:]
    private var dialogProbe: Task<Void, Never>?
    private let timing = Logger(subsystem: Brand.bundleID, category: "ApprovalTiming")
    private var sleepAssertion: IOPMAssertionID?
    /// The version of the checker sudo runs, read again whenever the installed file changes (also from Terminal).
    private var installedCheckerVersion = AppModel.readInstalledCheckerVersion()
    private var installedCheckerDate = AppModel.installedCheckerDate
    private var isBusy = false
    /// What the relay last got for the lock screen cards; nil sends it again.
    private var sentCard: RelayCard?
    private let nearby = NearbyPeripheral()
    private var deliveries: [String: NearbyDelivery] = [:]

    private init() {
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: Defaults.machineId) {
            machineId = id
        } else {
            machineId = UUID().uuidString
            defaults.set(machineId, forKey: Defaults.machineId)
        }
        devices = defaults.data(forKey: Defaults.devices).flatMap { try? JSONDecoder().decode([PairedDevice].self, from: $0) } ?? []
        keepAwakeOnPower = defaults.object(forKey: Defaults.keepAwake) as? Bool ?? true
        fillsPasswordDialogs = defaults.bool(forKey: Defaults.fillsPasswordDialogs)
        approvalWait = (defaults.object(forKey: Defaults.approvalWait) as? Int).flatMap { ApprovalWait.choices.contains($0) ? $0 : nil }
            ?? ApprovalWait.choices[0]
        authenticator = Authenticator(machineId: machineId)
    }

    func start() {
        guard controlSocket == nil else { return }
        configureNearby()
        connectToRelay()

        let controlSocket = ControlSocket { [weak self] connection in await self?.serveControl(connection) }
        do {
            try controlSocket.start()
            self.controlSocket = controlSocket
        } catch {
            note("Couldn't open the socket for sudo approvals: \(error.localizedDescription)", isError: true)
        }

        // A sleeping Mac drops the connection; reconnect as soon as it wakes or the network comes back.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.connection?.connect() }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.connection?.reconnectIfNeeded() }
        }
        pathMonitor.start(queue: .main)

        setUpLoginItemOnFirstLaunch()
        Task { await upgradeOldPasswordItem() }
        refreshStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshStatus() }
        }
        let scanner = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scanForNewDialog() }
        }
        RunLoop.main.add(scanner, forMode: .common)
        dialogTimer = scanner
        // 把已发现弹窗的辅助功能查询和卡片同步保持在原来的频率。
        cardTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.askedDialog != nil || self.dialogRequest != nil { self.checkPasswordDialog() }
                self.updateCard()
            }
        }
    }

    private func connectToRelay() {
        guard connection == nil else { return }
        guard let secret = agentSecret() else {
            relayState = .offline("couldn't read its relay secret from the keychain")
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                self?.connectToRelay()
            }
            return
        }
        let connection = RelayConnection(machineId: machineId, secret: secret) { [weak self] path, body in
            guard let self else { return (503, Data()) }
            return await self.handle(path: path, body: body)
        }
        connection.onStateChange = { [weak self] state in
            self?.relayState = state
            // A new connection gets the whole card again.
            self?.sentCard = nil
            if state == .connected { self?.updateCard() }
        }
        self.connection = connection
        connection.connect()
    }

    /// Claims this Mac's id on the relay, so nobody else can connect in its place. nil while the keychain can't be
    /// read: a new secret then would lose the one the relay knows, and with it this Mac's place for good.
    private func agentSecret() -> String? {
        switch Keychain.lookup(Self.agentSecretService) {
        case .found(let data):
            return String(data: data, encoding: .utf8)
        case .missing:
            let secret = randomToken()
            do {
                try Keychain.save(secret, service: Self.agentSecretService, label: "\(Brand.name): relay secret")
                return secret
            } catch {
                note("Couldn't save the relay secret in the keychain: \(error.localizedDescription)", isError: true)
                return nil
            }
        case .failed(let status):
            note("Couldn't read the relay secret from the keychain (error \(status)). Trying again.", isError: true)
            return nil
        }
    }

    // MARK: - Setup

    func refreshStatus() {
        let eventAccess = ScreenController.hasEventAccess
        if eventAccess != hasEventAccess { hasEventAccess = eventAccess }
        refreshDialogObservers()
        let loginItem = SMAppService.mainApp.status == .enabled
        if loginItem != launchAtLogin { launchAtLogin = loginItem }
        if let expires = pairingExpiresAt, expires < Date() { cancelPairing() }
        let trusted = devices.filter { trustedDeviceIds?.contains($0.id) ?? true }
        if Self.installedCheckerDate != installedCheckerDate {
            installedCheckerDate = Self.installedCheckerDate
            installedCheckerVersion = Self.readInstalledCheckerVersion()
        }
        let sudo = Self.readSudoApprovals(devices: trusted, checkerVersion: installedCheckerVersion)
        if sudo != sudoApprovals { sudoApprovals = sudo }
        updateSleepAssertion()
    }

    private static func readSudoApprovals(devices: [PairedDevice], checkerVersion: String?) -> SudoApprovals {
        let hasLine = sudoLocalHasLine
        guard let data = FileManager.default.contents(atPath: Approvers.path),
              let approvers = try? JSONDecoder().decode(Approvers.self, from: data)
        else { return hasLine ? .lineLeftOver : .off }
        // Without the line sudo never asks the checker, whatever else is installed.
        guard hasLine else { return .off }
        if let missing = devices.first(where: { device in !approvers.devices.contains { $0.isDevice(device.id) } }) {
            return .outdated(missing.name)
        }
        if let removed = approvers.devices.first(where: { approver in !devices.contains { approver.isDevice($0.id) } }) {
            return .stale(removed.name)
        }
        if let checkerVersion, checkerVersion != Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            return .otherVersion
        }
        return .on
    }

    private static var installedCheckerDate: Date? {
        (try? FileManager.default.attributesOfItem(atPath: installedChecker))?[.modificationDate] as? Date
    }

    private static func readInstalledCheckerVersion() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: installedChecker)
        process.arguments = ["version"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let version = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return process.terminationStatus == 0 ? version.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    // MARK: - Turning sudo approvals on and off

    private static let sudoLocal = "/etc/pam.d/sudo_local"

    /// Whether sudo_local has the PAM module's line (linux/sudo_setup.go adds it).
    private static var sudoLocalHasLine: Bool {
        guard let text = try? String(contentsOfFile: sudoLocal, encoding: .utf8) else { return false }
        return text.split(separator: "\n").contains { !$0.hasPrefix("#") && $0.contains("pam_\(Brand.id).so") }
    }

    /// sudo_local has this version's line, wherever it is, so enable-sudo leaves /etc/pam.d alone (enableMacPAM in
    /// linux/sudo_setup.go). Otherwise turning on has to change it, which only Terminal can.
    private static var sudoLocalHasCurrentLine: Bool {
        guard let text = try? String(contentsOfFile: sudoLocal, encoding: .utf8) else { return false }
        let line = ["auth", "sufficient", "/usr/local/lib/pam/pam_\(Brand.id).so.2", installedChecker]
        return text.split(separator: "\n").contains { $0.split(whereSeparator: \.isWhitespace).map(String.init) == line }
    }

    /// The checker, PAM module and pam-check this app carries (scripts/build-mac-helpers.sh).
    private static let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
    /// Where enable-sudo installs the checker (linux/checker.go), root-owned.
    private static let installedChecker = "/usr/local/libexec/\(Brand.id)/\(Brand.id)-agent"

    /// False in builds without the helpers; scripts/enable-mac-sudo.sh does the same from the source then.
    var canSetUpSudo: Bool {
        FileManager.default.isExecutableFile(atPath: Self.helpers.appendingPathComponent("\(Brand.id)-agent").path)
    }

    /// Makes sudo wait for the iPhones paired now (run it again after pairing another), or puts sudo back to just
    /// the password. Runs as root after macOS asks for an administrator's password. Returns an error message, or nil.
    ///
    /// macOS protects /etc/pam.d: it only lets a change through when it can ask you, which it can't for a script run
    /// through the administrator prompt. So that prompt only does what leaves sudo_local as it is (an update, or
    /// turning off, which leaves the line). Adding the line the first time runs the same script in Terminal.
    func setSudoApprovals(on: Bool) async -> String? {
        let script: String
        let reason: String
        if on {
            let inTerminal = !Self.sudoLocalHasCurrentLine
            guard let team = Self.teamIdentifier else { return "This copy of \(Brand.name) isn't signed, so it can't set up sudo." }
            // Pins the exact helpers this app was signed with: another program could swap in older ones, also signed by
            // the team, but not without changing the app on disk, which then no longer matches the one running.
            guard let hashes = Self.helperHashes else { return "\(Brand.name)'s files were changed. Download it again." }
            let approvers: Approvers
            do {
                approvers = try await trustedApprovers()
            } catch {
                return (error as? RequestError)?.message ?? error.localizedDescription
            }
            guard let json = try? JSONEncoder().encode(approvers) else { return "Couldn't list the paired iPhones." }
            let agent = "\(Brand.id)-agent", module = "pam_\(Brand.id).so.2"
            let helperNames = [agent, module, "pam-check"]
            let copies = helperNames.map { shellQuoted(Self.helpers.appendingPathComponent($0).path) }
            // Every architecture signed by the team, and the one this Mac runs exactly the one this app carries.
            let checks = helperNames.map { name in
                let team = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
                let file = "\"$dir\"/\(shellQuoted(name))"
                return "codesign --verify --strict -R=\(shellQuoted(team)) \(file)\n"
                    + "codesign --verify --strict --arch \"$(uname -m)\" -R=\(shellQuoted("cdhash H\"\(hashes[name] ?? "")\"")) \(file)"
            }
            // Any program running as you can change files in this app, so root runs root-owned copies, and only once
            // they're signed by the same team as this app. They go in /tmp, which is sticky: in your own temporary
            // folder another program could rename root's folder and put its own in its place. The iPhones come from
            // here rather than over the control socket, which another program could have taken over, and the password
            // prompt names them.
            script = """
                set -e
                dir=$(mktemp -d /private/tmp/\(Brand.id).XXXXXX)
                trap 'rm -rf "$dir"' EXIT
                cp \(copies.joined(separator: " ")) "$dir"
                \(checks.joined(separator: "\n"))
                printf '%s' \(shellQuoted(String(decoding: json, as: UTF8.self))) > "$dir/approvers.json"
                SUDO_USER=\(shellQuoted(NSUserName())) "$dir/\(agent)" enable-sudo --approvers "$dir/approvers.json" \\
                  --module "$dir/\(module)" --pam-check "$dir/pam-check"\(inTerminal ? " --ask" : "")
                """
            if inTerminal {
                // There the password prompt can't name the iPhones, so enable-sudo lists them and asks (--ask).
                return openInTerminal(script, intro: "\(Brand.name) turns on sudo approvals. sudo asks for your Mac password, then which iPhones to trust.",
                                      started: "Finish turning on sudo approvals in Terminal")
            }
            // Every iPhone is called "iPhone", so the key's fingerprint tells them apart (the iPhone app shows its own).
            let names = ListFormatter.localizedString(byJoining: approvers.devices.map {
                "\($0.name) (key \(PairedDevice.keyFingerprint($0.publicKey)))"
            })
            reason = "to let sudo wait for \(names)"
        } else {
            script = "\(Self.installedChecker) disable-sudo"
            reason = "to stop sudo from waiting for your iPhone"
        }
        let error = await Self.runAsAdministrator(script, prompt: "\(Brand.name) needs an administrator's password \(reason).")
        refreshStatus()
        if error == nil {
            note(on ? "sudo approvals are on" : "sudo approvals are off")
            if sudoApprovals == .lineLeftOver {
                note("A line stays in \(Self.sudoLocal) until you remove it in Terminal; sudo asks for your password meanwhile.")
            }
        } else if let error, !error.isEmpty {
            note("Couldn't change sudo approvals: \(error)", isError: true)
        }
        return error
    }

    /// Takes the line out of sudo_local after turning off left it there: in Terminal, which macOS lets change /etc/pam.d.
    func removeSudoLine() -> String? {
        openInTerminal("\(Self.installedChecker) disable-sudo", intro: "\(Brand.name) takes its line out of \(Self.sudoLocal). sudo asks for your Mac password.",
                       started: "Finish removing the line in Terminal")
    }

    /// Runs `rootScript` as root in a new Terminal window, where you type your password for sudo. Returns an error message,
    /// or nil once Terminal opened it; the status follows from the files once it's done.
    private func openInTerminal(_ rootScript: String, intro: String, started: String) -> String? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(Brand.id)-\(UUID().uuidString)", isDirectory: true)
        let root = dir.appendingPathComponent("root.sh"), command = dir.appendingPathComponent("\(Brand.name).command")
        let commandText = """
            #!/bin/sh
            echo \(shellQuoted(intro))
            echo
            sudo /bin/sh \(shellQuoted(root.path))
            status=$?
            rm -rf \(shellQuoted(dir.path))
            echo
            if [ $status -eq 0 ]; then echo "Done. You can close this window."; else echo "Stopped; see above."; fi
            """
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try rootScript.write(to: root, atomically: true, encoding: .utf8)
            try commandText.write(to: command, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        } catch {
            return "Couldn't prepare the Terminal command (\(error.localizedDescription))."
        }
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([command], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
        note(started)
        return nil
    }

    /// The code hashes of the helpers in this app (for the architecture this Mac runs), by file name, once this app's
    /// signature (which covers them) checks out. nil if it doesn't.
    private static var helperHashes: [String: String]? {
        guard isIntact, let names = try? FileManager.default.contentsOfDirectory(atPath: helpers.path) else { return nil }
        var hashes: [String: String] = [:]
        for name in names {
            var helper: SecStaticCode?
            var information: CFDictionary?
            guard SecStaticCodeCreateWithPath(helpers.appendingPathComponent(name) as CFURL, [], &helper) == errSecSuccess, let helper,
                  SecCodeCopySigningInformation(helper, [], &information) == errSecSuccess,
                  let hash = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
            else { return nil }
            hashes[name] = hash.map { String(format: "%02x", $0) }.joined()
        }
        // Again, so helpers swapped while their hashes were read don't count.
        return isIntact ? hashes : nil
    }

    /// This app's signature, which covers the helpers, checks out, and the bundle on disk is the one running. Another
    /// program could replace the bundle with a copy re-signed around older helpers; checking only the files would pass
    /// that. A new SecCode each time: an old one keeps saying yes after the files changed.
    private static var isIntact: Bool {
        var code: SecCode?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess, // errSecCSStaticCodeChanged once it was replaced
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode
        else { return false }
        return SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate), nil) == errSecSuccess
    }

    /// The team that signed this app; the helpers have to be signed by it too.
    private static var teamIdentifier: String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess
        else { return nil }
        return (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Runs a shell script as root through macOS's administrator prompt. Returns an error message, "" if you
    /// cancelled the prompt, or nil once it succeeded.
    private static func runAsAdministrator(_ script: String, prompt: String) async -> String? {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", "on run argv",
                                 "-e", "do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges",
                                 "-e", "end run", script, prompt]
            let errors = Pipe()
            process.standardError = errors
            process.standardOutput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return error.localizedDescription
            }
            let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            if process.terminationStatus == 0 { return nil }
            if output.contains("(-128)") { return "" }
            // osascript reports "0:123: execution error: <the script's error> (1)".
            var message = output.components(separatedBy: "execution error: ").last ?? output
            if let code = message.range(of: #" \(-?\d+\)\s*$"#, options: .regularExpression) { message.removeSubrange(code) }
            return message.trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
    }

    /// Returns an error message, or nil once the password is saved.
    func savePassword(_ password: String) async -> String? {
        guard !password.isEmpty else { return "Enter your password." }
        if await PasswordStore.check(password) == .wrong {
            return "That isn't the login password for \(NSUserName())."
        }
        // Keeps the iPhones listed with the previous password, if that password still checks out (or is this one), so
        // the list is the one this app saved. Otherwise (you changed your Mac password, or there was none) another
        // program could have written it, so you confirm each iPhone in the menu (`trust`).
        let saved = PasswordStore.load()
        var trusted: [PasswordStore.TrustedDevice]?
        if let saved, let list = saved.trusted {
            if saved.password == password {
                trusted = list
            } else if await PasswordStore.check(saved.password) == .correct {
                trusted = list
            }
        }
        do {
            try PasswordStore.save(password, trusting: trusted ?? [])
        } catch {
            return "Couldn't save it to the keychain (\(error.localizedDescription))."
        }
        hasPassword = true
        trustedDeviceIds = Self.readTrustedDeviceIds()
        devicesToConfirm = trusted == nil ? Set(devices.map(\.id)) : []
        note(devicesToConfirm.isEmpty ? "Saved your Mac password" : "Saved your Mac password. Confirm your iPhones in the menu.")
        return nil
    }

    /// Lists `device` next to the saved password after you confirmed it in the menu: only one the menu asked about
    /// after saving the password, and only while the saved password checks out.
    func trust(_ device: PairedDevice) async {
        guard devicesToConfirm.contains(device.id), let saved = PasswordStore.load(),
              await PasswordStore.check(saved.password) == .correct
        else { return }
        updateTrustedDevices { trusted in
            trusted.removeAll { $0.id == device.id }
            trusted.append(.init(device))
        }
        devicesToConfirm.remove(device.id)
        note("Confirmed \(device.name)")
    }

    func forgetPassword() {
        PasswordStore.delete()
        hasPassword = false
        trustedDeviceIds = nil
        devicesToConfirm = []
        note("Removed the saved Mac password")
    }

    private static func readTrustedDeviceIds() -> Set<String>? {
        PasswordStore.load()?.trusted.map { Set($0.map(\.id)) }
    }

    /// Changes the iPhones listed next to the saved password.
    private func updateTrustedDevices(_ change: (inout [PasswordStore.TrustedDevice]) -> Void) {
        guard let saved = PasswordStore.load() else { return }
        var trusted = saved.trusted ?? []
        change(&trusted)
        do {
            try PasswordStore.save(saved.password, trusting: trusted)
        } catch {
            note("Couldn't update the keychain: \(error.localizedDescription)", isError: true)
        }
        trustedDeviceIds = Self.readTrustedDeviceIds()
    }

    /// After an update from a version that kept the paired iPhones only in UserDefaults, which other programs can
    /// change: gives the password item an empty list and asks you to confirm each iPhone in the menu.
    private func upgradeOldPasswordItem() async {
        guard let saved = PasswordStore.load(), saved.trusted == nil, await PasswordStore.check(saved.password) == .correct
        else { return }
        updateTrustedDevices { _ in }
        devicesToConfirm = Set(devices.map(\.id))
    }

    /// The saved password and the iPhones listed next to it, once macOS confirms the password.
    private func confirmedPassword() async throws -> (password: String, trusted: [PasswordStore.TrustedDevice]) {
        guard let saved = PasswordStore.load() else {
            throw RequestError(status: 409, message: "Save your Mac password in \(Brand.name) on the Mac first.")
        }
        switch await PasswordStore.check(saved.password) {
        case .correct:
            return (saved.password, saved.trusted ?? [])
        case .wrong:
            throw RequestError(status: 409, message: "The password saved in \(Brand.name) is out of date. Update it on your Mac.")
        case .unknown:
            throw RequestError(status: 409, message: "Couldn't check the password saved in \(Brand.name) with macOS. Try again.")
        }
    }

    /// The saved password, if `device` may use it.
    private func password(for device: PairedDevice) async throws -> String {
        let (password, trusted) = try await confirmedPassword()
        guard trusted.contains(where: { $0.matches(device) }) else {
            throw RequestError(status: 403, message: "\(device.name) isn't confirmed on this Mac. Remove it in \(Brand.name) on the Mac and pair again.")
        }
        return password
    }

    /// The paired iPhones that may approve sudo: the ones listed next to the saved password.
    private func trustedApprovers() async throws -> Approvers {
        let trusted = try await confirmedPassword().trusted
        let approvers = devices.filter { device in trusted.contains { $0.matches(device) } }
        guard !approvers.isEmpty else { throw RequestError(status: 409, message: "No paired iPhone is confirmed on this Mac yet.") }
        return Approvers(machineId: machineId, machineName: machineName,
                         devices: approvers.map { .init(id: $0.id, name: $0.name, publicKey: $0.publicKey,
                                                        pairedAt: ISO8601DateFormatter().string(from: $0.pairedAt)) })
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            note("Couldn't change the login item: \(error.localizedDescription)", isError: true)
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func setUpLoginItemOnFirstLaunch() {
        guard !UserDefaults.standard.bool(forKey: Defaults.didSetUpLoginItem) else { return }
        UserDefaults.standard.set(true, forKey: Defaults.didSetUpLoginItem)
        if SMAppService.mainApp.status == .notRegistered { setLaunchAtLogin(true) }
    }

    // MARK: - Pairing

    func startPairing() {
        let token = authenticator.startPairing()
        invite = PairingInvite(machineId: machineId, machineName: machineName, platform: "macOS", relay: relay, token: token)
        pairingExpiresAt = authenticator.pairingExpiresAt
    }

    func cancelPairing() {
        authenticator.cancelPairing()
        invite = nil
        pairingExpiresAt = nil
    }

    func remove(_ device: PairedDevice) {
        updateTrustedDevices { $0.removeAll { $0.id == device.id } }
        devices.removeAll { $0.id == device.id }
        NearbyKey.remove(deviceId: device.id)
        configureNearby()
        saveDevices()
        note("Removed \(device.name)")
    }

    private func saveDevices() {
        UserDefaults.standard.set(try? JSONEncoder().encode(devices), forKey: Defaults.devices)
    }

    // MARK: - Requests from the iPhone

    func handle(path: String, body: Data) async -> (status: Int, body: Data) {
        do {
            switch path {
            case "/v1/pair": return try pair(decode(body))
            case "/v1/hello": return try hello(decode(body))
            case "/v1/command": return try await command(decode(body))
            default: return failure(404, "Not found.")
            }
        } catch let error as AuthError {
            note("Rejected a request: \(error.description)", isError: true)
            return failure(403, error.description)
        } catch let error as RequestError {
            note(error.message, isError: true)
            return failure(error.status, error.message)
        } catch {
            return failure(400, "Bad request.")
        }
    }

    private func pair(_ request: PairRequest) throws -> (status: Int, body: Data) {
        let device = try authenticator.completePairing(request)
        updateTrustedDevices { trusted in
            trusted.removeAll { $0.id == device.id }
            trusted.append(.init(device))
        }
        devices.removeAll { $0.id == device.id }
        devices.append(device)
        saveDevices()
        if let invite { NearbyKey.save(invite: invite, deviceId: device.id) }
        configureNearby()
        invite = nil
        pairingExpiresAt = nil
        note("Paired \(device.name)")
        return respond(PairResponse(machineId: machineId, machineName: machineName))
    }

    private func hello(_ request: HelloRequest) throws -> (status: Int, body: Data) {
        guard let index = devices.firstIndex(where: { $0.id == request.deviceId }) else { throw AuthError.unknownDevice }
        if let token = request.pushToken, token != (devices[index].pushToken ?? ""), token.isEmpty || PushToken.isValid(token) {
            devices[index].pushToken = token.isEmpty ? nil : token
            saveDevices()
        }
        if let card = request.cardId, card != (devices[index].cardId ?? ""), card.isEmpty || CardId.isValid(card) {
            devices[index].cardId = card.isEmpty ? nil : card
            saveDevices()
            updateCard()
        }
        let nonce = authenticator.issueNonce(for: request.deviceId)
        return respond(HelloResponse(machineId: machineId, machineName: machineName, nonce: nonce,
                                     locked: ScreenController.isLocked, approvals: waitingApprovals, approvalWait: approvalWait))
    }

    /// The requests the iPhone can still answer: sudo and the password dialog.
    private var waitingApprovals: [Approval] {
        var waiting = approvals.values.filter { !$0.answered }.map { ($0.approval, $0.deadline) }
        if let dialog = dialogRequest, !dialog.answered { waiting.append((dialog.approval, dialog.deadline)) }
        return waiting.compactMap { approval, deadline -> Approval? in
            guard deadline > Date() else { return nil }
            var approval = approval
            approval.expiresIn = Int(deadline.timeIntervalSinceNow.rounded(.up))
            return approval
        }
    }

    private func command(_ request: CommandRequest) async throws -> (status: Int, body: Data) {
        if request.action == .approve || request.action == .deny { return try await answerApproval(request) }
        let device = try authenticator.verify(request, devices: devices)
        guard !isBusy else { throw RequestError(status: 409, message: "Your Mac is still busy with the previous request.") }
        isBusy = true
        defer { isBusy = false }

        let response: CommandResponse
        switch request.action {
        case .status:
            let locked = ScreenController.isLocked
            response = CommandResponse(ok: true, locked: locked, message: locked ? "Locked" : "Unlocked")
        case .lock:
            if ScreenController.isLocked {
                response = CommandResponse(ok: true, locked: true, message: "Already locked")
            } else {
                let locked = await ScreenController.lock()
                response = CommandResponse(ok: locked, locked: locked, message: locked ? "Locked" : "Couldn't lock the Mac")
            }
        case .unlock:
            response = try await unlock(by: device)
        case .setWait:
            guard let wait = request.wait, ApprovalWait.choices.contains(wait) else {
                throw RequestError(status: 400, message: "Choose one of the offered waits.")
            }
            approvalWait = wait
            response = CommandResponse(ok: true, locked: ScreenController.isLocked, message: "Approvals wait \(ApprovalWait.name(wait).lowercased())")
        case .approve, .deny:
            throw RequestError(status: 400, message: "Bad request.")
        }

        markUsed(device.id)
        if request.action != .status {
            note("\(device.name): \(response.message)", isError: !response.ok)
        }
        return respond(response)
    }

    private func unlock(by device: PairedDevice) async throws -> CommandResponse {
        guard ScreenController.isLocked else {
            ScreenController.wakeDisplay()
            return CommandResponse(ok: true, locked: false, message: "Already unlocked")
        }
        guard ScreenController.hasEventAccess else {
            throw RequestError(status: 409, message: "\(Brand.name) on your Mac needs Accessibility permission.")
        }
        let password = try await password(for: device)
        let unlocked = await ScreenController.unlock(password: password)
        return CommandResponse(ok: unlocked, locked: !unlocked, message: unlocked ? "Unlocked" : "Typed the password, but the Mac is still locked")
    }

    // MARK: - Approvals for sudo

    /// sudo runs the root-owned checker (linux/checker.go) through the PAM module (Mac/PAM). The checker asks
    /// here over the control socket; the request shows up in the iPhone's hello and the iPhone's answer goes back
    /// to the checker, which verifies the signature itself against approvers.json. This app only
    /// passes messages along, so it can't approve anything on its own.
    private final class PendingApproval {
        enum Event {
            case answer(Action, PairedDevice, signature: String)
            /// A line from the checker, or nil when it hung up.
            case checker(CheckerMessage?)
            case timeout
        }

        let approval: Approval
        let deadline: Date
        let events: AsyncStream<Event>
        let post: AsyncStream<Event>.Continuation
        var answered = false
        private var verdict: CheckedContinuation<CheckerMessage?, Never>?

        init(_ approval: Approval) {
            self.approval = approval
            deadline = Date().addingTimeInterval(TimeInterval(approval.expiresIn))
            var post: AsyncStream<Event>.Continuation!
            events = AsyncStream { post = $0 }
            self.post = post
        }

        /// Sends the iPhone's approval to the checker and waits for its verdict.
        func approve(by device: PairedDevice, signature: String) async -> CheckerMessage? {
            await withCheckedContinuation { continuation in
                verdict = continuation
                post.yield(.answer(.approve, device, signature: signature))
            }
        }

        func resolve(_ message: CheckerMessage?) {
            verdict?.resume(returning: message)
            verdict = nil
        }
    }

    func serveControl(_ connection: ControlSocket.Connection) async {
        var lines = connection.lines.makeAsyncIterator()
        guard let line = await lines.next(),
              let request = try? JSONDecoder().decode(ControlRequest.self, from: Data(line.utf8))
        else { return }
        switch request.command {
        case "approvers":
            do {
                connection.send(ControlResponse(approvers: try await trustedApprovers()))
            } catch {
                connection.send(ControlResponse(error: (error as? RequestError)?.message ?? error.localizedDescription))
            }
        case "approval":
            await serveApproval(request.approval, connection: connection, lines: lines)
        default:
            connection.send(ControlResponse(error: "unknown command \(request.command)"))
        }
    }

    private func serveApproval(_ request: Approval?, connection: ControlSocket.Connection, lines: AsyncStream<String>.Iterator) async {
        guard var approval = request, !approval.id.isEmpty, !approval.nonce.isEmpty, !approval.title.isEmpty,
              approval.title.count <= 300, approval.detail.count <= 300, (1...ApprovalWait.untilAnswered).contains(approval.expiresIn),
              !(approval.title + approval.detail).contains(where: \.isNewline)
        else {
            connection.send(CheckerMessage(error: "invalid approval request"))
            return
        }
        guard !devices.isEmpty, relayState == .connected else {
            connection.send(CheckerMessage(error: devices.isEmpty ? "no iPhone is paired" : "not connected to the relay"))
            return
        }

        // This Mac's wait, not the checker's own.
        approval.expiresIn = approvalWait
        let pending = PendingApproval(approval)
        approvals[approval.id] = pending
        connection.send(CheckerMessage(waiting: true, expiresIn: approval.expiresIn))
        note("Waiting for your iPhone: \(approval.title)")
        notifyPhones(approval.id)

        // The checker only writes again after the iPhone answered, so anything earlier means it hung up.
        let reader = Task {
            var lines = lines
            while let line = await lines.next() {
                pending.post.yield(.checker(try? JSONDecoder().decode(CheckerMessage.self, from: Data(line.utf8))))
            }
            pending.post.yield(.checker(nil))
        }
        let wait = UInt64(approval.expiresIn)
        let timer = Task {
            try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            pending.post.yield(.timeout)
        }
        defer {
            reader.cancel()
            timer.cancel()
            approvals[approval.id] = nil
            pending.resolve(nil)
        }

        for await event in pending.events {
            switch event {
            case let .answer(decision, device, signature):
                connection.send(CheckerMessage(decision: decision.rawValue, deviceId: device.id, signature: signature))
                if decision == .deny { return }
            case .checker(let message):
                if pending.answered {
                    pending.resolve(message?.accepted == nil ? nil : message)
                } else {
                    note("Cancelled: \(approval.title)")
                }
                return
            case .timeout:
                // Once answered, the checker replies right away or hangs up by its own deadline.
                guard !pending.answered else { continue }
                connection.send(CheckerMessage(error: "No answer from your iPhone."))
                note("No answer from your iPhone: \(approval.title)", isError: true)
                return
            }
        }
    }

    private func answerApproval(_ request: CommandRequest) async throws -> (status: Int, body: Data) {
        guard let device = devices.first(where: { $0.id == request.deviceId }) else { throw AuthError.unknownDevice }
        if let dialog = dialogRequest, dialog.approval.id == request.approvalId {
            return try await answerPasswordDialog(request, by: device)
        }
        guard let id = request.approvalId, let pending = approvals[id], !pending.answered, pending.deadline > Date() else {
            throw AuthError.approvalGone
        }
        // Checked here too, so a bad signature gets a clear error without using up the request.
        if request.action == .approve,
           !device.isValidSignature(request.signature, for: ApprovalMessage.bytes(machineId: machineId, deviceId: device.id, approval: pending.approval)) {
            throw AuthError.badSignature
        }
        pending.answered = true
        if request.action == .deny {
            pending.post.yield(.answer(.deny, device, signature: ""))
            note("\(device.name) denied: \(pending.approval.title)")
            return respond(CommandResponse(ok: true, locked: false, message: "Denied. It asks for the password instead."))
        }
        let verdict = await pending.approve(by: device, signature: request.signature)
        guard let verdict, verdict.accepted == true else {
            throw RequestError(status: 403, message: verdict?.error ?? "Your Mac didn't confirm the approval.")
        }
        markUsed(device.id)
        note("\(device.name) approved: \(pending.approval.title)")
        return respond(CommandResponse(ok: true, locked: false, message: "Approved"))
    }

    // MARK: - Password dialogs

    /// A system password dialog waiting for the iPhone (see PasswordDialog). Unlike sudo, this app decides itself:
    /// it checks the iPhone's signature as for an unlock, then types the password as it does on the lock screen.
    private struct DialogRequest {
        let dialog: PasswordDialog.Found
        let approval: Approval
        let deadline: Date
        var answered = false
    }

    // 窗口事件只提示立即扫描。仍由原有发现流程核对可见窗口、签名和内容。
    private func refreshDialogObservers() {
        let enabled = hasEventAccess && fillsPasswordDialogs && hasPassword && !devices.isEmpty
        let agents = ["com.apple.LocalAuthentication.UIAgent", "com.apple.SecurityAgent"]
        let pids = Set(enabled ? agents.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .map { $0.processIdentifier } : [])
        for (pid, observer) in dialogObservers where !pids.contains(pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            dialogObservers[pid] = nil
        }
        for pid in pids where dialogObservers[pid] == nil {
            var observer: AXObserver?
            let result = AXObserverCreate(pid, { _, _, _, _ in
                Task { @MainActor in AppModel.shared.dialogWindowChanged() }
            }, &observer)
            guard result == .success, let observer else { continue }
            let app = AXUIElementCreateApplication(pid)
            let events = [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification]
            let registered = events.filter { AXObserverAddNotification(observer, app, $0 as CFString, nil) == .success }
            guard !registered.isEmpty else { continue }
            dialogObservers[pid] = observer
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            timing.notice("Authorization window observer ready")
        }
    }

    private var canScanForDialog: Bool {
        fillsPasswordDialogs && hasPassword && hasEventAccess && !devices.isEmpty &&
            askedDialog == nil && dialogRequest == nil && relayState == .connected
    }

    private func scanForNewDialog() {
        guard canScanForDialog else { return }
        checkPasswordDialog()
    }

    private func dialogWindowChanged() {
        guard canScanForDialog, dialogProbe == nil else { return }
        timing.info("Authorization window event")
        dialogProbe = Task {
            defer { dialogProbe = nil }
            // 系统可能先发事件，再把窗口和控件加入可见列表。合并同一轮的多次事件。
            scanForNewDialog()
            for delay in [16, 32, 64] {
                guard canScanForDialog else { return }
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                scanForNewDialog()
            }
        }
    }

    private func checkPasswordDialog() {
        let found = fillsPasswordDialogs && hasPassword && hasEventAccess && !devices.isEmpty ? PasswordDialog.find() : nil
        if let request = dialogRequest, !request.answered,
           request.deadline < Date() || !(found.map { $0.isSame(as: request.dialog) } ?? false) {
            // Expired, or handled on the Mac (Touch ID, typed, cancelled): the iPhone stops showing it.
            dialogRequest = nil
        }
        guard let found else {
            askedDialog = nil
            return
        }
        guard dialogRequest == nil, askedDialog.map({ !CFEqual($0, found.window) }) ?? true, relayState == .connected else { return }
        askedDialog = found.window
        if found.asksForAppSecret {
            // Another program wants the saved password (or the relay secret) itself; an approval would hand it over.
            note("A program asked the keychain for \(Brand.name)'s saved password. Deny it unless you started that.", isError: true)
            return
        }
        let approval = Approval(id: randomToken(byteCount: 16), title: found.title, detail: found.detail, nonce: randomToken(),
                                expiresIn: approvalWait)
        dialogRequest = DialogRequest(dialog: found, approval: approval, deadline: Date().addingTimeInterval(TimeInterval(approvalWait)))
        timing.notice("Dialog detected by \(self.dialogProbe == nil ? "timer" : "window event", privacy: .public)")
        note("Waiting for your iPhone: \(found.title)")
        notifyPhones(approval.id)
    }

    private func answerPasswordDialog(_ request: CommandRequest, by device: PairedDevice) async throws -> (status: Int, body: Data) {
        guard let dialog = dialogRequest, !dialog.answered, dialog.deadline > Date() else { throw AuthError.approvalGone }
        if request.action == .deny {
            dialogRequest = nil
            PasswordDialog.cancel(dialog.dialog)
            note("\(device.name) denied: \(dialog.approval.title)")
            return respond(CommandResponse(ok: true, locked: false, message: "Denied. Closed the dialog."))
        }
        guard device.isValidSignature(request.signature, for: ApprovalMessage.bytes(machineId: machineId, deviceId: device.id, approval: dialog.approval)) else {
            throw AuthError.badSignature
        }
        guard !isBusy else { throw RequestError(status: 409, message: "Your Mac is still busy with the previous request.") }
        isBusy = true
        dialogRequest?.answered = true
        defer {
            isBusy = false
            dialogRequest = nil
            // A dialog that's still open (wrong password, say) doesn't ask again.
            askedDialog = PasswordDialog.find()?.window
        }
        let password = try await password(for: device)
        markUsed(device.id)
        switch await PasswordDialog.fill(dialog.dialog, password: password) {
        case .filled:
            note("\(device.name) approved: \(dialog.approval.title)")
            return respond(CommandResponse(ok: true, locked: false, message: "Approved. Filled in your password."))
        case .closed:
            throw RequestError(status: 409, message: "The dialog closed before \(Brand.name) could fill it in.")
        case .failed(let reason):
            throw RequestError(status: 409, message: reason)
        }
    }

    private func configureNearby() {
        var keys: [String: NearbyKey] = [:]
        for device in devices { keys[device.id] = NearbyKey.load(deviceId: device.id) }
        nearby.configure(keys: keys)
    }

    private func notifyPhones(_ request: String) {
        var pending = Set<String>()
        var remote = Set<String>()
        for device in devices {
            let id = device.id
            let started = ContinuousClock.now
            if nearby.send(to: id, acknowledged: { [weak self] in
                guard let self, self.deliveries[request]?.pending.contains(id) == true else { return }
                let elapsed = started.duration(to: .now).components
                let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                self.note("BLE notification scheduled · \(ms) ms round trip")
                self.deliveries[request]?.acknowledge(id)
                self.updateCard()
            }) {
                pending.insert(id)
            } else {
                remote.insert(id)
            }
        }
        deliveries[request] = NearbyDelivery(pending: pending)
        notifyRemotely(remote, request: request)
        updateCard()
        guard !pending.isEmpty else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard let missed = deliveries[request]?.expire() else { return }
            notifyRemotely(missed, request: request)
            updateCard()
        }
    }

    private func notifyRemotely(_ ids: Set<String>, request: String) {
        guard !ids.isEmpty, let approval = waitingApprovals.first(where: { $0.id == request }) else { return }
        guard let delivery = deliveries[request] else { return }
        let addresses = Dictionary(grouping: devices, by: { $0.pushToken ?? "" })
        let tokens = addresses.compactMap { token, records -> String? in
            let group = Set(records.map(\.id))
            guard PushToken.isValid(token), !ids.isDisjoint(with: group), delivery.needsPush(for: group),
                  !records.contains(where: { CardId.isValid($0.cardId ?? "") }) else { return nil }
            return token
        }
        guard !tokens.isEmpty else { return }
        note("Sending approval notification via APNs")
        let notification = RelayNotification(machineName: machineName, pushTokens: tokens, expiresIn: approval.expiresIn)
        Task {
            if await connection?.send(notification) != true {
                note("Couldn't send the notification to your iPhone", isError: true)
            }
        }
    }

    /// Tells the relay what the iPhones' lock screen cards should show for this Mac, when that changed. Runs every
    /// second, which also catches the screen locking or unlocking.
    private func updateCard() {
        let waiting = waitingApprovals
        let active = Set(waiting.map(\.id))
        deliveries = deliveries.filter { active.contains($0.key) }
        var cards: [String] = []
        for card in devices.compactMap(\.cardId) where CardId.isValid(card) && !cards.contains(card) {
            cards.append(card)
        }
        guard !cards.isEmpty, relayState == .connected else {
            if cards.isEmpty { sentCard = nil }
            return
        }
        let previous = Set(sentCard?.card.approvals.map(\.id) ?? [])
        let added = active.subtracting(previous)
        let recipients = devices.filter { cards.contains($0.cardId ?? "") }
        // 每次快照可合并多条请求，只有全部新请求都已本地提醒才静默。
        var quiet = Set<String>()
        for device in recipients where !added.isEmpty {
            if added.contains(where: { deliveries[$0]?.pending.contains(device.id) == true }) { return }
            if added.allSatisfy({ deliveries[$0]?.delivered.contains(device.id) == true }), let id = device.cardId {
                quiet.insert(id)
            }
        }
        var card = RelayCard(cards: cards.sorted(), locked: ScreenController.isLocked,
                             approvals: waiting.sorted { $0.id < $1.id }.map(RelayCard.Waiting.init))
        if let sentCard, sentCard.isSame(as: card) { return }
        if !quiet.isEmpty { card.card.quietCards = quiet.sorted() }
        sentCard = card
        Task {
            if await connection?.send(card) != true, sentCard == card { sentCard = nil }
        }
    }

    private func markUsed(_ deviceId: String) {
        guard let index = devices.firstIndex(where: { $0.id == deviceId }) else { return }
        devices[index].lastUsedAt = Date()
        saveDevices()
    }

    // MARK: - Helpers

    func note(_ text: String, isError: Bool = false) {
        log.insert(LogEntry(text: text, isError: isError), at: 0)
        if log.count > 30 { log.removeLast(log.count - 30) }
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        try JSONDecoder().decode(T.self, from: data)
    }

    private func respond<T: Encodable>(_ value: T) -> (status: Int, body: Data) {
        (200, (try? JSONEncoder().encode(value)) ?? Data())
    }

    private func failure(_ status: Int, _ message: String) -> (status: Int, body: Data) {
        (status, (try? JSONEncoder().encode(ErrorResponse(error: message))) ?? Data())
    }

    /// On the power adapter, stay awake so the iPhone can reach the Mac while it's locked.
    private func updateSleepAssertion() {
        let wanted = keepAwakeOnPower && Self.isOnPowerAdapter
        if wanted, sleepAssertion == nil {
            var assertion: IOPMAssertionID = 0
            let reason = "\(Brand.name) keeps this Mac reachable so your iPhone can unlock it" as CFString
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &assertion) == kIOReturnSuccess {
                sleepAssertion = assertion
            }
        } else if !wanted, let assertion = sleepAssertion {
            IOPMAssertionRelease(assertion)
            sleepAssertion = nil
        }
    }

    private static var isOnPowerAdapter: Bool {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        return (IOPSGetProvidingPowerSourceType(snapshot).takeUnretainedValue() as String) == kIOPMACPowerKey
    }
}

/// Quotes text for /bin/sh.
private func shellQuoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
}
