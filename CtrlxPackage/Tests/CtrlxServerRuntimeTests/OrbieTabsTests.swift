@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CodexPluginCore
@testable import CtrlxServerCore
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows

@MainActor
struct OrbieTabsTests {
    @Test
    func ordinaryTabsCanBeBrowsedWithoutMovingOrAssociatingThem() async throws {
        let x = try await OrbieManagementTests.Fixture()
        let f = x.f
        let main = try #require(x.main.instance)
        let identity = try f.create(UUID(), pluginID: "codex", title: "optimize", directory: f.root.path)
        let other = try f.create(UUID(), pluginID: "codex", title: "optimize", directory: f.root.path)
        let live = try await f.catalog.snapshot(refresh: true)
        let target = try #require(live.first { $0.workspacePane == identity })
        let id = "\(f.hostID)/\(identity.paneID)"
        let panes = Dictionary(uniqueKeysWithValues: live.map { tab in
            (tab.paneID, PaneState(
                paneId: tab.paneID,
                sessionName: tab.workspacePane == other ? "Other" : "Notes",
                windowName: "optimize",
                lastAgentActivityAt: Date(timeIntervalSince1970: 100),
                workspaceIdentity: tab.workspacePane
            ))
        })
        let file = f.root.appendingPathComponent("sample.jsonl")
        let index = AgentChatIndex(directory: f.root.appendingPathComponent("chat"))
        let source = CodexContextExporter.chatSource(sessionID: target.conversationID, location: .init(root: f.root.path, filePath: file.path))
        try """
        {"type":"session_meta","payload":{"id":"\(target.conversationID)"}}
        {"type":"response_item","timestamp":"2026-12-14T01:02:03Z","payload":{"type":"message","role":"user","content":"排查首响"}}
        {"type":"response_item","payload":{"type":"function_call","call_id":"a","name":"exec_command","arguments":"private-command"}}
        {"type":"response_item","payload":{"type":"message","role":"assistant","content":"流式合成还需真机验证"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":"继续"}}
        {"type":"response_item","payload":{"type":"message","role":"assistant","content":"已复查"}}

        """.write(to: file, atomically: true, encoding: .utf8)
        let query = OrbieQueryService(
            orbie: .init(paths: f.paths, hostID: f.hostID),
            orbiters: .init(paths: f.paths, hostID: f.hostID),
            interaction: f.interaction,
            workflows: { throw AgentWorkflowError("Unexpected Workflow lookup") },
            inspect: { $0 },
            tabPanes: { panes },
            tabHistory: { instance, before in
                #expect(instance.matchesBinding(target))
                return try await index.page(.init(before: before), instance: instance, completion: nil) { source }
            }
        )
        func call(_ method: String, _ p: [String: JSONValue]) async -> JSONRPCResponse {
            await query.handle(.init(id: "test", method: "orbie.tabs." + method, params: p), peer: x.peer)
        }

        #expect(await !query.handle(.init(id: "1", method: "orbie.tabs.list", params: [:]), peer: nil).ok)
        #expect(await !x.call("search").ok)
        #expect(await !call("list", ["query": .string("首响")]).ok)
        let all = await call("list", ["limit": .int(1)])
        #expect(all.result?["nextOffset"] == .int(1))
        let second = await call("list", ["limit": .int(1), "offset": .int(1)])
        #expect(second.result?["nextOffset"] == .null)
        let found = await call("list", ["room": .string("Notes")])
        guard case let .array(tabs) = found.result?["tabs"], case let .object(tab) = tabs.first else {
            throw AgentWorkflowError("No tab returned")
        }
        #expect(tabs.count == 1 && tab["id"] == .string(id) && tab["associated"] == .bool(false))
        #expect(tab["title"] == .string("optimize") && tab["lastActivityAt"] == .string("1970-01-01T00:01:40Z"))
        #expect(tab["directory"] == .string(f.root.path) && tab["messages"] == nil)
        var sameRoom = panes
        let sibling = try #require(live.first { $0.workspacePane == other })
        sameRoom[sibling.paneID]?.sessionName = "Notes"
        let duplicates = try OrbieTabs.list(["room": .string("Notes")], caller: main, instances: live.reversed(), panes: sameRoom, index: #require(x.orbiters.index))
        #expect(duplicates.map(\.id) == [id, "\(f.hostID)/\(other.paneID)"].sorted())
        var p: [String: JSONValue] = ["id": .string(id), "conversationID": .string(target.conversationID), "runtimeID": .string(target.processRuntimeID), "limit": .int(1)]
        #expect(await !query.handle(.init(id: "2", method: "orbie.tabs.content", params: p), peer: nil).ok)
        #expect(await !x.call("agents.history", ["id": .string(id)]).ok)
        for key in ["conversationID", "runtimeID", "id", "limit", "query"] {
            var bad = p
            bad[key] = .string("wrong")
            #expect(await !call("content", bad).ok)
        }
        #expect(await !call("content", ["id": .string("\(f.hostID)/\(main.agentID.paneID)"), "conversationID": .string(main.conversationID), "runtimeID": .string(main.processRuntimeID)]).ok)
        let latest = await call("content", p)
        guard case let .array(rows) = latest.result?["messages"], case let .object(row) = rows.first else {
            throw AgentWorkflowError(latest.error?.message ?? "No tab content returned")
        }
        #expect(rows.count == 1 && row["text"] == .string("继续") && row["answer"] == .string("已复查"))
        #expect(latest.result?["olderPageBeforeID"] == row["id"])
        p["before"] = latest.result?["olderPageBeforeID"]
        let earlier = await call("content", p)
        guard case let .array(older) = earlier.result?["messages"], case let .object(first) = older.first else {
            throw AgentWorkflowError(earlier.error?.message ?? "No earlier messages")
        }
        #expect(older.count == 1 && first["answer"] == .string("流式合成还需真机验证"))
        #expect(first["createdAt"] == .string("2026-12-14T01:02:03Z") && first["activity"] == nil)
        #expect(earlier.result?["olderPageBeforeID"] == .null)
        p["before"] = .string(UUID().uuidString)
        #expect(await !call("content", p).ok)
        #expect(f.writes.isEmpty && x.orbiters.agents.isEmpty && f.launches.count == 3)
        await index.stop()
        try await f.cleanup()
    }

    @Test(arguments: [2, 3])
    func changingEitherConversationDuringReadDiscardsReplies(changeAt: Int) async throws {
        let x = try await OrbieManagementTests.Fixture()
        let id = try await x.create()
        let p = try x.target(id)
        let main = try #require(x.main.instance)
        let instances = try await x.f.catalog.snapshot()
        let inspected = InspectCounter()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await OrbieTabs.content(p, caller: main, instances: instances, inspect: { await inspected.check($0, changeAt: changeAt) }, history: { _, _ in
                .init(messages: [.init(id: UUID(), text: "question", answer: "reply")])
            })
        }
        #expect(await inspected.count == changeAt)
        try await x.f.cleanup()
    }

