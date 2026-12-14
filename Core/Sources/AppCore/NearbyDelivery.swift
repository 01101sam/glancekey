import Foundation

/// 每个审批请求独立等待回执。超时后不再接受迟到的回执。
public struct NearbyDelivery {
    public private(set) var pending: Set<String>
    public private(set) var delivered: Set<String> = []

    public init(pending: Set<String>) { self.pending = pending }

    /// 重新配对后，旧记录可能仍指向同一台手机。
    public func needsPush(for devices: Set<String>) -> Bool {
        pending.isDisjoint(with: devices) && delivered.isDisjoint(with: devices)
    }

    public mutating func acknowledge(_ device: String) {
        if pending.remove(device) != nil { delivered.insert(device) }
    }

    public mutating func expire() -> Set<String> {
        defer { pending.removeAll() }
        return pending
    }
}
