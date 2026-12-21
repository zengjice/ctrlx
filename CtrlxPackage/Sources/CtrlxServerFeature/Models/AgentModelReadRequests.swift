import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Host and Viewers share read-only work; cancellation of one reader does not cancel the others.
@MainActor
final class AgentModelReadRequests {
    private struct Pending {
        let id = UUID()
        let identity: WorkspacePaneIdentity
        let refresh: Bool
        let expectedConversationID: String?
        let task: Task<AgentModelSnapshot, Error>
    }

    private var pending: [String: Pending] = [:]

    /// A click can arrive during a silent poll. Finish that read before fresh write validation.
    func waitForRead(
        paneID: String,
        identity: WorkspacePaneIdentity,
        deadline: ContinuousClock.Instant? = nil
    ) async throws {
        while let current = pending[paneID] {
            guard current.identity.isSamePane(as: identity) else { throw AgentModelError("The terminal changed. Reopen its model controls.") }
            if let deadline {
                let readTask = current.task
                let completion = Task<Void, Never> {
                    _ = await readTask.result
                }
                try await DeadlineWaiter.wait(completion, until: deadline) {
                    AgentModelError("Model controls timed out waiting for a refresh to finish.")
                }
            } else {
                _ = await current.task.result
            }
            if pending[paneID]?.id == current.id {
                pending[paneID] = nil
            }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
    }

    func read(
        paneID: String, identity: WorkspacePaneIdentity, refresh: Bool, expectedConversationID: String? = nil,
        operation: @escaping @MainActor () async throws -> AgentModelSnapshot
    ) async throws -> AgentModelSnapshot {
        if let current = pending[paneID] {
            guard current.identity.isSamePane(as: identity) else { throw AgentModelError("The terminal changed. Reopen its model controls.") }
            let result = await current.task.result
            if pending[paneID]?.id == current.id {
                pending[paneID] = nil
            }
            try Task.checkCancellation()
            if current.expectedConversationID != expectedConversationID {
                return try await read(paneID: paneID, identity: identity, refresh: refresh, expectedConversationID: expectedConversationID, operation: operation)
            }
            if !refresh || current.refresh {
                return try result.get()
            }
            // An explicit catalog refresh cannot be satisfied by a state-only read.
            return try await read(paneID: paneID, identity: identity, refresh: true, expectedConversationID: expectedConversationID, operation: operation)
        }
        let current = Pending(identity: identity, refresh: refresh, expectedConversationID: expectedConversationID, task: Task { try await operation() })
        pending[paneID] = current
        defer {
            if pending[paneID]?.id == current.id {
                pending[paneID] = nil
            }
        }
        let value = try await current.task.value
        try Task.checkCancellation()
        return value
    }
}
