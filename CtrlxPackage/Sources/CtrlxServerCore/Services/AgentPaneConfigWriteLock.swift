import Foundation
import os.lock

/// Thrown when a caller's end-to-end deadline expires while queued on
/// `AgentPaneConfigWriteLock` or `AgentWorkflowInputGate`, before its operation begins.
package struct AgentPaneConfigWriteLockTimeoutError: Error, LocalizedError, Sendable {
    package var errorDescription: String? {
        "Timed out waiting for another configuration operation to finish."
    }
}

/// Race-free deadline waiter shared across FIFO queues (`AgentPaneConfigWriteLock`,
/// `AgentWorkflowInputGate`, `AgentModelReadRequests`).
///
/// Resumes `.success` BEFORE cancelling the internal timer and never delivers
/// `CancellationError` from internal timer cleanup — only true caller
/// cancellation (`onCancel`) produces `CancellationError`.
package enum DeadlineWaiter {
    private struct State {
        package var continuation: CheckedContinuation<Void, Error>?
        package var result: Result<Void, Error>?
        package var timer: Task<Void, Never>?
        package var waiter: Task<Void, Never>?
    }

    package static func wait(
        _ task: Task<Void, Never>,
        until deadline: ContinuousClock.Instant,
        timeoutError: @escaping @Sendable () -> Error
    ) async throws {
        try Task.checkCancellation()
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else {
            throw timeoutError()
        }
        let state = OSAllocatedUnfairLock(initialState: State())
        let finish: @Sendable (Result<Void, Error>) -> Void = { outcome in
            let (continuation, timer) = state.withLock { current -> (CheckedContinuation<Void, Error>?, Task<Void, Never>?) in
                guard current.result == nil else { return (nil, nil) }
                current.result = outcome
                let pending = current.continuation
                current.continuation = nil
                let timer = current.timer
                current.timer = nil
                return (pending, timer)
            }
            if let continuation {
                switch outcome {
                case .success:
                    continuation.resume()
                case let .failure(error):
                    continuation.resume(throwing: error)
                }
            }
            timer?.cancel()
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediate: Result<Void, Error>? = state.withLock { current in
                    if let existing = current.result {
                        return existing
                    }
                    current.continuation = continuation
                    return nil
                }
                if let immediate {
                    switch immediate {
                    case .success:
                        continuation.resume()
                    case let .failure(error):
                        continuation.resume(throwing: error)
                    }
                    return
                }
                let timer = Task {
                    try? await Task.sleep(for: remaining)
                    guard !Task.isCancelled else { return }
                    finish(.failure(timeoutError()))
                }
                let waiter = Task {
                    await task.value
                    finish(.success(()))
                }
                let alreadyDone = state.withLock { current -> Bool in
                    if current.result != nil {
                        return true
                    }
                    current.timer = timer
                    current.waiter = waiter
                    return false
                }
                if alreadyDone {
                    timer.cancel()
                    waiter.cancel()
                }
            }
        } onCancel: {
            finish(.failure(CancellationError()))
            let (timer, waiter) = state.withLock { ($0.timer, $0.waiter) }
            timer?.cancel()
            waiter?.cancel()
        }
    }
}

/// Per-pane async FIFO serializer for out-of-band and TUI session configuration
/// writes (rename + model/effort switches).
///
/// Global lock order invariant (prevents AB-BA deadlocks with Workflows):
///   `AgentWorkflowInputGate` (outer) -> `AgentPaneConfigWriteLock` (inner) -> sync `OSAllocatedUnfairLock` (leaf).
/// Never acquire or await `AgentWorkflowInputGate` while holding this lock.
final package class AgentPaneConfigWriteLock: Sendable {
    private struct Tail {
        package let id: UUID
        package let task: Task<Void, Never>
    }

    private let tails = OSAllocatedUnfairLock(initialState: [String: Tail]())

    package init() { }

    package func withLock<Value: Sendable>(
        paneID: String,
        deadline: ContinuousClock.Instant? = nil,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        if let deadline, ContinuousClock.now >= deadline {
            throw AgentPaneConfigWriteLockTimeoutError()
        }
        let id = UUID()
        let work = tails.withLock { state -> Task<Value, Error> in
            let previous = state[paneID]?.task
            let work = Task {
                if let previous {
                    if let deadline {
                        try await DeadlineWaiter.wait(previous, until: deadline) {
                            AgentPaneConfigWriteLockTimeoutError()
                        }
                    } else {
                        await previous.value
                    }
                }
                try Task.checkCancellation()
                if let deadline, ContinuousClock.now >= deadline {
                    throw AgentPaneConfigWriteLockTimeoutError()
                }
                return try await operation()
            }
            // The chain tail ALWAYS waits for both `previous` and `work` before
            // clearing `state[paneID]`, so a timed-out waiter never lets a
            // subsequent waiter overlap `previous`.
            let chainTail = Task<Void, Never> { [weak self] in
                await previous?.value
                _ = await work.result
                self?.tails.withLock { state in
                    if state[paneID]?.id == id {
                        state.removeValue(forKey: paneID)
                    }
                }
            }
            state[paneID] = Tail(id: id, task: chainTail)
            return work
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }
}
