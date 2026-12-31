import CtrlxCore
import CtrlxNetworking
import Foundation

extension AgentModelSwitches.Target {
    package init(_ key: AgentModelDisplayCache.Key) {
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
    package func isSwitching(_ key: AgentModelDisplayCache.Key) -> Bool {
        isSwitching(Target(key))
    }

    package func begin(_ key: AgentModelDisplayCache.Key) -> Bool {
        begin(Target(key))
    }

    package func end(_ key: AgentModelDisplayCache.Key) {
        end(Target(key))
    }
}
