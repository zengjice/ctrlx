import Foundation

/// Idle previews keep renewing their leases; input wakes a sleeping poll immediately.
@MainActor
final package class RemotePreviewPoller {
    private var unchangedCount = 0
    private var sleeper: Task<Void, any Error>?
    private var waitID = UUID()

    package init() { }

    package var interval: Duration {
        .milliseconds(min(2_000, 180 * (1 << min(unchangedCount, 4))))
    }

    package func received(unchanged: Bool) {
        unchangedCount = unchanged ? min(unchangedCount + 1, 4) : 0
    }

    package func wake() {
        unchangedCount = 0
        sleeper?.cancel()
    }

    package func wait() async {
        sleeper?.cancel()
        let id = UUID()
        waitID = id
        let interval = interval
        let task = Task { try await Task.sleep(for: interval) }
        sleeper = task
        await withTaskCancellationHandler {
            _ = await task.result
        } onCancel: { task.cancel() }
        if waitID == id {
            sleeper = nil
        }
    }
}
