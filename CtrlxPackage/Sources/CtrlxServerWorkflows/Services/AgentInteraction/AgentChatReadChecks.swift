import CtrlxServerCore
import CtrlxNetworking
import Foundation

/// Only concurrent discovery reads share work. No completed check authorizes
/// another read, a post-read check, or input.
@MainActor
final package class AgentChatReadChecks {
    private var pending: [AgentID: (target: AgentChatTarget, task: Task<AgentWorkflowInstance, Error>)] = [:]

    package init() { }

    package func resolve(
        hostID: UUID, target: AgentChatTarget,
        inspect: @escaping @MainActor () async throws -> AgentWorkflowInstance
    ) async throws -> AgentWorkflowInstance {
        let id = AgentID(hostID: hostID, paneID: target.workspacePane.paneID)
        if let current = pending[id], current.target == target {
            return try await current.task.value
        }
        let task = Task { try await inspect() }
        pending[id] = (target, task)
        defer {
            if pending[id]?.task == task {
                pending[id] = nil
            }
        }
        return try await task.value
    }

    package static func pane(for target: AgentChatTarget, hostID: UUID, in panes: [PaneState]) throws -> PaneState {
        let id = AgentID(hostID: hostID, paneID: target.workspacePane.paneID)
        let resolved = id.resolve(in: panes) { pane in
            pane.workspaceIdentity.map { AgentID(hostID: hostID, paneID: $0.paneID) }
        }
        guard
            AgentChatWire.engineIDs.contains(target.pluginID), let pane = resolved.value,
            target.workspacePane.isSamePane(as: pane.workspaceIdentity),
            pane.agentSession?.pluginID == target.pluginID,
            target.conversationID == nil || target.conversationID == pane.claudeSessionID else {
            throw AgentWorkflowError("The selected Agent conversation is unavailable or changed.")
        }
        return pane
    }
}
