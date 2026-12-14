import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// 只用于近距离提醒。配对结束后不保留二维码令牌。
public struct NearbyKey: Sendable {
    public static let characteristic = "884C9DD4-6C16-47FB-B89D-BCAB852CB8DE"
    private let key: SymmetricKey

    init(invite: PairingInvite, deviceId: String) {
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(invite.token.utf8)),
            salt: Data(invite.machineId.utf8), info: Data(("nearby/v1/" + deviceId).utf8), outputByteCount: 32)
    }

    private init(data: Data) { key = SymmetricKey(data: data) }

    private func tag(_ purpose: String, _ data: Data = Data()) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(purpose.utf8) + data, using: key))
    }

    public var service: String {
        var bytes = tag("service").prefix(16)
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: bytes.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }).uuidString
    }

    /// 适配最小 ATT 负载，4 字节时间、6 字节随机数和 10 字节认证码。
    public func event(now: Date = Date()) -> Data {
        packet("event", now: now)
    }

    /// 订阅建立时只测试双向通信，认证域与真实提醒隔离。
    public func probe(now: Date = Date()) -> Data {
        packet("probe", now: now)
    }

    private func packet(_ purpose: String, now: Date) -> Data {
        var seconds = UInt32(now.timeIntervalSince1970).bigEndian
        let header = withUnsafeBytes(of: &seconds) { Data($0) } + SymmetricKey(size: .bits128).withUnsafeBytes { Data($0.prefix(6)) }
        return header + tag(purpose, header).prefix(10)
    }

    public func receipt(for event: Data, now: Date = Date()) -> Data? {
        receipt(for: event, purpose: "event", now: now)
    }

    public func probeReceipt(for event: Data, now: Date = Date()) -> Data? {
        receipt(for: event, purpose: "probe", now: now)
    }

    private func receipt(for event: Data, purpose: String, now: Date) -> Data? {
        guard event.count == 20 else { return nil }
        let timestamp = event.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        guard abs(now.timeIntervalSince1970 - Double(timestamp)) <= 30,
              event.suffix(10) == tag(purpose, event.prefix(10)).prefix(10) else { return nil }
        return tag("receipt", event).prefix(16)
    }

    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Brand.keychainService("nearby"),
         kSecAttrAccount as String: id]
    }

    public static func load(deviceId: String) -> NearbyKey? {
        var request = query(deviceId)
        request[kSecReturnData as String] = true
        let context = LAContext()
        context.interactionNotAllowed = true
        request[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, data.count == 32 else { return nil }
        return NearbyKey(data: data)
    }

    public static func save(invite: PairingInvite, deviceId: String) {
        let secret = NearbyKey(invite: invite, deviceId: deviceId)
        var item = query(deviceId)
        item[kSecValueData as String] = secret.key.withUnsafeBytes { Data($0) }
        #if os(iOS)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        remove(deviceId: deviceId)
        SecItemAdd(item as CFDictionary, nil)
    }

    public static func remove(deviceId: String) {
        SecItemDelete(query(deviceId) as CFDictionary)
    }
}
