import AppCore
import CoreBluetooth
import Foundation
import OSLog

@MainActor
final class NearbyPeripheral: NSObject, @preconcurrency CBPeripheralManagerDelegate {
    private struct Pending {
        let deadline: ContinuousClock.Instant
        let acknowledged: () -> Void
    }

    private var manager: CBPeripheralManager?
    private let timing = Logger(subsystem: Brand.bundleID, category: "ApprovalTiming")
    private var keys: [String: NearbyKey] = [:]
    private var services: [String: CBMutableService] = [:]
    private var ready: Set<String> = []
    private var rotation: Task<Void, Never>?
    private var pending: [String: [Data: Pending]] = [:]

    func configure(keys: [String: NearbyKey]) {
        self.keys = keys
        if manager == nil, !keys.isEmpty {
            manager = CBPeripheralManager(delegate: self, queue: .main)
        }
        if let manager, manager.state == .poweredOn {
            synchronize(manager)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == CBUUID(string: NearbyKey.characteristic) else { return }
        peripheral.setDesiredConnectionLatency(.low, for: central)
        timing.notice("BLE subscribed")
        guard let id = services.first(where: { $0.value.characteristics?.first === characteristic })?.key,
              let key = keys[id], let value = characteristic as? CBMutableCharacteristic else { return }
        let probe = key.probe()
        guard let receipt = key.probeReceipt(for: probe),
              peripheral.updateValue(probe, for: value, onSubscribedCentrals: [central]) else { return }
        track(receipt, for: id) { [timing] in timing.notice("BLE probe verified") }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        timing.notice("BLE unsubscribed")
    }

    func send(to deviceId: String, acknowledged: @escaping () -> Void) -> Bool {
        guard let manager, manager.state == .poweredOn, ready.contains(deviceId),
              let key = keys[deviceId],
              let characteristic = services[deviceId]?.characteristics?.first as? CBMutableCharacteristic,
              let centrals = characteristic.subscribedCentrals, !centrals.isEmpty else {
            timing.notice("BLE unavailable, using remote delivery")
            return false
        }

        let event = key.event()
        guard let receipt = key.receipt(for: event),
              manager.updateValue(event, for: characteristic, onSubscribedCentrals: centrals) else { return false }

        timing.notice("BLE approval notification sent")
        track(receipt, for: deviceId) { [timing] in
            timing.notice("BLE approval notification acknowledged")
            acknowledged()
        }
        return true
    }

    private func track(_ receipt: Data, for deviceId: String, acknowledged: @escaping () -> Void) {
        let deadline = ContinuousClock.now + .seconds(1)
        pending[deviceId, default: [:]][receipt] = Pending(deadline: deadline, acknowledged: acknowledged)
        Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            self?.pending[deviceId]?[receipt] = nil
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral.state == .poweredOn else {
            rotation?.cancel()
            services.removeAll()
            ready.removeAll()
            pending.removeAll()
            return
        }
        synchronize(peripheral)
    }

    private func synchronize(_ peripheral: CBPeripheralManager) {
        // 仅移除失效的配对，避免打断其他手机的订阅。
        var removed = false
        for (id, service) in services where keys[id].map({ CBUUID(string: $0.service) }) != service.uuid {
            if ready.remove(id) != nil { peripheral.remove(service) }
            services[id] = nil
            pending[id] = nil
            removed = true
        }
        if removed { advertise(peripheral) }
        for (id, key) in keys where services[id] == nil {
            let service = CBMutableService(type: CBUUID(string: key.service), primary: true)
            service.characteristics = [CBMutableCharacteristic(
                type: CBUUID(string: NearbyKey.characteristic), properties: [.notify, .write],
                value: nil, permissions: [.writeable]
            )]
            services[id] = service
            peripheral.add(service)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard let id = services.first(where: { $0.value === service })?.key else {
            if error == nil, let stale = service as? CBMutableService { peripheral.remove(stale) }
            return
        }
        guard error == nil else {
            services[id] = nil
            return
        }
        ready.insert(id)
        advertise(peripheral)
    }

    private static func broadcast(_ service: CBUUID, on peripheral: CBPeripheralManager) {
        // 部分扫描回调只带本地名称。仅复用公开服务标识的前缀，不广播电脑名称。
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [service],
                                     CBAdvertisementDataLocalNameKey: String(service.uuidString.prefix(8))])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if error != nil { timing.error("BLE advertising failed") }
        else { timing.notice("BLE advertising active") }
    }

    private func advertise(_ peripheral: CBPeripheralManager) {
        rotation?.cancel()
        peripheral.stopAdvertising()
        let uuids = ready.sorted().compactMap { services[$0]?.uuid }
        guard let first = uuids.first else { return }
        // 广播包通常只装得下一个 128 位服务。轮播不影响已建立的连接。
        Self.broadcast(first, on: peripheral)
        guard uuids.count > 1 else { return }
        rotation = Task {
            var index = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                guard peripheral.state == .poweredOn else { return }
                index = (index + 1) % uuids.count
                peripheral.stopAdvertising()
                Self.broadcast(uuids[index], on: peripheral)
            }
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let request = requests.first else { return }
        // 每次写入只接受一条完整回执，按配对和事件匹配，消费后不可重放。
        guard requests.count == 1, request.offset == 0, let receipt = request.value, receipt.count == 16,
              let id = services.first(where: { $0.value.characteristics?.first === request.characteristic })?.key,
              let event = pending[id]?.removeValue(forKey: receipt), ContinuousClock.now < event.deadline else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        peripheral.respond(to: request, withResult: .success)
        event.acknowledged()
    }
}
