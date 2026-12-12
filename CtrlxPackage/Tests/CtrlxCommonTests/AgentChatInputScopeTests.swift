import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

struct AgentChatInputScopeTests {
    @Test(arguments: ["codex", "claude-code", "antigravity"])
    func observationsPreserveTheDraftButReplacementPickersCannotFollowIt(plugin: String) {
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: plugin, processID: 123, processRuntimeID: "original", workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "same-conversation", displayName: "Agent", workingDirectory: "/fixture", capabilities: nil, readiness: .ready)
        let scope = AgentChatInputScope(instance: instance, draftID: "draft")
        let observation = AgentWorkflowInstance(hostID: instance.hostID, pluginID: instance.pluginID, processID: instance.processID, processRuntimeID: instance.processRuntimeID, workspacePane: instance.workspacePane, paneID: instance.paneID, conversationID: instance.conversationID, displayName: "Renamed", workingDirectory: instance.workingDirectory, capabilities: nil, readiness: .busy)
        #expect(scope.matches(observation, draftID: "draft"))
        #expect(!scope.matches(observation, draftID: "another-draft"))
        let replacement = AgentWorkflowInstance(hostID: instance.hostID, pluginID: instance.pluginID, processID: 124, processRuntimeID: "replacement", workspacePane: instance.workspacePane, paneID: instance.paneID, conversationID: instance.conversationID, displayName: "Agent", workingDirectory: instance.workingDirectory, capabilities: nil, readiness: .ready)
        #expect(!scope.matches(replacement, draftID: "draft"))
        var changed = observation
        changed.conversationID = "new-conversation"
        #expect(!scope.matches(changed, draftID: "draft"))
        changed = observation
        changed.workingDirectory = "/elsewhere"
        #expect(!scope.matches(changed, draftID: "draft"))
        changed = observation
        changed.workspacePane.paneID = UUID()
        #expect(!scope.matches(changed, draftID: "draft"))
        #expect(!scope.matches(nil, draftID: "draft"))
    }
}
