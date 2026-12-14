import Foundation
import Testing
@testable import AppCore

struct NearbyTests {
    let invite = PairingInvite(machineId: "mac", machineName: "Mac", platform: "macOS", relay: Brand.relay, token: "test-token")

    @Test func authenticatedEvent() throws {
        let mac = NearbyKey(invite: invite, deviceId: "phone")
        let phone = NearbyKey(invite: invite, deviceId: "phone")
        let other = NearbyKey(invite: invite, deviceId: "other")
        #expect(UUID(uuidString: mac.service) != nil)
        #expect(mac.service == phone.service)
        #expect(mac.service != other.service)
        let now = Date(timeIntervalSince1970: 1234567890)
        var event = mac.event(now: now)
        #expect(event.count == 20)
        let receipt = try #require(phone.receipt(for: event, now: now))
        #expect(receipt.count == 16)
        #expect(mac.receipt(for: event, now: now) == receipt)
        #expect(mac.receipt(for: mac.event(now: now), now: now) != receipt)
        #expect(other.receipt(for: event, now: now) == nil)
        #expect(phone.receipt(for: event, now: now.addingTimeInterval(-31)) == nil)
        #expect(phone.receipt(for: event, now: now.addingTimeInterval(31)) == nil)
        #expect(phone.receipt(for: event.dropLast(), now: now) == nil)
        event[4] ^= 1
        #expect(phone.receipt(for: event, now: now) == nil)
    }

    @Test func connectionProbeCannotNotify() throws {
        let key = NearbyKey(invite: invite, deviceId: "phone")
        let probe = key.probe()
        #expect(key.receipt(for: probe) == nil)
        #expect(key.probeReceipt(for: key.event()) == nil)
        #expect(key.probeReceipt(for: probe)?.count == 16)
        #expect(NearbyKey(invite: invite, deviceId: "other").probeReceipt(for: probe) == nil)
    }

    @Test func fallbackPerPhone() {
        var delivery = NearbyDelivery(pending: ["nearby", "lost"])
        #expect(delivery.needsPush(for: ["remote"]))
        #expect(!delivery.needsPush(for: ["old", "nearby"]))
        delivery.acknowledge("nearby")
        #expect(delivery.expire() == ["lost"])
        delivery.acknowledge("lost")
        #expect(delivery.needsPush(for: ["lost"]))
        #expect(!delivery.needsPush(for: ["old", "nearby"]))
        #expect(delivery.expire().isEmpty)
    }

    @Test func quietFlagOnlyAppliesToOneUpdate() throws {
        let original = RelayCard(cards: ["card"], locked: true, approvals: [])
        var copy = original
        copy.card.quietCards = ["card"]
        #expect(copy.isSame(as: original))
        let data = try JSONEncoder().encode(copy)
        #expect(try JSONDecoder().decode(RelayCard.self, from: data).card.quietCards == ["card"])
        let old = try JSONEncoder().encode(original)
        #expect(!String(decoding: old, as: UTF8.self).contains("quietCards"))
    }
}
