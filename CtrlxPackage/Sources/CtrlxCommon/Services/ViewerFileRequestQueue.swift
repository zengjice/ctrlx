import CtrlxNetworking
import Foundation

/// One budget per Viewer connection, shared by all previews and other queued Host work.
@MainActor
final class ViewerFileRequestQueue {
    private struct Waiter {
        let id: UUID
        let background: Bool
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var active: Set<UUID> = []
    private var waiting: [Waiter] = []
    private var limit = FileBrowserLimits.maximumConcurrentRequests
    private var reservedInteractiveSlots = 1

    func configure(limit: Int, reservedInteractiveSlots: Int) {
        self.limit = max(FileBrowserLimits.maximumConcurrentRequests, limit)
        self.reservedInteractiveSlots = max(1, min(reservedInteractiveSlots, self.limit - 1))
        drainWaiters()
    }

    func hasSlot(_ id: UUID) -> Bool {
        active.contains(id)
    }

    var waitingCount: Int {
        waiting.count
    }

    func acquire(_ id: UUID, command: CommandType) async throws {
        let background = switch command {
        case let .manageAgentChat(request):
            switch request.operation {
            case .text,
                 .stagedAttachment: true
            default: false
            }
        case let .manageOrbieChat(request):
            switch request.operation {
            case .chat(_, .text),
                 .chat(_, .stagedAttachment): true
            default: false
            }
        case let .manageRoomNotes(request):
            if case .thumbnail = request.operation {
                true
            } else {
                false
            }
        case let .manageArchivedAgents(request):
            !request.operation.isMutation
        case let .browseFiles(request):
            if case .download = request.operation {
                true
            } else {
                false
            }
        default:
            false
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if canAcquire(background: background) {
                    active.insert(id)
                    continuation.resume()
                } else {
                    waiting.append(Waiter(id: id, background: background, continuation: continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelWaiting(id) }
        }
    }

    /// Sent work retains its slot until a response, timeout or connection reset.
    func release(_ id: UUID) {
        guard active.remove(id) != nil else { return }
        drainWaiters()
    }

    private func drainWaiters() {
        while let index = nextWaiterIndex() {
            let next = waiting.remove(at: index)
            active.insert(next.id)
            next.continuation.resume()
        }
    }

    private func nextWaiterIndex() -> Int? {
        if canAcquire(background: false), let interactive = waiting.firstIndex(where: { !$0.background }) {
            return interactive
        }
        return waiting.firstIndex(where: { canAcquire(background: $0.background) })
    }

    private func canAcquire(background: Bool) -> Bool {
        // Background reads and file downloads leave reserved slots for interactive requests.
        active.count < limit - (background ? reservedInteractiveSlots : 0)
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
