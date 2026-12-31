import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentChatNativeInputTests {
    @Test
    func nativeChatIgnoresTerminalDraftWithoutUsingTerminalWriter() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        _ = try f.create(UUID(), pluginID: "codex", title: "Chat", directory: "/fixture")
        f.observations[0].readiness = .draft
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        let id = UUID()
        try await f.interaction.sendChat(id: id, instance: current, text: "Independent input", followUp: false)
        let message = try #require(try await f.interaction.store.message(id))
        #expect(message.status == .awaitingAcceptance)
        #expect(f.nativeWrites == [message.prompt] && f.writes.isEmpty)
        #expect(f.observations[0].readiness == .draft)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.interaction.sendChat(id: id, instance: current, text: "Duplicate", followUp: false)
        }
        #expect(f.nativeWrites.count == 1)
        try await f.cleanup()
    }

    @Test(.timeLimit(.minutes(1)))
    func nativeResponseDoesNotBlockTerminalTyping() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        _ = try f.create(UUID(), pluginID: "codex", title: "Chat", directory: "/fixture")
        f.observations[0].readiness = .busy
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        var terminalDraft = "Existing Terminal draft"
        f.duringNativeWrite = {
            try await f.gate.human(paneID: current.paneID) { @MainActor in
                terminalDraft += " continues"
            }
        }
        let id = UUID()
        try await f.interaction.sendChat(id: id, instance: current, text: "Follow-up", followUp: true)
        #expect(terminalDraft == "Existing Terminal draft continues")
        #expect(f.nativeWrites == ["Follow-up"] && f.writes.isEmpty)
        #expect(try await f.interaction.store.message(id)?.status == .succeeded)
        try await f.cleanup()
    }

    @Test(arguments: [false, true])
    func rejectionAndLostResponseNeverFallBackOrReplay(lost: Bool) async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        _ = try f.create(UUID(), pluginID: "codex", title: "Chat", directory: "/fixture")
        f.nativeRejected = !lost
        f.nativeReplyLost = lost
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        let id = UUID()
        try await f.interaction.sendChat(id: id, instance: current, text: "Only once", followUp: false)
        #expect(try await f.interaction.store.message(id)?.status == (lost ? .uncertain : .failed))
        try await f.restartInteraction()
        #expect(f.writes.isEmpty && f.nativeWrites.count == (lost ? 1 : 0))
        await #expect(throws: AgentWorkflowError.self) {
            try await f.interaction.sendChat(id: id, instance: current, text: "Only once", followUp: false)
        }
        try await f.cleanup()
    }

    @Test(arguments: [AgentWorkflowReadiness.awaitingHuman, .unavailable])
    func nativeChatStillRejectsQuestionsAndUnavailableInstances(readiness: AgentWorkflowReadiness) async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        _ = try f.create(UUID(), pluginID: "codex", title: "Chat", directory: "/fixture")
        f.observations[0].readiness = readiness
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        let id = UUID()
        try await f.interaction.sendChat(id: id, instance: current, text: "Do not send", followUp: false)
        #expect(try await f.interaction.store.message(id)?.status == .failed)
        #expect(f.writes.isEmpty && f.nativeWrites.isEmpty)
        try await f.cleanup()
    }

    @Test
    func workflowAndOtherAgentsKeepTheirTerminalGuards() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        _ = try f.create(UUID(), pluginID: "codex", title: "Chat", directory: "/fixture")
        f.observations[0].readiness = .draft
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        var ordinary = AgentMessage(instance: current, text: "Workflow-style ordinary delivery")
        try await f.interaction.send(ordinary)
        #expect(try await f.interaction.store.message(ordinary.id)?.status == .failed)
        _ = try f.create(UUID(), pluginID: "claude-code", title: "Claude", directory: "/fixture")
        f.observations[1].readiness = .draft
        let claude = try #require(try await f.catalog.snapshot(refresh: true).first { $0.pluginID == "claude-code" })
        ordinary = AgentMessage(instance: claude, text: "Claude draft")
        try await f.interaction.sendChat(id: ordinary.id, instance: claude, text: ordinary.text, followUp: false)
        #expect(try await f.interaction.store.message(ordinary.id)?.status == .failed)
        #expect(f.writes.isEmpty && f.nativeWrites.isEmpty)
        try await f.cleanup()
    }
}
