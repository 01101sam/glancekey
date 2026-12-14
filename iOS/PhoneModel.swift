import AppCore
import Foundation
import LocalAuthentication
import SwiftUI
import UIKit
import UserNotifications

struct PairedMachine: Codable, Identifiable, Equatable {
    var id: String { machineId }
    var machineId: String
    var machineName: String
    /// "macOS" or "linux".
    var platform: String
    var relay: URL
    var deviceId: String

    var client: RelayClient { RelayClient(relay: relay, machineId: machineId) }
    var symbolName: String { platform == "macOS" ? "laptopcomputer" : "desktopcomputer" }
    var kind: String { platform == "macOS" ? "Mac" : "Linux" }
}

struct OperationResult: Equatable {
    var success: Bool
    var message: String
    var date = Date()
}

enum OperationState: Equatable {
    case idle
    case working(String)
    case finished(OperationResult)
}

/// What a computer answered when the app last asked, which needs no Face ID.
struct MachineStatus: Equatable {
    /// nil if the computer couldn't tell or runs an older version of the app.
    var locked: Bool?
    var approvals: [Approval] = []
    /// Why the computer couldn't be reached.
    var error: String?
    /// How long its approvals wait for the iPhone (`ApprovalWait`); nil if it can't be changed from here.
    var approvalWait: Int?
    var checkedAt = Date()

    func waitingApprovals(on machine: PairedMachine) -> [WaitingApproval] {
        let now = Date()
        return approvals.compactMap { approval in
            let seconds = min(max(approval.expiresIn, 0), ApprovalWait.untilAnswered)
            let expiresAt = checkedAt.addingTimeInterval(TimeInterval(seconds))
            guard expiresAt > now else { return nil }
            return WaitingApproval(machine: machine, approval: approval, expiresAt: expiresAt)
        }
    }
}

private extension MachineStatus {
    init(_ hello: HelloResponse) {
        self.init(locked: hello.locked, approvals: hello.approvals ?? [], approvalWait: hello.approvalWait)
    }
}

private struct ComputerNotPaired: LocalizedError {
    var errorDescription: String? { "This computer is no longer paired. Choose a paired computer." }
}

/// A password prompt on one of the computers, waiting for you (see `Approval`).
struct WaitingApproval: Identifiable, Equatable {
    var id: String { approval.id }
    let machine: PairedMachine
    let approval: Approval
    let expiresAt: Date
}

@MainActor
final class PhoneModel: ObservableObject {
    static let shared = PhoneModel()

    private enum Defaults {
        static let machines = "pairedMachines"
        static let notifications = "notificationsEnabled"
        static let pushToken = "pushToken"
    }

