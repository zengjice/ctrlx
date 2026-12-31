import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentChatFollowUpTests {
    @Test(arguments: ["codex", "claude-code", "antigravity", "traex"])
    func nativeFollowUpsDoNotReplaceTheOriginalReply(plugin: String) async throws {
        let f = try await AgentInteractionTestSupport()
        _ = try f.create(UUID(), pluginID: plugin, title: "Chat", directory: "/fixture")
        let first = try #require(try await f.catalog.snapshot(refresh: true).first)
        let id = UUID()
        try await f.interaction.sendChat(id: id, instance: first, text: "Original", followUp: false)
        let original = try #require(try await f.interaction.store.message(id))
        f.observations[0].readiness = .busy
        let busy = try #require(try await f.catalog.snapshot(refresh: true).first)
        let submitting = try await f.interaction.chatInputStatus(for: busy.agentID, following: busy)
        #expect(submitting.pending?.id == id && submitting.issue == nil)
        #expect(try await f.interaction.availability(busy.agentID) != nil)

        let peer = try #require(PluginIngressPeer.capture(peerPID: first.processID, userID: 501) { pid in
            .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        })
        let turn = UUID().uuidString
        let file = f.root.appendingPathComponent("chat.jsonl")
        try Data().write(to: file)
        func receive(_ kind: PluginWorkflowEvent.Kind, text: String) async throws {
            try await f.interaction.receive(.init(
                pluginID: plugin, sessionID: first.conversationID, tmuxPane: first.paneID,
                workflow: .init(kind: kind, nativeTurnID: turn, transcriptPath: file.path, text: text)
            ), peer: peer)
        }
        try await receive(.submitted, text: original.prompt)
        for _ in 0..<200 {
            if try await f.interaction.store.message(id)?.status == .running {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let running = try await f.interaction.chatInputStatus(for: busy.agentID, following: busy)
        #expect(running.pending == nil && running.issue == nil)
        #expect(try await f.interaction.availability(busy.agentID) != nil)
        for text in ["First follow-up", "Second follow-up"] {
            let followUp = UUID()
            try await f.interaction.sendChat(id: followUp, instance: busy, text: text, followUp: true)
            let receipt = try #require(try await f.interaction.store.message(followUp))
            #expect(receipt.hasChatReceipt)
            #expect(receipt.status == .succeeded && receipt.nativeEvent == nil && receipt.answer == nil)
            await #expect(throws: AgentWorkflowError.self) {
                try await f.interaction.sendChat(id: followUp, instance: busy, text: text, followUp: true)
            }
        }
        #expect(f.writes == [original.prompt, "First follow-up", "Second follow-up"])
        #expect(try await f.interaction.store.pending().map(\.id) == [id])
        try (JSONEncoder().encode(["turn": turn, "final": "Combined reply"]) + Data([10])).write(to: file)
        try await receive(.stopCandidate, text: "Combined reply")
        for _ in 0..<200 {
            if try await f.interaction.store.message(id)?.status == .succeeded {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await f.interaction.store.message(id)?.answer == "Combined reply")
        try await f.cleanup()
    }

    @Test
    func terminalTurnAndUncertainFollowUpNeverReplay() async throws {
        let f = try await AgentInteractionTestSupport()
        _ = try f.create(UUID(), pluginID: "codex", title: "Chat", directory: "/fixture")
        f.observations[0].readiness = .busy
        let busy = try #require(try await f.catalog.snapshot(refresh: true).first)
        let id = UUID()
        f.lostWriteReply = true
        try await f.interaction.sendChat(id: id, instance: busy, text: "Continue", followUp: true)
        let uncertain = try #require(try await f.interaction.store.message(id))
        #expect(uncertain.status == .uncertain && !uncertain.hasChatReceipt)
        try await f.restartInteraction()
        let input = try await f.interaction.chatInputStatus(for: busy.agentID, following: busy)
        let pending = try #require(input.pending)
        #expect(input.issue != nil && input.issue == uncertain.issue)
        #expect(pending.id == id)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.interaction.sendChat(id: UUID(), instance: busy, text: "Must not write", followUp: true)
        }
        try await f.interaction.stopWaiting(pending, for: busy)
        #expect(try await f.interaction.store.message(id)?.hasChatReceipt == true)
        #expect(try await f.interaction.availability(busy.agentID, following: busy) == nil)
        #expect(f.writes == ["Continue"])
        try await f.cleanup()
    }

    @Test
    func unresolvedFollowUpTakesPriorityOverTheActiveChatTurn() async throws {
        let f = try await AgentInteractionTestSupport()
        _ = try f.create(UUID(), pluginID: "codex", title: "Chat", directory: "/fixture")
        f.observations[0].readiness = .busy
        let busy = try #require(try await f.catalog.snapshot(refresh: true).first)
        var original = AgentMessage(instance: busy, text: "Original")
        original.status = .running
        original.nativeEvent = .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: "/fixture/turn", text: original.prompt)
        try await f.interaction.store.insert(original)
        // A verified message from another consumer (Orbie or Handoff) still reserves its pane.
        #expect(try await f.interaction.availability(busy.agentID, following: busy) != nil)
        try await f.interaction.store.update(original.id) { $0.chatDelivery = .turn }
        var changed = busy
        changed.conversationID = "another"
        #expect(try await f.interaction.availability(changed.agentID, following: changed) != nil)
        #expect(try await f.interaction.availability(busy.agentID, following: busy) == nil)
        let id = UUID()
        f.lostWriteReply = true
        try await f.interaction.sendChat(id: id, instance: busy, text: "Follow-up", followUp: true)
        let pending = try #require(try await f.interaction.chatInputStatus(for: busy.agentID).pending)
        #expect(pending.id == id)
        #expect(try await f.interaction.chatInputStatus(for: busy.agentID, following: busy).pending?.id == id)
        try await f.interaction.stopWaiting(pending, for: busy)
        #expect(try await f.interaction.store.message(original.id)?.status == .running)
        #expect(try await f.interaction.availability(busy.agentID, following: busy) == nil)
        try await f.cleanup()
    }

    @Test
    func followUpDoesNotRelaxOtherInputGuards() async throws {
        let f = try await AgentInteractionTestSupport()
        _ = try f.create(UUID(), pluginID: "codex", title: "Chat", directory: "/fixture")
        f.observations[0].readiness = .busy
        let busy = try #require(try await f.catalog.snapshot(refresh: true).first)
        try await f.interaction.send(AgentMessage(instance: busy, text: "Ordinary message"))
        f.workflowOccupied = true
        await #expect(throws: AgentWorkflowError.self) {
            try await f.interaction.sendChat(id: UUID(), instance: busy, text: "During workflow", followUp: true)
        }
        f.workflowOccupied = false
        for state in [AgentWorkflowReadiness.draft, .awaitingHuman, .unavailable] {
            f.observations[0].readiness = state
            let id = UUID()
            try await f.interaction.sendChat(id: id, instance: busy, text: "Blocked", followUp: true)
            #expect(try await f.interaction.store.message(id)?.status == .failed)
        }
        f.observations[0].readiness = .busy
        f.observations[0].conversationID = "replacement"
        try await f.interaction.sendChat(id: UUID(), instance: busy, text: "Wrong session", followUp: true)
        #expect(f.writes.isEmpty)
        try await f.cleanup()
    }
}