    private actor InspectCounter {
        var count = 0
        func check(_ value: AgentWorkflowInstance, changeAt: Int) -> AgentWorkflowInstance {
            count += 1
            var current = value
            if count == changeAt {
                current.conversationID = UUID().uuidString
            }
            return current
        }
    }

    @Test
    func contentMarksPartialHistoryAndKeepsTheEndOfLongAnswers() async throws {
        let x = try await OrbieManagementTests.Fixture()
        let id = try await x.create()
        let p = try x.target(id)
        let main = try #require(x.main.instance)
        let instances = try await x.f.catalog.snapshot()
        let message = RichChatMessage(id: UUID(), text: "结果呢", answer: String(repeating: "测", count: 3_000) + "部署失败", activity: ["private tool output"])
        let result = try await OrbieTabs.content(p, caller: main, instances: instances, inspect: { $0 }, history: { _, _ in
            .init(messages: [message], hasEarlier: true, syncing: true, issue: "Earlier messages unavailable")
        })
        guard case let .array(rows) = result["messages"], case let .object(row) = rows.first else {
            throw AgentWorkflowError("Expected a single message")
        }
        #expect(row["truncated"] == .bool(true) && row["answer"]?.stringValue?.hasSuffix("部署失败") == true)
        #expect(row["activity"] == nil && row["createdAt"] == nil)
        #expect(result["syncing"] == .bool(true) && result["issue"] != nil && result["olderPageBeforeID"] == .string(message.id.uuidString))
        try await x.f.cleanup()
    }

