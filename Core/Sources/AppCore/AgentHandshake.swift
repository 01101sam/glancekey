#if os(macOS)
import Darwin
import Foundation

/// 一次 WebSocket 握手。仅在同一次握手成功后清理用过的注册文件。
public struct AgentHandshake {
    public let request: URLRequest
    private let enrollmentFile: URL

    public init?(machineId: String, secret: String) {
        let file = URL.applicationSupportDirectory.appending(path: Brand.name).appending(path: "enrollment-token")
        self.init(machineId: machineId, secret: secret, enrollmentFile: file)
    }

    init?(machineId: String, secret: String, enrollmentFile: URL) {
        guard UUID(uuidString: machineId) != nil,
              var endpoint = URLComponents(url: Brand.relay, resolvingAgainstBaseURL: false) else { return nil }
        endpoint.scheme = "wss"
        endpoint.path = "/v1/agent/\(machineId)"
        guard let url = endpoint.url else { return nil }
        self.enrollmentFile = enrollmentFile
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.token(at: enrollmentFile), forHTTPHeaderField: "X-Enrollment")
        self.request = request
    }

    public func didConnect() {
        guard let sent = request.value(forHTTPHeaderField: "X-Enrollment"),
              Self.token(at: enrollmentFile) == sent else { return }
        try? FileManager.default.removeItem(at: enrollmentFile)
    }

    private static func token(at file: URL) -> String? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode == S_IFREG | 0o600, (1...4096).contains(info.st_size),
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 4096),
              data.count == info.st_size, let text = String(data: data, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .newlines)
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return token
    }
}
#endif
