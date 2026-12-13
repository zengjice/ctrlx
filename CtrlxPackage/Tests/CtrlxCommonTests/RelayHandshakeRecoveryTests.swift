import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct RelayHandshakeRecoveryTests {
    @Test
    func aBlockedRetryCannotPreventTheRebuildDeadline() async throws {
        let recovery = RelayHandshakeRecovery()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { recovery.cancel()
            continuation.finish()
        }
        var attempts: [Int] = []
        recovery.start(interval: .milliseconds(20)) { number in
            attempts.append(number)
            if number < 3 {
                for await _ in stream { }
            }
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while attempts.last != 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(attempts == [1, 2, 3])
    }

    @Test
    func repeatedPresenceDoesNotExtendTheDeadline() async throws {
        let recovery = RelayHandshakeRecovery()
        defer { recovery.cancel() }
        var attempts: [Int] = []
        recovery.start(interval: .milliseconds(30)) { number in
            attempts.append(number)
            recovery.start(interval: .seconds(10)) { _ in Issue.record("A refresh replaced the pending deadline") }
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while attempts.last != 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(attempts == [1, 2, 3])
    }

    @Test
    func cancellationCannotClearOrRunAReplacementHandshake() async throws {
        let recovery = RelayHandshakeRecovery()
        defer { recovery.cancel() }
        recovery.start(interval: .seconds(10)) { _ in Issue.record("A cancelled handshake ran") }
        recovery.cancel()
        var attempts: [Int] = []
        recovery.start(interval: .milliseconds(20)) { attempts.append($0) }
        let deadline = ContinuousClock.now + .seconds(1)
        while attempts.last != 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(attempts == [1, 2, 3])
        recovery.cancel()
        let count = attempts.count
        try await Task.sleep(for: .milliseconds(70))
        #expect(attempts.count == count)
    }
}
