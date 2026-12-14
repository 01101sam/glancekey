import Foundation

/// The app's name. To rename the app, change it here, in project.yml, linux/brand.go, relay/src/index.ts and
/// relay/wrangler.jsonc; scripts/check-brand.sh (part of scripts/test.sh) checks that they agree and that nothing
/// else spells it out. `name` is only what you see. `id` also names the URL scheme, keychain items and the files
/// and paths on the computers, so changing it means setting up again: pairing, and enable-sudo.
public enum Brand {
    public static let name = "GlanceKey"
    public static let id = "glancekey"
    public static let bundleID = "hk.0s.\(id)"
    public static let urlScheme = bundleID
    public static let relay = URL(string: "https://secure-apple-auth.0s.hk")!
    public static let website = URL(string: "https://github.com/01101sam/\(id)")!
    public static let download = website
    public static let docs = website.appending(path: "blob/main/README.md")
    public static let privacyPolicy = website.appending(path: "blob/main/site/public/privacy.html")

    /// 只接受配置中的完整 HTTPS 地址，拒绝端口、路径、查询串及用户信息等变体。
    public static func isHostedRelay(_ candidate: URL) -> Bool {
        candidate.absoluteString == relay.absoluteString
    }

    public static func isMachineID(_ id: String) -> Bool {
        (8...64).contains(id.utf8.count) && id.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
        }
    }

    public static func isSameRelay(_ one: URL, _ other: URL) -> Bool {
        isHostedRelay(one) && isHostedRelay(other)
    }

    public static func keychainService(_ item: String) -> String {
        "\(bundleID).\(item)"
    }
}
