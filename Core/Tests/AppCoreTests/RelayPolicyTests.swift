import Foundation
import Testing
@testable import AppCore

struct RelayPolicyTests {
    private let machineId = "8c52a590-42f1-4927-83f6-7d36268cc949"

    @Test func rejectExternalRelayInLinksAndBareCodes() async throws {
        let relay = Brand.relay.absoluteString
        let host = try #require(Brand.relay.host)
        for value in ["https://example.invalid", "http://\(host)", "\(relay).invalid", "\(relay).",
                      "https://user@\(host)", "\(relay)@example.invalid", "\(relay):443", "\(relay)/v1",
                      "\(relay)?q", "\(relay)#fragment"] {
            let url = try #require(URL(string: value))
            let invite = PairingInvite(machineId: machineId, machineName: "Test", platform: "macOS", relay: url, token: "sample")
            let code = try JSONEncoder().encode(invite).base64URLEncodedString()
            #expect(PairingInvite(string: code) == nil)
            #expect(PairingInvite(string: invite.url.absoluteString) == nil)
            await #expect(throws: ClientError.invalidDestination) {
                try await RelayClient(invite: invite).hello(deviceId: "test")
            }
        }
    }

    @Test func rejectMachinePathInPairingCode() {
        let invite = PairingInvite(machineId: "../other-agent", machineName: "Test", platform: "macOS", relay: Brand.relay, token: "sample")
        #expect(PairingInvite(string: invite.url.absoluteString) == nil)
    }

    #if os(macOS)
    @Test func enrollmentFollowsSuccessfulHandshakeOnly() throws {
        let directory = URL(filePath: #filePath).deletingLastPathComponent().appending(path: UUID().uuidString)
        let file = directory.appending(path: "enrollment-token")
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        func handshake() throws -> AgentHandshake {
            try #require(AgentHandshake(machineId: machineId, secret: "test", enrollmentFile: file))
        }
        func write(_ value: String, permissions: Int = 0o600) throws {
            try Data(value.utf8).write(to: file, options: .atomic)
            try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path)
        }

        #expect(AgentHandshake(machineId: "../other-agent", secret: "test", enrollmentFile: file) == nil)
        try write("first\r\n")
        let first = try handshake()
        #expect(first.request.url?.absoluteString == "wss://\(Brand.relay.host!)/v1/agent/\(machineId)")
        #expect(first.request.value(forHTTPHeaderField: "Authorization") == "Bearer test")
        #expect(first.request.value(forHTTPHeaderField: "X-Enrollment") == "first")
        #expect(try handshake().request.value(forHTTPHeaderField: "X-Enrollment") == "first")
        try write("second\n")
        first.didConnect()
        let second = try handshake()
        #expect(second.request.value(forHTTPHeaderField: "X-Enrollment") == "second")
        second.didConnect()
        #expect(!manager.fileExists(atPath: file.path))
        let reconnect = try handshake()
        #expect(reconnect.request.value(forHTTPHeaderField: "X-Enrollment") == nil)
        #expect(reconnect.request.value(forHTTPHeaderField: "Authorization") == "Bearer test")

        try write("insecure", permissions: 0o644)
        #expect(try handshake().request.value(forHTTPHeaderField: "X-Enrollment") == nil)
        try write("two\nlines")
        #expect(try handshake().request.value(forHTTPHeaderField: "X-Enrollment") == nil)
        let target = directory.appending(path: "target")
        try write("private")
        try manager.moveItem(at: file, to: target)
        try manager.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(try handshake().request.value(forHTTPHeaderField: "X-Enrollment") == nil)
    }
    #endif
}
