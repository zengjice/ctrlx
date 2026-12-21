import Foundation
import os.lock

/// Per-pane async FIFO serializer for out-of-band and TUI session configuration
/// writes (rename + model/effort switches).
///
/// Global lock order invariant (prevents AB-BA deadlocks with Workflows):
///   `AgentWorkflowInputGate` (outer) -> `AgentPaneConfigWriteLock` (inner) -> sync `OSAllocatedUnfairLock` (leaf).
/// Never acquire or await `AgentWorkflowInputGate` while holding this lock.
final class AgentPaneConfigWriteLock: Sendable {
    private struct Tail {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let tails = OSAllocatedUnfairLock(initialState: [String: Tail]())

    func withLock<Value: Sendable>(
        paneID: String,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let id = UUID()
        let work = tails.withLock { state -> Task<Value, Error> in
            let previous = state[paneID]?.task
            let work = Task {
                await previous?.value
                try Task.checkCancellation()
                return try await operation()
            }
            state[paneID] = Tail(id: id, task: Task { _ = await work.result })
            return work
        }
        defer {
            tails.withLock { state in
                if state[paneID]?.id == id {
                    state.removeValue(forKey: paneID)
                }
            }
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }
}
