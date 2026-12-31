import CtrlxNetworking
import Foundation

/// One budget per Viewer connection, shared by all previews and other queued Host work.
@MainActor
final package class ViewerFileRequestQueue {
    private struct Waiter {
        package let id: UUID
        package let background: Bool
        package let continuation: CheckedContinuation<Void, any Error>
    }

    private var active: Set<UUID> = []
    private var waiting: [Waiter] = []
    private var limit = FileBrowserLimits.maximumConcurrentRequests
    private var reservedInteractiveSlots = 1

    package func configure(limit: Int, reservedInteractiveSlots: Int) {
        self.limit = max(FileBrowserLimits.maximumConcurrentRequests, limit)
        self.reservedInteractiveSlots = max(1, min(reservedInteractiveSlots, self.limit - 1))
        drainWaiters()
    }

    package func hasSlot(_ id: UUID) -> Bool {
        active.contains(id)
    }

    package var waitingCount: Int {
        waiting.count
    }

    package func acquire(_ id: UUID, command: CommandType) async throws {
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
    package func release(_ id: UUID) {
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

    package func reset() {
        active.removeAll()
        let previous = waiting
        waiting.removeAll()
        for waiter in previous {
            waiter.continuation.resume(throwing: ViewerRelayClientError.notConnected)
        }
    }
}

/// Separate per-Viewer budget for read-only `.listSessionDirectories` requests.
/// Repeated requests for the same `(path, includeHidden)` share one slot, matching
/// the Host's coalescing queue, so hung refreshes cannot exhaust `ViewerFileRequestQueue`
/// or block switching to healthy directories.
@MainActor
final package class ViewerDirectoryRequestQueue {
    private struct Key: Hashable {
        package let path: String
        package let includeHidden: Bool
    }

    private struct Waiter {
        package let id: UUID
        package let key: Key
        package let continuation: CheckedContinuation<Void, any Error>
    }

    private var activeKeys: [Key: Set<UUID>] = [:]
    private var commandKey: [UUID: Key] = [:]
    private var waiting: [Waiter] = []
    private let limit: Int

    package init(limit: Int = 4) {
        self.limit = max(1, limit)
    }

    package func hasSlot(_ id: UUID) -> Bool {
        commandKey[id] != nil
    }

    package var activeSlotCount: Int {
        activeKeys.count
    }

    package var waitingCount: Int {
        waiting.count
    }

    package func acquire(_ id: UUID, spec: ListRoomDirectories) async throws {
        let key = Key(path: spec.path, includeHidden: spec.includeHidden)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if activeKeys[key] != nil || activeKeys.count < limit {
                    activeKeys[key, default: []].insert(id)
                    commandKey[id] = key
                    continuation.resume()
                } else {
                    waiting.append(Waiter(id: id, key: key, continuation: continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelWaiting(id) }
        }
    }

    package func release(_ id: UUID) {
        guard let key = commandKey.removeValue(forKey: id) else { return }
        if var ids = activeKeys[key] {
            ids.remove(id)
            if ids.isEmpty {
                activeKeys.removeValue(forKey: key)
            } else {
                activeKeys[key] = ids
            }
        }
        drainWaiters()
    }

    private func drainWaiters() {
        var index = 0
        while index < waiting.count {
            let waiter = waiting[index]
            if activeKeys[waiter.key] != nil || activeKeys.count < limit {
                waiting.remove(at: index)
                activeKeys[waiter.key, default: []].insert(waiter.id)
                commandKey[waiter.id] = waiter.key
                waiter.continuation.resume()
            } else {
                index += 1
            }
        }
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    package func reset() {
        activeKeys.removeAll()
        commandKey.removeAll()
        let previous = waiting
        waiting.removeAll()
        for waiter in previous {
            waiter.continuation.resume(throwing: ViewerRelayClientError.notConnected)
        }
    }
}
