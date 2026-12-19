import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct AgentModelSwitchesTests {
    @Test
    func switchingFollowsTheConversationAcrossTabMoves() {
        let switches = AgentModelSwitches()
        let pane = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let key = AgentModelDisplayCache.Key(hostID: "office", pane: pane, pluginID: "codex", runtimeID: "pid:start", conversationID: "A")
        #expect(switches.begin(key))
        var moved = pane
        moved.sessionID = UUID()
        moved.windowID = UUID()
        let movedKey = AgentModelDisplayCache.Key(hostID: "office", pane: moved, pluginID: "codex", runtimeID: "pid:start", conversationID: "A")
        #expect(switches.isSwitching(movedKey) && !switches.begin(movedKey))
        for other in [
            AgentModelDisplayCache.Key(hostID: "home", pane: pane, pluginID: "codex", runtimeID: "pid:start", conversationID: "A"),
            AgentModelDisplayCache.Key(hostID: "office", pane: pane, pluginID: "codex", runtimeID: "pid:start", conversationID: "B"),
            AgentModelDisplayCache.Key(hostID: "office", pane: pane, pluginID: "codex", runtimeID: "new-process", conversationID: "A"),
        ] {
            #expect(!switches.isSwitching(other))
        }
        switches.end(movedKey)
        #expect(!switches.isSwitching(key))
    }
}
