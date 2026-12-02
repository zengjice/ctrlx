import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Shared conditional reads") @MainActor
struct RelayReadCoalescerTests {
    @Test
    func oneCancellationDoesNotCancelAnotherReaderAndResetCannotPublishStaleData() async throws {
        let reads = RelayReadCoalescer()
        let (stream, release) = AsyncStream<Void>.makeStream()
        var calls = 0
        let operation: @MainActor () async -> Result<CommandResponseMessage, Error> = {
            calls += 1
            for await _ in stream {
                break
            }
            return .success(.success(for: UUID()))
        }
        let first = Task { await reads.read(key: "peer/read", operation: operation) }
        try await wait { calls == 1 }
        let second = Task { await reads.read(key: "peer/read", operation: operation) }
        try await Task.sleep(for: .milliseconds(20))
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value.get() }
        release.yield()
        release.finish()
        #expect(try await second.value.get().success)
        #expect(calls == 1)

        let (blocked, unblock) = AsyncStream<Void>.makeStream()
        let pending = Task { await reads.read(key: "peer/read") {
            calls += 1
            for await _ in blocked {
                break
            }
            return .success(.success(for: UUID()))
        } }
        try await wait { calls == 2 }
        reads.reset()
        await #expect(throws: ViewerRelayClientError.self) { try await pending.value.get() }
        unblock.finish()
        let fresh = try await reads.read(key: "peer/read") { .success(.success(for: UUID())) }.get()
        #expect(fresh.success)
    }

    private func wait(_ condition: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < until {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }
}
