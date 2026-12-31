import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows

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
        _ = try await restored.consumeBotOutcomes()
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

    @Test
    func resultMarkerParsingToleratesFormattingAndRejectsProseOrEmptyBody() async throws {
        let positive: [(String, AgentMessage.BotResult, String)] = [
            ("v3.1\n[CtrlX result: changed]", .changed, "v3.1\n"),
            ("Same release.\r\n[ctrlx  result :  UNCHANGED ]  \n", .unchanged, "Same release.\r\n"),
            ("Updated.\n**[CtrlX result: changed]**", .changed, "Updated.\n"),
            ("No change.\n- `[CtrlX result: unchanged]`。", .unchanged, "No change.\n"),
            ("Source timeout.\n> _[CtrlX result: failed]_!", .failed, "Source timeout.\n"),
            ("Summary\n\n```text\n[CtrlX result: changed]\n```\n", .changed, "Summary\n\n"),
            ("No diff\n```\n[CtrlX result: unchanged]\n```", .unchanged, "No diff\n"),
        ]
        for (raw, expectedResult, expectedStripped) in positive {
            let match = try #require(OrbiterResultMarker.parse(raw), "Expected match for: \(raw)")
            #expect(match.result == expectedResult)
            #expect(match.stripped == expectedStripped)
            #expect(OrbieAgentCatalog.displayAnswer(raw) == expectedStripped)
        }

        let negative = [
            "[CtrlX result: changed]",
            "\n```\n[CtrlX result: changed]\n```",
            "Failed because output was missing [CtrlX result: changed].",
            "Summary\n[CtrlX result: changed] or [CtrlX result: unchanged]",
            "Line 1\n[CtrlX result: changed]\nMore details",
            "Summary\n```\nfoo\n[CtrlX result: changed]\n```",
            "Summary\n[CtrlX result: pending]",
            "Summary\n[CtrlX result: changed] (note)",
        ]
        for raw in negative {
            #expect(OrbiterResultMarker.parse(raw) == nil, "Expected nil for: \(raw)")
            #expect(OrbieAgentCatalog.displayAnswer(raw) == raw)
        }

        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = .daily
        let record = try await x.orbiters.saveBot(bot)
        try await x.orbiters.runDueBots(now: #require(record.nextRun))
        let first = try #require(x.orbiters.messages.last)
        try await x.f.complete(first, answer: "Release 4.0\n```text\n**[CtrlX result: changed]**\n```")
        await x.orbiters.refresh()
        #expect(x.orbiters.contacts.first?.baseline == "Release 4.0")
        #expect(x.orbiters.contacts.first?.baselineMessageID == first.id)
        #expect(x.orbiters.contacts.first?.scheduleIssue == nil)

        // Prose mentioning a marker must NOT overwrite the valid baseline.
        let nextDue = try #require(x.orbiters.contacts.first?.nextRun)
        _ = try await x.orbiters.consumeBotOutcomes()
        await x.orbiters.runDueBots(now: nextDue)
        let second = try #require(x.orbiters.messages.last)
        try await x.f.complete(second, answer: "Could not verify because missing [CtrlX result: changed].")
        await x.orbiters.refresh()
        #expect(x.orbiters.contacts.first?.baseline == "Release 4.0")
        #expect(x.orbiters.contacts.first?.baselineMessageID == first.id)
        #expect(x.orbiters.contacts.first?.scheduleIssue != nil)
        try await x.f.cleanup()
    }

    @Test
    func clearBotBaselineRequiresIdleAndRevisionAndDoesNotResurrectOnRefresh() async throws {
        let x = try await Fixture()
        let record = try await x.orbiters.saveBot(configuration())
        x.orbiters.drafts[record.id] = "Check v1"
        try await x.orbiters.send(record.id)
        let first = try #require(x.orbiters.messages.last)
        try await x.f.complete(first, answer: "Good baseline v1\n[CtrlX result: changed]")
        await x.orbiters.refresh()
        #expect(x.orbiters.contacts.first?.baseline == "Good baseline v1")
        #expect(x.orbiters.contacts.first?.baselineMessageID == first.id)

        // Pending message blocks clearing baseline.
        x.orbiters.drafts[record.id] = "Follow-up question"
        try await x.orbiters.send(record.id)
        let second = try #require(x.orbiters.messages.last)
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.clearBotBaseline(record.id, revision: 1, expectedBaselineMessageID: first.id)
        }
        try await x.f.complete(second, answer: "Good baseline v2\n[CtrlX result: changed]")
        await x.orbiters.refresh()
        #expect(x.orbiters.contacts.first?.baseline == "Good baseline v2")
        #expect(x.orbiters.contacts.first?.baselineMessageID == second.id)

        // Stale baselineMessageID (same revision = 1, older baseline first.id) must NOT clear newer baseline second.id.
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.clearBotBaseline(record.id, revision: 1, expectedBaselineMessageID: first.id)
        }
        #expect(x.orbiters.contacts.first?.baseline == "Good baseline v2")

        // Stale revision fails.
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.clearBotBaseline(record.id, revision: 99, expectedBaselineMessageID: second.id)
        }

        // Live instance waiting for approval or busy blocks clearing baseline.
        for blockingReadiness in [AgentWorkflowReadiness.awaitingHuman, .busy] {
            x.f.observations[1].readiness = blockingReadiness
            await #expect(throws: AgentWorkflowError.self) {
                try await x.orbiters.clearBotBaseline(record.id, revision: 1, expectedBaselineMessageID: second.id)
            }
            #expect(x.orbiters.contacts.first?.baseline == "Good baseline v2")
            #expect(x.orbiters.contacts.first?.bot?.revision == 1)
        }
        x.f.observations[1].readiness = .ready

        // Clearing succeeds, bumps revision, keeps chat messages, and is idempotent on retry.
        let cleared = try await x.orbiters.clearBotBaseline(record.id, revision: 1, expectedBaselineMessageID: second.id)
        #expect(cleared.baseline == nil && cleared.bot?.revision == 2 && cleared.messageIDs == [first.id, second.id])
        let retried = try await x.orbiters.clearBotBaseline(record.id, revision: 1, expectedBaselineMessageID: second.id)
        #expect(retried.baseline == nil && retried.bot?.revision == 2)

        // Refresh and reload must NOT resurrect earlier baselines.
        await x.orbiters.refresh()
        #expect(x.orbiters.contacts.first?.baseline == nil)
        let restored = await x.f.orbiters()
        await restored.refresh()
        #expect(restored.contacts.first?.baseline == nil)

        // Subsequent send omits the cleared baseline, and a newer changed reply establishes a fresh baseline.
        restored.drafts[record.id] = "Check v3"
        try await restored.send(record.id)
        let third = try #require(restored.messages.last)
        #expect(!third.prompt.contains("Good baseline v2") && !third.prompt.contains("Previous comparison data"))
        try await x.f.complete(third, answer: "Fresh baseline v3\n**[CtrlX result: changed]**")
        await restored.refresh()
        #expect(restored.contacts.first?.baseline == "Fresh baseline v3")
        #expect(restored.contacts.first?.baselineMessageID == third.id)
        try await x.f.cleanup()
    }

    @Test(arguments: [OrbiterBot.Frequency.manual, .daily])
    func runBotNowUsesScheduledCheckPreservesNextRunAndEnforcesGuards(frequency: OrbiterBot.Frequency) async throws {
        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = frequency
        bot.schedule.changesOnly = true
        let record = try await x.orbiters.saveBot(bot)
        let originalNextRun = record.nextRun

        // Stale revision is rejected.
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(record.id, revision: 99, messageID: UUID())
        }
        #expect(x.f.writes.isEmpty)

        // Local draft, attachment, or unconfirmed attempt blocks Run Now.
        var hasAttachments = false
        var hasUnconfirmed = false
        x.orbiters.localDraftAccess = .init(
            text: { [weak orbiters = x.orbiters] id in orbiters?.drafts[id] ?? "" },
            hasAttachments: { _ in hasAttachments },
            hasUnconfirmedAttempt: { _ in hasUnconfirmed },
            initializeInitial: { _, _, _ in },
            migrateKey: { _, _ in },
            consumeInitial: { _, _ in }
        )
        x.orbiters.drafts[record.id] = "Unsent draft"
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(record.id, revision: 1, messageID: UUID())
        }
        x.orbiters.drafts[record.id] = ""
        hasAttachments = true
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(record.id, revision: 1, messageID: UUID())
        }
        hasAttachments = false
        hasUnconfirmed = true
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(record.id, revision: 1, messageID: UUID())
        }
        hasUnconfirmed = false
        #expect(x.f.writes.isEmpty)

        // Happy path: runs with scheduled check format, preserves nextRun, clears pending issue once delivered.
        let runID = UUID()
        let accepted = try await x.orbiters.runBotNow(record.id, revision: 1, messageID: runID)
        #expect(accepted == runID && x.f.writes.count == 1)
        let sent = try #require(x.orbiters.messages.last)
        #expect(sent.id == runID)
        #expect(sent.prompt.contains("Scheduled check") && sent.prompt.contains("[CtrlX result: changed]"))
        #expect(x.orbiters.contacts.first?.nextRun == originalNextRun)
        #expect(x.orbiters.contacts.first?.scheduleIssue == nil)

        // Idempotent retry with same messageID succeeds without a second write; a distinct run while busy fails.
        #expect(try await x.orbiters.runBotNow(record.id, revision: 1, messageID: runID) == runID)
        #expect(x.f.writes.count == 1)
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(record.id, revision: 1, messageID: UUID())
        }

        // Manual run outcomes are never quiet-suppressed even when changesOnly == true.
        try await x.f.complete(sent, answer: "No diffs.\n- `[CtrlX result: unchanged]`")
        let outcome = try #require(try await x.orbiters.consumeBotOutcomes().first)
        #expect(outcome.message?.id == runID && !outcome.quiet && outcome.failure == nil)
        #expect(x.orbiters.contacts.first?.nextRun == originalNextRun)
        #expect(x.orbiters.contacts.first?.scheduledManualTrigger == nil)

        // Pre-reservation failure rolls back the manual claim cleanly.
        x.f.observations[1].readiness = .busy
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(record.id, revision: 1, messageID: UUID())
        }
        #expect(x.orbiters.contacts.first?.scheduleNoticePending == false)
        #expect(x.orbiters.contacts.first?.scheduledManualTrigger == nil)
        x.f.observations[1].readiness = .ready

        // Disabled custom bots and vocabulary bots cannot use Run Now.
        try await x.orbiters.changeBotState(record.id, revision: 1, state: .disabled)
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(record.id, revision: 2, messageID: UUID())
        }
        try await x.enableVocabulary()
        let vocabulary = try #require(x.orbiters.vocabularyBot)
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(vocabulary.id, revision: vocabulary.bot?.revision ?? 1, messageID: UUID())
        }
        try await x.f.cleanup()
    }

    @Test
    func runBotNowRollsBackUnpersistedValidationFailureAndCancellation() async throws {
        let x = try await Fixture()
        let record = try await x.orbiters.saveBot(configuration())
        // First run succeeds so the Bot has a live instance.
        let baselineID = UUID()
        _ = try await x.orbiters.runBotNow(record.id, revision: 1, messageID: baselineID)
        let baselineMessage = try #require(x.orbiters.messages.last)
        try await x.f.complete(baselineMessage, answer: "Baseline v1\n[CtrlX result: changed]")
        _ = try await x.orbiters.consumeBotOutcomes()

        // Force AgentInputWriter.validate to fail AFTER OrbiterService.send appends messageID to record.messageIDs.
        let originalCapabilities = x.f.observations[1].capabilities
        x.f.observations[1].capabilities = .init(maximumInputBytes: 10)
        let failedID = UUID()
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(record.id, revision: 1, messageID: failedID)
        }
        let afterFailure = try #require(x.orbiters.record(forChatID: record.id))
        #expect(afterFailure.scheduleNoticePending == false)
        #expect(afterFailure.scheduledMessageID == nil)
        #expect(afterFailure.scheduledManualTrigger == nil)
        #expect(!afterFailure.messageIDs.contains(failedID))
        #expect(try await x.f.interaction.store.message(failedID) == nil)

        // Restore valid limit and verify the Bot is not stuck: clearBotBaseline, runBotNow, and disable all work.
        x.f.observations[1].capabilities = originalCapabilities
        let cleared = try await x.orbiters.clearBotBaseline(record.id, revision: 1, expectedBaselineMessageID: baselineID)
        #expect(cleared.baseline == nil && cleared.bot?.revision == 2)

        // Cancellation before message persistence also rolls back cleanly.
        let secondRecord = try await x.orbiters.saveBot(configuration())
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        x.f.beforeScan = { [weak f = x.f] in
            guard let f, f.observations.count == 3 else { return }
            f.beforeScan = nil
            for await _ in gate.stream { }
        }
        let cancelledID = UUID()
        let task = Task {
            try await x.orbiters.runBotNow(secondRecord.id, revision: 1, messageID: cancelledID)
        }
        for _ in 0..<200 where x.f.beforeScan != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        gate.continuation.finish()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        let afterCancel = try #require(x.orbiters.record(forChatID: secondRecord.id))
        #expect(afterCancel.scheduleNoticePending == false)
        #expect(afterCancel.scheduledMessageID == nil)
        #expect(afterCancel.scheduledManualTrigger == nil)
        #expect(!afterCancel.messageIDs.contains(cancelledID))
        try await x.orbiters.changeBotState(secondRecord.id, revision: 1, state: .disabled)
        #expect(x.orbiters.record(forChatID: secondRecord.id)?.bot?.effectiveState == .disabled)
        try await x.f.cleanup()
    }

    @Test
    func crlfAndControlCharsInBaselineAreSanitizedForSubsequentSends() async throws {
        let x = try await Fixture()
        let record = try await x.orbiters.saveBot(configuration())
        x.orbiters.drafts[record.id] = "Check CRLF"
        try await x.orbiters.send(record.id)
        let first = try #require(x.orbiters.messages.last)
        try await x.f.complete(first, answer: "Line 1\r\nLine 2\u{001B}\r\n[CtrlX result: changed]")
        await x.orbiters.refresh()
        let updated = try #require(x.orbiters.record(forChatID: record.id))
        #expect(updated.baseline == "Line 1\nLine 2")

        // Next send and Run Now must succeed through AgentInputWriter.validate.
        x.orbiters.drafts[record.id] = "Compare again"
        try await x.orbiters.send(record.id)
        let second = try #require(x.orbiters.messages.last)
        #expect(second.prompt.contains("Line 1\nLine 2") && !second.prompt.contains("\r"))
        try await x.f.complete(second, answer: "Still good")
        await x.orbiters.refresh()

        let manualID = UUID()
        _ = try await x.orbiters.runBotNow(record.id, revision: 1, messageID: manualID)
        let third = try #require(x.orbiters.messages.last)
        #expect(third.id == manualID && third.prompt.contains("Line 1\nLine 2") && !third.prompt.contains("\r"))

        // Even a pre-existing legacy baseline with \r\n is sanitized before prompt injection.
        var legacy = updated
        legacy.baseline = "Legacy\r\nData\u{0007}"
        let injected = legacy.contextForBot(scheduled: false)
        #expect(injected.contains("Legacy\nData") && !injected.contains("\r") && !injected.contains("\u{0007}"))
        try await x.f.cleanup()
    }

    @Test
    func scheduledRunWaitsForUnsettledManualRunOutcome() async throws {
        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = .daily
        bot.schedule.changesOnly = true
        let record = try await x.orbiters.saveBot(bot)
        let due = try #require(record.nextRun)

        let manualID = UUID()
        _ = try await x.orbiters.runBotNow(record.id, revision: 1, messageID: manualID)
        let manual = try #require(x.orbiters.messages.last)
        try await x.f.complete(manual, answer: "No changes.\n[CtrlX result: unchanged]")

        // Before consumeBotOutcomes drains the manual result, runDueBots must NOT overwrite it.
        await x.orbiters.runDueBots(now: due)
        #expect(x.f.writes.count == 1)
        #expect(x.orbiters.contacts.first?.scheduledMessageID == manualID)
        #expect(x.orbiters.contacts.first?.scheduledManualTrigger == true)

        let outcomes = try await x.orbiters.consumeBotOutcomes()
        #expect(outcomes.count == 1 && outcomes.first?.message?.id == manualID && outcomes.first?.quiet == false)

        // Once consumed, the due scheduled run proceeds normally.
        await x.orbiters.runDueBots(now: due)
        #expect(x.f.writes.count == 2)
        try await x.f.cleanup()
    }

    @Test
    func nativeSegmentedReplyStripsTrailingResultMarkerAndUpdatesSegmentStarts() async throws {
        let x = try await Fixture()
        let instance = try #require(x.main.instance)
        var saved = AgentMessage(instance: instance, text: "Check")
        saved.status = .succeeded

        // Two segments: prose + standalone trailing marker segment.
        var answer = AgentChatHistory.Answer()
        answer.append("Release 4.0 adds new APIs.")
        answer.append("[CtrlX result: changed]")
        let row = RichChatMessage(id: saved.id, text: "Check", answer: answer.text, answerSegmentStarts: answer.segmentStarts)
        let decorated = AgentMessagePresentation.decorate(row, saved: saved, agentTitles: [:], offersGiveToOrbie: false)
        #expect(decorated.answer == "Release 4.0 adds new APIs.")
        #expect(decorated.answerSegmentStarts == nil)

        // Two segments: prose + standalone trailing fenced marker segment.
        var fenced = AgentChatHistory.Answer()
        fenced.append("No differences found.")
        fenced.append("```text\n[CtrlX result: unchanged]\n```")
        let fencedRow = RichChatMessage(id: saved.id, text: "Check", answer: fenced.text, answerSegmentStarts: fenced.segmentStarts)
        let fencedDecorated = AgentMessagePresentation.decorate(fencedRow, saved: saved, agentTitles: [:], offersGiveToOrbie: false)
        #expect(fencedDecorated.answer == "No differences found.")
        #expect(fencedDecorated.answerSegmentStarts == nil)

        // Two segments with emoji and body+marker in second segment keep accurate UTF-16 offset.
        var multi = AgentChatHistory.Answer()
        multi.append("🚀 Intro")
        multi.append("Details\n[CtrlX result: changed]")
        let multiRow = RichChatMessage(id: saved.id, text: "Check", answer: multi.text, answerSegmentStarts: multi.segmentStarts)
        let multiDecorated = AgentMessagePresentation.decorate(multiRow, saved: saved, agentTitles: [:], offersGiveToOrbie: false)
        #expect(multiDecorated.answer == "🚀 Intro\n\nDetails\n")
        #expect(multiDecorated.answerSegmentStarts == ["🚀 Intro\n\n".utf16.count])

        // Marker-only with empty earlier segment is NOT stripped; mid-body marker is NOT stripped.
        var mid = AgentChatHistory.Answer()
        mid.append("Part 1\n[CtrlX result: changed]")
        mid.append("Part 2")
        let midResult = OrbieAgentCatalog.displayAnswer(mid.text, segmentStarts: mid.segmentStarts)
        #expect(midResult.text == mid.text && midResult.segmentStarts == mid.segmentStarts)
        #expect(OrbieAgentCatalog.displayAnswer("[CtrlX result: changed]", segmentStarts: nil).text == "[CtrlX result: changed]")

        // Conflicting markers in the final segment must preserve the entire failure explanation (plain and fenced).
        let conflictingFinals = [
            "Source unavailable. Read details in the log.\n[CtrlX result: failed]\n**[CtrlX result: changed]**",
            "Source unavailable. Read details in the log.\n[CtrlX result: failed]\n```text\n[CtrlX result: changed]\n```",
            "```\n```\n[CtrlX result: changed]",
        ]
        for finalSegment in conflictingFinals {
            var conflicting = AgentChatHistory.Answer()
            conflicting.append("Checking release feed…")
            conflicting.append(finalSegment)
            let conflictRow = RichChatMessage(id: saved.id, text: "Check", answer: conflicting.text, answerSegmentStarts: conflicting.segmentStarts)
            let conflictDecorated = AgentMessagePresentation.decorate(conflictRow, saved: saved, agentTitles: [:], offersGiveToOrbie: false)
            #expect(conflictDecorated.answer == conflicting.text)
            #expect(conflictDecorated.answerSegmentStarts == conflicting.segmentStarts)
        }
        try await x.f.cleanup()
    }

    @Test
    func runBotNowRejectsCrossBotMessageIDWithoutCrossContaminatingOutcomes() async throws {
        let x = try await Fixture()
        var botA = configuration()
        botA.name = "Watcher A"
        botA.schedule.frequency = .daily
        var botB = configuration()
        botB.name = "Watcher B"
        botB.schedule.frequency = .daily
        let recordA = try await x.orbiters.saveBot(botA)
        let recordB = try await x.orbiters.saveBot(botB)
        let dueB = try #require(recordB.nextRun)

        let idA = UUID()
        _ = try await x.orbiters.runBotNow(recordA.id, revision: 1, messageID: idA)
        let messageA = try #require(x.orbiters.messages.last)
        try await x.f.complete(messageA, answer: "Bot A changed.\n[CtrlX result: changed]")
        let outcomesA = try await x.orbiters.consumeBotOutcomes()
        #expect(outcomesA.count == 1 && outcomesA.first?.message?.id == idA)

        // Bot B reusing Bot A's completed messageID must fail BEFORE claiming any schedule state on B.
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(recordB.id, revision: 1, messageID: idA)
        }
        let afterCompletedReuse = try #require(x.orbiters.record(forChatID: recordB.id))
        #expect(afterCompletedReuse.scheduledMessageID == nil)
        #expect(afterCompletedReuse.scheduleNoticePending != true)
        #expect(afterCompletedReuse.scheduledManualTrigger == nil)
        #expect(afterCompletedReuse.messageIDs.isEmpty)
        #expect(try await x.orbiters.consumeBotOutcomes().isEmpty)

        // Bot B reusing an in-flight messageID of Bot A is also rejected, while Bot A's own retry remains idempotent.
        let idA2 = UUID()
        _ = try await x.orbiters.runBotNow(recordA.id, revision: 1, messageID: idA2)
        #expect(try await x.orbiters.runBotNow(recordA.id, revision: 1, messageID: idA2) == idA2)
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(recordB.id, revision: 1, messageID: idA2)
        }
        let afterInFlightReuse = try #require(x.orbiters.record(forChatID: recordB.id))
        #expect(afterInFlightReuse.scheduledMessageID == nil && afterInFlightReuse.scheduleNoticePending != true)

        // Restarting still produces no outcome for Bot B, and Bot B can run both manually and on schedule.
        let restored = await x.f.orbiters()
        #expect(try await restored.consumeBotOutcomes().isEmpty)
        let freshB = UUID()
        #expect(try await restored.runBotNow(recordB.id, revision: 1, messageID: freshB) == freshB)
        let messageB = try #require(try await x.f.interaction.store.message(freshB))
        try await x.f.complete(messageB, answer: "Bot B ok.\n[CtrlX result: unchanged]")
        let outcomesB = try await restored.consumeBotOutcomes()
        #expect(outcomesB.count == 1 && outcomesB.first?.message?.id == freshB && outcomesB.first?.target.conversationID == recordB.id)
        await restored.runDueBots(now: dueB)
        #expect(restored.record(forChatID: recordB.id)?.messageIDs.count == 2)
        try await x.f.cleanup()
    }

    @Test
    func editingScheduleAfterUnconsumedLaunchFailureSettlesAndUnblocksFutureRuns() async throws {
        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = .daily
        bot.schedule.hour = 9
        let record = try await x.orbiters.saveBot(bot)
        let due = try #require(record.nextRun)

        // Trigger a launch failure without consuming its outcome notification.
        x.f.rejectLaunch = true
        await x.orbiters.runDueBots(now: due)
        let failed = try #require(x.orbiters.record(forChatID: record.id))
        #expect(failed.scheduledMessageID == nil && failed.scheduleNoticePending == true && failed.scheduleIssue != nil)

        // Changing the schedule settles the unconsumed launch failure rather than deadlocking scheduleNoticePending.
        var edited = try #require(failed.bot)
        edited.schedule.hour = 10
        let saved = try await x.orbiters.saveBot(edited)
        #expect(saved.scheduleNoticePending == false && saved.scheduleIssue == nil && saved.nextRun != nil)

        // Reload from disk and verify Run Now and scheduled runs both work again.
        let restored = await x.f.orbiters()
        #expect(try await restored.consumeBotOutcomes().isEmpty)
        x.f.rejectLaunch = false
        let manualID = UUID()
        #expect(try await restored.runBotNow(record.id, revision: saved.bot?.revision ?? 2, messageID: manualID) == manualID)

        // Control: editing the schedule while a real message is still pending settlement preserves scheduleNoticePending.
        var editedWhileRunning = try #require(restored.record(forChatID: record.id)?.bot)
        editedWhileRunning.schedule.hour = 11
        let whileRunning = try await restored.saveBot(editedWhileRunning)
        #expect(whileRunning.scheduleNoticePending == true && whileRunning.scheduledMessageID == manualID)

        let manual = try #require(try await x.f.interaction.store.message(manualID))
        try await x.f.complete(manual, answer: "Done.\n[CtrlX result: unchanged]")
        let outcomes = try await restored.consumeBotOutcomes()
        #expect(outcomes.count == 1 && outcomes.first?.message?.id == manualID)

        let nextDue = try #require(restored.record(forChatID: record.id)?.nextRun)
        await restored.runDueBots(now: nextDue)
        #expect(x.f.writes.count == 2)
        try await x.f.cleanup()
    }

    @Test
    func emptyBodyAfterStrippingInternalReferencesOrControlsDoesNotOverwriteBaseline() async throws {
        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = .daily
        bot.schedule.changesOnly = true
        let record = try await x.orbiters.saveBot(bot)
        let due = try #require(record.nextRun)

        await x.orbiters.runDueBots(now: due)
        let first = try #require(x.orbiters.messages.last)
        try await x.f.complete(first, answer: "Valid baseline v1\n[CtrlX result: changed]")
        _ = try await x.orbiters.consumeBotOutcomes()
        #expect(x.orbiters.record(forChatID: record.id)?.baseline == "Valid baseline v1")
        #expect(x.orbiters.record(forChatID: record.id)?.baselineMessageID == first.id)

        let emptyOrAmbiguous = [
            "[CtrlX Agent: \(record.id)]\n**[CtrlX result: changed]**",
            "[CtrlX Workflow: \(UUID().uuidString)]\n```text\n[CtrlX result: changed]\n```",
            "\u{001B}\u{0007}\n[CtrlX result: changed]",
            OrbiterSuggestion.format + "\n[CtrlX result: changed]",
            "[CtrlX result: failed]\n**[CtrlX result: changed]**",
            "[CtrlX result: failed]\n[CtrlX result: unchanged]",
            "```text\n[CtrlX result: failed]\n```\n[CtrlX result: changed]",
            "```\n```\n[CtrlX result: changed]",
            "Summary\n[CtrlX result: failed]\n[CtrlX result: changed]",
        ]
        for raw in emptyOrAmbiguous {
            #expect(OrbiterResultMarker.parse(raw) == nil, "Expected nil for: \(raw)")
            let nextDue = try #require(x.orbiters.record(forChatID: record.id)?.nextRun)
            await x.orbiters.runDueBots(now: nextDue)
            let sent = try #require(x.orbiters.messages.last)
            try await x.f.complete(sent, answer: raw)
            let outcomes = try await x.orbiters.consumeBotOutcomes()
            #expect(outcomes.count == 1 && outcomes.first?.failure != nil && outcomes.first?.quiet == false)
            let current = try #require(x.orbiters.record(forChatID: record.id))
            #expect(current.baseline == "Valid baseline v1" && current.baselineMessageID == first.id)
        }

        // Segmented reply with stacked standalone markers is not stripped.
        var stacked = AgentChatHistory.Answer()
        stacked.append("[CtrlX result: failed]")
        stacked.append("[CtrlX result: changed]")
        let stackedDisplay = OrbieAgentCatalog.displayAnswer(stacked.text, segmentStarts: stacked.segmentStarts)
        #expect(stackedDisplay.text == stacked.text && stackedDisplay.segmentStarts == stacked.segmentStarts)

        // Control: prose mentioning a marker followed by a valid trailing failed marker parses as .failed.
        let proseMention = try #require(OrbiterResultMarker.parse("Failed because missing [CtrlX result: changed].\n[CtrlX result: failed]"))
        #expect(proseMention.result == .failed)

        // Control: substantive prose accompanied by an internal reference or code fence still strips cleanly and updates baseline.
        let finalDue = try #require(x.orbiters.record(forChatID: record.id)?.nextRun)
        await x.orbiters.runDueBots(now: finalDue)
        let good = try #require(x.orbiters.messages.last)
        try await x.f.complete(good, answer: "Release 6.0 shipped [CtrlX Agent: \(record.id)]\n```json\n{\"v\": 6}\n```\n[CtrlX result: changed]")
        let goodOutcomes = try await x.orbiters.consumeBotOutcomes()
        #expect(goodOutcomes.count == 1 && goodOutcomes.first?.failure == nil)
        let finalRecord = try #require(x.orbiters.record(forChatID: record.id))
        #expect(finalRecord.baseline == "Release 6.0 shipped \n```json\n{\"v\": 6}\n```" && finalRecord.baselineMessageID == good.id)
        try await x.f.cleanup()
    }

    @Test
    func runBotNowIdempotencyUsesPersistedTriggerAndOriginalRevision() async throws {
        let x = try await Fixture()
        var bot = configuration()
        bot.schedule.frequency = .daily
        let record = try await x.orbiters.saveBot(bot)
        let due = try #require(record.nextRun)

        // 1. Ordinary chat message with text identical to bot.instructions must NOT pass Run Now idempotency.
        x.orbiters.drafts[record.id] = bot.instructions
        try await x.orbiters.send(record.id)
        let chatMessage = try #require(x.orbiters.messages.last)
        #expect(chatMessage.botTrigger == nil)
        try await x.f.complete(chatMessage, answer: "Interactive reply")
        await x.orbiters.refresh()
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(record.id, revision: 1, messageID: chatMessage.id)
        }

        // 2. Scheduled timer message must NOT pass Run Now idempotency.
        await x.orbiters.runDueBots(now: due)
        let scheduledMessage = try #require(x.orbiters.messages.last)
        #expect(scheduledMessage.botTrigger == .scheduled)
        try await x.f.complete(scheduledMessage, answer: "Scheduled reply\n[CtrlX result: unchanged]")
        _ = try await x.orbiters.consumeBotOutcomes()
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.runBotNow(record.id, revision: 1, messageID: scheduledMessage.id)
        }

        // 3. Accepted Run Now persists .manualRun + original revision, and remains idempotent after duties change and restart.
        let runID = UUID()
        #expect(try await x.orbiters.runBotNow(record.id, revision: 1, messageID: runID) == runID)
        let manualMessage = try #require(try await x.f.interaction.store.message(runID))
        #expect(manualMessage.botTrigger == .manualRun && manualMessage.botRevision == 1)
        try await x.f.complete(manualMessage, answer: "Manual reply\n[CtrlX result: unchanged]")
        _ = try await x.orbiters.consumeBotOutcomes()

        var edited = try #require(x.orbiters.record(forChatID: record.id)?.bot)
        edited.instructions = "Check security advisories instead"
        let updated = try await x.orbiters.saveBot(edited)
        #expect(updated.bot?.revision == 2)

        let writesBeforeRetry = x.f.writes.count
        let restored = await x.f.orbiters()
        #expect(try await restored.runBotNow(record.id, revision: 1, messageID: runID) == runID)
        #expect(x.f.writes.count == writesBeforeRetry)

        // Mismatched revision for the same Run Now ID is rejected.
        await #expect(throws: AgentWorkflowError.self) {
            try await restored.runBotNow(record.id, revision: 2, messageID: runID)
        }

        // Legacy AgentMessage JSON without botTrigger decodes cleanly with botTrigger == nil.
        let encoded = try JSONEncoder().encode(chatMessage)
        let decoded = try JSONDecoder().decode(AgentMessage.self, from: encoded)
        #expect(decoded.botTrigger == nil)
        try await x.f.cleanup()
    }
}
