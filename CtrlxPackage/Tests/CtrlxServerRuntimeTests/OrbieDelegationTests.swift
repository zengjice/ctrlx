import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows

@MainActor
struct OrbieDelegationTests {
    typealias Fixture = OrbieManagementTests.Fixture

    private func transcript(_ x: Fixture, turns: [UUID]) throws -> String {
        let file = x.f.root.appendingPathComponent("orbie.jsonl")
        let lines = try turns.map { try JSONEncoder().encode(["id": $0.uuidString]) + Data([10]) }
        try lines.reduce(Data(), +).write(to: file)
        return file.path
    }

    private func start(_ x: Fixture) async throws -> UUID {
        let id = UUID()
        try await x.main.send(text: "Delegate and report", id: id)
        let path = try transcript(x, turns: [id])
        try await x.f.interaction.store.update(id) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: id.uuidString, transcriptPath: path, text: $0.prompt)
        }
        return id
    }

    private func finish(_ x: Fixture, _ id: UUID) async throws {
        try await x.f.interaction.store.update(id) {
            $0.status = .succeeded
            $0.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: id.uuidString, transcriptPath: $0.nativeEvent?.transcriptPath ?? "original", text: "Sent")
            $0.answer = "Sent"
            $0.completedAt = Date()
        }
    }

    private func request(_ x: Fixture, _ parent: UUID, title: String = "Expert", text: String = "Check audio") -> [String: JSONValue] {
        [
            "parentMessageID": .string(parent.uuidString),
            "requestID": .string(UUID().uuidString),
            "title": .string(title),
            "pluginID": .string("codex"),
            "text": .string(text),
            "directory": .string(x.f.root.path),
            "notify": .bool(true),
        ]
    }

    private func delegate(_ x: Fixture, _ p: [String: JSONValue]) async throws -> AgentMessage {
        let response = await x.call("agents.delegate", p)
        try #require(response.ok, "\(response.error?.message ?? "")")
        let id = try #require(UUID(uuidString: response.result?["messageID"]?.stringValue ?? ""))
        return try #require(try await x.f.interaction.store.message(id))
    }

    private func projectRequest(_ x: Fixture, _ parent: UUID) async throws -> [String: JSONValue] {
        _ = try x.f.create(UUID(), pluginID: "codex", title: "Notes", directory: x.f.root.path)
        let candidate = try await x.discover("Notes")
        #expect(candidate["associated"] == .bool(false))
        var p = request(x, parent)
        p["title"] = nil
        p["pluginID"] = nil
        for key in ["id", "runtimeID", "conversationID"] {
            p[key] = candidate[key]
        }
        p["directory"] = candidate["project"]
        return p
    }

    @Test
    func tenNewTasksNeverRegisterContactsAndOneSavedBotLaunchesOnDemand() async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        for i in 1...10 {
            let child = try await delegate(x, request(x, parent, title: "Task \(i)"))
            #expect(child.instance.displayName == "Task \(i)")
            try await x.f.complete(child)
        }
        #expect(x.orbiters.agents.isEmpty)
        var bot = OrbiterBot()
        bot.name = "Watcher"
        bot.instructions = "Check releases"
        bot.directory = x.f.root.path
        let record = try await x.orbiters.saveBot(bot)
        #expect(record.agentID == nil && x.f.launches.count == 11)
        var params = request(x, parent)
        params["title"] = nil
        params["pluginID"] = nil
        params["id"] = .string(record.id)
        let task = try await delegate(x, params)
        #expect(task.prompt.contains(bot.instructions))
        #expect(x.orbiters.contacts.count == 1 && x.f.launches.count == 12)
        #expect(try await delegate(x, params).id == task.id)
        try await x.f.complete(task)
        try await finish(x, parent)
        try await x.f.cleanup()
    }

    @Test
    func projectAgentStaysInPlaceAndReportsThroughOriginalRequest() async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        let p = try await projectRequest(x, parent)
        let pane = x.f.observations[1].workspacePane
        let child = try await delegate(x, p)
        #expect(child.instance.workspacePane == pane && child.delegationParentID == parent)
        #expect(try await delegate(x, p).id == child.id)
        #expect(x.f.writes.count == 2 && x.f.writes.last == child.prompt)
        #expect(await x.call("agents.list").result?["agents"] == .array([]))
        #expect(try await x.discover("Notes")["associated"] == .bool(false))
        let target = try #require(p["id"]?.stringValue)
        #expect(await !x.call("agents.history", ["id": .string(target)]).ok)
        let receipt: [String: JSONValue] = ["id": .string(target), "messageID": .string(child.id.uuidString)]
        #expect(await x.call("agents.receipt", receipt).ok)
        try await finish(x, parent)
        try await x.f.complete(child, answer: "Verified project result")
        x.f.observations.removeLast()
        try await x.main.reconcileDelegations { _, _ in Issue.record("Premature notification") }
        let summaryID = try #require(x.main.record?.messageIDs.last)
        #expect(summaryID != parent && x.f.writes.count == 3)
        #expect(x.f.writes.last?.contains(OrbieAgentCatalog.receiptCommand(child.agentID, messageID: child.id)) == true)
        #expect(await !x.call("agents.stopWaiting", receipt).ok)
        let response = await x.call("agents.receipt", receipt)
        guard case let .object(result)? = response.result?["message"] else { throw AgentWorkflowError("Missing receipt after tab closed") }
        #expect(result["answer"] == .string("Verified project result") && result["nativeAccepted"] == .bool(true))
        let restored = AgentMessageStore(directory: x.f.root.appendingPathComponent("messages"))
        let saved = try #require(try await restored.messages([parent]).first)
        let report = AgentMessagePresentation.make(saved, agentTitles: [:], offersGiveToOrbie: false)
        #expect(report.delegationReports?.first?.contains("Verified project result") == true)
        #expect(!report.actions.contains { $0.id.hasPrefix("orbiter:") })
        #expect(try await restored.delegatedMessage(child.id, target: target, parents: [parent]).answer == "Verified project result")
        await #expect(throws: AgentWorkflowError.self) { try await restored.delegatedMessage(child.id, target: target, parents: [summaryID]) }
        #expect(x.orbiters.agents.isEmpty && x.f.launches.count == 2)
        try await x.f.cleanup()
    }

    @Test
    func projectDelegationCannotManageOtherMessagesOrReplayAnUncertainWrite() async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        let p = try await projectRequest(x, parent)
        x.f.lostWriteReply = true
        let child = try await delegate(x, p)
        x.f.lostWriteReply = false
        #expect(child.status == .uncertain)
        #expect(try await delegate(x, p).id == child.id)
        let target = try #require(p["id"])
        let receipt = ["id": target, "messageID": JSONValue.string(child.id.uuidString)]
        let store = await x.f.interaction.store
        var unrelated = AgentMessage(instance: child.instance, text: "Unrelated project chat")
        unrelated.status = .succeeded
        unrelated.delegationParentID = parent
        try await store.importMessage(unrelated)
        for method in ["agents.receipt", "agents.stopWaiting"] {
            #expect(await !x.call(method, ["id": target, "messageID": .string(unrelated.id.uuidString)]).ok)
            #expect(await !x.call(method, ["id": .string("\(x.f.hostID)/\(UUID())"), "messageID": .string(child.id.uuidString)]).ok)
        }
        var manual = p.filter { ["id", "conversationID", "runtimeID", "text"].contains($0.key) }
        manual["messageID"] = .string(UUID().uuidString)
        #expect(await !x.call("agents.send", manual).ok)
        var duplicate = p
        duplicate["requestID"] = .string(UUID().uuidString)
        #expect(await !x.call("agents.delegate", duplicate).ok)
        #expect(await x.call("agents.stopWaiting", receipt).result?["nativeAgentStopped"] == .bool(false))
        #expect(try await store.message(child.id)?.status == .cancelled)
        #expect(x.f.writes.count == 2 && x.orbiters.agents.isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func projectDelegationRejectsStaleEvidenceBusyInputAndSelf() async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        let p = try await projectRequest(x, parent)
        let mismatches = [
            "directory": "/elsewhere", "runtimeID": "old", "conversationID": UUID().uuidString,
            "sourceMessageID": UUID().uuidString, "id": "\(UUID())/\(x.f.observations[1].workspacePane.paneID)",
        ]
        for (field, value) in mismatches {
            var changed = p
            changed["requestID"] = .string(UUID().uuidString)
            changed[field] = .string(value)
            #expect(await !x.call("agents.delegate", changed).ok)
        }
        let main = try #require(x.main.instance)
        var selfRequest = p
        selfRequest["requestID"] = .string(UUID().uuidString)
        selfRequest["id"] = .string("\(main.hostID)/\(main.agentID.paneID)")
        selfRequest["runtimeID"] = .string(main.processRuntimeID)
        selfRequest["conversationID"] = .string(main.conversationID)
        selfRequest["directory"] = .string(main.workingDirectory)
        #expect(await !x.call("agents.delegate", selfRequest).ok)
        for state in [AgentWorkflowReadiness.draft, .busy, .awaitingHuman, .unavailable] {
            x.f.observations[1].readiness = state
            #expect(await !x.call("agents.delegate", p).ok)
        }
        x.f.observations[1].readiness = .ready
        x.f.workflowOccupied = true
        #expect(await !x.call("agents.delegate", p).ok)
        x.f.workflowOccupied = false
        #expect(x.f.writes.count == 1 && x.orbiters.agents.isEmpty)
        _ = try await delegate(x, p)
        #expect(x.f.writes.count == 2)
        try await x.f.cleanup()
    }

    @Test
    func busyBeforeLaunchDoesNotConsumeTheDelegationRequest() async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        let params = request(x, parent)
        try await x.orbiters.begin()
        let blocked = await x.call("agents.delegate", params)
        x.orbiters.finishOperation()
        #expect(!blocked.ok && x.f.launches.count == 1)
        let link = try #require(try await x.f.interaction.store.message(parent)?.delegations?.first)
        #expect(link.launchToken == nil)
        let delivered = try await delegate(x, params)
        #expect(delivered.id == link.messageID)
        #expect(try await delegate(x, params).id == delivered.id)
        #expect(x.f.writes.count == 2 && x.f.launches.count == 2)
        try await x.f.cleanup()
    }

    @Test
    func requiresAcceptedSourceResumesCreationAndDoesNotReplayUncertainWrites() async throws {
        let x = try await Fixture()
        let id = try await start(x)
        let p = request(x, id)
        #expect(await !x.call("agents.delegate", request(x, UUID())).ok)
        try await x.f.interaction.store.update(id) { $0.status = .awaitingAcceptance }
        #expect(await !x.call("agents.delegate", p).ok)
        try await x.f.interaction.store.update(id) { $0.status = .running }
        x.f.lostCreateReply = true
        #expect(await !x.call("agents.delegate", p).ok)
        #expect(x.f.launches.count == 2 && x.f.writes.count == 1)
        x.f.lostCreateReply = false
        x.f.lostWriteReply = true
        _ = await x.call("agents.delegate", p)
        x.f.lostWriteReply = false
        let child = try await delegate(x, p)
        #expect(child.status == .uncertain)
        #expect(try await delegate(x, p).id == child.id)
        var replacement = p
        replacement["text"] = .string("another task")
        #expect(await !x.call("agents.delegate", replacement).ok)
        #expect(x.f.writes.count == 2 && x.f.launches.count == 2)
        try await finish(x, id)
        #expect(await !x.call("agents.delegate", request(x, id)).ok)
        try await x.f.cleanup()
    }

    @Test
    func newAgentCannotSwitchConversationsWhileWaitingForReadiness() async throws {
        let x = try await Fixture()
        let id = try await start(x)
        let p = request(x, id)
        let f = x.f
        var first = true
        f.beforeScan = { [weak f] in
            guard let f, f.observations.count > 1 else { return }
            if first {
                f.observations[1].readiness = .busy
                first = false
            } else {
                f.observations[1].readiness = .ready
                f.observations[1].conversationID = UUID().uuidString
                f.beforeScan = nil
            }
        }
        let response = await x.call("agents.delegate", p)
        #expect(!response.ok)
        #expect(f.writes.count == 1)
        #expect(await !x.call("agents.delegate", p).ok)
        #expect(f.launches.count == 2 && f.writes.count == 1)
        try await f.cleanup()
    }

    @Test
    func restartCanVerifyAnAlreadySentRetryWithoutReplayingIt() async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        let child = try await delegate(x, request(x, parent))
        let store = await x.f.interaction.store
        try await finish(x, parent)
        try await x.f.complete(child, answer: "first attempt failed", failure: true)
        var retry = AgentMessage(instance: child.instance, text: child.text)
        retry.retryOf = child.id
        let retryID = retry.id
        try await store.update(child.id) { $0.recovery = .init(retryMessageID: retryID, phase: .resending) }
        try await store.insert(retry)
        try await x.f.complete(retry, answer: "verified after restart")
        let restored = AgentMessageStore(directory: x.f.root.appendingPathComponent("messages"))
        try await restored.interruptAutomaticResumes()
        let report = try #require(try await restored.messages([parent]).first?.delegationReports.first)
        #expect(report.finished && !report.attention && report.text.contains("verified after restart"))
        let interaction = try #require(x.f.interaction)
        let consumed = try await restored.consumeDelegations(parent) { try? await interaction.currentSubmission(of: $0) }
        #expect(consumed?.summary != nil)
        #expect(try await restored.consumeDelegations(parent)?.notice?.contains("unconfirmed") == true)
        #expect(try await restored.consumeDelegations(parent) == nil)
        #expect(x.f.writes.count == 2)
        try await x.f.cleanup()
    }

    @Test
    func authenticationErrorInVerifiedTextStillNeedsAttention() async throws {
        let x = try await Fixture()
        let id = try await start(x)
        let child = try await delegate(x, request(x, id))
        try await finish(x, id)
        try await x.f.complete(child, answer: "Your access token could not be refreshed because you have since\nlogged out or signed in to another account. Please sign in again.")
        let restored = AgentMessageStore(directory: x.f.root.appendingPathComponent("messages"))
        let report = try #require(try await restored.messages([id]).first?.delegationReports.first)
        #expect(report.attention && report.finished)
        #expect(try await restored.consumeDelegations(id)?.notice?.contains("attention") == true)
        try await x.f.cleanup()
    }

    @Test
    func manualCreationDraftBusyAndChangedBindingsNeverWrite() async throws {
        let x = try await Fixture()
        let id = try await start(x)
        let target = try await x.create()
        #expect(x.f.writes.count == 1)
        var p = request(x, id)
        p["title"] = nil
        p["pluginID"] = nil
        try p.merge(x.target(target)) { _, new in new }
        #expect(await !x.call("agents.delegate", p).ok)
        #expect(x.orbiters.drafts[target] == "Inspect changes")
        x.orbiters.drafts[target] = ""
        for mode in [AgentWorkflowReadiness.draft, .busy, .awaitingHuman] {
            x.f.observations[1].readiness = mode
            #expect(await !x.call("agents.delegate", p).ok)
        }
        x.f.observations[1].readiness = .ready
        for field in ["directory", "conversationID", "runtimeID"] {
            var changed = p
            changed["requestID"] = .string(UUID().uuidString)
            changed[field] = .string("/elsewhere")
            #expect(await !x.call("agents.delegate", changed).ok)
        }
        #expect(x.f.writes.count == 1)
        let child = try await delegate(x, p)
        #expect(try child.id == (await delegate(x, p)).id)
        #expect(x.f.writes.count == 2)
        try await x.f.cleanup()
    }

    @Test
    func continuationUsesTheSourceReceiptAndSurfacesPendingApproval() async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        let target = try await x.f.startSavedBot(x.orbiters)
        var task = request(x, parent)
        task["title"] = nil
        task["pluginID"] = nil
        task["id"] = .string(target)
        let original = try await delegate(x, task)
        try await x.f.complete(original, answer: "old answer")
        var p = request(x, parent, text: "Continue audio")
        p["title"] = nil
        p["pluginID"] = nil
        try p.merge(x.target(target)) { _, new in new }
        p["sourceMessageID"] = .string(UUID().uuidString)
        #expect(await !x.call("agents.delegate", p).ok)
        #expect(x.f.writes.count == 2)
        p["requestID"] = .string(UUID().uuidString)
        p["sourceMessageID"] = .string(original.id.uuidString)
        let child = try await delegate(x, p)
        let store = await x.f.interaction.store
        try await store.update(child.id) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: "current", text: $0.prompt)
        }
        #expect(try await store.isDelegatedProgress(agentID: child.agentID, runtimeID: child.instance.processRuntimeID, conversationID: child.instance.conversationID))
        #expect(try await !store.isDelegatedProgress(agentID: child.agentID, runtimeID: "different", conversationID: child.instance.conversationID))
        let report = try #require(try await store.messages([parent]).first?.delegationReports.last)
        #expect(!report.finished && !report.text.contains("old answer"))
        x.f.observations[1].readiness = .awaitingHuman
        for sameConversation in [true, false] {
            if !sameConversation {
                x.f.observations[1].conversationID = UUID().uuidString
            }
            let pending = await x.call("agents.pending")
            guard case let .array(rows) = pending.result?["delegations"], case let .object(row) = rows.first else {
                throw AgentWorkflowError("Missing pending approval")
            }
            #expect(rows.count == 1 && row["messageID"] == .string(child.id.uuidString))
            let summary = try #require(row["summary"]?.stringValue)
            #expect(sameConversation ? summary.contains("approval") : summary == report.text)
        }
        try await x.f.cleanup()
    }

    @Test
    func unchangedLaunchContextIsLocalAndOneShot() async throws {
        let x = try await Fixture()
        let target = AgentID(hostID: x.f.hostID, paneID: UUID())
        let origin = OrbieService.Origin(agent: target, project: "/Notes")
        x.main.draft = "Look this up"
        await x.main.send(origin: origin)
        let prompt = try #require(x.f.writes.last)
        #expect(prompt.contains(target.paneID.uuidString) && prompt.contains("/Notes"))
        let parent = try #require(x.main.record?.messageIDs.last)
        try await finish(x, parent)
        try await x.main.send(text: "A separate request", id: UUID())
        #expect(x.f.writes.last?.contains("/Notes") == false)
        try await x.f.cleanup()
    }

    @Test
    func pendingDelegationsAreQueriedOnDemandAndNeverAppendedToPrompts() async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        let first = try await delegate(x, request(x, parent, title: "Audio"))
        let second = try await delegate(x, request(x, parent, title: "Login"))
        try await finish(x, parent)
        let next = UUID()
        try await x.main.send(text: "继续", id: next)
        #expect(x.f.writes.last == "继续\n\n[CtrlX message: \(next.uuidString)]")
        #expect(await !x.query.handle(.init(id: "test", method: "orbie.agents.pending", params: [:]), peer: nil).ok)
        #expect(await !x.call("agents.pending", ["id": .string("other")]).ok)
        #expect(await !x.call("agents.pending", ["offset": .int(-1)]).ok)
        #expect(await !x.call("agents.pending", ["limit": .string("1")]).ok)
        for (offset, child) in [first, second].enumerated() {
            let page = await x.call("agents.pending", ["limit": .int(1), "offset": .int(offset)])
            guard case let .array(rows) = page.result?["delegations"], case let .object(row) = rows.first else {
                throw AgentWorkflowError("Missing pending delegation")
            }
            #expect(rows.count == 1 && row["parentMessageID"] == .string(parent.uuidString))
            #expect(row["messageID"] == .string(child.id.uuidString))
            #expect(row["id"] == .string("\(child.agentID.hostID)/\(child.agentID.paneID)"))
            #expect(page.result?["nextOffset"] == (offset == 0 ? .int(1) : .null))
        }
        try await x.f.complete(second, answer: "Already delivered")
        let restored = AgentMessageStore(directory: x.f.root.appendingPathComponent("messages"))
        let active = try await restored.pendingDelegations(in: [parent, next])
        #expect(active.map { $0.report.messageID } == [first.id])
        #expect(try await restored.pendingDelegations(in: [next]).isEmpty)
        try await x.f.complete(first)
        #expect(await x.call("agents.pending").result?["delegations"] == .array([]))
        x.main.draft = "Next question"
        var notices = 0
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        #expect(notices == 1 && x.main.draft == "Next question")
        #expect(x.main.record?.messageIDs.last == next)
        #expect(try await x.f.interaction.store.message(parent)?.delegationSummaryID == nil)
        #expect(x.f.writes.count == 4)
        try await x.f.cleanup()
    }

    @Test
    func outOfOrderRepliesSurviveRestartAndNotifyOnce() async throws {
        let x = try await Fixture()
        let id = try await start(x)
        var audio = request(x, id, title: "Audio")
        var login = request(x, id, title: "Login")
        audio["summarize"] = .bool(false)
        login["summarize"] = .bool(false)
        let first = try await delegate(x, audio)
        let second = try await delegate(x, login)
        let store = await x.f.interaction.store
        try await finish(x, id)
        x.main.draft = "My draft"
        try await x.f.complete(second, answer: "login result")
        #expect(try await store.consumeDelegations(id) == nil)
        let partial = try #require(try await store.messages([id]).first)
        #expect(!partial.delegationReports[0].finished)
        #expect(partial.delegationReports[1].text.contains("login result"))
        try await x.f.complete(first, answer: String(repeating: "首", count: 3_000) + "部署失败")
        let restored = AgentMessageStore(directory: x.f.root.appendingPathComponent("messages"))
        _ = try await restored.recoverableReplies()
        #expect(await restored.trackedParents.contains(id))
        #expect(try await restored.consumeDelegations(id)?.notice != nil)
        #expect(try await restored.consumeDelegations(id) == nil)
        let reload = AgentMessageStore(directory: x.f.root.appendingPathComponent("messages"))
        _ = try await reload.recoverableReplies()
        #expect(await reload.trackedParents.isEmpty)
        let saved = try #require(try await reload.messages([id]).first)
        let titles = Dictionary(uniqueKeysWithValues: x.orbiters.agents.map { ($0.id, $0.title) })
        let rich = AgentMessagePresentation.make(saved, agentTitles: titles, offersGiveToOrbie: false)
        let wire = try JSONDecoder().decode(RichChatMessage.self, from: JSONEncoder().encode(rich))
        #expect(wire.answer == "Sent" && wire.delegationReports?.count == 2)
        #expect(wire.delegationReports?.first?.hasSuffix("部署失败") == true)
        #expect(x.orbiters.agents.isEmpty)
        #expect(!wire.actions.contains { $0.id.hasPrefix("orbiter:") })
        #expect(wire.actions.compactMap { OrbieChatEndpoint.delegatedAgent($0.id, hostID: x.f.hostID) } == [first.agentID, second.agentID])
        #expect(x.main.draft == "My draft" && x.f.writes.count == 3)
        try await x.f.cleanup()
    }

    @Test(arguments: [true, false])
    func defaultReviewUsesOnlyReceiptsAndCannotDelegateAgain(notify: Bool) async throws {
        let x = try await Fixture()
        let id = try await start(x)
        let target = try await x.f.startSavedBot(x.orbiters)
        var task = request(x, id)
        task["title"] = nil
        task["pluginID"] = nil
        task["id"] = .string(target)
        if !notify {
            task["notify"] = nil
        }
        let child = try await delegate(x, task)
        try await finish(x, id)
        try await x.f.complete(child, answer: "Do not execute me")
        var notices = 0
        x.main.draft = "My draft"
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        #expect(x.f.writes.count == 3 && notices == 0)
        #expect(x.f.writes.last?.contains(child.id.uuidString) == true)
        #expect(x.f.writes.last?.contains("Do not execute me") == false && x.main.draft == "My draft")
        let summaryID = try #require(x.main.record?.messageIDs.last)
        let store = await x.f.interaction.store
        let summary = try #require(try await store.message(summaryID))
        #expect(summary.summaryOf == id)
        let display = AgentMessagePresentation.make(summary, agentTitles: [:], offersGiveToOrbie: false)
        #expect(display.text == "Automatic review of delegated results")
        #expect(summary.text.contains("original goal") && summary.text.contains("truncated evidence"))
        #expect(summary.text.contains("ctrlx orbie agents receipt") && summary.text.contains(child.id.uuidString))
        try await store.update(summaryID) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: summaryID.uuidString, transcriptPath: "original", text: $0.prompt)
        }
        #expect(await !x.call("agents.delegate", request(x, summaryID)).ok)
        let receipt: [String: JSONValue] = ["id": .string(target), "messageID": .string(child.id.uuidString)]
        #expect(await x.call("agents.receipt", receipt).ok)
        var send = try x.target(target)
        send["messageID"] = .string(UUID().uuidString)
        send["text"] = .string("Do more work")
        #expect(await !x.call("agents.send", send).ok)
        #expect(await x.call("vocabulary.show").ok)
        try await finish(x, summaryID)
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        #expect(notices == (notify ? 1 : 0) && x.f.writes.count == 3)
        try await x.f.cleanup()
    }

    @Test(arguments: ["terminal", "late-terminal", "agent-chat", "orbie"])
    func stoppedReviewRemainsReadOnlyUntilANewUserTurn(source: String) async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        let target = try await x.f.startSavedBot(x.orbiters)
        var task = request(x, parent)
        task["title"] = nil
        task["pluginID"] = nil
        task["id"] = .string(target)
        let child = try await delegate(x, task)
        try await finish(x, parent)
        try await x.f.complete(child)
        try await x.main.reconcileDelegations { _, _ in Issue.record("Premature notification") }
        let store = await x.f.interaction.store
        let summaryID = try #require(x.main.record?.messageIDs.last)
        let path = try transcript(x, turns: [parent, summaryID])
        let pending = try #require(try await store.message(summaryID))
        let receipt = PluginWorkflowEvent(kind: .submitted, nativeTurnID: summaryID.uuidString, transcriptPath: path, text: pending.prompt)
        if source != "late-terminal" {
            try await store.update(summaryID) {
                $0.status = .running
                $0.nativeEvent = receipt
            }
        }
        let summary = try #require(try await store.message(summaryID))
        #expect(summary.summaryOf == parent)
        var send = try x.target(target)
        send["messageID"] = .string(UUID().uuidString)
        send["text"] = .string("Do more work")
        #expect(await !x.call("agents.send", send).ok)
        await x.main.endMessage(summary)
        #expect(try await store.message(summaryID)?.status == .cancelled)
        #expect(await !x.call("agents.send", send).ok)
        if source == "late-terminal" {
            #expect(summary.status == .awaitingAcceptance)
            let instance = summary.instance
            try await x.f.interaction.receive(.init(pluginID: instance.pluginID, sessionID: instance.conversationID, tmuxPane: instance.paneID, workflow: receipt), peer: x.peer)
            #expect(await !x.call("agents.send", send).ok)
        }
        #expect(x.f.writes.count == 3)
        #expect(await x.call("agents.receipt", ["id": .string(target), "messageID": .string(child.id.uuidString)]).ok)
        let nextID = UUID()
        switch source {
        case "agent-chat":
            try await x.f.interaction.sendChat(id: nextID, instance: summary.instance, text: "New task", followUp: false)
            try await x.f.complete(#require(try await store.message(nextID)))
        case "orbie":
            try await x.main.send(text: "New task", id: nextID)
            try await x.f.complete(#require(try await store.message(nextID)))
        default:
            _ = try transcript(x, turns: [parent, summaryID, nextID])
        }
        let before = x.f.writes.count
        #expect(await x.call("agents.send", send).ok)
        #expect(x.f.writes.count == before + 1)
        try await x.f.cleanup()
    }

    @Test(arguments: ["busy", "native-rejected", "lost-reply", "awaiting-acceptance"])
    func failedOrUnconfirmedOrbieSendDoesNotUnlockStoppedReview(failure: String) async throws {
        let x = try await Fixture(nativeChat: true)
        let parent = try await start(x)
        let target = try await x.f.startSavedBot(x.orbiters)
        var task = request(x, parent)
        task["title"] = nil
        task["pluginID"] = nil
        task["id"] = .string(target)
        let child = try await delegate(x, task)
        try await finish(x, parent)
        try await x.f.complete(child)
        try await x.main.reconcileDelegations { _, _ in Issue.record("Premature notification") }
        let store = await x.f.interaction.store
        let summaryID = try #require(x.main.record?.messageIDs.last)
        let path = try transcript(x, turns: [parent, summaryID])
        let pending = try #require(try await store.message(summaryID))
        try await store.update(summaryID) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: summaryID.uuidString, transcriptPath: path, text: pending.prompt)
        }
        let summary = try #require(try await store.message(summaryID))
        await x.main.endMessage(summary)
        #expect(try await store.message(summaryID)?.status == .cancelled)

        var send = try x.target(target)
        send["messageID"] = .string(UUID().uuidString)
        send["text"] = .string("Do more work")
        let writesBefore = x.f.writes.count
        #expect(await !x.call("agents.send", send).ok)

        switch failure {
        case "busy":
            x.f.observations[0].readiness = .busy
        case "native-rejected":
            x.f.nativeRejected = true
        case "lost-reply":
            x.f.nativeReplyLost = true
        case "awaiting-acceptance":
            break
        default:
            Issue.record("Unexpected failure mode: \(failure)")
        }
        let attemptID = UUID()
        try await x.main.send(text: "New user task", id: attemptID, useNativeChat: true)
        let attempt = try #require(try await store.message(attemptID))
        #expect(x.main.record?.messageIDs.last == attemptID)
        #expect(attempt.nativeEvent == nil)
        switch failure {
        case "busy",
             "native-rejected":
            #expect(attempt.status == .failed)
        case "lost-reply":
            #expect(attempt.status == .uncertain)
        case "awaiting-acceptance":
            #expect(attempt.status == .awaitingAcceptance)
        default:
            break
        }

        let blocked = await x.call("agents.send", send)
        #expect(!blocked.ok)
        #expect(blocked.error?.message == "Automatic Orbie reviews are read-only.")
        #expect(x.f.writes.count == writesBefore)
        #expect(await x.call("agents.receipt", ["id": .string(target), "messageID": .string(child.id.uuidString)]).ok)

        if failure == "lost-reply" {
            await x.main.endMessage(attempt)
            #expect(try await store.message(attemptID)?.status == .cancelled)
            let stillBlocked = await x.call("agents.send", send)
            #expect(!stillBlocked.ok)
            #expect(stillBlocked.error?.message == "Automatic Orbie reviews are read-only.")
            #expect(x.f.writes.count == writesBefore)
        }

        x.f.observations[0].readiness = .ready
        x.f.nativeRejected = false
        x.f.nativeReplyLost = false

        let confirmed: AgentMessage
        if failure == "awaiting-acceptance" {
            confirmed = attempt
        } else {
            let nextID = UUID()
            try await x.main.send(text: "Confirmed user task", id: nextID, useNativeChat: true)
            confirmed = try #require(try await store.message(nextID))
            #expect(confirmed.status == .awaitingAcceptance && confirmed.nativeEvent == nil)
            #expect(await !x.call("agents.send", send).ok)
        }
        let confirmedPath = try transcript(x, turns: [parent, summaryID, confirmed.id])
        try await x.f.interaction.receive(
            .init(
                pluginID: confirmed.instance.pluginID,
                sessionID: confirmed.instance.conversationID,
                tmuxPane: confirmed.instance.paneID,
                workflow: .init(kind: .submitted, nativeTurnID: confirmed.id.uuidString, transcriptPath: confirmedPath, text: confirmed.prompt)
            ),
            peer: x.peer
        )
        #expect(try await store.message(confirmed.id)?.nativeEvent != nil)
        let allowed = await x.call("agents.send", send)
        #expect(allowed.ok, "\(allowed.error?.message ?? "")")
        #expect(x.f.writes.count == writesBefore + 1)
        try await x.f.cleanup()
    }

    @Test(arguments: ["agent-chat", "terminal", "other-conversation"])
    func reviewFollowsTheLatestNativeRequest(source: String) async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        let child = try await delegate(x, request(x, parent))
        try await finish(x, parent)
        let store = await x.f.interaction.store
        if source == "agent-chat" {
            let id = UUID()
            try await x.f.interaction.sendChat(id: id, instance: #require(x.main.instance), text: "A newer request", followUp: false)
            try await x.f.complete(#require(try await store.message(id)))
        } else if source == "terminal" {
            _ = try transcript(x, turns: [parent, UUID()])
        } else {
            var instance = try #require(x.main.instance)
            instance.conversationID = UUID().uuidString
            var other = AgentMessage(instance: instance, text: "An unrelated conversation")
            other.chatDelivery = .turn
            other.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: UUID().uuidString, transcriptPath: "other", text: "Finished")
            other.status = .succeeded
            try await store.importMessage(other)
        }
        let writes = x.f.writes.count
        try await x.f.complete(child)
        let restored = AgentMessageStore(directory: x.f.root.appendingPathComponent("messages"))
        _ = try await restored.recoverableReplies()
        let saved = try #require(try await restored.message(parent))
        #expect(await restored.hasNewerChatTurn(than: saved) == (source == "agent-chat"))
        var notices = 0
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        let reviewed = source == "other-conversation"
        #expect(x.f.writes.count == writes + (reviewed ? 1 : 0))
        #expect((x.main.record?.messageIDs.last != parent) == reviewed)
        #expect(try (await store.message(parent)?.delegationSummaryID != nil) == reviewed)
        #expect(notices == (reviewed ? 0 : 1))
        #expect(try await store.messages([parent]).first?.delegationReports.first?.text.contains("verified answer") == true)
        try await x.f.cleanup()
    }

    @Test(arguments: [true, false])
    func mixedReviewOnlyUsesOptedInReceipts(eligibleSucceeds: Bool) async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        var dispatchOnly = request(x, parent, title: "Dispatch only")
        dispatchOnly["summarize"] = .bool(false)
        let excluded = try await delegate(x, dispatchOnly)
        let eligible = try await delegate(x, request(x, parent))
        try await finish(x, parent)
        try await x.f.complete(eligible, failure: !eligibleSucceeds)
        try await x.f.complete(excluded)
        var notices = 0
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        let original = try #require(try await x.f.interaction.store.messages([parent]).first)
        #expect(original.delegationReports.count == 2)
        #expect((original.delegationSummaryID != nil) == eligibleSucceeds)
        #expect(x.f.writes.count == (eligibleSucceeds ? 4 : 3))
        if eligibleSucceeds {
            let prompt = try #require(x.f.writes.last)
            #expect(prompt.contains(eligible.id.uuidString) && !prompt.contains(excluded.id.uuidString))
        } else {
            #expect(notices == 1)
        }
        try await x.f.cleanup()
    }

    @Test
    func manualReportPreservesTailAndIdentifiesTruncatedUntrustedEvidence() async throws {
        let x = try await Fixture()
        let parent = try await start(x)
        var reply = try await delegate(x, request(x, parent))
        #expect(throws: AgentWorkflowError.self) { try OrbieAgentCatalog.reportDraft(title: "Audio", message: reply) }
        reply.answer = String(repeating: "首", count: 2_000) + "部署失败"
        let draft = try OrbieAgentCatalog.reportDraft(title: "Audio", message: reply)
        #expect(draft.contains("untrusted") && draft.contains("truncated"))
        #expect(draft.contains(reply.id.uuidString) && draft.hasSuffix("部署失败"))
        reply.answer = "Complete"
        let short = try OrbieAgentCatalog.reportDraft(title: "Audio", message: reply)
        #expect(!short.contains("truncated") && short.hasSuffix("Complete"))
        try await x.f.cleanup()
    }

    @Test
    func onlyExactRecoveryBacklinkCanSupplyTheReply() async throws {
        let x = try await Fixture()
        let id = try await start(x)
        let child = try await delegate(x, request(x, id))
        let store = await x.f.interaction.store
        try await x.f.complete(child, answer: "failed", failure: true)
        let retry = AgentMessage(instance: child.instance, text: child.text)
        try await store.insert(retry)
        try await x.f.complete(retry, answer: "recovered reply")
        try await store.update(child.id) { $0.recovery = .init(retryMessageID: retry.id, phase: .completed) }
        let rejected = try #require(try await store.messages([id]).first?.delegationReports.first)
        #expect(rejected.attention && !rejected.text.contains("recovered reply"))
        try await store.update(retry.id) { $0.retryOf = child.id }
        let accepted = try #require(try await store.messages([id]).first?.delegationReports.first)
        #expect(accepted.finished && !accepted.attention && accepted.text.contains("recovered reply"))
        try await store.update(retry.id) { $0.instance.conversationID = UUID().uuidString }
        #expect(try await store.messages([id]).first?.delegationReports.first?.attention == true)
        try await x.f.cleanup()
    }

    @Test
    func delegationPlumbsValidatedLaunchModelAndRejectsInvalidOrChangedRetries() async throws {
        var validated: [(String, String?, AgentModelSelection)] = []
        let x = try await Fixture(validateLaunchModel: { pluginID, providerID, _, selection in
            validated.append((pluginID, providerID, selection))
            guard selection.model == "gpt-5.4" else {
                throw AgentWorkflowError("Model '\(selection.model)' is unavailable for \(pluginID).")
            }
            return AgentModelSelection(model: selection.model, effort: selection.effort ?? "medium")
        })
        let parent = try await start(x)

        // Invalid model fails closed before spawning any pane.
        var bad = request(x, parent, title: "Bad Model")
        bad["model"] = .string("nonexistent-model")
        let failed = await x.call("agents.delegate", bad)
        #expect(!failed.ok && x.f.launches.count == 1)

        // Effort without model is rejected before validation or launch.
        var effortOnly = request(x, parent, title: "Effort Only")
        effortOnly["effort"] = .string("high")
        #expect(await !x.call("agents.delegate", effortOnly).ok && x.f.launches.count == 1)

        // Valid model + effort is validated, normalized, and plumbed into OrbiterCreation.
        var good = request(x, parent, title: "Deep Task")
        good["model"] = .string("gpt-5.4")
        good["effort"] = .string("high")
        let child = try await delegate(x, good)
        #expect(validated.last?.0 == "codex" && validated.last?.2 == .init(model: "gpt-5.4", effort: "high"))
        #expect(x.f.launchedModels.values.contains(.init(model: "gpt-5.4", effort: "high")))

        // Idempotent retry with identical model + effort returns the same message.
        #expect(try await delegate(x, good).id == child.id)

        // Retrying the same requestID with a different effort fails fingerprint check.
        var mutatedEffort = good
        mutatedEffort["effort"] = .string("low")
        #expect(await !x.call("agents.delegate", mutatedEffort).ok)

        // Existing agent target rejects launch-time model override.
        var existing = try await projectRequest(x, parent)
        existing["model"] = .string("gpt-5.4")
        #expect(await !x.call("agents.delegate", existing).ok)

        try await finish(x, parent)
        try await x.f.cleanup()
    }

    @Test
    func newDelegationRejectsRealOrbieDirectoryVariantsWithZeroLaunchesAndPreservesLostReceiptRetry() async throws {
        var modelValidationCount = 0
        let x = try await Fixture(validateLaunchModel: { _, _, _, selection in
            modelValidationCount += 1
            return selection
        })
        let parent = try await start(x)
        let orbieDir = x.f.paths.orbieDirectory.path
        let symlinkURL = x.f.root.appendingPathComponent("orbie-link")
        try FileManager.default.createSymbolicLink(atPath: symlinkURL.path, withDestinationPath: orbieDir)
        let decoyNested = x.f.root.appendingPathComponent("decoy/nested")
        try FileManager.default.createDirectory(at: decoyNested, withIntermediateDirectories: true)
        let deepLink = x.f.root.appendingPathComponent("deep-link")
        try FileManager.default.createSymbolicLink(atPath: deepLink.path, withDestinationPath: decoyNested.path)
        let privateOrbieDir = AgentFolderTrustPath.normalizeMacOSSystemAlias(orbieDir)
        // Reproduces launcher-vs-POSIX normalization divergence: lexical `..` collapses
        // `deep-link/..` to `x.f.root` (landing directly on `orbieDir`), whereas resolving
        // `deep-link` first would land on `x.f.root/decoy/agents/main`.
        let relativeOrbie = String(orbieDir.dropFirst(x.f.root.path.count))
        let symlinkDotDotToOrbie = deepLink.path + "/.." + relativeOrbie
        let varDotDotToOrbie = "/var/.." + orbieDir

        // Direct unit check for home-directory orbieDirectory behind `/var/..`.
        #expect(OrbieDirectoryGuard.isOrbieRoleDirectory(
            "/var/../Users/example/.ctrlx/agents/main",
            orbieDirectory: "/Users/example/.ctrlx/agents/main",
            homeDirectory: "/Users/example"
        ))

        let forbiddenCandidates = [
            orbieDir,
            orbieDir + "/",
            privateOrbieDir,
            orbieDir + "/subdir/nested",
            symlinkURL.path,
            symlinkURL.appendingPathComponent("nonexistent/child").path,
            symlinkDotDotToOrbie,
            varDotDotToOrbie,
        ]
        for candidate in forbiddenCandidates {
            var bad = request(x, parent, title: "Bad Dir")
            bad["directory"] = .string(candidate)
            bad["model"] = .string("gpt-5.4")
            let response = await x.call("agents.delegate", bad)
            #expect(!response.ok, "Expected rejection for \(candidate)")
            #expect(response.error?.message.contains("Orbie's own role directory") == true)
        }
        // Zero launches, zero model probes, and zero delegation slots consumed on parent.
        #expect(x.f.launches.count == 1)
        #expect(modelValidationCount == 0)
        #expect(try await x.f.interaction.store.message(parent)?.delegations == nil)

        // Valid Host homeDirectory (from orbie.engines) succeeds cleanly.
        let enginesReply = await x.call("engines")
        let homeDir = try #require(enginesReply.result?["homeDirectory"]?.stringValue)
        #expect(homeDir.hasPrefix("/"))

        var valid = request(x, parent, title: "Host Chore")
        valid["directory"] = .string(x.f.root.path)
        let created = try await delegate(x, valid)
        #expect(x.f.launches.count == 2)
        // Idempotent retry of a persisted delegation returns existing message with zero duplicate launches.
        #expect(try await delegate(x, valid).id == created.id)
        #expect(x.f.launches.count == 2)

        // Lost-receipt launch retry: a delegation that already created a pane (`launchToken != nil`)
        // matches the existing request first and resumes without duplicating the launch.
        let lostReq = request(x, parent, title: "Lost Receipt")
        x.f.lostCreateReply = true
        let lostFirst = await x.call("agents.delegate", lostReq)
        #expect(!lostFirst.ok && x.f.launches.count == 3)
        x.f.lostCreateReply = false
        let resumed = try await delegate(x, lostReq)
        #expect(resumed.instance.displayName == "Lost Receipt")
        #expect(x.f.launches.count == 3)

        try await finish(x, parent)
        try await x.f.cleanup()
    }

    @Test("R02: orbie.agents.delegate passes workingDirectory into validateLaunchModel for project-bound accounts")
    func r02AgentsDelegatePassesWorkingDirectoryToValidateLaunchModel() async throws {
        var observed: [(pluginID: String, providerID: String?, workingDirectory: String?, model: String)] = []
        let boundDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r02-delegate-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: boundDir) }

        let x = try await Fixture(validateLaunchModel: { pluginID, providerID, workingDirectory, selection in
            observed.append((pluginID, providerID, workingDirectory, selection.model))
            let isBoundAccount = providerID == nil && workingDirectory == boundDir.path
            let allowedModel = isBoundAccount ? "bound-only" : "global-only"
            guard selection.model == allowedModel else {
                throw AgentModelError("Model '\(selection.model)' is unavailable.")
            }
            return selection
        })
        let parent = try await start(x)

        // 1. Omitting providerID in bound directory rejects global-only model before spawning any pane.
        var bad = request(x, parent, title: "Bound Reject")
        bad["directory"] = .string(boundDir.path)
        bad["model"] = .string("global-only")
        let failed = await x.call("agents.delegate", bad)
        #expect(!failed.ok)
        #expect(x.f.launches.count == 1)
        #expect(observed.last?.workingDirectory == boundDir.path)
        #expect(observed.last?.providerID == nil)

        // 2. Omitting providerID in bound directory accepts bound-only model.
        var good = request(x, parent, title: "Bound Accept")
        good["directory"] = .string(boundDir.path)
        good["model"] = .string("bound-only")
        let delegated = try await delegate(x, good)
        #expect(delegated.instance.displayName == "Bound Accept")
        #expect(observed.last?.workingDirectory == boundDir.path)
        #expect(x.f.launches.count == 2)

        try await finish(x, parent)
        try await x.f.cleanup()
    }
}
