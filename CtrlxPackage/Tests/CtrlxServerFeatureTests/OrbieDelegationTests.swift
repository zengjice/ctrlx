import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct OrbieDelegationTests {
    typealias Fixture = OrbieManagementTests.Fixture

    private func start(_ x: Fixture) async throws -> UUID {
        let id = UUID()
        try await x.main.send(text: "Delegate and report", id: id)
        try await x.f.interaction.store.update(id) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: id.uuidString, transcriptPath: "original", text: $0.prompt)
        }
        return id
    }

    private func finish(_ x: Fixture, _ id: UUID) async throws {
        try await x.f.interaction.store.update(id) {
            $0.status = .succeeded
            $0.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: id.uuidString, transcriptPath: "original", text: "Sent")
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
        #expect(try await restored.consumeDelegations(parent)?.notice?.contains("ready") == true)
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
        let original = try await delegate(x, request(x, parent))
        try await x.f.complete(original, answer: "old answer")
        let target = "\(original.agentID.hostID)/\(original.agentID.paneID)"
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
        #expect(x.f.writes.count == 4)
        try await x.f.cleanup()
    }

    @Test
    func outOfOrderRepliesSurviveRestartAndNotifyOnce() async throws {
        let x = try await Fixture()
        let id = try await start(x)
        let first = try await delegate(x, request(x, id, title: "Audio"))
        let second = try await delegate(x, request(x, id, title: "Login"))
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
        #expect(wire.actions.filter { $0.id.hasPrefix("orbiter:") }.count == 2)
        #expect(x.main.draft == "My draft" && x.f.writes.count == 3)
        try await x.f.cleanup()
    }

    @Test
    func summaryIsExplicitReferencesOnlyAndCannotDelegateAgain() async throws {
        let x = try await Fixture()
        let id = try await start(x)
        var p = request(x, id)
        p["summarize"] = .bool(true)
        let child = try await delegate(x, p)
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
        try await store.update(summaryID) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: summaryID.uuidString, transcriptPath: "original", text: $0.prompt)
        }
        #expect(await !x.call("agents.delegate", request(x, summaryID)).ok)
        try await finish(x, summaryID)
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        try await x.main.reconcileDelegations { _, _ in notices += 1 }
        #expect(notices == 1 && x.f.writes.count == 3)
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
}
