import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxExternalServerLib

@Suite("Review invitations")
struct ReviewInvitationTests {
    private func registration(_ code: String = String(repeating: "AB", count: 32)) -> PairingRegistration {
        PairingRegistration(
            deviceId: "review-host", deviceName: "Review Host", pairingCode: code,
            publicKey: "host-public-key", publicKeyId: "host-key-id", username: "review"
        )
    }

    private func completion(_ code: String, device: String = "reviewer") -> PairingCompletion {
        PairingCompletion(
            pairingCode: code, deviceId: device, deviceName: device,
            publicKey: "viewer-public-key", publicKeyId: "viewer-key-id"
        )
    }

    @Test("Invitations require account authority and do not extend ordinary pairing codes")
    func authorityAndLifetime() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try await RelayAccessService.open(directory: directory)
        let owner = try await service.createAccount(name: "review", monthlyBytes: 1_000)
        await #expect(throws: RelayAccessFailure.self) {
            try await service.register(registration(), token: nil, isReviewInvitation: true)
        }
        await #expect(throws: (any Error).self) {
            try await service.register(registration(), token: owner.key)
        }
        await #expect(throws: (any Error).self) {
            try await service.register(registration("ABCDEF"), token: owner.key, isReviewInvitation: true)
        }
        let started = Date().timeIntervalSince1970.rounded(.down)
        let invite = try await service.register(registration(), token: owner.key, isReviewInvitation: true)
        let expires = try #require(invite.expiresAt)
        #expect(expires.timeIntervalSince1970 >= started + ReviewInvitation.lifetime)
        #expect(expires.timeIntervalSince1970 <= Date().timeIntervalSince1970 + ReviewInvitation.lifetime)
        let normalStarted = Date().timeIntervalSince1970.rounded(.down)
        let normal = try await service.register(registration("ABCDEF"), token: owner.key)
        #expect(normal.expiresAt == nil)
        let rows = try await service.perform { db in
            try db.query("SELECT id,code_hash,expires_at,registration FROM access_pairs")
        }
        let ordinary = try #require(rows.first { $0["id"] == normal.pairId })
        let ordinaryExpiry = try #require(Int64(ordinary["expires_at"] ?? ""))
        #expect(Double(ordinaryExpiry) >= normalStarted + 300)
        #expect(Double(ordinaryExpiry) <= Date().timeIntervalSince1970 + 300)
        let saved = try #require(rows.first { $0["id"] == invite.pairId })
        #expect(saved["code_hash"] == RelayAccessService.digest(registration().pairingCode))
        #expect(saved["registration"]?.contains(registration().pairingCode) == false)
        try await service.shutdown()
    }

    @Test("A durable invitation binds its Host and permits exactly one concurrent redemption")
    func durableSingleUse() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try await RelayAccessService.open(directory: directory)
        let owner = try await first.createAccount(name: "review", monthlyBytes: 1_000)
        let input = registration()
        let invite = try await first.register(input, token: owner.key, isReviewInvitation: true)
        try await first.shutdown()
        let service = try await RelayAccessService.open(directory: directory)
        let results = await withTaskGroup(of: Pair?.self) { group in
            for device in ["one", "two"] {
                let request = completion(input.pairingCode, device: device)
                group.addTask {
                    do { return try await service.complete(request).0 }
                    catch { return nil }
                }
            }
            var pairs: [Pair] = []
            for await pair in group {
                if let pair {
                    pairs.append(pair)
                }
            }
            return pairs
        }
        #expect(results.count == 1)
        let pair = try #require(results.first)
        #expect(pair.id == invite.pairId)
        #expect(pair.hostDeviceId == input.deviceId)
        #expect(pair.hostPublicKey == input.publicKey)
        #expect(pair.hostPublicKeyId == input.publicKeyId)
        await #expect(throws: RelayAccessFailure.self) {
            try await service.complete(completion(input.pairingCode))
        }
        try await service.shutdown()
    }

    @Test("Expiry denies redemption and only the owning account can revoke an expired invitation")
    func expiryAndRevocation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try await RelayAccessService.open(directory: directory)
        let owner = try await service.createAccount(name: "owner", monthlyBytes: 1_000)
        let other = try await service.createAccount(name: "other", monthlyBytes: 1_000)
        let invite = try await service.register(registration(), token: owner.key, isReviewInvitation: true)
        let ownerPrincipal = try await service.authenticate(owner.key, role: "account")
        let otherPrincipal = try await service.authenticate(other.key, role: "account")
        await #expect(throws: RelayAccessFailure.self) {
            try await service.removeOwnedPair(invite.pairId, principal: otherPrincipal)
        }
        _ = try await service.perform { db in
            try db.query("UPDATE access_pairs SET expires_at=0 WHERE id=?", [.text(invite.pairId)])
        }
        await #expect(throws: RelayAccessFailure.self) {
            try await service.complete(completion(registration().pairingCode))
        }
        try await service.removeOwnedPair(invite.pairId, principal: ownerPrincipal)
        await #expect(throws: RelayAccessFailure.self) {
            try await service.authenticate(invite.relayCredential, pairID: invite.pairId, role: "host")
        }
        try await service.shutdown()
    }

    @Test("Revoking a redeemed invitation removes both peers' authority")
    func revokeRedeemedPair() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try await RelayAccessService.open(directory: directory)
        let owner = try await service.createAccount(name: "review", monthlyBytes: 1_000)
        let invite = try await service.register(registration(), token: owner.key, isReviewInvitation: true)
        let (_, viewer) = try await service.complete(completion(registration().pairingCode))
        let principal = try await service.authenticate(owner.key, role: "account")
        try await service.removeOwnedPair(invite.pairId, principal: principal)
        for token in [invite.relayCredential, viewer.relayCredential] {
            await #expect(throws: RelayAccessFailure.self) { try await service.authenticate(token) }
        }
        try await service.shutdown()
    }
}
