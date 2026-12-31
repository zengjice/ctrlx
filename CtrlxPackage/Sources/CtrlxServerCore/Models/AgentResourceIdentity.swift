import CtrlxNetworking
import Foundation

/// Conversation ownership is separate from the process allowed to execute now.
package struct AgentResourceIdentity: Equatable, Sendable {
    package let hostID: UUID
    package let paneID: UUID
    package let pluginID: String
    package let conversationID: String
    /// Human grants remain scoped to the session that authorized them.
    package let authorizationSessionID: UUID

    package init(hostID: UUID, pane: WorkspacePaneIdentity, pluginID: String, conversationID: String) {
        self.hostID = hostID
        self.paneID = pane.paneID
        self.pluginID = pluginID
        self.conversationID = conversationID
        self.authorizationSessionID = pane.sessionID
    }

    /// Length prefixes keep the native bridge key unambiguous. Versions, names,
    /// working directories and movable window/session IDs are not identities.
    package var agentID: AgentID {
        .init(hostID: hostID, paneID: paneID)
    }

    package var key: String {
        [agentID.hostID.uuidString, agentID.paneID.uuidString, pluginID, conversationID]
            .map { "\($0.utf8.count):\($0)" }.joined()
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key
    }
}
