import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct OrbieWorkSearchTests {
    @Test
    func termsFindSameNameAndProjectBySavedEvidenceWithoutNewWrites() async throws {
        let x = try await OrbieManagementTests.Fixture()
        let a = try await x.create(title: "optimize")
        let b = try await x.create(title: "optimize")
        #expect(x.f.writes.isEmpty)
        for (agent, request, answer) in [(a, "排查首响", "音频还需要真机验证"), (b, "Check sign-in", "登录通过")] {
            let id = UUID()
            try await x.orbiters.send(agent, text: request, messageID: id)
            let saved = try #require(try await x.f.interaction.store.message(id))
            try await x.f.complete(saved, answer: answer)
        }
        for (term, expected) in [("首响", a), ("音频", a), ("登录", b), ("optimize 音频", a)] {
            let r = await x.call("search", ["query": .string(term), "day": .string("today")])
            guard case let .array(matches) = r.result?["matches"], case let .object(hit) = matches.first else {
                Issue.record("Missing search evidence for \(term)")
                continue
            }
            #expect(matches.count == 1 && hit["id"] == .string(expected))
            #expect(hit["sourceID"] != nil && hit["activityAt"] != nil)
            #expect(hit["excerpt"]?.stringValue?.contains(term.split(separator: " ").last.map(String.init) ?? "") == true)
        }
        let page = await x.call("search", ["query": .string("optimize"), "limit": .int(1), "preferredID": .string(a)])
        #expect(page.result?["nextOffset"] == .int(1))
        guard case let .array(matches) = page.result?["matches"], case let .object(top) = matches.first else {
            Issue.record("Missing preferred match")
            try await x.f.cleanup()
            return
        }
        #expect(top["id"] == .string(a))
        let next = await x.call("search", ["query": .string("optimize"), "limit": .int(1), "preferredID": .string(a), "offset": .int(1)])
        #expect(next.result?["nextOffset"] == .null)
        #expect(await !x.call("search", ["day": .string("tomorrow")]).ok)
        #expect(x.f.writes.count == 2 && x.f.launches.count == 3)
        try await x.f.cleanup()
    }

    @Test
    func oldRunFoundByYesterdayResultInHostLocalTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 8 * 3_600))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-14T16:05:00Z"))
        let completed = now.addingTimeInterval(-600)
        let created = now.addingTimeInterval(-3 * 86_400)
        let node = AgentWorkflowNode(name: "Review", content: .init(text: "Task"))
        let definition = AgentWorkflowDefinition(name: "Notes", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id)
        var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: created, authorizationExpiresAt: now)
        let id = UUID()
        let delivery = AgentWorkflowDelivery(runID: run.id, round: 1, invocationID: id, toAgentID: nil, sources: [], input: .init(text: "Task"))
        var invocation = AgentWorkflowInvocation(id: id, nodeID: node.id, round: 1, delivery: delivery, createdAt: created)
        invocation.status = .succeeded
        invocation.result = .init(invocationID: id, nativeTurnID: "turn", text: "audio verified", completedAt: completed)
        run.invocations = [invocation]
        let yesterday = try OrbieWorkSearch(query: "notes audio", day: "yesterday", now: now, calendar: calendar)
        let match = try #require(yesterday.workflow(run))
        #expect(match.kind == "workflowRun" && match.id == run.id.uuidString && match.sourceID == id && match.createdAt == created && match.activityAt == completed)
        #expect(try OrbieWorkSearch(query: "audio", day: "today", now: now, calendar: calendar).workflow(run) == nil)
        run.invocations[0].status = .running
        #expect(yesterday.workflow(run) == nil)
    }

    @Test
    func defaultRoleUpgradesExactlyOnceAndPreservesCustomizedFiles() async throws {
        let x = try await OrbieManagementTests.Fixture()
        let directory = x.f.paths.orbieDirectory
        let agent = directory.appendingPathComponent("AGENTS.md")
        let claude = directory.appendingPathComponent("CLAUDE.md")
        let fresh = try Data(contentsOf: agent)
        let old = """
        # Orbie

        You are Orbie, the user's assistant in CtrlX. Discuss the user's tasks and
        return concise answers with evidence when available. Use the ordinary
        terminal for questions and approvals. Do not claim access to task search,
        shared memory or task delegation features that have not been provided.
        This directory is your working directory, not a permissions sandbox.
        """
        let custom = Data((old + "\nMy rule").utf8)
        try Data(old.utf8).write(to: agent)
        try custom.write(to: claude)
        for _ in 0..<2 {
            _ = try await OrbieStore(paths: x.f.paths, hostID: x.f.hostID).load()
            #expect(try Data(contentsOf: agent) == fresh)
            #expect(try Data(contentsOf: claude) == custom)
        }
        try await x.main.send(text: "Hello", id: UUID())
        let prompt = try #require(x.f.writes.last)
        #expect(prompt.count < 2_000 && prompt.contains("orbie search") && prompt.contains("agents delegate"))
        try await x.f.cleanup()
    }
}
