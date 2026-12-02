import Foundation
import Synchronization
import Testing
@testable import CtrlxExternalServerLib

@Suite("Relay account bandwidth", .timeLimit(.minutes(1)))
struct RelayAccountRateLimitTests {
    @Test("Mbps uses decimal bits, including fractional rates", arguments: [
        ("2.5", Int64(2_500_000)), ("5", 5_000_000), ("0.000001", 1), ("12.345678", 12_345_678),
    ])
    func rates(input: String, expected: Int64) throws {
        #expect(try RelayAdmin.parseMbps(input) == expected)
    }

    @Test("Invalid rates fail clearly", arguments: ["0", "0.0", "-1", "NaN", "inf", "2.5Mbps", "1e3", ".5", "5.", "2.0000001", "9223372036854775807"])
    func invalidRates(input: String) {
        #expect(throws: (any Error).self) { try RelayAdmin.parseMbps(input) }
    }

    @Test("Existing accounts migrate with credentials and usage intact; operator changes survive reopen")
    func migration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-relay-rate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try await RelayAccessService.open(directory: directory)
        let key = try await original.createAccount(name: "alice", monthlyBytes: 1_000)
        let principal = try await original.authenticate(key.key)
        _ = try await original.admit(principal, bytes: 123)
        try await original.shutdown()
        // Reconstruct the previous schema without changing any account data.
        let old = try RelaySQLite(path: directory.appendingPathComponent("relay-access.sqlite").path)
        try old.query("ALTER TABLE accounts DROP COLUMN rate_limit_bps")
        try old.query("PRAGMA user_version=1")
        try old.close()

        let relay = try await RelayAccessService.open(directory: directory)
        #expect(try await relay.accountConfiguration(account: "alice").rateLimitBitsPerSecond == 2_500_000)
        #expect(try await relay.status(token: key.key).usedBytes == 123)
        let env = ["DATA_DIRECTORY": directory.path]
        let output = try await RelayAdmin.run(arguments: ["account", "set", "--account", "alice", "--rate-limit-mbps", "5"], environment: env)
        #expect(try JSONDecoder().decode(RelayAccountConfiguration.self, from: Data(output.utf8)).rateLimitMbps == 5)
        #expect(try await relay.accountConfiguration(account: key.accountID).rateLimitBitsPerSecond == 5_000_000)
        #expect(try await relay.status(token: key.key).usedBytes == 123)
        #expect(try await relay.status(token: key.key).baseBytes == 1_000)
        try await relay.shutdown()
        let reopened = try await RelayAccessService.open(directory: directory)
        #expect(try await reopened.accountConfiguration(account: "alice").rateLimitMbps == 5)
        try await reopened.shutdown()

        let show = try await RelayAdmin.run(arguments: ["account", "show", "--account", "alice"], environment: env)
        #expect(try JSONDecoder().decode(RelayAccountConfiguration.self, from: Data(show.utf8)).monthlyBytes == 1_000)
        let create = try await RelayAdmin.run(arguments: ["account", "create", "--name", "bob", "--monthly-quota", "2KiB", "--rate-limit-mbps", "1.25"], environment: env)
        let bob = try JSONDecoder().decode(RelayAccountKey.self, from: Data(create.utf8))
        let final = try await RelayAccessService.open(directory: directory)
        #expect(try await final.accountConfiguration(account: bob.accountID).rateLimitBitsPerSecond == 1_250_000)
        await #expect(throws: (any Error).self) { try await final.setAccount(account: "bob", rateLimitBitsPerSecond: 0) }
        try await final.shutdown()
    }

    @Test("Simultaneous transfers share an account budget, without an initial or idle burst")
    func sharedRate() async throws {
        let limiter = RelayAccountRateLimiter()
        let start = ContinuousClock.now
        async let first: Void = limiter.wait(account: "alice", bytes: 25_000) { 1_000_000 }
        async let second: Void = limiter.wait(account: "alice", bytes: 25_000) { 1_000_000 }
        async let third: Void = limiter.wait(account: "alice", bytes: 25_000) { 1_000_000 }
        _ = try await (first, second, third)
        #expect(start.duration(to: .now) >= .milliseconds(590))
        let next = ContinuousClock.now
        try await limiter.wait(account: "alice", bytes: 25_000) { 1_000_000 }
        #expect(next.duration(to: .now) >= .milliseconds(190))
    }

    @Test("Insufficient monthly quota is rejected before a slow bandwidth wait, without charging")
    func quotaBeforePacing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-relay-rate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try await RelayAccessService.open(directory: directory)
        let key = try await service.createAccount(name: "alice", monthlyBytes: 100, rateLimitBitsPerSecond: 1)
        let principal = try await service.authenticate(key.key)
        let start = ContinuousClock.now
        await #expect(throws: (any Error).self) { try await service.pace(principal, bytes: 101) }
        #expect(start.duration(to: .now) < .seconds(1))
        #expect(try await service.status(token: key.key).usedBytes == 0)
        try await service.shutdown()
    }

    @Test("Canceling active and queued work releases capacity; other accounts do not wait")
    func cancellationAndIsolation() async throws {
        let limiter = RelayAccountRateLimiter()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let blocked = Task {
            try await limiter.wait(account: "alice", bytes: 1_000_000) {
                signal.yield()
                return 8_000
            }
        }
        for await _ in started {
            break
        }
        let canceled = Task { try await limiter.wait(account: "alice", bytes: 1_000_000) { 8_000 } }
        try await Task.sleep(for: .milliseconds(50))
        canceled.cancel()
        let start = ContinuousClock.now
        try await limiter.wait(account: "bob", bytes: 1_000) { 8_000_000 }
        #expect(start.duration(to: .now) < .seconds(1))
        blocked.cancel()
        await #expect(throws: CancellationError.self) { try await blocked.value }
        await #expect(throws: CancellationError.self) { try await canceled.value }
        try await limiter.wait(account: "alice", bytes: 1_000) { 8_000_000 }
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test("A pending transfer reloads the operator's rate and a failed credential does not poison the queue")
    func refreshAndFailure() async throws {
        let limiter = RelayAccountRateLimiter()
        let rate = Mutex<Int64>(8_000)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let transfer = Task {
            try await limiter.wait(account: "alice", bytes: 100_000) {
                signal.yield()
                return rate.withLock { $0 }
            }
        }
        for await _ in started {
            break
        }
        let start = ContinuousClock.now
        rate.withLock { $0 = 8_000_000 }
        try await transfer.value
        #expect(start.duration(to: .now) < .seconds(3))
        await #expect(throws: Denied.self) {
            try await limiter.wait(account: "alice", bytes: 1_000) { throw Denied() }
        }
        try await limiter.wait(account: "alice", bytes: 1_000) { 8_000_000 }
    }

    private struct Denied: Error { }

    @Test("A small same-account operation gets a turn during a large transfer")
    func smallMessagesDoNotWaitForWholeFrames() async throws {
        let limiter = RelayAccountRateLimiter()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let large = Task {
            try await limiter.wait(account: "alice", bytes: 932_300) {
                signal.yield()
                return 2_500_000
            }
        }
        for await _ in started {
            break
        }
        let start = ContinuousClock.now
        try await limiter.wait(account: "alice", bytes: 512) { 2_500_000 }
        #expect(start.duration(to: .now) < .milliseconds(500))
        large.cancel()
        await #expect(throws: CancellationError.self) { try await large.value }
    }
}
