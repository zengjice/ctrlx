import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Preview polling") @MainActor
struct RemotePreviewPollerTests {
    @Test
    func inputWakesIdlePollingAndCancellationJoins() async throws {
        let poller = RemotePreviewPoller()
        for _ in 0..<8 {
            poller.received(unchanged: true)
        }
        #expect(poller.interval == .seconds(2))
        let start = ContinuousClock.now
        let wait = Task { await poller.wait() }
        try await Task.sleep(for: .milliseconds(20))
        poller.wake()
        await wait.value
        #expect(start.duration(to: .now) < .seconds(1))
        #expect(poller.interval == .milliseconds(180))
        let cancelled = Task { await poller.wait() }
        cancelled.cancel()
        await cancelled.value
    }
}
