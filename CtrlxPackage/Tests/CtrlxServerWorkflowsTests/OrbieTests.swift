import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct OrbieTests {
    @Test(arguments: ["codex", "claude-code", "traex", "antigravity"])
    func twentyRepliesUseOneAgentAndNeverCreateWorkflows(plugin: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: plugin, providerID: "custom")
        let target = service.record?.target?.agentID
        for i in 0..<20 {
            service.draft = "message \(i)"
            await service.send()
            let message = try #require(service.messages.last)
            #expect(message.prompt == "message \(i)\n\n[CtrlX message: \(message.id.uuidString)]")
            #expect(f.writes.last == message.prompt)
            try await f.complete(message, answer: "answer \(i)")
            await service.refresh()
            #expect(service.availability == nil)
            #expect(service.messages.last?.answer == "answer \(i)")
        }
        #expect(service.messages.count == 20 && f.writes.count == 20 && f.launches.count == 1)
        #expect(service.record?.target?.agentID == target)
        #expect(!FileManager.default.fileExists(atPath: f.paths.stateRoot.appendingPathComponent("Workflows").path))
        let reopened = await f.orbie()
        #expect(reopened.messages.count == 20 && reopened.record?.target == service.record?.target)
        let next = UUID()
        try await reopened.send(text: "继续", id: next)
        #expect(f.writes.last == "继续\n\n[CtrlX message: \(next.uuidString)]")
        try await f.cleanup()
    }

    @Test(arguments: ["codex", "claude-code"])
    func existingConversationGetsOneRoleReminderOnlyForManagedInstructions(plugin: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: plugin, providerID: nil)
        let store = OrbieStore(paths: f.paths, hostID: f.hostID)
        var legacy = try await store.load()
        legacy.creation?.roleRevision = nil
        try await store.save(legacy)
        let name = plugin == "claude-code" ? "CLAUDE.md" : "AGENTS.md"
        let file = f.paths.orbieDirectory.appendingPathComponent(name)
        try Data("My custom role".utf8).write(to: file)
        let custom = await f.orbie()
        let first = UUID()
        try await custom.send(text: "Question", id: first)
        #expect(f.writes.last == "Question\n\n[CtrlX message: \(first)]")
        try await f.complete(#require(custom.messages.last))

        let previous = try #require(OrbieStore.previousInstructions.last)
        try previous.write(to: file)
        let upgraded = await f.orbie()
        #expect(f.writes.count == 1)
        let id = UUID()
        try await upgraded.send(text: "Make a page", id: id)
        let sent = try #require(upgraded.messages.last)
        #expect(sent.text == "Make a page" && sent.prompt.contains("Read \(name) again"))
        #expect(sent.prompt.hasSuffix("[CtrlX message: \(id)]"))
        #expect(upgraded.record?.creation?.roleRevision == nil)
        try await f.complete(sent)
        let reopened = await f.orbie()
        #expect(reopened.record?.creation?.roleRevision == OrbieStore.roleRevision)
        let next = UUID()
        try await reopened.send(text: "Next", id: next)
        #expect(f.writes.last == "Next\n\n[CtrlX message: \(next)]")
        try await f.cleanup()
    }

    @Test
    func lostCreationReplyDoesNotCreateAnotherTab() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        f.lostCreateReply = true
        await #expect(throws: AgentWorkflowError.self) { try await service.create(pluginID: "codex", providerID: nil) }
        await service.refresh()
        #expect(service.instance != nil && f.launches.count == 1)
        await #expect(throws: AgentWorkflowError.self) { try await service.create(pluginID: "codex", providerID: nil) }
        try await f.cleanup()
    }

    @Test(arguments: [AgentWorkflowReadiness.draft, .busy, .awaitingHuman, .unavailable])
    func humanInputAndTemporaryModesPreservePanelDraft(readiness: AgentWorkflowReadiness) async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        f.observations[0].readiness = readiness
        f.observations[0].inputIssue = "Exit copy mode."
        service.draft = "keep me"
        await service.send()
        #expect(f.writes.isEmpty && service.draft == "keep me")
        #expect(service.instance?.capabilityIssue == nil)
        try await f.cleanup()
    }

    @Test
    func uncertainWriteIsNotReplayedAndNewDraftSurvives() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        f.lostWriteReply = true
        service.draft = "old"
        f.beforeWrite = { service.draft = "new" }
        await service.send()
        #expect(service.messages.last?.status == .uncertain && service.draft == "new")
        await service.saveDraft()
        let reopened = await f.orbie()
        await reopened.send()
        #expect(reopened.draft == "new" && f.writes.count == 1)
        try await f.cleanup()
    }

    @Test
    func corruptWorkflowLedgerDoesNotAffectOrdinaryMessages() async throws {
        let f = try await AgentInteractionTestSupport()
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
        let file = f.root.appendingPathComponent("ledger.json")
        try Data("broken".utf8).write(to: file)
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        service.draft = "hello"
        await service.send()
        #expect(f.writes.count == 1)
        #expect(try String(contentsOf: file, encoding: .utf8) == "broken")
        try await f.cleanup()
    }

    @Test
    func newRuntimeRetainsRoleButDoesNotAdoptOldReply() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let agentID = service.instance?.agentID
        f.observations[0].processRuntimeID = "501:100:200:0"
        f.observations[0].conversationID = UUID().uuidString
        f.observations[0].workspacePane = .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: f.observations[0].workspacePane.paneID)
        await service.refresh()
        #expect(service.instance?.agentID == agentID)
        #expect(service.instance?.processRuntimeID == "501:100:200:0")
        try await f.cleanup()
    }

    @Test
    func explicitHandoffOnlyStagesSelectedText() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        service.draft = "existing"
        try await service.stageReport("selected reply")
        #expect(service.draft == "existing\n\nselected reply" && f.writes.isEmpty)
        try await f.cleanup()
    }

    @Test
    func roleRevisionFiveIncludesBuiltInPresetsAndRetainsPreviousRevisionsForAutoMigration() {
        #expect(OrbieStore.roleRevision == 5)
        #expect(OrbieStore.instructions.contains("orbie engines --models"))
        #expect(OrbieStore.instructions.contains("--model"))
        #expect(OrbieStore.instructions.contains("--effort"))
        #expect(OrbieStore.instructions.contains("homeDirectory"))
        #expect(OrbieStore.instructions.contains("gitWorktreePath"))
        #expect(OrbieStore.instructions.contains("tabs content"))
        #expect(OrbieStore.instructions.contains("Orbie's own role directory"))
        #expect(OrbieStore.instructions.contains("--room-id"))
        #expect(OrbieStore.previousInstructions.contains(Data(OrbieStore.botDelegationInstructions.utf8)))
        #expect(OrbieStore.previousInstructions.contains(Data(OrbieStore.modelPolicyInstructions.utf8)))
        #expect(OrbieStore.previousInstructions.last == Data(OrbieStore.v4Instructions.utf8))
    }
}