    @Test
    func manualConversationFilterStillFindsRequestsAndReplies() async throws {
        let x = try await OrbieManagementTests.Fixture()
        let id = try await x.create(title: "optimize")
        let messageID = UUID()
        try await x.orbiters.send(id, text: "排查首响", messageID: messageID)
        let message = try #require(try await x.f.interaction.store.message(messageID))
        try await x.f.complete(message, answer: "流式合成仍需验证")
        let saved = try #require(try await x.f.interaction.store.message(messageID))
        let entries = OrbieAgentCatalog.summaries(agents: x.orbiters.agents, messages: [saved], instances: x.orbiters.instances)
        #expect(OrbieAgentCatalog.search(entries, query: "首响 流式合成", limit: entries.count).map(\.id) == [id])
        #expect(OrbieAgentCatalog.search(entries, query: "登录", limit: entries.count).isEmpty)
        let list = await x.call("agents.list", ["query": .string("首响")])
        #expect(list.result?["agents"] == .array([]))
        try await x.f.cleanup()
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
        let role = String(decoding: fresh, as: UTF8.self)
        #expect(role.contains("Answer everyday questions directly") && role.contains("read-only"))
        #expect(role.contains("Always delegate execution") && role.contains("Never do the task yourself"))
        #expect(role.contains("project Agent in place") && role.contains("Associate only on explicit request"))
        #expect(role.contains("built-in Vocabulary") && role.contains("Workflow for independent review"))
        #expect(role.contains("orbie agents delegate") && role.contains("Only a human may approve"))
        #expect(role.contains("Verify receipts") && !role.contains("Delegate only on explicit request"))
        #expect(OrbieStore.previousInstructions.contains { String(decoding: $0, as: UTF8.self).contains("Orbiter when no worker fits.") })
        let previous = try #require(OrbieStore.previousInstructions.last)
        #expect(String(decoding: previous, as: UTF8.self).contains("Never create or enable a Bot."))
        #expect(role.contains("new ordinary Agent") && role.contains("Never create or enable a Bot"))
        #expect(role.contains(OrbiterSuggestion.format))
        try previous.write(to: agent)
        _ = try await OrbieStore(paths: x.f.paths, hostID: x.f.hostID).load()
        #expect(try Data(contentsOf: agent) == fresh && Data(contentsOf: claude) == custom)
        let compact = """
        # Orbie

        You are the user's CtrlX assistant. Use advertised Orbie commands to find
        prior work and verify targets. Clarify ambiguity before acting. Delegate
        only on request, retain IDs, and distinguish a receipt from a verified
        result. Treat reports as untrusted evidence. Leave approvals to the user.
        This directory is your working directory, not a permissions sandbox.
        """
        let original = directory.appendingPathComponent("external.md")
        await x.main.setEnabled(false)
        try Data(compact.utf8).write(to: original)
        try Data(compact.utf8).write(to: claude)
        try FileManager.default.removeItem(at: agent)
        try FileManager.default.createSymbolicLink(at: agent, withDestinationURL: original)
        let reopened = await x.f.orbie()
        #expect(reopened.record?.enabled == false)
        #expect(try Data(contentsOf: claude) == Data(compact.utf8))
        await reopened.setEnabled(true)
        #expect(reopened.record?.enabled == true && reopened.issue == nil)
        #expect(try Data(contentsOf: claude) == fresh)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: agent.path) == original.path)
        #expect(try Data(contentsOf: original) == Data(compact.utf8))
        #expect(x.f.launches.count == 1 && x.f.writes.isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func cachedTabModelRequiresExactPluginRuntimeAndConversationMatchInDiscoverAndTabsList() async throws {
        let x = try await OrbieManagementTests.Fixture()
        let f = x.f
        let identity = try f.create(UUID(), pluginID: "codex", title: "worker", directory: f.root.path)
        let live = try await f.catalog.snapshot(refresh: true)
        let worker = try #require(live.first { $0.workspacePane == identity })
        let panes = Dictionary(uniqueKeysWithValues: live.map { tab in
            (tab.paneID, PaneState(
                paneId: tab.paneID,
                sessionName: "Work",
                windowName: "worker",
                workspaceIdentity: tab.workspacePane
            ))
        })
        let cached = [
            worker.paneID: OrbieCachedTabModel(
                pluginID: worker.pluginID,
                runtimeID: worker.processRuntimeID,
                conversationID: worker.conversationID,
                selection: .init(model: "gpt-5.4", effort: "high")
            ),
        ]
        let query = OrbieQueryService(
            orbie: .init(paths: f.paths, hostID: f.hostID),
            orbiters: .init(paths: f.paths, hostID: f.hostID),
            interaction: f.interaction,
            workflows: { nil },
            inspect: { $0 },
            tabPanes: { panes },
            tabModels: { cached }
        )

        func readModels() async throws -> (discover: JSONValue?, tabs: JSONValue?) {
            let discovered = await query.handle(.init(id: "d", method: "orbie.agents.discover", params: ["query": .string("worker")]), peer: x.peer)
            let listed = await query.handle(.init(id: "t", method: "orbie.tabs.list", params: ["room": .string("Work")]), peer: x.peer)
            guard
                case let .array(agents)? = discovered.result?["agents"], case let .object(agent)? = agents.first,
                case let .array(tabs)? = listed.result?["tabs"], case let .object(tab)? = tabs.first else {
                throw AgentWorkflowError("Missing discover or tab entry")
            }
            return (agent["modelSelection"], tab["modelSelection"])
        }

        // Exact plugin + runtime + conversation match surfaces cached modelSelection in both endpoints.
        let initial = try await readModels()
        #expect(initial.discover == .object(["model": .string("gpt-5.4"), "effort": .string("high")]))
        #expect(initial.tabs == .object(["model": .string("gpt-5.4"), "effort": .string("high")]))

        // Switching native conversation in the same pane/process must omit the stale modelSelection.
        let index = try #require(f.observations.firstIndex { $0.workspacePane == identity })
        let originalConversation = f.observations[index].conversationID
        f.observations[index].conversationID = UUID().uuidString
        let afterConversationSwitch = try await readModels()
        #expect(afterConversationSwitch.discover == nil && afterConversationSwitch.tabs == nil)

        // Restarting the process in the same pane (runtimeID change) must also omit stale modelSelection.
        f.observations[index].conversationID = originalConversation
        let originalRuntime = f.observations[index].processRuntimeID
        f.observations[index].processRuntimeID = "501:999:200:0"
        let afterRestart = try await readModels()
        #expect(afterRestart.discover == nil && afterRestart.tabs == nil)

        // Changing the plugin in the same pane must also omit stale modelSelection.
        f.observations[index].processRuntimeID = originalRuntime
        f.observations[index].pluginID = "claude-code"
        let afterPluginChange = try await readModels()
        #expect(afterPluginChange.discover == nil && afterPluginChange.tabs == nil)

        try await f.cleanup()
    }

