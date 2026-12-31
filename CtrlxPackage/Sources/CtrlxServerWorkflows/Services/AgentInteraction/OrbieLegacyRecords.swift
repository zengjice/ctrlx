import CtrlxServerCore
import CtrlxNetworking
import Foundation

/// Read only migration formats; never used for live Agent interaction.
package struct LegacyOrbiterTask: Codable, Equatable, Sendable, Identifiable {
    package enum Origin: String, Codable, Sendable { case newAgent, fork, associated }
    package let id: UUID
    package let title: String
    package let createdAt: Date
    package let goal: String
    package let source: String
    package let materials: String
    package var directory: String
    package let origin: Origin
    package let pluginID: String
    package let providerID: String?
    package let forkSource: AgentWorkflowInstance?
    package var pane: WorkspacePaneIdentity?
    package var binding: AgentWorkflowInstance?
    package var runIDs: [UUID] = []
    package var pendingRunID: UUID?
    package var draft: String
    package var archived = false

    package func agentID(hostID: UUID) -> AgentID? {
        if let binding {
            guard binding.hostID == hostID else { return nil }
            return binding.agentID
        }
        return pane.map { AgentID(hostID: hostID, paneID: $0.paneID) }
    }

    package var initialInput: String {
        """
        Goal:
        \(goal)

        Source supplied by the user:
        \(source.isEmpty ? "None" : source)

        Selected materials:
        \(materials.isEmpty ? "None" : materials)

        Return a concise Agent report with Summary, Evidence, Artifacts and Next steps.
        State incomplete work and uncertainty. A finished reply does not establish that the goal was verified.
        """
    }
}

package struct LegacyOrbiterIndex: Codable, Equatable, Sendable {
    package var schemaVersion = 1
    package let hostID: UUID
    package var draft = OrbiterDraft()
    package var tasks: [LegacyOrbiterTask] = []
}
