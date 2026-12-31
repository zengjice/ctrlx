import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows

@MainActor
struct OrbiterLifecycleTests {
    typealias Fixture = OrbieManagementTests.Fixture

    private func bot() -> OrbiterBot {
        var result = OrbiterBot()
        result.name = "Watcher"
        result.instructions = "Check releases"
        result.schedule.frequency = .daily
        return result
    }

    @Test(arguments: [OrbiterBot.State.disabled, .archived, .deleted])
    func stateChangesStopSchedulesAndKeepOriginalReceipts(state: OrbiterBot.State) async throws {
        let x = try await Fixture()
        let record = try await x.orbiters.saveBot(bot())
        x.orbiters.drafts[record.id] = "Check once"
        try await x.orbiters.send(record.id)
        let message = try #require(x.orbiters.messages.last)
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.changeBotState(record.id, revision: 1, state: state)
        }
        try await x.f.complete(message)
        await x.orbiters.refresh()
        try await x.orbiters.changeBotState(record.id, revision: 1, state: state)
        let changed = try #require(x.orbiters.record(forChatID: record.id))
        #expect(changed.bot?.effectiveState == state && changed.bot?.revision == 2 && changed.nextRun == nil)
        #expect(changed.messageIDs == [message.id] && changed.agentID == message.agentID)
        #expect(x.f.writes.count == 1 && x.f.observations.count == 2)
        let listed = await x.call("agents.list").result?["agents"]?.arrayValue ?? []
        if state == .disabled {
            #expect(listed.count == 1)
            #expect(listed.first?.objectValue?["id"]?.stringValue == record.id)
            #expect(listed.first?.objectValue?["botState"]?.stringValue == "disabled")
            #expect(listed.first?.objectValue?["availability"]?.stringValue != nil)
        } else {
            #expect(listed.isEmpty)
        }
        #expect(await x.call("agents.discover", ["query": .string("Watcher")]).result?["agents"] == .array([]))
        let restored = await x.f.orbiters()
        let saved = try #require(restored.record(forChatID: record.id))
        #expect(restored.history(saved).first?.answer == "verified answer")
        #expect(restored.availability(saved) != nil)
        await restored.runDueBots(now: Date().addingTimeInterval(864_000))
        #expect(x.f.writes.count == 1)
        let directory = try restored.directory(offset: 0, engine: "codex", providerID: nil)
        #expect(directory.lifecycleVersion == 1 && directory.managementVersion == 1)
        #expect(directory.bots.contains { $0.id == record.id } == (state == .disabled))
        if state == .disabled {
            #expect(directory.bots.first { $0.id == record.id }?.state == .disabled)
            #expect(directory.bots.first { $0.id == record.id }?.isDisabled == true)
        }
        #expect(directory.archived?.contains { $0.id == record.id } == (state == .archived))
        if state == .archived {
            #expect(directory.archived?.first { $0.id == record.id }?.state == .archived)
            #expect(directory.archived?.first { $0.id == record.id }?.isDisabled == false)
        }
        if state != .deleted {
            try await restored.changeBotState(record.id, revision: 2, state: .active)
            #expect(restored.record(forChatID: record.id)?.nextRun != nil)
            #expect(restored.contacts.count == 1)
        } else {
            await #expect(throws: AgentWorkflowError.self) { try await restored.saveBot(#require(saved.bot)) }
            await #expect(throws: AgentWorkflowError.self) { try await restored.clearBotBaseline(record.id, revision: 2, expectedBaselineMessageID: message.id) }
        }
        try await x.f.cleanup()
    }

    @Test
    func staleConfigurationCannotUndoLifecycleChangeOrReenablePreset() async throws {
        let x = try await Fixture()
        var preset = bot()
        preset.kind = .vocabulary
        let saved = try await x.orbiters.saveBot(preset)
        let stale = try #require(saved.bot)
        try await x.orbiters.changeBotState(saved.id, revision: 1, state: .disabled)
        #expect(x.orbiters.vocabularyBot == nil)
        await #expect(throws: AgentWorkflowError.self) { try await x.orbiters.saveBot(stale) }
        await #expect(throws: AgentWorkflowError.self) { try await x.orbiters.prepareBot(saved.id, revision: 1) }
        let directory = try x.orbiters.directory(offset: 0, engine: "codex", providerID: nil)
        #expect(directory.vocabularyID == saved.id)
        try await x.orbiters.changeBotState(saved.id, revision: 2, state: .active)
        #expect(x.orbiters.vocabularyBot?.id == saved.id)
        try await x.f.cleanup()
    }

    @Test
    func oldWireProfilesRemainActiveAndLifecycleRequiresAdvertisedSupport() throws {
        var original = bot()
        original.state = nil
        let restored = try JSONDecoder().decode(OrbiterBot.self, from: JSONEncoder().encode(original))
        #expect(restored.effectiveState == .active)
        let directory = OrbiterDirectory(bots: [], history: [], vocabularyID: nil, timeZoneID: "UTC", engine: "codex", providerID: nil, nextOffset: nil)
        #expect(directory.lifecycleVersion == nil && directory.managementVersion == nil && directory.archived == nil)
        let legacyEntry = try JSONDecoder().decode(OrbieChatConversation.self, from: Data(#"{"id":"bot/1","title":"Watcher"}"#.utf8))
        #expect(legacyEntry.state == nil && !legacyEntry.isDisabled)
    }

    @Test
    func disabledNeverStartedBotCannotStartOnDemand() async throws {
        let x = try await Fixture()
        let saved = try await x.orbiters.saveBot(bot())
        #expect(x.orbiters.canStartBot(saved))
        try await x.orbiters.changeBotState(saved.id, revision: 1, state: .disabled)
        let disabled = try #require(x.orbiters.record(forChatID: saved.id))
        #expect(!x.orbiters.canStartBot(disabled))
        #expect(disabled.chatEntry.state == .disabled && disabled.chatEntry.isDisabled)
        try await x.f.cleanup()
    }

    @Test(arguments: [OrbiterBot.State.active, .disabled, .archived, .deleted])
    func vocabularyStartupRetryRequiresTheOriginalEnabledBot(state: OrbiterBot.State) async throws {
        let x = try await Fixture()
        try await x.enableVocabulary()
        let owner = try #require(x.orbiters.vocabularyBot)
        let requestID = UUID(), messageID = UUID()
        let params: [String: JSONValue] = try ["requestID": .string(requestID.uuidString), "messageID": .string(messageID.uuidString), "pluginID": .string("codex"), "input": OrbieAPIParameters.encode(VocabularyOrbiterInput(sourceID: "startup", terms: ["Orbie"]))]
        x.f.beforeScan = { [f = x.f] in
            for i in f.observations.indices where f.observations[i].displayName != "Orbie" {
                f.observations[i].readiness = .busy
            }
        }
        let pending = await x.call("vocabulary.collect", params)
        #expect(pending.ok && pending.result?["message"] == .null && x.f.writes.isEmpty)
        x.f.beforeScan = nil
        for i in x.f.observations.indices {
            x.f.observations[i].readiness = .ready
        }
        if state != .active {
            try await x.orbiters.changeBotState(owner.id, revision: 1, state: state)
        }
        if state == .deleted {
            try await x.enableVocabulary()
            #expect(x.orbiters.vocabularyBot?.id != owner.id)
            let restored = await x.f.orbiters()
            #expect(restored.vocabularyBot?.id == x.orbiters.vocabularyBot?.id)
        }
        let retry = await x.call("vocabulary.collect", params)
        #expect(retry.ok == (state == .active))
        #expect(x.f.writes.count == (state == .active ? 1 : 0))
        if state == .active {
            #expect(await x.call("vocabulary.collect", params).ok)
            #expect(x.f.writes.count == 1)
        } else {
            #expect(try await x.f.interaction.store.message(messageID) == nil)
        }
        try await x.f.cleanup()
    }
}
