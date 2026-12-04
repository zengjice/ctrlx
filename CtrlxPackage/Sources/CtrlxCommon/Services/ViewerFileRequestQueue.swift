import CtrlxNetworking
import Foundation

/// One budget per Viewer connection, shared by all previews and other queued Host work.
@MainActor
final class ViewerFileRequestQueue {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var active: Set<UUID> = []
    private var waiting: [Waiter] = []

    func hasSlot(_ id: UUID) -> Bool {
        active.contains(id)
    }

    var waitingCount: Int {
        waiting.count
    }

    func acquire(_ id: UUID) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if active.count < FileBrowserLimits.maximumConcurrentRequests {
                    active.insert(id)
                    continuation.resume()
                } else {
                    waiting.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelWaiting(id) }
        }
    }

    /// Sent work retains its slot until a response, timeout or connection reset.
    func release(_ id: UUID) {
        guard active.remove(id) != nil, !waiting.isEmpty else { return }
        let next = waiting.removeFirst()
        active.insert(next.id)
        next.continuation.resume()
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    func reset() {
        active.removeAll()
        let previous = waiting
        waiting.removeAll()
        for waiter in previous {
            waiter.continuation.resume(throwing: ViewerRelayClientError.notConnected)
        }
    }
}
