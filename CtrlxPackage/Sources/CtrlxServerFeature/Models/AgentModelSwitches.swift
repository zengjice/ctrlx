import CtrlxCommon
import CtrlxNetworking
import Foundation

extension AgentModelSwitches.Target {
    init(_ key: AgentModelDisplayCache.Key) {
        self.init(
            hostID: key.hostID,
            serverID: key.pane.serverID,
            paneID: key.pane.paneID,
            pluginID: key.pluginID,
            runtimeID: key.runtimeID,
            conversationID: key.conversationID
        )
    }
}

extension AgentModelSwitches {
    func isSwitching(_ key: AgentModelDisplayCache.Key) -> Bool {
        isSwitching(Target(key))
    }

    func begin(_ key: AgentModelDisplayCache.Key) -> Bool {
        begin(Target(key))
    }

    func end(_ key: AgentModelDisplayCache.Key) {
        end(Target(key))
    }
}
