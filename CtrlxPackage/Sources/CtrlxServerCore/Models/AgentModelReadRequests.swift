import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Host and Viewers share read-only work; cancellation of one reader does not
/// cancel the others, while cancellation of the final remaining waiter cancels
/// the underlying in-flight read immediately (R10).
@MainActor
final package class AgentModelReadRequests {
    @MainActor
    private final class Pending {
        package let id = UUID()
        package let identity: WorkspacePaneIdentity
        package let refresh: Bool
        package let expectedConversationID: String?
        package var task: Task<AgentModelSnapshot, Error>?
        package var readWaiters: [UUID: CheckedContinuation<AgentModelSnapshot, Error>] = [:]
        package var completionWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        package var completedResult: Result<AgentModelSnapshot, Error>?
        package var isCancelled = false

        package init(identity: WorkspacePaneIdentity, refresh: Bool, expectedConversationID: String?) {
            self.identity = identity
            self.refresh = refresh
            self.expectedConversationID = expectedConversationID
        }

        package func finish(with result: Result<AgentModelSnapshot, Error>) {
            guard completedResult == nil else { return }
            completedResult = result
            let readers = readWaiters
            readWaiters.removeAll()
            for (_, continuation) in readers {
                continuation.resume(with: result)
            }
            let waiters = completionWaiters
            completionWaiters.removeAll()
            for (_, continuation) in waiters {
                continuation.resume()
            }
        }
    }

    private var pending: [String: Pending] = [:]

    package init() { }

    /// A click can arrive during a silent poll. Finish that read before fresh write validation.
    package func waitForRead(
        paneID: String,
        identity: WorkspacePaneIdentity,
        deadline: ContinuousClock.Instant? = nil
    ) async throws {
        while let current = pending[paneID] {
            guard current.identity.isSamePane(as: identity) else {
                throw AgentModelError("The terminal changed. Reopen its model controls.")
            }
            if let deadline {
                let waitTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    try? await self.awaitCompletion(of: current, paneID: paneID)
                }
                defer { waitTask.cancel() }
                try await DeadlineWaiter.wait(waitTask, until: deadline) {
                    AgentModelError("Model controls timed out waiting for a refresh to finish.")
                }
            } else {
                try await awaitCompletion(of: current, paneID: paneID)
            }
            if pending[paneID]?.id == current.id, current.completedResult != nil {
                pending[paneID] = nil
            }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
    }

    package func read(
        paneID: String, identity: WorkspacePaneIdentity, refresh: Bool, expectedConversationID: String? = nil,
        operation: @escaping @MainActor () async throws -> AgentModelSnapshot
    ) async throws -> AgentModelSnapshot {
        try Task.checkCancellation()
        if let current = pending[paneID] {
            guard current.identity.isSamePane(as: identity) else {
                throw AgentModelError("The terminal changed. Reopen its model controls.")
            }
            if !current.isCancelled, current.expectedConversationID == expectedConversationID, !refresh || current.refresh {
                return try await awaitRead(of: current, paneID: paneID)
            }
            // Wait for the incompatible, cancelled, or non-forced in-flight read to unwind, then run fresh.
            try await awaitCompletion(of: current, paneID: paneID)
            return try await read(
                paneID: paneID,
                identity: identity,
                refresh: refresh,
                expectedConversationID: expectedConversationID,
                operation: operation
            )
        }

        let created = Pending(identity: identity, refresh: refresh, expectedConversationID: expectedConversationID)
        pending[paneID] = created
        created.task = Task { @MainActor [weak self] in
            do {
                let snapshot = try await operation()
                if let self {
                    self.complete(created, paneID: paneID, result: .success(snapshot))
                } else {
                    created.finish(with: .success(snapshot))
                }
                return snapshot
            } catch {
                if let self {
                    self.complete(created, paneID: paneID, result: .failure(error))
                } else {
                    created.finish(with: .failure(error))
                }
                throw error
            }
        }
        return try await awaitRead(of: created, paneID: paneID)
    }

    private func awaitRead(of current: Pending, paneID: String) async throws -> AgentModelSnapshot {
        let waiterID = UUID()
        return try await withTaskCancellationHandler { @MainActor in
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let done = current.completedResult {
                    continuation.resume(with: done)
                    return
                }
                current.readWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelReadWaiter(waiterID, on: current, paneID: paneID)
            }
        }
    }

    private func awaitCompletion(of current: Pending, paneID: String) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler { @MainActor in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if current.completedResult != nil {
                    continuation.resume()
                    return
                }
                current.completionWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelCompletionWaiter(waiterID, on: current, paneID: paneID)
            }
        }
    }

    private func cancelReadWaiter(_ waiterID: UUID, on current: Pending, paneID: String) {
        if let continuation = current.readWaiters.removeValue(forKey: waiterID) {
            continuation.resume(throwing: CancellationError())
        }
        cancelPendingIfOrphaned(current, paneID: paneID)
    }

    private func cancelCompletionWaiter(_ waiterID: UUID, on current: Pending, paneID: String) {
        if let continuation = current.completionWaiters.removeValue(forKey: waiterID) {
            continuation.resume(throwing: CancellationError())
        }
        cancelPendingIfOrphaned(current, paneID: paneID)
    }

    private func cancelPendingIfOrphaned(_ current: Pending, paneID _: String) {
        guard current.readWaiters.isEmpty,
              current.completionWaiters.isEmpty,
              current.completedResult == nil else {
            return
        }
        current.isCancelled = true
        current.task?.cancel()
    }

    private func complete(_ current: Pending, paneID: String, result: Result<AgentModelSnapshot, Error>) {
        if pending[paneID]?.id == current.id {
            pending[paneID] = nil
        }
        current.finish(with: result)
    }
}
