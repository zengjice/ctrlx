#if os(macOS)
    import Foundation

    /// Coordinates concurrent background CLI and bundled-plugin maintenance.
    ///
    /// Concurrency rules:
    /// - Different agents run in parallel.
    /// - Same-agent CLI mutations (exclusive) serialize against same-agent plugin
    ///   maintenance (shared), while multiple config roots of the same plugin can
    ///   update concurrently when no CLI mutation is active for that agent.
    /// - Shared external installers such as Homebrew serialize per prefix so
    ///   concurrent `brew upgrade` calls do not collide on Homebrew's global lock.
    ///
    /// Lock ordering is strictly `agentID` before any `exclusiveKey` (e.g.
    /// `homebrew:<prefix>`), preventing deadlocks.
    package actor AgentMaintenanceCoordinator {
        package init() { }

        private struct AgentWaiter {
            package let id: UUID
            package let isWriter: Bool
            package let continuation: CheckedContinuation<Void, Error>
        }

        private struct AgentLockState {
            package var activeReaders = 0
            package var writerActive = false
            package var waiters: [AgentWaiter] = []
        }

        private struct ExclusiveWaiter {
            package let id: UUID
            package let continuation: CheckedContinuation<Void, Error>
        }

        private struct ExclusiveLockState {
            package var active = false
            package var waiters: [ExclusiveWaiter] = []
        }

        private var agentLocks: [String: AgentLockState] = [:]
        private var exclusiveLocks: [String: ExclusiveLockState] = [:]

        package func withAgentExclusive<T: Sendable>(
            _ agentID: String,
            onWait: (@Sendable () async -> Void)? = nil,
            operation: @Sendable () async throws -> T
        ) async throws -> T {
            try await acquireAgent(agentID, isWriter: true, onWait: onWait)
            defer { releaseAgent(agentID, isWriter: true) }
            return try await operation()
        }

        package func withAgentShared<T: Sendable>(
            _ agentID: String,
            onWait: (@Sendable () async -> Void)? = nil,
            operation: @Sendable () async throws -> T
        ) async throws -> T {
            try await acquireAgent(agentID, isWriter: false, onWait: onWait)
            defer { releaseAgent(agentID, isWriter: false) }
            return try await operation()
        }

        package func withExclusive<T: Sendable>(
            _ key: String,
            onWait: (@Sendable () async -> Void)? = nil,
            operation: @Sendable () async throws -> T
        ) async throws -> T {
            try await acquireExclusive(key, onWait: onWait)
            defer { releaseExclusive(key) }
            return try await operation()
        }

        private func acquireAgent(
            _ agentID: String,
            isWriter: Bool,
            onWait: (@Sendable () async -> Void)?
        ) async throws {
            try Task.checkCancellation()
            if tryGrantAgent(agentID, isWriter: isWriter) {
                return
            }
            await onWait?()
            try Task.checkCancellation()
            if tryGrantAgent(agentID, isWriter: isWriter) {
                return
            }

            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if tryGrantAgent(agentID, isWriter: isWriter) {
                        continuation.resume()
                        return
                    }
                    var state = agentLocks[agentID, default: .init()]
                    state.waiters.append(.init(id: waiterID, isWriter: isWriter, continuation: continuation))
                    agentLocks[agentID] = state
                }
            } onCancel: {
                Task { await self.cancelAgentWaiter(agentID: agentID, id: waiterID) }
            }
        }

        private func canGrantAgent(_ state: AgentLockState, isWriter: Bool) -> Bool {
            if isWriter {
                !state.writerActive && state.activeReaders == 0 && state.waiters.isEmpty
            } else {
                !state.writerActive && state.waiters.isEmpty
            }
        }

        private func tryGrantAgent(_ agentID: String, isWriter: Bool) -> Bool {
            var state = agentLocks[agentID, default: .init()]
            guard canGrantAgent(state, isWriter: isWriter) else { return false }
            if isWriter {
                state.writerActive = true
            } else {
                state.activeReaders += 1
            }
            agentLocks[agentID] = state
            return true
        }

        private func releaseAgent(_ agentID: String, isWriter: Bool) {
            guard var state = agentLocks[agentID] else { return }
            if isWriter {
                state.writerActive = false
            } else {
                state.activeReaders = max(0, state.activeReaders - 1)
            }
            drainAgentWaiters(&state)
            storeAgentState(state, for: agentID)
        }

        private func cancelAgentWaiter(agentID: String, id: UUID) {
            guard
                var state = agentLocks[agentID],
                let index = state.waiters.firstIndex(where: { $0.id == id })
            else { return }
            let waiter = state.waiters.remove(at: index)
            // Cancelling a queued writer can unblock readers waiting behind it.
            drainAgentWaiters(&state)
            storeAgentState(state, for: agentID)
            waiter.continuation.resume(throwing: CancellationError())
        }

        private func drainAgentWaiters(_ state: inout AgentLockState) {
            while let first = state.waiters.first {
                if first.isWriter {
                    guard !state.writerActive, state.activeReaders == 0 else { break }
                    state.waiters.removeFirst()
                    state.writerActive = true
                    first.continuation.resume()
                    break
                } else {
                    guard !state.writerActive else { break }
                    state.waiters.removeFirst()
                    state.activeReaders += 1
                    first.continuation.resume()
                }
            }
        }

        private func storeAgentState(_ state: AgentLockState, for agentID: String) {
            if !state.writerActive, state.activeReaders == 0, state.waiters.isEmpty {
                agentLocks.removeValue(forKey: agentID)
            } else {
                agentLocks[agentID] = state
            }
        }

        private func acquireExclusive(
            _ key: String,
            onWait: (@Sendable () async -> Void)?
        ) async throws {
            try Task.checkCancellation()
            if tryGrantExclusive(key) {
                return
            }
            await onWait?()
            try Task.checkCancellation()
            if tryGrantExclusive(key) {
                return
            }

            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if tryGrantExclusive(key) {
                        continuation.resume()
                        return
                    }
                    var state = exclusiveLocks[key, default: .init()]
                    state.waiters.append(.init(id: waiterID, continuation: continuation))
                    exclusiveLocks[key] = state
                }
            } onCancel: {
                Task { await self.cancelExclusiveWaiter(key: key, id: waiterID) }
            }
        }

        private func tryGrantExclusive(_ key: String) -> Bool {
            var state = exclusiveLocks[key, default: .init()]
            guard !state.active, state.waiters.isEmpty else { return false }
            state.active = true
            exclusiveLocks[key] = state
            return true
        }

        private func releaseExclusive(_ key: String) {
            guard var state = exclusiveLocks[key] else { return }
            if let next = state.waiters.first {
                state.waiters.removeFirst()
                state.active = true
                exclusiveLocks[key] = state
                next.continuation.resume()
            } else {
                exclusiveLocks.removeValue(forKey: key)
            }
        }

        private func cancelExclusiveWaiter(key: String, id: UUID) {
            guard
                var state = exclusiveLocks[key],
                let index = state.waiters.firstIndex(where: { $0.id == id })
            else { return }
            let waiter = state.waiters.remove(at: index)
            if !state.active, state.waiters.isEmpty {
                exclusiveLocks.removeValue(forKey: key)
            } else {
                exclusiveLocks[key] = state
            }
            waiter.continuation.resume(throwing: CancellationError())
        }
    }
#endif
