import AppCore
import CoreBluetooth
import Foundation
import UserNotifications

/// 蓝牙只负责提醒。打开通知后，仍由原有流程拉取待办并完成生物识别。
@MainActor
final class NearbyNotifications: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private struct Pair {
        let name: String
        let key: NearbyKey
    }

    private let characteristicID = CBUUID(string: NearbyKey.characteristic)
    private var pairs: [CBUUID: Pair] = [:]
    private var central: CBCentralManager?
    private var peers: [UUID: CBPeripheral] = [:]
    private var foregroundScan: Task<Void, Never>?
    private var foreground = false

    func setForeground(_ active: Bool) {
        guard foreground != active else { return }
        foreground = active
        scan()
    }

    // 仅保留最近的连接状态，便于区分扫描、连接和订阅失败。
    private var history: [String] = []
    private func record(_ state: String) {
        guard let folder = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true) else { return }
        history = Array(history.suffix(23))
        history.append(String(Int(Date().timeIntervalSince1970)) + " " + state)
        try? history.joined(separator: "\n").write(to: folder.appendingPathComponent("nearby-status.txt"),
                                                  atomically: true, encoding: .utf8)
    }

    func configure(_ machines: [PairedMachine]) {
        var next: [CBUUID: Pair] = [:]
        for machine in machines where machine.platform == "macOS" {
            guard let key = NearbyKey.load(deviceId: machine.deviceId) else { continue }
            next[CBUUID(string: key.service)] = Pair(name: machine.machineName, key: key)
        }
        let changed = pairs.keys != next.keys
        let removedServices = pairs.keys.filter { next[$0] == nil }
        record(machines.isEmpty ? "disabled" : next.isEmpty ? "missing-key" : "configured")
        pairs = next
        guard changed else {
            if let central, central.state == .poweredOn { recover(central) }
            return
        }
        foregroundScan?.cancel()
        for removed in removedServices {
            UserDefaults.standard.removeObject(forKey: "nearby.peer." + removed.uuidString)
        }
        if let central, central.state == .poweredOn {
            central.stopScan()
            for peer in peers.values {
                peer.delegate = nil
                central.cancelPeripheralConnection(peer)
            }
        }
        peers.removeAll()
        if pairs.isEmpty {
            central = nil
        } else if central == nil {
            central = CBCentralManager(delegate: self, queue: .main, options: [
                CBCentralManagerOptionRestoreIdentifierKey: "nearby.notifications",
                CBCentralManagerOptionShowPowerAlertKey: false
            ])
        } else {
            if let central, central.state == .poweredOn { recover(central) }
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState state: [String: Any]) {
        guard central === self.central else { return }
        for peer in state[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? [] {
            peers[peer.identifier] = peer
            peer.delegate = self
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        record("bluetooth-" + String(central.state.rawValue))
        guard central.state == .poweredOn else {
            if central.state != .unknown { peers.removeAll() }
            return
        }
        recover(central)
    }

    private func recover(_ central: CBCentralManager) {
        guard !pairs.isEmpty else { return }
        // 系统可能仍持有连接，重新进入前台时不一定会收到广播。
        let known = pairs.keys.compactMap { service in
            UserDefaults.standard.string(forKey: "nearby.peer." + service.uuidString).flatMap(UUID.init(uuidString:))
        }
        let connected = central.retrieveConnectedPeripherals(withServices: Array(pairs.keys))
        for peer in connected + central.retrievePeripherals(withIdentifiers: known) where peers[peer.identifier] == nil {
            peers[peer.identifier] = peer
            peer.delegate = self
        }
        for peer in peers.values {
            if peer.state == .connected { peer.discoverServices(Array(pairs.keys)) }
            if peer.state == .disconnected { central.connect(peer) }
        }
        scan()
    }

    /// 后台扫描必须指定服务。所有配对均已订阅时停止扫描。
    private func scan() {
        guard let central, central.state == .poweredOn else { return }
        var missing = Set(pairs.keys)
        for peer in peers.values where peer.state == .connected {
            for service in peer.services ?? [] {
                if service.characteristics?.contains(where: { $0.uuid == characteristicID && $0.isNotifying }) == true {
                    missing.remove(service.uuid)
                }
            }
        }
        central.stopScan()
        foregroundScan?.cancel()
        guard !missing.isEmpty else { record("subscribed"); return }
        guard foreground else {
            central.scanForPeripherals(withServices: Array(missing))
            record("background-scan")
            return
        }
        // 场景激活时立即扫描，避免 UIKit 状态尚未同步造成整轮漏扫。
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        record("foreground-scan")
        foregroundScan = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.central === central, central.state == .poweredOn else { return }
            central.stopScan()
            central.scanForPeripherals(withServices: Array(missing))
            self.record("filtered-scan")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central, peers[peripheral.identifier] == nil else { return }
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            + (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        // 扫描模式切换后仍可能收到上一轮回调，始终验证广播标识。
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        guard services.contains(where: { pairs[$0] != nil }) ||
              pairs.keys.contains(where: { String($0.uuidString.prefix(8)) == name }) else { return }
        record("discovered")
        peers[peripheral.identifier] = peripheral
        peripheral.delegate = self
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, peers[peripheral.identifier] === peripheral else { return }
        record("connected")
        peripheral.discoverServices(Array(pairs.keys))
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        disconnected(central, peripheral)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        disconnected(central, peripheral)
    }

    private func disconnected(_ central: CBCentralManager, _ peer: CBPeripheral) {
        guard central === self.central, peers[peer.identifier] === peer else { return }
        record("disconnected")
        peers.removeValue(forKey: peer.identifier)
        scan()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = (peripheral.services ?? []).filter { pairs[$0.uuid] != nil }
        guard error == nil, !services.isEmpty else {
            record("missing-service")
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        for service in services {
            peripheral.discoverCharacteristics([characteristicID], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        peripheral.discoverServices(Array(pairs.keys))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let characteristic = service.characteristics?.first(where: { $0.uuid == characteristicID }) else {
            record("missing-characteristic")
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.setNotifyValue(true, for: characteristic)
        if characteristic.isNotifying { scan() }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying else {
            record("subscription-failed")
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        scan()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let received = Date()
        guard error == nil, peers[peripheral.identifier] === peripheral, characteristic.uuid == characteristicID,
              let service = characteristic.service?.uuid, let pair = pairs[service],
              let event = characteristic.value else { return }
        if let receipt = pair.key.probeReceipt(for: event) {
            UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "nearby.peer." + service.uuidString)
            record("probe-received")
            peripheral.writeValue(receipt, for: characteristic, type: .withResponse)
            return
        }
        guard let receipt = pair.key.receipt(for: event), NearbyReplay.accept(event) else { return }

        let content = UNMutableNotificationContent()
        content.title = "\(pair.name) is waiting for you"
        content.body = "Tap to approve or deny with \(Brand.name)."
        content.sound = .default
        // 与中继发送的限时审批通知保持一致，仍由用户控制时效性通知权限。
        content.interruptionLevel = .timeSensitive
        let request = UNNotificationRequest(identifier: event.base64EncodedString(), content: content, trigger: nil)
        Task {
            let center = UNUserNotificationCenter.current()
            guard pairs[service] != nil else { return }
            let started = Date()
            do {
                try await center.add(request)
            } catch {
                AlertTiming.mark("submit-failed")
                return
            }
            let accepted = Date()
            // 系统会按当前权限处理通知。提交后再核实授权，避免阻塞锁屏提醒。
            let settings = await center.notificationSettings()
            defer {
                AlertTiming.submitted(request.identifier, received: received, started: started, accepted: accepted)
                AlertTiming.settings(settings)
            }
            guard settings.authorizationStatus == .authorized, pairs[service] != nil,
                  peers[peripheral.identifier] === peripheral, peripheral.state == .connected else { return }
            peripheral.writeValue(receipt, for: characteristic, type: .withResponse)
        }
    }
}

/// 先原子写入已验签的事件，再调度通知。写入失败时交给远程推送兜底。
@MainActor
enum NearbyReplay {
    static func accept(_ event: Data) -> Bool {
        do {
            let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
            return try accept(event, now: Date().timeIntervalSince1970, file: directory.appendingPathComponent("nearby-events"))
        } catch {
            return false
        }
    }

    static func accept(_ event: Data, now: TimeInterval, file: URL) throws -> Bool {
        func fresh(_ value: Data) -> Bool {
            let seconds = value.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return value.count == 20 && abs(Double(seconds) - floor(now)) <= 30
        }
        guard fresh(event) else { return false }
        var events: [Data]
        do {
            events = try JSONDecoder().decode([Data].self, from: Data(contentsOf: file)).filter(fresh)
        } catch CocoaError.fileReadNoSuchFile {
            events = []
        }
        guard !events.contains(event) else { return false }
        events.append(event)
        try JSONEncoder().encode(events).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return true
    }
}
