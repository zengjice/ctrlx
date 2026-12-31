import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentChatPendingMessageTests {
    @Test(arguments: [("codex", false), ("codex", true), ("claude-code", true), ("antigravity", false), ("antigravity", true)])
    func replacedProcessCanReleaseItsSavedWaitWithoutReplaying(plugin: String, initiallyBound: Bool) async throws {
        let fixture = try await AgentInteractionTestSupport()
        fixture.newConversationHasIdentity = initiallyBound
        _ = try fixture.create(UUID(), pluginID: plugin, title: "Chat", directory: "/fixture")
        let original = try #require(try await fixture.catalog.snapshot(refresh: true).first)
        let old = AgentMessage(instance: original, text: "Original send")
        fixture.lostWriteReply = true
        try await fixture.interaction.send(old)
        #expect(try await fixture.interaction.store.message(old.id)?.status == .uncertain)
        #expect(fixture.writes.count == 1)
        // The reservation survives a Host service restart and a new native process.
        try await fixture.restartInteraction()
        fixture.observations[0].processID += 100
        fixture.observations[0].processRuntimeID = "501:\(fixture.observations[0].processID):100:0"
        fixture.observations[0].conversationID = "new-conversation"
        let current = try #require(try await fixture.catalog.snapshot(refresh: true).first)
        let pending = try #require(try await fixture.interaction.chatInputStatus(for: current.agentID).pending)
        #expect(pending.id == old.id && pending.instance.matchesBinding(original))
        #expect(!pending.instance.matchesConversation(current) && !pending.instance.matchesBinding(current))
        #expect(try await fixture.interaction.availability(current.agentID) != nil)
        await #expect(throws: AgentWorkflowError.self) {
            try await fixture.interaction.send(.init(instance: current, text: "Blocked before explicit stop"))
        }
        fixture.workflowOccupied = true
        try await fixture.interaction.stopWaiting(pending, for: current)
        #expect(try await fixture.interaction.availability(current.agentID) != nil)
        fixture.workflowOccupied = false
        #expect(try await fixture.interaction.store.message(old.id)?.status == .cancelled)
        #expect(try await fixture.interaction.chatInputStatus(for: current.agentID).pending == nil)
        #expect(try await fixture.interaction.availability(current.agentID) == nil)
        #expect(fixture.writes.count == 1)

        fixture.lostWriteReply = false
        // Stopping the wait does not authorize a draft or the dead process to write.
        fixture.observations[0].readiness = .draft
        try await fixture.interaction.send(.init(instance: current, text: "Must not overwrite terminal draft"))
        #expect(fixture.writes.count == 1)
        fixture.observations[0].readiness = .ready
        try await fixture.interaction.send(.init(instance: original, text: "Must not follow a replacement"))
        #expect(fixture.writes.count == 1)
        let next = AgentMessage(instance: current, text: "Explicit new send")
        try await fixture.interaction.send(next)
        #expect(fixture.writes.count == 2 && fixture.writes.last?.contains(next.text) == true)
        // A delayed retry of Stop Waiting addresses only the old delivery ID.
        try await fixture.interaction.stopWaiting(pending, for: current)
        #expect(try await fixture.interaction.chatInputStatus(for: current.agentID).pending?.id == next.id)
        #expect(fixture.writes.count == 2)
        try await fixture.complete(next)
        #expect(try await fixture.interaction.store.message(next.id)?.status == .succeeded)
        try await fixture.cleanup()
    }

    @Test
    func stopRejectsOtherHostsPanesMessagesAndSavedSources() async throws {
        let fixture = try await AgentInteractionTestSupport()
        _ = try fixture.create(UUID(), pluginID: "codex", title: "Chat", directory: "/fixture")
        let current = try #require(try await fixture.catalog.snapshot(refresh: true).first)
        let old = AgentMessage(instance: current, text: "Waiting")
        fixture.lostWriteReply = true
        try await fixture.interaction.send(old)
        let pending = try #require(try await fixture.interaction.chatInputStatus(for: current.agentID).pending)
        var pane = current
        pane.workspacePane.paneID = UUID()
        var server = current
        server.workspacePane.serverID = "other-server"
        let otherHost = replacing(current, hostID: UUID())
        for wrongTarget in [pane, server, otherHost] {
            await #expect(throws: AgentWorkflowError.self) { try await fixture.interaction.stopWaiting(pending, for: wrongTarget) }
        }
        var conversation = current
        conversation.conversationID = "another-conversation"
        var directory = current
        directory.workingDirectory = "/another-workspace"
        let otherProcess = replacing(current, runtimeID: "another-runtime")
        let otherPlugin = replacing(current, pluginID: "antigravity")
        for wrongSource in [pane, server, otherHost, conversation, directory, otherProcess, otherPlugin] {
            await #expect(throws: AgentWorkflowError.self) {
                try await fixture.interaction.stopWaiting(.init(id: old.id, instance: wrongSource), for: current)
            }
        }
        await #expect(throws: AgentWorkflowError.self) {
            try await fixture.interaction.stopWaiting(.init(id: UUID(), instance: current), for: current)
        }
        #expect(try await fixture.interaction.chatInputStatus(for: current.agentID).pending == pending)
        #expect(fixture.writes.count == 1)
        try await fixture.interaction.stopWaiting(pending, for: current)
        #expect(try await fixture.interaction.availability(current.agentID) == nil)
        #expect(fixture.writes.count == 1)
        try await fixture.cleanup()
    }

    @Test
    func savedSourceIsRecheckedWhenFirstNativeIdentityArrives() async throws {
        let fixture = try await AgentInteractionTestSupport()
        fixture.newConversationHasIdentity = false
        _ = try fixture.create(UUID(), pluginID: "codex", title: "Chat", directory: "/fixture")
        let current = try #require(try await fixture.catalog.snapshot(refresh: true).first)
        let message = AgentMessage(instance: current, text: "First input")
        fixture.lostWriteReply = true
        try await fixture.interaction.send(message)
        let oldReference = try #require(try await fixture.interaction.chatInputStatus(for: current.agentID).pending)
        try await fixture.interaction.store.update(message.id) { $0.instance.conversationID = "first-native" }
        await #expect(throws: AgentWorkflowError.self) { try await fixture.interaction.stopWaiting(oldReference, for: current) }
        let refreshed = try #require(try await fixture.interaction.chatInputStatus(for: current.agentID).pending)
        try await fixture.interaction.stopWaiting(refreshed, for: current)
        #expect(try await fixture.interaction.availability(current.agentID) == nil)
        #expect(fixture.writes.count == 1)
        try await fixture.cleanup()
    }

    private func replacing(_ source: AgentWorkflowInstance, hostID: UUID? = nil, pluginID: String? = nil, runtimeID: String? = nil) -> AgentWorkflowInstance {
        .init(hostID: hostID ?? source.hostID, pluginID: pluginID ?? source.pluginID, processID: source.processID, processRuntimeID: runtimeID ?? source.processRuntimeID, workspacePane: source.workspacePane, paneID: source.paneID, conversationID: source.conversationID, displayName: source.displayName, workingDirectory: source.workingDirectory, capabilities: source.capabilities, readiness: source.readiness)
    }
}
