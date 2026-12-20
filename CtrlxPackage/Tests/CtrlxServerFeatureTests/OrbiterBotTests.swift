import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct OrbiterBotTests {
    typealias Fixture = OrbieManagementTests.Fixture

    private func configuration() -> OrbiterBot {
        var bot = OrbiterBot()
        bot.name = "Project watcher"
        bot.instructions = "Check release notes"
        bot.memory = "Compare stable releases"
        bot.materials = ["Official project source"]
        return bot
    }

    @Test
    func draftsDoNotAuthorizeCreationAndDuplicateConfirmationsAreIdempotent() async throws {
        let x = try await Fixture()
        let current = try #require(x.main.instance)
        var message = AgentMessage(instance: current, text: "Track monthly. Never include this transcript.")
        message.answer = """
        Verified report
        [CtrlX Bot: {"name":"Watcher","topic":"releases","instructions":"Check releases","materials":["project A","source B"],"engine":"unknown","directory":"/tmp"}]
        """
        message.summaryOf = UUID()
        let policy = OrbiterSuggestionPolicy(index: x.orbiters.index, main: true)
        #expect(policy.actions(for: message).isEmpty)
        message.status = .succeeded
        message.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: "turn", transcriptPath: "source", text: "answer")
        #expect(policy.actions(for: message).map(\.id) == ["save-bot", "preview-bot", "dismiss-bot"])
        var draft = try OrbiterSuggestion.draft(from: message, engine: "codex", providerID: "default")
        #expect(draft.directory.isEmpty && draft.engine == "codex" && draft.providerID == "default" && draft.schedule.frequency == .manual)
        #expect(OrbieAgentCatalog.displayAnswer(message.answer ?? "") == "Verified report\n")
        try await x.orbiters.dismissSuggestion("releases")
        #expect(OrbiterSuggestionPolicy(index: x.orbiters.index, main: true).actions(for: message).map(\.id) == ["save-bot"])
        #expect(x.orbiters.contacts.isEmpty)
        draft.materials.removeLast()
        let created = try await x.orbiters.saveBot(draft)
        #expect(try await x.orbiters.saveBot(draft).id == created.id)
        #expect(x.orbiters.contacts.count == 1 && x.f.launches.count == 1 && x.f.writes.isEmpty)
        #expect(created.bot?.materials == ["project A"])
        #expect(OrbiterSuggestionPolicy(index: x.orbiters.index, main: true).actions(for: message).isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func historyIsSeparateAndIdleBotsKeepContextAcrossAgentChanges() async throws {
        let x = try await Fixture()
        let legacy = try await x.create()
        let record = try await x.orbiters.saveBot(configuration())
        let directory = try x.orbiters.directory(offset: 0, engine: "codex", providerID: nil)
        #expect(directory.bots.map(\.id) == [record.id] && directory.history.map(\.id) == [legacy])
        x.orbiters.drafts[record.id] = "Check now"
        try await x.orbiters.send(record.id)
        let currentRecord = try #require(x.orbiters.record(forChatID: record.id))
        let first = try #require(x.orbiters.history(currentRecord).last)
        #expect(first.prompt.contains("Official project source") && first.prompt.contains("Compare stable releases"))
        try await x.f.complete(first, answer: "v3.1\n[CtrlX result: changed]")
        await x.orbiters.refresh()
        var next = try #require(record.bot)
        next.name = "Updated"
        next.engine = "claude-code"
        let edited = try await x.orbiters.saveBot(next)
        #expect(edited.id == record.id && edited.agentID == nil && edited.messageIDs == [first.id])
        let reference = try OrbieAgentCatalog.reportDraft(title: edited.title, message: #require(x.orbiters.history(edited).last), botID: edited.id)
        #expect(reference.contains("agents receipt \(edited.id) --message-id \(first.id)"))
        #expect(OrbieAgentCatalog.candidates(in: "[CtrlX Agent: \(edited.id)]") == [edited.id])
        let receipt = await x.call("agents.receipt", ["id": .string(edited.id), "messageID": .string(first.id.uuidString)])
        #expect(receipt.ok && receipt.result?["message"] != .null)
        await #expect(throws: AgentWorkflowError.self) { try await x.orbiters.saveBot(next) }
        let restored = await x.f.orbiters()
        let beforeLaunch = try #require(restored.contacts.first)
        #expect(restored.sourceInstance(for: first, in: beforeLaunch)?.agentID == first.agentID)
        restored.drafts[record.id] = "What changed?"
        try await restored.send(record.id)
        let restoredRecord = try #require(restored.record(forChatID: record.id))
        let second = try #require(restored.history(restoredRecord).last)
        #expect(second.agentID != first.agentID && second.instance.pluginID == "claude-code")
        #expect(second.prompt.contains("v3.1") && !second.prompt.contains("Check now"))
        #expect(restored.contacts.first?.messageIDs == [first.id, second.id])
        try await x.f.cleanup()
    }

    @Test
    func closingTheTabPreservesTheContactAndNeverReplays() async throws {
        let x = try await Fixture()
        let f = x.f
        let entry = try await x.orbiters.saveBot(configuration())
        x.orbiters.drafts[entry.id] = "Original request"
        try await x.orbiters.send(entry.id)
        let original = try #require(x.orbiters.messages.last)
        try await f.complete(original)
        await x.orbiters.refresh()
        f.observations.removeAll { $0.workspacePane.paneID == original.agentID.paneID }
        let recovery = AgentRoleRecovery(file: f.root.appendingPathComponent("resume.json"), paneExists: { id in
            await f.observations.contains { $0.workspacePane.paneID == id.paneID }
        }, launch: { _, _ in throw AgentWorkflowError("Unexpected resume") }, locate: { _ in nil }, inspect: { _, _ in nil })
        let service = await f.orbiters(recovery: recovery)
        let record = try #require(service.contacts.first)
        #expect(record.id == entry.id && service.canStartBot(record))
        #expect(service.history(record).first?.answer == "verified answer")
        #expect(f.writes.count == 1 && f.launches.count == 2)
        service.drafts[entry.id] = "Next request"
        try await service.send(entry.id)
        #expect(service.contacts.count == 1 && service.contacts.first?.id == entry.id)
        #expect(service.contacts.first?.agentID != original.agentID)
        #expect(f.writes.count == 2 && f.launches.count == 3)
        try await f.cleanup()
    }

    @Test(arguments: [true, false])
    func weeklyNotificationPolicyConsumesEachReceiptOnce(changesOnly: Bool) async throws {
        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = .weekly
        bot.schedule.weekday = 2
        bot.schedule.changesOnly = changesOnly
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let record = try await x.orbiters.saveBot(bot, calendar: calendar)
        let due = try #require(record.nextRun)
        #expect(calendar.component(.weekday, from: due) == 2 && calendar.component(.hour, from: due) == 9)
        await x.orbiters.runDueBots(now: due, calendar: calendar)
        let message = try #require(x.orbiters.messages.last)
        let awaitingReply = await x.f.orbiters()
        #expect(try await awaitingReply.consumeBotOutcomes().isEmpty)
        try await x.f.complete(message, answer: "No changes found.\n[CtrlX result: unchanged]")
        let outcome = try #require(try await awaitingReply.consumeBotOutcomes().first)
        #expect(outcome.quiet == changesOnly && outcome.failure == nil)
        let reloaded = await x.f.orbiters()
        #expect(try await reloaded.consumeBotOutcomes().isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func missedDatesCollapseAndNeverReplayOrOverwriteGoodDataOnFailure() async throws {
        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = .daily
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let record = try await x.orbiters.saveBot(bot, now: now, calendar: calendar)
        let due = try #require(record.nextRun)
        #expect(calendar.component(.hour, from: due) == 9)
        let late = due.addingTimeInterval(3 * 86_400)
        x.orbiters.drafts[record.id] = "do not interrupt"
        await x.orbiters.runDueBots(now: late, calendar: calendar)
        #expect(x.f.writes.isEmpty)
        x.orbiters.drafts[record.id] = ""
        await x.orbiters.runDueBots(now: late, calendar: calendar)
        let current = try #require(x.orbiters.contacts.first)
        let first = try #require(x.orbiters.history(current).last)
        #expect(first.prompt.contains("Scheduled check"))
        try await x.f.complete(first, answer: "Good data\n[CtrlX result: changed]")
        let restored = await x.f.orbiters()
        await restored.runDueBots(now: late, calendar: calendar)
        #expect(x.f.writes.count == 1 && restored.contacts.first?.baseline == "Good data")
        let next = try #require(current.nextRun)
        x.f.observations[1].readiness = .awaitingHuman
        await restored.runDueBots(now: next, calendar: calendar)
        #expect(x.f.writes.count == 1)
        x.f.observations[1].readiness = .ready
        await restored.runDueBots(now: next, calendar: calendar)
        let second = try #require(restored.messages.last)
        #expect(second.id != first.id && second.prompt.contains("Good data"))
        try await x.f.complete(second, answer: "Source unavailable\n[CtrlX result: failed]")
        await restored.refresh()
        #expect(restored.contacts.first?.baselineMessageID == first.id && restored.contacts.first?.scheduleIssue != nil)
        var disabled = try #require(restored.contacts.first?.bot)
        disabled.schedule.frequency = .manual
        try await restored.saveBot(disabled)
        await restored.runDueBots(now: next.addingTimeInterval(864_000), calendar: calendar)
        #expect(x.f.writes.count == 2 && restored.contacts.first?.nextRun == nil)
        try await x.f.cleanup()
    }

    @Test(arguments: [true, false])
    func directVocabularyUsesOnlyVerifiedMatchingBatches(valid: Bool) async throws {
        let x = try await Fixture()
        try await x.enableVocabulary()
        let id = try #require(x.orbiters.vocabularyBot?.id)
        x.orbiters.drafts[id] = "收词：Orbie，Orbiter"
        try await x.orbiters.send(id)
        let record = try #require(x.orbiters.vocabularyBot)
        let batch = try #require(record.directCollection)
        let task = try #require(batch.vocabularyTask)
        let message = try #require(try await x.f.interaction.store.message(task.messageID))
        let directory = x.f.paths.orbiterDirectory(task.messageID)
        let input = valid ? task.input : VocabularyOrbiterInput(sourceID: task.input.sourceID, terms: ["Other"])
        try JSONEncoder().encode(input.expectedCollection()).write(to: directory.appendingPathComponent("COLLECTION.json"))
        try "Proposal ready".write(to: directory.appendingPathComponent("RESULT.md"), atomically: true, encoding: .utf8)
        await x.orbiters.refresh()
        #expect(try await x.orbiters.vocabulary.read().entries.isEmpty)
        try await x.f.complete(message)
        await x.orbiters.refresh()
        let updated = try #require(x.orbiters.vocabularyBot)
        #expect(updated.directCollection == nil && (updated.collectionIssue == nil) == valid)
        #expect(try await x.orbiters.vocabulary.read().entries.count == (valid ? 2 : 0))
        var bypass = try x.target(id)
        bypass["messageID"] = .string(UUID().uuidString)
        bypass["text"] = .string("/collect Other")
        #expect(await !x.call("agents.send", bypass).ok && x.f.writes.count == 1)
        try await x.f.cleanup()
    }

    @Test(arguments: [false, true])
    func changedDutiesPreventAutomaticRestartAndResend(scheduled: Bool) async throws {
        let x = try await Fixture()
        var bot = configuration()
        if scheduled {
            bot.schedule.frequency = .daily
        }
        let record = try await x.orbiters.saveBot(bot)
        if scheduled {
            try await x.orbiters.runDueBots(now: #require(record.nextRun))
        } else {
            x.orbiters.drafts[record.id] = "Check today"
            try await x.orbiters.send(record.id)
        }
        let original = try #require(x.orbiters.messages.last)
        let orbie = try #require(x.main.record)
        let saved = try await x.orbiters.store.load()
        var edited = try #require(record.bot)
        edited.instructions = "Check experimental releases instead"
        try await x.orbiters.saveBot(edited)
        try await x.f.complete(original, answer: "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again.")
        let store = await x.f.interaction.store
        let failed = try #require(try await store.message(original.id))
        let changed = try await x.orbiters.store.load()
        #expect(AgentMessageAutoResume.belongsToLatestRoleMessage(failed, orbie: orbie, orbiters: saved))
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(failed, orbie: orbie, orbiters: changed))
        // Force the resume callback as if the edit landed after its first ownership check.
        let resume = await x.makeResume()
        await resume.completed(failed)
        let result = try #require(try await store.message(original.id)?.recovery)
        #expect(result.phase == .failed)
        #expect(try await store.message(result.retryMessageID) == nil)
        #expect(x.f.writes.count == 1 && x.orbiters.contacts.first?.messageIDs == [original.id])
        try await x.f.cleanup()
    }

    @Test(arguments: ["vocabulary", "unchanged", "failed"])
    func authenticationDoesNotSettleABotBeforeItsVerifiedRetry(result: String) async throws {
        let vocabulary = result == "vocabulary"
        let x = try await Fixture()
        if vocabulary {
            try await x.enableVocabulary()
            let id = try #require(x.orbiters.vocabularyBot?.id)
            x.orbiters.drafts[id] = "/collect Orbie, Orbiter"
            try await x.orbiters.send(id)
        } else {
            var bot = configuration()
            bot.schedule.frequency = .daily
            let record = try await x.orbiters.saveBot(bot)
            try await x.orbiters.runDueBots(now: #require(record.nextRun))
        }
        let original = try #require(x.orbiters.messages.last)
        let pendingIssue = x.orbiters.contacts.first?.scheduleIssue
        let store = await x.f.interaction.store
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        x.f.onCompleted = { message in
            if message.id == original.id {
                for await _ in gate.stream { }
            }
        }
        let failure = "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again."
        try await x.f.complete(original, answer: failure)
        let failed = try #require(try await store.message(original.id))
        #expect(await store.checkingRecovery.contains(original.id))
        #expect(try await x.orbiters.consumeBotOutcomes().isEmpty)
        await x.orbiters.refresh()
        if vocabulary {
            #expect(x.orbiters.vocabularyBot?.directCollection != nil)
        } else {
            #expect(x.orbiters.contacts.first?.scheduleNoticePending == true)
            #expect(x.orbiters.contacts.first?.scheduleIssue == pendingIssue)
        }
        let resume = await x.makeResume()
        await resume.completed(failed)
        gate.continuation.finish()
        for _ in 0..<200 {
            if await !store.checkingRecovery.contains(original.id) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let source = try #require(try await store.message(original.id))
        try #require(source.recovery?.phase == .completed)
        let retry = try #require(x.orbiters.messages.last)
        #expect(retry.retryOf == original.id && retry.agentID == original.agentID)
        #expect(try await x.orbiters.consumeBotOutcomes().isEmpty)
        if vocabulary {
            let batch = try #require(x.orbiters.vocabularyBot?.directCollection?.vocabularyTask)
            #expect(batch.messageID == retry.id && batch.input.sourceID == original.id.uuidString)
            let directory = x.f.paths.orbiterDirectory(retry.id)
            try JSONEncoder().encode(batch.input.expectedCollection()).write(to: directory.appendingPathComponent("COLLECTION.json"))
            try "Verified".write(to: directory.appendingPathComponent("RESULT.md"), atomically: true, encoding: .utf8)
            try await x.f.complete(retry)
            #expect(try await x.orbiters.consumeBotOutcomes().isEmpty)
            #expect(try await x.orbiters.vocabulary.read().entries.count == 2)
            #expect(x.orbiters.vocabularyBot?.directCollection == nil)
        } else {
            #expect(retry.prompt.contains("Scheduled check") && retry.prompt.contains("[CtrlX result: unchanged]") && retry.prompt.contains("[CtrlX result: failed]"))
            let answer = result == "unchanged" ? "Same release." : "Missing source."
            try await x.f.complete(retry, answer: "\(answer)\n[CtrlX result: \(result)]")
            let outcome = try #require(try await x.orbiters.consumeBotOutcomes().first)
            #expect(outcome.message?.id == retry.id)
            #expect(outcome.quiet == (result == "unchanged"))
            #expect((outcome.failure != nil) == (result == "failed"))
            #expect(try await x.orbiters.consumeBotOutcomes().isEmpty)
        }
        try await x.f.cleanup()
    }

    @Test(arguments: ["approval", "terminal-draft", "chat-draft"])
    func firstLaunchBlockerKeepsTheOccurrenceDueAcrossRestart(blocker: String) async throws {
        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = .daily
        let record = try await x.orbiters.saveBot(bot)
        let due = try #require(record.nextRun)
        x.f.beforeScan = { [weak f = x.f, weak orbiters = x.orbiters] in
            guard let f, f.observations.count == 2 else { return }
            switch blocker {
            case "approval": f.observations[1].readiness = .awaitingHuman
            case "terminal-draft": f.observations[1].readiness = .draft
            default: orbiters?.drafts[record.id] = "Unsent chat draft"
            }
            f.beforeScan = nil
        }
        await x.orbiters.runDueBots(now: due)
        #expect(x.f.writes.isEmpty && x.orbiters.contacts.first?.nextRun == due)
        #expect(try await x.orbiters.consumeBotOutcomes().isEmpty)
        let restored = await x.f.orbiters()
        await restored.runDueBots(now: due)
        #expect(x.f.writes.isEmpty)
        if blocker == "chat-draft" {
            #expect(restored.drafts[record.id] == "Unsent chat draft")
            restored.drafts[record.id] = ""
        }
        x.f.observations[1].readiness = .ready
        await restored.runDueBots(now: due)
        await restored.runDueBots(now: due)
        #expect(x.f.writes.count == 1 && x.f.launches.count == 2)
        #expect(try #require(restored.contacts.first?.nextRun) > due)
        try await x.f.cleanup()
    }

    @Test
    func cancelledStartupSettlesOnceOnRestartWithoutRedelivery() async throws {
        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = .daily
        let record = try await x.orbiters.saveBot(bot)
        let due = try #require(record.nextRun)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        x.f.beforeScan = { [weak f = x.f] in
            guard let f, f.observations.count == 2 else { return }
            f.beforeScan = nil
            for await _ in gate.stream { }
        }
        let task = Task { await x.orbiters.runDueBots(now: due) }
        for _ in 0..<200 where x.f.beforeScan != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(x.f.beforeScan == nil && x.orbiters.contacts.first?.scheduledMessageID != nil)
        #expect(try await x.orbiters.consumeBotOutcomes().isEmpty)
        task.cancel()
        gate.continuation.finish()
        await task.value
        try await x.f.restartInteraction()
        let restored = await x.f.orbiters()
        let outcomes = try await restored.consumeBotOutcomes()
        #expect(outcomes.count == 1 && outcomes.first?.failure != nil)
        #expect(outcomes.first?.target.conversationID == record.id && outcomes.first?.quiet == false)
        let reopened = await x.f.orbiters()
        await reopened.runDueBots(now: due)
        #expect(try await reopened.consumeBotOutcomes().isEmpty)
        #expect(reopened.contacts.first?.scheduleNoticePending == false)
        #expect(x.f.writes.isEmpty && x.f.launches.count == 2)
        try await x.f.cleanup()
    }

    @Test(arguments: [false, true])
    func startupFailureNotifiesOnceWithoutAMessage(lostReply: Bool) async throws {
        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = .daily
        let record = try await x.orbiters.saveBot(bot)
        let due = try #require(record.nextRun)
        x.f.rejectLaunch = !lostReply
        x.f.lostCreateReply = lostReply
        await x.orbiters.runDueBots(now: due)
        let restored = await x.f.orbiters()
        let outcomes = try await restored.consumeBotOutcomes()
        #expect(outcomes.count == 1)
        let outcome = try #require(outcomes.first)
        #expect(outcome.failure == (lostReply ? "Lost creation reply" : "Engine unavailable"))
        #expect(!outcome.quiet && outcome.message == nil && outcome.target.hostID == x.f.hostID)
        #expect(outcome.target.conversationID == record.id)
        let reopened = await x.f.orbiters()
        await reopened.runDueBots(now: due)
        #expect(try await reopened.consumeBotOutcomes().isEmpty)
        #expect(x.f.writes.isEmpty && x.f.launches.count == (lostReply ? 2 : 1))
        try await x.f.cleanup()
    }

    @Test
    func vocabularyNeedsOneExplicitEnableAndKeepsSeparateReceipts() async throws {
        let x = try await Fixture()
        func params() throws -> [String: JSONValue] {
            let source = UUID()
            return try ["requestID": .string(source.uuidString), "messageID": .string(UUID().uuidString), "pluginID": .string("codex"), "input": OrbieAPIParameters.encode(VocabularyOrbiterInput(sourceID: source.uuidString, terms: ["Orbie"]))]
        }
        let first = try params()
        #expect(await !x.call("vocabulary.collect", first).ok)
        #expect(x.f.launches.count == 1)
        try await x.enableVocabulary()
        try await x.enableVocabulary()
        var receipts: [UUID] = []
        for request in try [first, params()] {
            let response = await x.call("vocabulary.collect", request)
            #expect(response.ok)
            let id = try #require(UUID(uuidString: request["messageID"]?.stringValue ?? ""))
            receipts.append(id)
            let message = try #require(try await x.f.interaction.store.message(id))
            try await x.f.complete(message)
        }
        let directory = try x.orbiters.directory(offset: 0, engine: "codex", providerID: nil)
        #expect(directory.bots.count == 1 && directory.history.isEmpty)
        #expect(x.orbiters.vocabularyBot?.messageIDs == receipts)
        try await x.f.cleanup()
    }
}