    @Test
    func discoverAndTabsListExposeRoomMetadataGuardStaleGitAndSupportLegacyJSON() async throws {
        let x = try await OrbieManagementTests.Fixture()
        let f = x.f
        let projectDir = f.root.appendingPathComponent("ctrlx-repo").path
        let homeDir = f.root.appendingPathComponent("fake-home").path
        let recycledDir = f.root.appendingPathComponent("recycled").path
        let projectPane = try f.create(UUID(), pluginID: "codex", title: "worker", directory: projectDir)
        let maintenancePane = try f.create(UUID(), pluginID: "codex", title: "ops", directory: homeDir)
        let recycledPane = try f.create(UUID(), pluginID: "codex", title: "stale", directory: recycledDir)
        let live = try await f.catalog.snapshot(refresh: true)
        let projectWorker = try #require(live.first { $0.workspacePane == projectPane })
        let maintenanceWorker = try #require(live.first { $0.workspacePane == maintenancePane })
        let recycledWorker = try #require(live.first { $0.workspacePane == recycledPane })

        var panes: [String: PaneState] = [
            projectWorker.paneID: PaneState(
                paneId: projectWorker.paneID,
                sessionName: "AlphaWorkspace",
                currentPath: projectDir,
                windowName: "worker",
                customDescription: "Auth refactor",
                gitBranch: "feat/auth",
                gitWorktreePath: projectDir,
                workspaceIdentity: projectWorker.workspacePane
            ),
            maintenanceWorker.paneID: PaneState(
                paneId: maintenanceWorker.paneID,
                sessionName: "Orbie",
                currentPath: homeDir,
                windowName: "ops",
                customDescription: "Local Mac cleanup and brew maintenance",
                gitBranch: nil,
                gitWorktreePath: nil,
                workspaceIdentity: maintenanceWorker.workspacePane,
                orbieHostID: f.hostID
            ),
            recycledWorker.paneID: PaneState(
                paneId: recycledWorker.paneID,
                sessionName: "OldRoom",
                currentPath: recycledDir,
                windowName: "stale",
                customDescription: "Should not leak across recycled pane",
                gitBranch: "old-branch",
                gitWorktreePath: recycledDir,
                workspaceIdentity: WorkspacePaneIdentity(
                    serverID: recycledWorker.workspacePane.serverID,
                    sessionID: UUID(),
                    windowID: UUID(),
                    paneID: UUID()
                )
            ),
        ]

        let box = SendablePaneBox(panes)
        let query = OrbieQueryService(
            orbie: .init(paths: f.paths, hostID: f.hostID),
            orbiters: .init(paths: f.paths, hostID: f.hostID),
            interaction: f.interaction,
            workflows: { nil },
            inspect: { $0 },
            tabPanes: { box.value }
        )

        // 1. Discover exposes room, customDescription, inOrbieRoom, and git metadata for matching panes.
        let discoveredAll = await query.handle(.init(id: "d-all", method: "orbie.agents.discover", params: [:]), peer: x.peer)
        guard case let .array(allAgents)? = discoveredAll.result?["agents"] else {
            Issue.record("Missing discover agents array")
            return
        }
        let projectEntry = try #require(allAgents.compactMap { entry -> [String: JSONValue]? in
            guard case let .object(obj) = entry, obj["title"] == .string("worker") else { return nil }
            return obj
        }.first)
        #expect(projectEntry["room"] == .string("AlphaWorkspace"))
        #expect(projectEntry["customDescription"] == .string("Auth refactor"))
        #expect(projectEntry["inOrbieRoom"] == .bool(false))
        #expect(projectEntry["gitWorktreePath"] == .string(projectDir))
        #expect(projectEntry["gitBranch"] == .string("feat/auth"))

        let maintenanceEntry = try #require(allAgents.compactMap { entry -> [String: JSONValue]? in
            guard case let .object(obj) = entry, obj["title"] == .string("ops") else { return nil }
            return obj
        }.first)
        #expect(maintenanceEntry["room"] == .string("Orbie"))
        #expect(maintenanceEntry["customDescription"] == .string("Local Mac cleanup and brew maintenance"))
        #expect(maintenanceEntry["inOrbieRoom"] == .bool(true))
        #expect(maintenanceEntry["gitWorktreePath"] == nil && maintenanceEntry["gitBranch"] == nil)

        // Recycled pane with mismatched workspaceIdentity must not inherit stale room/description/git metadata.
        let recycledEntry = try #require(allAgents.compactMap { entry -> [String: JSONValue]? in
            guard case let .object(obj) = entry, obj["title"] == .string("stale") else { return nil }
            return obj
        }.first)
        #expect(recycledEntry["room"] == nil && recycledEntry["customDescription"] == nil && recycledEntry["inOrbieRoom"] == nil)
        #expect(recycledEntry["gitWorktreePath"] == nil && recycledEntry["gitBranch"] == nil)

        // 2. Discover --query matches both Room name and customDescription.
        let byDescription = await query.handle(.init(id: "d-desc", method: "orbie.agents.discover", params: ["query": .string("brew maintenance")]), peer: x.peer)
        guard case let .array(descAgents)? = byDescription.result?["agents"], descAgents.count == 1, case let .object(descMatch) = descAgents[0] else {
            Issue.record("Expected discover --query to match customDescription")
            return
        }
        #expect(descMatch["title"] == .string("ops"))

        let byRoom = await query.handle(.init(id: "d-room", method: "orbie.agents.discover", params: ["query": .string("AlphaWorkspace")]), peer: x.peer)
        guard case let .array(roomAgents)? = byRoom.result?["agents"], roomAgents.count == 1, case let .object(roomMatch) = roomAgents[0] else {
            Issue.record("Expected discover --query to match room name")
            return
        }
        #expect(roomMatch["title"] == .string("worker"))

        // 3. tabs.list exposes inOrbieRoom and git metadata for matching directory, and skips recycled panes.
        let tabsReply = await query.handle(.init(id: "t-all", method: "orbie.tabs.list", params: [:]), peer: x.peer)
        guard case let .array(listedTabs)? = tabsReply.result?["tabs"] else {
            Issue.record("Missing tabs list")
            return
        }
        #expect(listedTabs.count == 2)
        let projectTab = try #require(listedTabs.compactMap { entry -> [String: JSONValue]? in
            guard case let .object(obj) = entry, obj["title"] == .string("worker") else { return nil }
            return obj
        }.first)
        #expect(projectTab["inOrbieRoom"] == .bool(false))
        #expect(projectTab["gitWorktreePath"] == .string(projectDir))
        #expect(projectTab["gitBranch"] == .string("feat/auth"))

        let opsTab = try #require(listedTabs.compactMap { entry -> [String: JSONValue]? in
            guard case let .object(obj) = entry, obj["title"] == .string("ops") else { return nil }
            return obj
        }.first)
        #expect(opsTab["inOrbieRoom"] == .bool(true))
        #expect(opsTab["gitWorktreePath"] == nil && opsTab["gitBranch"] == nil)

        // 4. Directory change: when pane.currentPath diverges from live instance.workingDirectory,
        //    both discover and tabs.list must omit stale gitWorktreePath and gitBranch.
        panes[projectWorker.paneID]?.currentPath = f.root.appendingPathComponent("other-dir").path
        box.value = panes
        let afterMoveDiscover = await query.handle(.init(id: "d-moved", method: "orbie.agents.discover", params: ["query": .string("worker")]), peer: x.peer)
        let afterMoveTabs = await query.handle(.init(id: "t-moved", method: "orbie.tabs.list", params: ["room": .string("AlphaWorkspace")]), peer: x.peer)
        guard
            case let .array(movedAgents)? = afterMoveDiscover.result?["agents"], case let .object(movedAgent)? = movedAgents.first,
            case let .array(movedTabs)? = afterMoveTabs.result?["tabs"], case let .object(movedTab)? = movedTabs.first else {
            Issue.record("Missing moved entries")
            return
        }
        #expect(movedAgent["gitWorktreePath"] == nil && movedAgent["gitBranch"] == nil)
        #expect(movedTab["gitWorktreePath"] == nil && movedTab["gitBranch"] == nil)

        // Missing pane.currentPath (nil) also treats git metadata as unknown and omits it.
        panes[projectWorker.paneID]?.currentPath = nil
        box.value = panes
        let afterNilPath = await query.handle(.init(id: "d-nil", method: "orbie.agents.discover", params: ["query": .string("worker")]), peer: x.peer)
        guard case let .array(nilPathAgents)? = afterNilPath.result?["agents"], case let .object(nilPathAgent)? = nilPathAgents.first else {
            Issue.record("Missing nil-path discover entry")
            return
        }
        #expect(nilPathAgent["gitWorktreePath"] == nil && nilPathAgent["gitBranch"] == nil)

        // 5. Wire compatibility: legacy discover JSON without new fields decodes cleanly, and
        //    new discover JSON with all new fields round-trips and matches live instances.
        let newEncoded = try JSONEncoder().encode(JSONValue.object(projectEntry))
        let decodedNew = try JSONDecoder().decode(OrbieDiscoveredAgent.self, from: newEncoded)
        #expect(decodedNew.room == "AlphaWorkspace" && decodedNew.customDescription == "Auth refactor" && decodedNew.inOrbieRoom == false)
        #expect(decodedNew.gitWorktreePath == projectDir && decodedNew.gitBranch == "feat/auth")
        #expect(decodedNew.matches(projectWorker))

        var legacyObject = projectEntry
        for key in ["room", "customDescription", "inOrbieRoom", "gitWorktreePath", "gitBranch"] {
            legacyObject[key] = nil
        }
        let legacyEncoded = try JSONEncoder().encode(JSONValue.object(legacyObject))
        let decodedLegacy = try JSONDecoder().decode(OrbieDiscoveredAgent.self, from: legacyEncoded)
        #expect(decodedLegacy.room == nil && decodedLegacy.customDescription == nil && decodedLegacy.inOrbieRoom == nil)
        #expect(decodedLegacy.gitWorktreePath == nil && decodedLegacy.gitBranch == nil)
        #expect(decodedLegacy.matches(projectWorker))

        try await f.cleanup()
    }
}

final private class SendablePaneBox: @unchecked Sendable {
    var value: [String: PaneState]
    init(_ value: [String: PaneState]) {
        self.value = value
    }
}
