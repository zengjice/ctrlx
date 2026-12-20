import CtrlxCommon
import CtrlxNetworking
import Foundation

struct RoomNavigation: Hashable, Sendable {
    struct PaneSelection: Hashable, Sendable {
        let paneID: String
        let id = UUID()
    }

    let sessionName: String
    let hostId: String
    var reference: ViewerWorkspaceReference? = nil
    var restoresSelection = false
    var paneSelection: PaneSelection? = nil
    var orbieConversationID: String? = nil

    static func workflow(instance: AgentWorkflowInstance, hostID: String, catalog: ViewerWorkspaceCatalog?) -> Self? {
        guard
            let catalog, catalog.pairID == hostID, catalog.scope.hostID == instance.hostID,
            let reference = catalog.reference(paneID: instance.paneID),
            let route = catalog.resolve(reference), route.identity.isSamePane(as: instance.workspacePane) else { return nil }
        // A fresh pane request also replaces a reused Room destination on repeated step taps.
        return .init(
            sessionName: route.sessionName, hostId: hostID, reference: reference.sessionReference,
            paneSelection: .init(paneID: route.paneID)
        )
    }

    static func notification(agentID: AgentID?, hostID: String, catalog: ViewerWorkspaceCatalog?, orbiter: OrbiterNotificationTarget? = nil) -> Self? {
        guard let catalog else { return nil }
        if let orbiter {
            guard let conversation = catalog.orbieConversation(orbiter: orbiter, pairID: hostID) else { return nil }
            return .init(sessionName: "", hostId: hostID, orbieConversationID: conversation)
        }
        guard let agentID else { return nil }
        if let conversation = catalog.orbieConversation(agentID: agentID, pairID: hostID) {
            return .init(sessionName: "", hostId: hostID, orbieConversationID: conversation)
        }
        guard let route = catalog.resolve(agentID: agentID, pairID: hostID).value else { return nil }
        return .init(sessionName: route.sessionName, hostId: hostID, reference: catalog.reference(paneID: route.paneID), paneSelection: .init(paneID: route.paneID))
    }
}
