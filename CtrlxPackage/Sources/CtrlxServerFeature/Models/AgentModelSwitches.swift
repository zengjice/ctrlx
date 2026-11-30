import CtrlxNetworking
import Foundation
import Observation

/// In-flight changes belong to the running conversation, beyond any one chat view.
@MainActor @Observable
final class AgentModelSwitches {
    private struct Target: Hashable {
        let hostID: String
        let serverID: String
        let paneID: UUID
        let pluginID: String
        let runtimeID: String?
        let conversationID: String?

        init(_ key: AgentModelDisplayCache.Key) {
            self.hostID = key.hostID
            self.serverID = key.pane.serverID
            self.paneID = key.pane.paneID
            self.pluginID = key.pluginID
            self.runtimeID = key.runtimeID
            self.conversationID = key.conversationID
        }
    }

    private var active: Set<Target> = []

    func isSwitching(_ key: AgentModelDisplayCache.Key) -> Bool {
        active.contains(Target(key))
    }

    func isSwitching(hostID: String?, instance: AgentWorkflowInstance?) -> Bool {
        guard let instance else { return false }
        return isSwitching(.init(hostID: hostID ?? "local", pane: instance.workspacePane, pluginID: instance.pluginID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID))
    }

    func begin(_ key: AgentModelDisplayCache.Key) -> Bool {
        active.insert(Target(key)).inserted
    }

    func end(_ key: AgentModelDisplayCache.Key) {
        active.remove(Target(key))
    }
}
