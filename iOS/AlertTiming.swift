import Foundation
import UserNotifications

/// 只在本机缓存时间、设置与临时序号，不保存通知正文、设备标识或审批内容。
@MainActor
enum AlertTiming {
    private static var lines: [String] = []
    private static var pending: [String: Int] = [:]
    private static var sequence = 0

    static func mark(_ stage: String, at date: Date = Date()) {
        lines.append(String(Int64(date.timeIntervalSince1970 * 1000)) + " " + stage)
        lines = Array(lines.suffix(96))
        guard let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let file = folder.appendingPathComponent("alert-timing.txt")
        try? Data(lines.joined(separator: "\n").utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func settings(_ value: UNNotificationSettings) {
        func flag(_ value: UNNotificationSetting) -> String {
            switch value {
            case .enabled: return "on"
            case .disabled: return "off"
            default: return "unsupported"
            }
        }
        mark(["settings", "lock=" + flag(value.lockScreenSetting), "sensitive=" + flag(value.timeSensitiveSetting),
              "summary=" + flag(value.scheduledDeliverySetting), "sound=" + flag(value.soundSetting),
              "center=" + flag(value.notificationCenterSetting)].joined(separator: " "))
    }

    static func submitted(_ id: String, received: Date, started: Date, accepted: Date) {
        sequence += 1
        let number = String(sequence)
        if pending.count >= 32, let first = pending.min(by: { $0.value < $1.value }) { pending[first.key] = nil }
        pending[id] = sequence
        mark("ble " + number, at: received)
        mark("submit " + number, at: started)
        mark("accepted " + number, at: accepted)
        Task {
            for delay in [200, 800, 2500] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard pending[id] != nil else { return }
                await observe()
                if pending[id] != nil { mark("not-listed " + number) }
            }
        }
    }

    static func delivered(_ notification: UNNotification) {
        guard let n = pending.removeValue(forKey: notification.request.identifier) else { return }
        mark("delivered " + String(n), at: notification.date)
        mark("observed " + String(n))
    }

    static func observe(clear: Bool = false) async {
        let center = UNUserNotificationCenter.current()
        let notifications = await center.deliveredNotifications()
        for item in notifications { delivered(item) }
        if clear && !notifications.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: notifications.map { $0.request.identifier })
        }
    }
}