    @Published private(set) var machines: [PairedMachine]
    @Published private(set) var states: [String: OperationState] = [:]
    @Published private(set) var statuses: [String: MachineStatus] = [:]
    @Published private(set) var approvalStates: [String: OperationState] = [:]
    @Published private(set) var isPairing = false
    @Published var pairingResult: OperationResult?
    /// A pairing code waiting for you to confirm it: one from a link (which could come from anywhere), or one that
    /// would replace a pairing. ContentView asks.
    @Published var pendingInvite: PairingInvite?
    /// Computers notify this iPhone when they wait for an approval: the relay sends Apple a notification for
    /// `pushToken`. Turning it on asks for permission first.
    @Published var notificationsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(notificationsEnabled, forKey: Defaults.notifications)
            if notificationsEnabled, !oldValue {
                Task { await enableNotifications() }
            } else if !notificationsEnabled {
                nearby.configure([])
                notificationProblem = nil
                Task { await refresh() }
            }
        }
    }
    /// Why notifications don't work, if they don't.
    @Published var notificationProblem: String?
    /// The lock screen card (`LiveCardController`).
    @Published var liveCardEnabled = LiveCardController.shared.isEnabled {
        didSet {
            guard liveCardEnabled != oldValue else { return }
            Task {
                await LiveCardController.shared.setEnabled(liveCardEnabled)
                await refresh()
            }
        }
    }
    /// A request or computer the list should scroll to: the one a lock screen card button was about.
    @Published var scrollTarget: String?
    /// The subscription, offered when something needs it (`freeLimitsBlock`); ContentView shows it.
    @Published var offer: UnlimitedOffer?
    /// Where Apple delivers this iPhone's notifications; nil until Apple hands it over.
    private var pushToken: String?
    /// The push token, while notifications are on.
    var notificationAddress: String? { notificationsEnabled ? pushToken : nil }

    private struct InFlight {
        let id = UUID()
        let action: Action
        let machineId: String
        let task: Task<OperationResult, Never>
    }

    private var inFlight: InFlight?
    private var smartTask: Task<OperationResult?, Never>?
    private var liveRefresh: Task<Void, Never>?
    private var cameFromBackground = true

    private init() {
        let defaults = UserDefaults.standard
        let saved = defaults.data(forKey: Defaults.machines).flatMap { try? JSONDecoder().decode([PairedMachine].self, from: $0) } ?? []
        machines = saved.filter { Brand.isHostedRelay($0.relay) && Brand.isMachineID($0.machineId) }
        notificationsEnabled = defaults.bool(forKey: Defaults.notifications)
        pushToken = defaults.string(forKey: Defaults.pushToken)
    }

    func state(for machine: PairedMachine) -> OperationState {
        states[machine.machineId] ?? .idle
    }

    func isWorking(on machine: PairedMachine) -> Bool {
        if case .working = state(for: machine) { return true }
        return false
    }

    func approvalState(for waiting: WaitingApproval) -> OperationState {
        approvalStates[waiting.id] ?? .idle
    }

    var waitingApprovals: [WaitingApproval] {
        machines.flatMap { machine in
            statuses[machine.machineId]?.waitingApprovals(on: machine) ?? []
        }
    }

    var lockedMachines: [PairedMachine] {
        machines.filter { statuses[$0.machineId]?.locked == true }
    }

    // MARK: - Asking the computers (no Face ID)

    func checkApprovals(onMachineWithId id: String, showInApp: Bool) async throws -> [WaitingApproval] {
        guard let machine = machines.first(where: { $0.machineId == id }) else { throw ComputerNotPaired() }
        let hello = try await machine.client.hello(deviceId: machine.deviceId)
        try Task.checkCancellation()
        guard machines.contains(where: { $0.machineId == id && $0.deviceId == machine.deviceId }) else {
            throw ComputerNotPaired()
        }

        let status = MachineStatus(hello)
        let pending = status.waitingApprovals(on: machine)
        if showInApp {
            statuses[id] = status
            scrollTarget = pending.first?.id ?? id
        }
        return pending
    }

    enum ApprovalDecision: String {
        case approve = "Approve"
        case deny = "Deny"
    }

    private struct ApprovalKey: Hashable {
        let machineId, deviceId, id, nonce: String

        init(_ request: WaitingApproval) {
            machineId = request.machine.machineId
            deviceId = request.machine.deviceId
            id = request.id
            nonce = request.approval.nonce
        }
    }

    private struct ApprovalError: LocalizedError {
        let errorDescription: String?
    }

    private enum ApprovalEvent {
        case ready
        case cancelled(ApprovalKey)
        case finished(ApprovalKey, ApprovalDecision, OperationResult)
        case available(Set<ApprovalKey>, since: Date)
    }

    private var approvalShortcuts: [String: AsyncThrowingStream<ApprovalEvent, Error>.Continuation] = [:]
    private var sentAnswers: Set<ApprovalKey> = []

    private var approvalSceneActive = false

    // 系统完成前台切换请求时，锁屏动画和场景激活可能还没结束。
    private func waitForApprovalScene() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !approvalSceneActive || UIApplication.shared.applicationState != .active {
            guard ContinuousClock.now < deadline else { throw ForegroundRequired() }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
    }

    func approveAction(onMachineWithId id: String, bringToForeground: @MainActor () async throws -> Void) async throws -> ApprovalDecision {
        guard approvalShortcuts[id] == nil else {
            throw ApprovalError(errorDescription: "Already waiting for a decision on this computer.")
        }
        // 查询期间也可能收到界面操作的回执。先登记，再按查询结果筛选已缓冲的事件。
        let (events, output) = AsyncThrowingStream<ApprovalEvent, Error>.makeStream()
        approvalShortcuts[id] = output
        defer {
            approvalShortcuts[id] = nil
            output.finish()
        }

        // 仅在有待办时请求前台。解锁期间不能把新的请求当成触发快捷指令的那一条。
        let background = !approvalSceneActive || UIApplication.shared.applicationState != .active
        var snapshot = try await checkApprovals(onMachineWithId: id, showInApp: !background)
        if background, !snapshot.isEmpty {
            let original = Set(snapshot.map(ApprovalKey.init))
            if UIApplication.shared.applicationState != .active { try await bringToForeground() }
            try await waitForApprovalScene()
            snapshot = try await checkApprovals(onMachineWithId: id, showInApp: true)
            guard Set(snapshot.map(ApprovalKey.init)) == original else {
                throw ApprovalError(errorDescription: "Requests changed. Review them in the app.")
            }
        }
        guard let first = snapshot.first else { throw ApprovalError(errorDescription: "No requests are waiting.") }
        try await waitForApprovalScene()
        let checkedAt = Date()
        var pending = Set(snapshot.map(ApprovalKey.init))
        let expiry = Task {
            for deadline in Set(snapshot.map(\.expiresAt)).sorted() {
                try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                let active = snapshot.filter { $0.expiresAt > Date() }
                output.yield(.available(sentAnswers.union(active.map(ApprovalKey.init)), since: Date()))
            }
        }
        var automatic: Task<Void, Never>?
        defer {
            expiry.cancel()
            automatic?.cancel()
        }

        var autoApprove = snapshot.count == 1
        output.yield(.ready)
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .ready:
                guard autoApprove else { continue }
                automatic = Task {
                    do {
                        try await waitForApprovalScene()
                    } catch {
                        output.finish(throwing: error)
                        return
                    }
                    guard first.expiresAt > Date(), !Task.isCancelled else { return }
                    await approve(first)
                }
            case .cancelled(let key):
                if pending.contains(key) {
                    autoApprove = false
                    automatic?.cancel()
                }
            case .finished(let key, let decision, let result):
                guard pending.contains(key) else { continue }
                guard result.success else { throw ApprovalError(errorDescription: result.message) }
                return decision
            case .available(let active, let since):
                guard since >= checkedAt else { continue }
                pending.formIntersection(active)
                if pending.isEmpty { throw ApprovalError(errorDescription: "The requests are no longer waiting.") }
            }
        }
        throw CancellationError()
    }

    /// Asks every paired computer whether it's locked and what it's waiting for, all at once.
    func refresh() async {
        let started = Date()
        // Sending "" when notifications or the card are off makes the computers forget them.
        let token = notificationsEnabled ? pushToken : ""
        let results = await withTaskGroup(of: (PairedMachine, Result<HelloResponse, Error>).self) { group in
            for machine in machines {
                let card = LiveCardController.shared.cardId(for: machine)
                group.addTask {
                    do {
                        return (machine, .success(try await machine.client.hello(deviceId: machine.deviceId, pushToken: token, cardId: card)))
                    } catch {
                        return (machine, .failure(error))
                    }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        // Cancelled because you tapped something meanwhile: the failed requests say nothing about the computers.
        guard !Task.isCancelled else { return }
        for (machine, result) in results {
            switch result {
            case .success(let hello):
                let status = MachineStatus(hello)
                statuses[machine.machineId] = status
                if let output = approvalShortcuts[machine.machineId] {
                    // 电脑可能先移除请求，稍后才返回命令的回执。
                    let active = status.waitingApprovals(on: machine).map(ApprovalKey.init)
                    output.yield(.available(sentAnswers.union(active), since: started))
                }
                if hello.machineName != machine.machineName {
                    update(machine.machineId) { $0.machineName = hello.machineName }
                }
            case .failure(let error):
                statuses[machine.machineId] = MachineStatus(error: Self.describe(error))
            }
        }
        await LiveCardController.shared.show(liveCardContent)
    }

    /// What the lock screen card shows, as far as the app knows.
    var liveCardContent: LiveCardAttributes.ContentState {
        // Only the computers on the card's relay, which pushes the whole card.
        let onCard = machines.filter { LiveCardController.shared.isOnCard($0) }
        let computers = onCard.map { machine -> LiveCardAttributes.ContentState.Computer in
            let status = statuses[machine.machineId]
            let state: LiveCardAttributes.ContentState.Computer.State = switch (status?.error, status?.locked) {
            case (.some, _): .offline
            case (nil, true?): .locked
            case (nil, false?): .unlocked
            default: .unknown
            }
            return .init(id: machine.machineId, name: machine.machineName, state: state)
        }
        let requests = waitingApprovals.filter { LiveCardController.shared.isOnCard($0.machine) }.prefix(3).map {
            LiveCardAttributes.ContentState.Request(computer: $0.machine.machineId, id: $0.approval.id, title: $0.approval.title,
                                                    detail: $0.approval.detail, until: Int($0.expiresAt.timeIntervalSince1970))
        }
        return .init(computers: computers, requests: Array(requests), key: LiveCardController.shared.key)
    }

    /// Siri, Shortcuts and the Action button unlock the one locked computer (`perform(_:onMachineWithId:)`).
    /// 智能解锁只展示待审批请求。Approve Action 可对唯一请求直接发起生物识别验证。
    @discardableResult
    func smartOpen() async -> OperationResult? {
        if let smartTask { return await smartTask.value }
        let task = Task { await runSmartOpen() }
        smartTask = task
        let result = await task.value
        smartTask = nil
        return result
    }

    private func runSmartOpen() async -> OperationResult? {
        await refresh()
        let waiting = waitingApprovals
        let locked = lockedMachines
        switch (waiting.count, locked.count) {
        case (0, 1):
            return await perform(.unlock, on: locked[0])
        case (0, 0):
            // An older computer doesn't say whether it's locked: unlock it if it's the only one, as before.
            if machines.count == 1, let machine = machines.first, let status = statuses[machine.machineId],
               status.error == nil, status.locked == nil {
                return await perform(.unlock, on: machine)
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: - Unlock and lock

    /// Runs `action` with Face ID. A second identical request while one is running waits for that one instead.
    @discardableResult
    func perform(_ action: Action, on machine: PairedMachine) async -> OperationResult {
        while let current = inFlight {
            if current.action == action && current.machineId == machine.machineId { return await current.task.value }
            _ = await current.task.value
        }
        let operation = InFlight(action: action, machineId: machine.machineId, task: Task { [weak self] in
            await self?.run(action, on: machine) ?? OperationResult(success: false, message: "Cancelled")
        })
        inFlight = operation
        let result = await operation.task.value
        if inFlight?.id == operation.id { inFlight = nil }
        return result
    }

    /// For Siri, Shortcuts and the Action button. Without a computer, unlocking does what's waiting (see
    /// `smartOpen`) and locking uses the first one paired.
    func perform(_ action: Action, onMachineWithId machineId: String?) async -> OperationResult {
        if machineId == nil, action == .unlock, !machines.isEmpty {
            return await smartOpen() ?? OperationResult(success: true, message: waitingSummary)
        }
        guard let machine = machines.first(where: { $0.machineId == machineId }) ?? machines.first else {
            return OperationResult(success: false, message: "Pair \(Brand.name) with a computer first.")
        }
        return await perform(action, on: machine)
    }

    /// What's left after a smart open that didn't act, for Siri.
    private var waitingSummary: String {
        let waiting = waitingApprovals.count, locked = lockedMachines.count
        if waiting > 0 { return "Open \(Brand.name) to approve: \(waiting) request(s) waiting." }
        if locked == 0 { return "Nothing is locked or waiting." }
        return "Open \(Brand.name) to choose: \(locked) computers are locked."
    }

    private func run(_ action: Action, on machine: PairedMachine) async -> OperationResult {
        if action == .unlock, let blocked = freeLimitsBlock([machine]) {
            states[machine.machineId] = .finished(blocked)
            return blocked
        }
        states[machine.machineId] = .working(action == .unlock ? "Unlocking…" : "Locking…")
        let context = Biometry.context()
        let reason = action == .unlock ? "Unlock \(machine.machineName)" : "Lock \(machine.machineName)"

        // Ask for Face ID while fetching the challenge, so the two waits overlap.
        async let approval = context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
        let result: OperationResult
        do {
            let hello: HelloResponse
            do {
                hello = try await machine.client.hello(deviceId: machine.deviceId)
            } catch {
                context.invalidate() // dismisses the Face ID sheet
                _ = try? await approval
                throw error
            }
            _ = try await approval

            let request = try signedCommand(action, on: machine, hello: hello, context: context)
            let response = try await machine.client.command(action, nonce: hello.nonce, signature: request.signature, deviceId: machine.deviceId,
                                                            passwordKey: request.passwordKey, wrappedKey: request.wrappedKey)
            if hello.machineName != machine.machineName {
                update(machine.machineId) { $0.machineName = hello.machineName }
            }
            result = OperationResult(success: response.ok, message: response.message)
        } catch {
            result = OperationResult(success: false, message: Self.describe(error))
        }
        states[machine.machineId] = .finished(result)
        if result.success, action == .unlock { countUse(of: [machine]) }
        if result.success, action != .status {
            statuses[machine.machineId]?.locked = action == .lock
            await LiveCardController.shared.set(machine.machineId, to: action == .lock ? .locked : .unlocked)
        }
        haptic(for: result)
        return result
    }

    private struct SignedCommand {
        var signature: Data
        var passwordKey: String?
        var wrappedKey: WrappedKey?
    }

    /// Signs `action` for `hello`'s challenge. For a computer that seals its password (`PasswordSeal`) it also sends
    /// the password key it asked for, and for an unlock the key that opens the password, wrapped to the challenge's
    /// session key. `context` must already have passed Face ID.
    private func signedCommand(_ action: Action, on machine: PairedMachine, hello: HelloResponse, context: LAContext) throws -> SignedCommand {
        let passwordKey = hello.wantsPasswordKey == true ? try DeviceKey.passwordKey(tag: machine.deviceId).base64EncodedString() : nil
        var wrappedKey: WrappedKey?
        if action == .unlock, let sealed = hello.sealedPassword, let sealKey = Data(base64Encoded: sealed.sealKey) {
            let secret = try DeviceKey.passwordSecret(with: sealKey, tag: machine.deviceId, context: context)
            let key = PasswordSeal.passwordKey(sharedSecret: secret, sealKey: sealKey, machineId: machine.machineId, deviceId: machine.deviceId)
            wrappedKey = try PasswordSeal.wrap(key, sessionKey: sealed.sessionKey, machineId: machine.machineId,
                                               deviceId: machine.deviceId, nonce: hello.nonce)
        }
        let message = SignedMessage.bytes(machineId: machine.machineId, deviceId: machine.deviceId, action: action, nonce: hello.nonce,
                                          sessionKey: hello.sealedPassword?.sessionKey, passwordKey: passwordKey, wrappedKey: wrappedKey)
        return SignedCommand(signature: try DeviceKey.sign(message, tag: machine.deviceId, context: context),
                             passwordKey: passwordKey, wrappedKey: wrappedKey)
    }

    private func haptic(for result: OperationResult) {
        if result.success {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else if result.message != "Cancelled" {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    /// Unlocks every locked computer with one Face ID.
    @discardableResult
    func unlockAll() async -> OperationResult {
        let targets = lockedMachines
        guard !targets.isEmpty, inFlight == nil, !targets.contains(where: { if case .working = state(for: $0) { true } else { false } }) else {
            return OperationResult(success: false, message: "Nothing to unlock right now.")
        }
        if let blocked = freeLimitsBlock(targets) { return blocked }
        for machine in targets { states[machine.machineId] = .working("Unlocking…") }
        let context = Biometry.context()
        let names = ListFormatter.localizedString(byJoining: targets.map(\.machineName))

        // As with one computer: fetch the challenges while Face ID runs.
        async let approval = context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: "Unlock \(names)")
        let hellos = await withTaskGroup(of: (String, Result<HelloResponse, Error>).self) { group in
            for machine in targets {
                group.addTask {
                    do { return (machine.machineId, .success(try await machine.client.hello(deviceId: machine.deviceId))) }
                    catch { return (machine.machineId, .failure(error)) }
                }
            }
            return await group.reduce(into: [String: Result<HelloResponse, Error>]()) { $0[$1.0] = $1.1 }
        }
        do {
            _ = try await approval
        } catch {
            let result = OperationResult(success: false, message: Self.describe(error))
            for machine in targets { states[machine.machineId] = .finished(result) }
            haptic(for: result)
            return result
        }

        var requests: [(PairedMachine, String, SignedCommand)] = []
        for machine in targets {
            do {
                let hello = try hellos[machine.machineId]!.get()
                requests.append((machine, hello.nonce, try signedCommand(.unlock, on: machine, hello: hello, context: context)))
            } catch {
                states[machine.machineId] = .finished(OperationResult(success: false, message: Self.describe(error)))
            }
        }
        let results = await withTaskGroup(of: (String, OperationResult).self) { group in
            for (machine, nonce, request) in requests {
                group.addTask {
                    do {
                        let response = try await machine.client.command(.unlock, nonce: nonce, signature: request.signature,
                                                                        deviceId: machine.deviceId, passwordKey: request.passwordKey,
                                                                        wrappedKey: request.wrappedKey)
                        return (machine.machineId, OperationResult(success: response.ok, message: response.message))
                    } catch {
                        return (machine.machineId, OperationResult(success: false, message: Self.describe(error)))
                    }
                }
            }
            return await group.reduce(into: [String: OperationResult]()) { $0[$1.0] = $1.1 }
        }
        for (machineId, result) in results {
            states[machineId] = .finished(result)
            if result.success {
                statuses[machineId]?.locked = false
                await LiveCardController.shared.set(machineId, to: .unlocked)
            }
        }
        countUse(of: targets.filter { results[$0.machineId]?.success == true })
        let failed = targets.count - results.values.filter(\.success).count
        let result = failed == 0
            ? OperationResult(success: true, message: "Unlocked \(names)")
            : OperationResult(success: false, message: "\(failed) of \(targets.count) didn't unlock")
        haptic(for: result)
        return result
    }

    // MARK: - Free limits (Store)

    /// Stops an unlock or approval on `targets` that the free version doesn't cover, before Face ID, and offers the
    /// subscription instead. The computers just ask for the password as usual.
    private func freeLimitsBlock(_ targets: [PairedMachine]) -> OperationResult? {
        let store = Store.shared
        if targets.contains(where: { store.isBeyondFreeComputers($0, among: machines) }) {
            offer = UnlimitedOffer(reason: .computers)
            return OperationResult(success: false, message: store.computerLimitMessage)
        }
        guard !store.canUse(targets.filter { store.isLimited($0.relay) }.count) else { return nil }
        offer = UnlimitedOffer(reason: .daily)
        return OperationResult(success: false, message: "Today's free unlocks and approvals are used up.")
    }

    /// Counts successful unlocks and approvals on `targets`: for the free limits, and for when to ask for a rating.
    private func countUse(of targets: [PairedMachine]) {
        let store = Store.shared
        store.recordUse(targets.filter { store.isLimited($0.relay) }.count)
        if !targets.isEmpty { ReviewPrompt.recordSuccess() }
    }

    // MARK: - Approvals

    /// Sets how long `machine`'s approvals wait for this iPhone, after Face ID. The computer keeps the setting and checks
    /// the signature over the value.
    @discardableResult
    func setApprovalWait(_ wait: Int, on machine: PairedMachine) async -> OperationResult {
        let context = Biometry.context()
        let result: OperationResult
        do {
            async let approval = context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                        localizedReason: "Let \(machine.machineName) wait \(ApprovalWait.name(wait).lowercased())")
            let hello = try await machine.client.hello(deviceId: machine.deviceId)
            _ = try await approval
            let message = WaitMessage.bytes(machineId: machine.machineId, deviceId: machine.deviceId, nonce: hello.nonce, wait: wait)
            let signature = try DeviceKey.sign(message, tag: machine.deviceId, context: context)
            let response = try await machine.client.setWait(wait, nonce: hello.nonce, signature: signature, deviceId: machine.deviceId)
            result = OperationResult(success: response.ok, message: response.message)
            if response.ok { statuses[machine.machineId]?.approvalWait = wait }
        } catch {
            result = OperationResult(success: false, message: Self.describe(error))
        }
        if !result.success, result.message != "Cancelled" { states[machine.machineId] = .finished(result) }
        return result
    }

    /// Approves a waiting password prompt with Face ID. The computer verifies the signature.
    @discardableResult
    func approve(_ waiting: WaitingApproval) async -> OperationResult {
        if case .working = approvalState(for: waiting) { return OperationResult(success: false, message: "Already approving") }
        if let blocked = freeLimitsBlock([waiting.machine]) {
            approvalStates[waiting.id] = .finished(blocked)
            approvalShortcuts[waiting.machine.id]?.yield(.finished(ApprovalKey(waiting), .approve, blocked))
            return blocked
        }
        approvalStates[waiting.id] = .working("Approving…")
        let machine = waiting.machine, approval = waiting.approval
        let context = Biometry.context()
        let title = approval.title.count > 60 ? String(approval.title.prefix(59)) + "…" : approval.title
        let result: OperationResult
        var decision: ApprovalDecision? = .approve
        do {
            _ = try await withTaskCancellationHandler {
                try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: "Approve “\(title)” on \(machine.machineName)")
            } onCancel: {
                context.invalidate()
            }
            try Task.checkCancellation()
            let message = ApprovalMessage.bytes(machineId: machine.machineId, deviceId: machine.deviceId, approval: approval)
            let signature = try DeviceKey.sign(message, tag: machine.deviceId, context: context)
            sentAnswers.insert(ApprovalKey(waiting))
            let response = try await machine.client.approve(approval, signature: signature, deviceId: machine.deviceId)
            result = OperationResult(success: response.ok, message: response.ok ? "Approved on \(machine.machineName)" : response.message)
        } catch is CancellationError where Task.isCancelled {
            decision = nil
            result = OperationResult(success: false, message: "Cancelled")
        } catch {
            if let error = error as? LAError, [.userCancel, .appCancel, .systemCancel, .userFallback].contains(error.code) {
                decision = nil
            }
            result = OperationResult(success: false, message: Self.describe(error))
        }
        if result.success { countUse(of: [machine]) }
        finish(waiting, with: result, decision: decision)
        return result
    }

    /// Makes the computer stop waiting and ask for its password. No Face ID needed.
    func deny(_ waiting: WaitingApproval) async {
        approvalStates[waiting.id] = .working("Denying…")
        sentAnswers.insert(ApprovalKey(waiting))
        let result: OperationResult
        do {
            let response = try await waiting.machine.client.deny(waiting.approval, deviceId: waiting.machine.deviceId)
            result = OperationResult(success: response.ok, message: response.message)
        } catch {
            result = OperationResult(success: false, message: Self.describe(error))
        }
        finish(waiting, with: result, decision: .deny)
    }

    /// 取消生物识别后，仍可在界面上重试或拒绝。只有命令已发送时才移除请求。
    private func finish(_ waiting: WaitingApproval, with result: OperationResult, decision: ApprovalDecision?) {
        let key = ApprovalKey(waiting)
        let output = approvalShortcuts[key.machineId]
        if let decision { output?.yield(.finished(key, decision, result)) }
        else { output?.yield(.cancelled(key)) }
        approvalStates[waiting.id] = .finished(result)
        if sentAnswers.remove(key) != nil {
            statuses[waiting.machine.machineId]?.approvals.removeAll { $0.id == waiting.id }
            states[waiting.machine.machineId] = .finished(result)
            Task { await LiveCardController.shared.remove(request: waiting.id) }
        }
        haptic(for: result)
    }

    nonisolated static func describe(_ error: Error) -> String {
        if let error = error as? LAError {
            switch error.code {
            // No "Enter Password" in the prompt (`Biometry.context`), but should iOS offer it anyway: it can't open the key.
            case .userCancel, .appCancel, .systemCancel, .userFallback: return "Cancelled"
            case .biometryNotEnrolled: return "Set up \(Biometry.name) in Settings first."
            case .passcodeNotSet: return "Set a passcode and \(Biometry.name) in Settings first."
            // Only Face ID has a switch per app in Settings.
            case .biometryNotAvailable where Biometry.isTouchID: return "Touch ID isn't available. Check it in Settings, Touch ID & Passcode."
            case .biometryNotAvailable: return "Face ID isn't available. Allow it for \(Brand.name) in Settings."
            case .biometryLockout: return "\(Biometry.name) is locked. Unlock your iPhone with its passcode, then try again."
            case .authenticationFailed: return "\(Biometry.name) didn't recognise you."
            default: return error.localizedDescription
            }
        }
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        return "Couldn't sign the request. If you changed \(Biometry.name) since pairing, pair this iPhone again."
    }

    // MARK: - Pairing

    func handle(url: URL) {
        guard url.scheme == Brand.urlScheme else { return }
        switch url.host {
        case "card":
            if let link = LiveCardLink(url: url, key: LiveCardController.shared.key) { Task { await open(link) } }
        default:
            if let invite = invite(from: url.absoluteString) { pendingInvite = invite }
        }
    }

    /// A button on the lock screen card that needs Face ID, which opened the app.
    private func open(_ link: LiveCardLink) async {
        switch link {
        case .open(let request):
            await refresh()
            scrollTarget = request
        case .unlock(let computer, let shown), .lock(let computer, let shown):
            guard let machine = machines.first(where: { $0.machineId == computer }) else { return }
            scrollTarget = computer
            // Only for the computer the card named: the relay fills in the card, so it could name another.
            guard shown == LiveCardLink.shown(machine.machineName) else { return }
            let unlocking = link == .unlock(computer: computer, shown: shown)
            // The card shows it working too, for when you go back to the Lock Screen.
            await LiveCardController.shared.setBusy(computer, unlocking ? .unlock : .lock)
            await perform(unlocking ? .unlock : .lock, on: machine)
            await LiveCardController.shared.setBusy(computer, nil)
        case .approve(let computer, let request, let shown):
            // The request as the computer has it now, with its challenge.
            await refresh()
            if let waiting = waitingApprovals.first(where: { $0.machine.machineId == computer && $0.approval.id == request }) {
                scrollTarget = request
                // Right away only if the card showed all of it. Otherwise it's on screen here, waiting for Approve.
                guard shown == LiveCardLink.shown(waiting.approval.title, waiting.machine.machineName) else { return }
                await LiveCardController.shared.setBusy(request, .approve)
                await approve(waiting)
                await LiveCardController.shared.setBusy(request, nil)
            } else if machines.contains(where: { $0.machineId == computer }) {
                states[computer] = .finished(OperationResult(success: false, message: "That request isn't waiting anymore."))
                scrollTarget = computer
            }
        }
    }

    /// Pairs with a code you pasted, after asking if it replaces a pairing.
    func pair(code: String) async {
        guard let invite = invite(from: code) else { return }
        if pairedMachine(replacedBy: invite) != nil {
            pendingInvite = invite
        } else {
            await pair(invite)
        }
    }

    /// The paired computer that pairing with `invite` would replace.
    func pairedMachine(replacedBy invite: PairingInvite) -> PairedMachine? {
        machines.first { $0.machineId == invite.machineId }
    }

    /// The invite in a pairing code; says so in `pairingResult` if it isn't one.
    private func invite(from code: String) -> PairingInvite? {
        guard let invite = PairingInvite(string: code) else {
            pairingResult = OperationResult(success: false, message: "That isn't a \(Brand.name) pairing code. Update both apps if it should be.")
            return nil
        }
        return invite
    }

    func pair(_ invite: PairingInvite) async {
        pendingInvite = nil
        guard !isPairing else { return }
        guard Store.shared.canPair(on: invite.relay, replacing: invite.machineId, among: machines) else {
            pairingResult = OperationResult(success: false, message: Store.shared.computerLimitMessage)
            offer = UnlimitedOffer(reason: .computers, invite: invite)
            return
        }
        isPairing = true
        defer { isPairing = false }

        let deviceId = UUID().uuidString
        do {
            let publicKey = try DeviceKey.create(tag: deviceId)
            do {
                let passwordKey = invite.wantsPasswordKey == true ? try DeviceKey.passwordKey(tag: deviceId) : nil
                let response = try await RelayClient(invite: invite).pair(invite: invite, deviceId: deviceId, deviceName: UIDevice.current.name,
                                                                          publicKey: publicKey, passwordKey: passwordKey)
                if let previous = machines.first(where: { $0.machineId == response.machineId }) {
                    approvalShortcuts[previous.id]?.finish(throwing: ComputerNotPaired())
                    DeviceKey.delete(tag: previous.deviceId)
                    NearbyKey.remove(deviceId: previous.deviceId)
                }
                if invite.platform == "macOS" { NearbyKey.save(invite: invite, deviceId: deviceId) }
                machines.removeAll { $0.machineId == response.machineId }
                machines.append(PairedMachine(machineId: response.machineId, machineName: response.machineName,
                                              platform: invite.platform, relay: invite.relay, deviceId: deviceId))
                states[response.machineId] = nil
                save()
                configureNearbyNotifications()
                pairingResult = OperationResult(success: true, message: "Paired with \(response.machineName)")
                Task { await refresh() }
            } catch {
                DeviceKey.delete(tag: deviceId)
                throw error
            }
        } catch {
            pairingResult = OperationResult(success: false, message: Self.describe(error))
        }
    }

    func remove(_ machine: PairedMachine) {
        approvalShortcuts[machine.id]?.finish(throwing: ComputerNotPaired())
        DeviceKey.delete(tag: machine.deviceId)
        NearbyKey.remove(deviceId: machine.deviceId)
        machines.removeAll { $0.machineId == machine.machineId }
        states[machine.machineId] = nil
        statuses[machine.machineId] = nil
        save()
        configureNearbyNotifications()
        // The card drops it, on the relay too (or goes, with the last computer).
        Task { await refresh() }
    }

    // MARK: - Notifications

    private let nearby = NearbyNotifications()

    func configureNearbyNotifications() {
        nearby.configure(notificationsEnabled ? machines : [])
    }

    func enableNotifications() async {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        guard granted else {
            notificationsEnabled = false
            notificationProblem = "Allow notifications for \(Brand.name) in Settings, then turn this on again."
            return
        }
        notificationProblem = nil
        configureNearbyNotifications()
        UIApplication.shared.registerForRemoteNotifications()
    }

    func registered(pushToken token: String) {
        notificationProblem = nil
        guard token != pushToken, PushToken.isValid(token) else { return }
        pushToken = token
        UserDefaults.standard.set(token, forKey: Defaults.pushToken)
        Task { await refresh() }
    }

    /// Tapping the notification of a waiting approval shows it.
    func openedFromNotification() async {
        await refresh()
    }

    // MARK: - When the app opens

    func scenePhaseChanged(to phase: ScenePhase) {
        approvalSceneActive = phase == .active
        if phase == .active { startLiveRefresh() } else { liveRefresh?.cancel() }
        switch phase {
        case .background:
            AlertTiming.mark("background")
            nearby.setForeground(false)
            cameFromBackground = true
            // "Paired with …" is news for this visit only.
            pairingResult = nil
        case .active:
            nearby.setForeground(true)
            // Face ID's own sheet makes the app inactive and active again; only react to real launches.
            guard cameFromBackground else { return }
            cameFromBackground = false
            AlertTiming.mark("active")
            configureNearbyNotifications()
            // The app shows what's waiting now, so its notifications are done.
            Task {
                await AlertTiming.observe(clear: true)
                AlertTiming.settings(await UNUserNotificationCenter.current().notificationSettings())
            }
            Task { await Store.shared.refresh() }
            guard !machines.isEmpty, inFlight == nil else { return }
            Task { await refresh() }
        default:
            break
        }
    }

    /// While the app is on screen, new requests (say, a sudo you just typed) show up within a couple of seconds.
    private func startLiveRefresh() {
        liveRefresh?.cancel()
        liveRefresh = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.inFlight == nil, self.smartTask == nil, !self.machines.isEmpty { await self.refresh() }
            }
        }
    }

    // MARK: - Storage

    private func update(_ machineId: String, _ change: (inout PairedMachine) -> Void) {
        guard let index = machines.firstIndex(where: { $0.machineId == machineId }) else { return }
        change(&machines[index])
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(machines), forKey: Defaults.machines)
    }
}
