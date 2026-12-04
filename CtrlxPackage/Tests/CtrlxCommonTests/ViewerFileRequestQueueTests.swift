import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct ViewerFileRequestQueueTests {
    @Test
    func cancelledWaiterDoesNotUseASlotAndResetRejectsOldWaiters() async throws {
        let queue = ViewerFileRequestQueue()
        let active = (0..<FileBrowserLimits.maximumConcurrentRequests).map { _ in UUID() }
        for id in active {
            try await queue.acquire(id)
        }
        let cancelledID = UUID()
        let cancelled = Task { try await queue.acquire(cancelledID) }
        try await waitForWaiter(queue)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(!queue.hasSlot(cancelledID))

        let nextID = UUID()
        let next = Task { try await queue.acquire(nextID) }
        queue.release(active[0])
        try await next.value
        #expect(queue.hasSlot(nextID))
        let oldID = UUID()
        let waiting = Task { try await queue.acquire(oldID) }
        try await waitForWaiter(queue)
        queue.reset()
        await #expect(throws: ViewerRelayClientError.self) { try await waiting.value }
        for id in active {
            queue.release(id)
        }
        let freshID = UUID()
        try await queue.acquire(freshID)
        #expect(queue.hasSlot(freshID))
        #expect(!queue.hasSlot(oldID))
        queue.release(freshID)
    }

    private func waitForWaiter(_ queue: ViewerFileRequestQueue) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while queue.waitingCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(queue.waitingCount == 1)
    }

    @Test
    func unrelatedCommandsDoNotCompeteWithFileRequests() {
        #expect(BrowseFiles(.info(path: "/image.png")).commandType.usesFileRequestQueue)
        #expect(CommandType.readDashboard(ReadDashboard()).usesFileRequestQueue)
        #expect(!SendKeystroke([.text("typing")]).commandType.usesFileRequestQueue)
    }
}
