import CodexPluginCore
import ConcurrencyExtras
import CryptoKit
import CtrlxCore
import CtrlxEncryption
import CtrlxLoopbackTestSupport
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxServerWorkflowsTestSupport
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows

@MainActor
struct OrbieManagementTests {
    @MainActor
    final class Fixture {
        let f: AgentInteractionTestSupport
        let main: OrbieService
        let orbiters: OrbiterService
        let workflowStore: AgentWorkflowStore
        let workflow: AgentWorkflowService
        let query: OrbieQueryService
        let peer: PluginIngressPeer
        init(
            nativeChat: Bool = false,
            homeDirectory: @escaping @Sendable () -> String = { FileManager.default.homeDirectoryForCurrentUser.path },
            tabPanes: @escaping @Sendable () async -> [String: PaneState] = { [:] },
            livePaneSnapshot: @escaping @Sendable () async throws -> AgentWorkflowLivePaneSnapshot = { .init() },
            schedules: @escaping () -> AgentScheduleService? = { nil },
            engines: @escaping (OrbieEnginesQuery) async throws -> JSONValue = { _ in .array([]) },
            validateLaunchModel: @escaping (String, String?, String?, AgentModelSelection) async throws -> AgentModelSelection = { _, _, _, selection in selection }
        ) async throws {
            let f = try await AgentInteractionTestSupport(nativeChat: nativeChat)
            self.f = f
            let main = await f.orbie()
            self.main = main
            try await main.create(pluginID: "codex", providerID: nil)
            let current = try #require(main.instance)
            self.peer = try #require(PluginIngressPeer.capture(peerPID: current.processID, userID: 501) { pid in
                .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            })
            let orbiters = await f.orbiters()
            self.orbiters = orbiters
            let store = AgentWorkflowStore(fileURL: f.root.appendingPathComponent("workflows.json"), hostID: f.hostID)
            self.workflowStore = store
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in await f.observations },
                schedule: { _ in },
                livePaneSnapshot: livePaneSnapshot,
                hostHomeDirectory: homeDirectory
            )
            self.workflow = service
            let management = OrbieManagementService(
                orbiters: orbiters,
                interaction: f.interaction,
                workflows: { service },
                schedules: schedules,
                vocabulary: .fileBacked(url: f.root.appendingPathComponent("vocabulary.json")),
                homeDirectory: homeDirectory,
                engines: engines,
                validateLaunchModel: validateLaunchModel
            )
            self.query = OrbieQueryService(
                orbie: .init(paths: f.paths, hostID: f.hostID),
                orbiters: .init(paths: f.paths, hostID: f.hostID),
                interaction: f.interaction,
                workflows: { try await service.snapshot() },
                inspect: { $0 },
                tabPanes: tabPanes,
                manage: { request, caller in
                    try await management.handle(request, caller: caller)
                }
            )
        }

        func makeResume() async -> AgentMessageAutoResume {
            let x = self
            return AgentMessageAutoResume(file: x.f.root.appendingPathComponent("automatic-resume.json"), store: await x.f.interaction.store, eligible: { _ in true }, restart: { failed, retryID, resumed in
                try await Task { @MainActor in
                    let claim = x.f.gate.claim(paneID: failed.instance.paneID)
                    let index = try #require(x.f.observations.firstIndex { $0.matchesProcess(failed.instance) })
                    x.f.observations[index].processID += 1_000
                    x.f.observations[index].processRuntimeID = "501:\(x.f.observations[index].processID):100:0"
                    let live = try #require(try await x.f.catalog.snapshot(refresh: true).first { $0.agentID == failed.agentID })
                    try await resumed()
                    try await x.orbiters.retryAfterResume(failed, retryID: retryID, live: live, claim: claim)
                }.value
            }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        }

        func enableVocabulary() async throws {
            var bot = OrbiterBot()
            bot.name = "Vocabulary"
            bot.kind = .vocabulary
            bot.instructions = "Collect explicit terms"
            try await orbiters.saveBot(bot)
        }

        func call(_ method: String, _ params: [String: JSONValue] = [:]) async -> JSONRPCResponse {
            await query.handle(.init(id: UUID().uuidString, method: "orbie." + method, params: params), peer: peer)
        }

        func create(_ token: UUID = UUID(), title: String = "Expert") async throws -> String {
            let response = await call("agents.create", ["requestID": .string(token.uuidString), "title": .string(title), "goal": .string("Inspect changes"), "directory": .string(f.root.path), "pluginID": .string("codex")])
            #expect(response.ok, "\(response.error?.message ?? "")")
            return try #require(response.result?["id"]?.stringValue)
        }

        func target(_ id: String) throws -> [String: JSONValue] {
            let record = try #require(orbiters.record(forChatID: id))
            let instance = try #require(orbiters.currentInstance(record))
            return ["id": .string(id), "conversationID": .string(instance.conversationID), "runtimeID": .string(instance.processRuntimeID)]
        }

        func discover(_ title: String) async throws -> [String: JSONValue] {
            let reply = await call("agents.discover", ["query": .string(title)])
            guard case let .array(entries)? = reply.result?["agents"], entries.count == 1, case let .object(entry) = entries[0] else {
                throw AgentWorkflowError("Expected one discovered Agent for \(title).")
            }
            return entry
        }

        func forkParameters(_ source: [String: JSONValue]) -> [String: JSONValue] {
            var p = source.filter { ["id", "conversationID", "runtimeID"].contains($0.key) }
            p["requestID"] = .string(UUID().uuidString)
            p["title"] = .string("Child")
            p["directory"] = .string(f.root.path)
            return p
        }
    }

    @Test
    func builtInPresetListingShowAndReadOnlyGuardsReplaceTemplateDiscovery() async throws {
        let x = try await Fixture()
        let removedTemplates = await x.call("workflows.templates")
        #expect(!removedTemplates.ok)
        let removedTemplate = await x.call("workflows.template", ["scenario": .string("release")])
        #expect(!removedTemplate.ok)

        let list = await x.call("workflows.list")
        #expect(list.ok)
        guard case let .array(definitions)? = list.result?["workflows"] else {
            Issue.record("Missing built-in workflow definitions")
            return
        }
        #expect(definitions.count == 8)
        for item in definitions {
            guard case let .object(entry) = item else {
                Issue.record("Expected definition object")
                continue
            }
            #expect(entry["isBuiltIn"] == .bool(true))
            #expect(entry["revision"] == .int(AgentWorkflowScenario.currentVersion))
        }
        for scenario in AgentWorkflowScenario.allCases {
            let presetID = scenario.presetID
            let shown = await x.call("workflows.show", ["id": .string(presetID.uuidString)])
            #expect(shown.ok)
            let raw = try #require(shown.result?["definition"])
            let decoded = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONEncoder().encode(raw))
            #expect(decoded.id == presetID && decoded.isBuiltIn == true && decoded.agentTargets == nil && decoded.agentLaunchSpecs == nil)
            #expect(decoded.template?.scenarioID == scenario.id && decoded.template?.version == AgentWorkflowScenario.currentVersion)
            // R14: Built-in presets are read-only for both validate and save, while duplicated copies validate cleanly.
            #expect(!(await x.call("workflows.validate", ["definition": raw]).ok))
            let duplicated = try scenario.definition(hostID: decoded.hostID)
            let duplicatedJSON = try OrbieAPIParameters.encode(duplicated)
            #expect(await x.call("workflows.validate", ["definition": duplicatedJSON]).ok)
            let saveBuiltIn = await x.call("workflows.save", ["definition": raw])
            #expect(!saveBuiltIn.ok)
        }
        #expect(await !x.call("workflows.decideApproval").ok)
        // Built-in presets are served dynamically and never persisted to ledger.json.
        let snapshot = try await x.workflow.snapshot()
        #expect(snapshot.definitions.isEmpty && snapshot.runs.isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func orbieWorkflowsShowAndStartSupportAcceptanceOptionAndRejectUnsupportedPreset() async throws {
        let x = try await Fixture()
        defer { Task { try? await x.f.cleanup() } }
        let hotfixID = AgentWorkflowScenario.hotfix.presetID

        // 1. orbie.workflows.show with acceptance: true expands 3rd QA role with deterministic qaRoleID.
        let shown = await x.call("workflows.show", ["id": .string(hotfixID.uuidString), "acceptance": .bool(true)])
        #expect(shown.ok, "\(shown.error?.message ?? "")")
        let rawDef = try #require(shown.result?["definition"])
        let decoded = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONEncoder().encode(rawDef))
        #expect(decoded.agents.count == 3)
        #expect(decoded.agents[2] == AgentWorkflowParticipant(agentInstanceID: AgentWorkflowScenario.hotfix.qaRoleID, name: "QA"))
        #expect(decoded.usesAcceptanceFeature)

        // 2. Non-development preset rejects acceptance: true on show.
        let badShow = await x.call("workflows.show", ["id": .string(AgentWorkflowScenario.release.presetID.uuidString), "acceptance": .bool(true)])
        #expect(!badShow.ok)

        // 3. orbie.workflows.start with acceptance: true accepts 3rd QA role launch spec and starts 3-role run.
        let workDir = x.f.root.appendingPathComponent("work-acceptance").path
        let launchSpecs: JSONValue = .object([
            AgentWorkflowScenario.hotfix.leadRoleID.uuidString: .object([
                "pluginID": .string("codex"), "destination": .string("newRoom"), "workingDirectory": .string(workDir),
            ]),
            AgentWorkflowScenario.hotfix.reviewerRoleID.uuidString: .object([
                "pluginID": .string("codex"), "destination": .string("newRoom"), "workingDirectory": .string(workDir),
            ]),
            AgentWorkflowScenario.hotfix.qaRoleID.uuidString: .object([
                "pluginID": .string("codex"), "destination": .string("newRoom"), "workingDirectory": .string(workDir),
            ]),
        ])
        let started = await x.call("workflows.start", [
            "id": .string(hotfixID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))),
            "roomID": .string(UUID().uuidString),
            "acceptance": .bool(true),
            "commit": .bool(true),
            "roleLaunchSpecs": launchSpecs,
        ])
        #expect(started.ok, "\(started.error?.message ?? "")")
        let run = try #require(try await x.workflow.snapshot().runs.first)
        #expect(run.definition.agents.count == 3)
        #expect(run.definition.usesAcceptanceFeature)
        #expect(run.definition.nodes.last?.name == "Commit")
        #expect(run.presetOptions == .init(commit: true, acceptance: true))
    }

    @Test(arguments: ["none", "native-failure", "auth-reply"])
    func builtInVocabularyOwnsInstructionsAndVerifiesResultBeforeApplying(recoveryMode: String) async throws {
        let x = try await Fixture()
        try await x.enableVocabulary()
        let requestID = UUID(), messageID = UUID()
        let input = VocabularyOrbiterInput(sourceID: "preset-acceptance", kind: .acceptanceTest, terms: ["Orbie", "欧比", "Orbie"], aliases: ["欧比": "Orbie"])
        let p: [String: JSONValue] = try ["requestID": .string(requestID.uuidString), "messageID": .string(messageID.uuidString), "pluginID": .string("codex"), "input": OrbieAPIParameters.encode(input)]
        let preset = await x.call("vocabulary.preset")
        #expect(preset.ok && preset.result?["id"] == .string("vocabulary"))
        let start = await x.call("vocabulary.collect", p)
        #expect(start.ok, "\(start.error?.message ?? "")")
        let id = try #require(start.result?["id"]?.stringValue)
        #expect(await x.call("vocabulary.collect", p).ok)
        #expect(x.f.launches.count == 2 && x.f.writes.count == 1)
        let record = try #require(x.orbiters.record(forChatID: id))
        #expect(record.creation?.vocabularyTask?.input == input)
        let directory = x.f.paths.orbiterDirectory(requestID)
        #expect(record.directory == directory.path)
        for name in ["AGENTS.md", "CLAUDE.md"] {
            #expect(try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) == VocabularyOrbiterTask.instructions)
        }
        #expect(try JSONDecoder().decode(VocabularyOrbiterInput.self, from: Data(contentsOf: directory.appendingPathComponent("INPUT.json"))) == input)
        let show = await x.call("agents.show", ["id": .string(id)])
        if case let .object(agent)? = show.result?["agent"] {
            #expect(agent["presetID"] == .string("vocabulary"))
        }
        let proposal = VocabularyCollection(sourceID: input.sourceID, kind: .acceptanceTest, words: [.init(term: "Orbie", originalTerms: ["欧比", "Orbie"], aliases: ["欧比"])])
        try JSONEncoder().encode(proposal).write(to: directory.appendingPathComponent("COLLECTION.json"))
        try "One canonical word; proposed, not yet applied.".write(to: directory.appendingPathComponent("RESULT.md"), atomically: true, encoding: .utf8)
        let apply: [String: JSONValue] = ["id": .string(id), "messageID": .string(messageID.uuidString)]
        #expect(await !x.call("vocabulary.applyResult", apply).ok)
        let message = try #require(try await x.f.interaction.store.message(messageID))
        if recoveryMode == "none" {
            try await x.f.complete(message)
        } else {
            let authError = "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again."
            try await x.f.complete(message, answer: authError, failure: recoveryMode == "native-failure")
            let original = try #require(try await x.f.interaction.store.message(messageID))
            let recovery = await x.makeResume()
            await recovery.completed(original)
            await recovery.completed(original)
            let saved = try #require(try await x.f.interaction.store.message(messageID))
            #expect(saved.status == original.status && saved.nativeEvent == original.nativeEvent)
            #expect(saved.recovery?.phase == .completed)
            let retryID = try #require(saved.recovery?.retryMessageID)
            #expect(x.orbiters.record(forChatID: id)?.messageIDs.last == retryID)
            #expect(x.orbiters.vocabularyBot?.messageIDs.last == retryID && x.orbiters.vocabularyBot?.agentID == nil)
            #expect(await !x.call("vocabulary.applyResult", apply).ok)
            let retry = try #require(try await x.f.interaction.store.message(retryID))
            try await x.f.complete(retry)
            #expect(await !x.call("vocabulary.applyResult", ["id": .string(id), "messageID": .string(retryID.uuidString)]).ok)
        }
        let updated = await x.call("vocabulary.applyResult", apply)
        #expect(updated.ok, "\(updated.error?.message ?? "")")
        #expect(await x.call("vocabulary.applyResult", apply).result == updated.result)
        #expect(await x.call("vocabulary.show").result == updated.result)
        let snapshot = await x.call("vocabulary.snapshot")
        let value = try #require(snapshot.result?["snapshot"])
        let decoded = try JSONDecoder().decode(VoiceInputVocabulary.Snapshot.self, from: JSONEncoder().encode(value))
        #expect(decoded.terms.contains("Orbie") && decoded.aliasHints == ["欧比 → Orbie"])
        let saved = try await PersonalVocabularyClient.fileBacked(url: x.f.root.appendingPathComponent("vocabulary.json")).read()
        let entry = try #require(saved.entries.first)
        #expect(saved.entries.count == 1 && entry.sources.count == 1)
        #expect(entry.sources.first?.kind == .acceptanceTest)
        var changed = p
        changed["messageID"] = .string(UUID().uuidString)
        #expect(await !x.call("vocabulary.collect", changed).ok)
        #expect(x.f.launches.count == 2 && x.f.writes.count == (recoveryMode == "none" ? 1 : 2))
        try await x.f.cleanup()
    }

    @Test(arguments: ["pending", "failed", "missing-native", "unrelated-message", "wrong-conversation", "foreign-role", "wrong-backlink", "wrong-text"])
    func vocabularyRejectsUnverifiedOrUnrelatedRecovery(kind: String) async throws {
        let x = try await Fixture()
        try await x.enableVocabulary()
        let requestID = UUID(), messageID = UUID(), retryID = UUID()
        let input = VocabularyOrbiterInput(sourceID: "recovery-validation", terms: ["Orbie"])
        let params: [String: JSONValue] = try ["requestID": .string(requestID.uuidString), "messageID": .string(messageID.uuidString), "pluginID": .string("codex"), "input": OrbieAPIParameters.encode(input)]
        let start = await x.call("vocabulary.collect", params)
        let id = try #require(start.result?["id"]?.stringValue)
        let original = try #require(try await x.f.interaction.store.message(messageID))
        try await x.f.complete(original, answer: "Authentication failed", failure: true)
        let target = kind == "foreign-role" ? try await x.create() : id
        try await x.orbiters.send(target, text: kind == "wrong-text" ? "An unrelated follow-up" : original.text, messageID: retryID, automaticRetryOf: kind == "foreign-role" || kind == "unrelated-message" ? nil : messageID)
        try await x.f.interaction.store.update(messageID) { $0.recovery = .init(retryMessageID: retryID, phase: .completed) }
        if kind != "pending" {
            let retry = try #require(try await x.f.interaction.store.message(retryID))
            try await x.f.complete(retry, failure: kind == "failed")
        }
        try await x.f.interaction.store.update(retryID) {
            if kind == "missing-native" {
                $0.nativeEvent = nil
            }
            if kind == "wrong-conversation" {
                $0.instance.conversationID = "another-conversation"
            }
            if kind == "wrong-backlink" {
                $0.retryOf = UUID()
            }
        }
        let directory = x.f.paths.orbiterDirectory(requestID)
        try JSONEncoder().encode(input.expectedCollection()).write(to: directory.appendingPathComponent("COLLECTION.json"))
        try "A valid proposal still needs its verified task completion.".write(to: directory.appendingPathComponent("RESULT.md"), atomically: true, encoding: .utf8)
        #expect(await !x.call("vocabulary.applyResult", ["id": .string(id), "messageID": .string(messageID.uuidString)]).ok)
        #expect(!FileManager.default.fileExists(atPath: x.f.root.appendingPathComponent("vocabulary.json").path))
        try await x.f.cleanup()
    }

    @Test
    func presetCollectionStartingAndLostCreationResponsesKeepRequestIdentity() async throws {
        let x = try await Fixture()
        try await x.enableVocabulary()
        let requestID = UUID(), messageID = UUID()
        let p: [String: JSONValue] = try ["requestID": .string(requestID.uuidString), "messageID": .string(messageID.uuidString), "pluginID": .string("codex"), "input": OrbieAPIParameters.encode(VocabularyOrbiterInput(sourceID: "late-ready", terms: ["Orbie"]))]
        x.f.newConversationHasIdentity = false
        x.f.lostCreateReply = true
        #expect(await !x.call("vocabulary.collect", p).ok)
        x.f.lostCreateReply = false
        x.f.beforeScan = { [f = x.f] in
            for i in f.observations.indices where f.observations[i].displayName != "Orbie" {
                f.observations[i].readiness = .busy
            }
        }
        let pending = await x.call("vocabulary.collect", p)
        #expect(pending.ok && pending.result?["message"] == .null)
        #expect(x.f.launches.count == 2 && x.f.writes.isEmpty)
        x.f.beforeScan = nil
        let index = try #require(x.f.observations.indices.last)
        x.f.observations[index].readiness = .ready
        #expect(await x.call("vocabulary.collect", p).ok)
        #expect(await x.call("vocabulary.collect", p).ok)
        #expect(x.f.launches.count == 2 && x.f.writes.count == 1)
        let saved = try #require(try await x.f.interaction.store.message(messageID))
        #expect(saved.instance.conversationID.isEmpty && saved.text == VocabularyOrbiterTask.prompt)
        try await x.f.cleanup()
    }

    @Test(arguments: ["word", "source", "kind", "scope", "report", "symlink", "oversize"])
    func presetRejectsChangedOrUnsafeOutputsBeforeUpdating(kind: String) async throws {
        let x = try await Fixture()
        try await x.enableVocabulary()
        let token = UUID(), mid = UUID()
        let input = VocabularyOrbiterInput(sourceID: "strict-input", terms: ["Orbie"])
        let p: [String: JSONValue] = try ["requestID": .string(token.uuidString), "messageID": .string(mid.uuidString), "pluginID": .string("codex"), "input": OrbieAPIParameters.encode(input)]
        let started = await x.call("vocabulary.collect", p)
        let id = try #require(started.result?["id"]?.stringValue)
        let message = try #require(try await x.f.interaction.store.message(mid))
        try await x.f.complete(message)
        let directory = x.f.paths.orbiterDirectory(token)
        let result = directory.appendingPathComponent("COLLECTION.json")
        let proposal = VocabularyCollection(sourceID: kind == "source" ? "other" : input.sourceID, kind: kind == "kind" ? .acceptanceTest : .explicitCollection, projectDirectory: kind == "scope" ? "/other-project" : nil, words: [.init(term: kind == "word" ? "Invented" : "Orbie", originalTerms: ["Orbie"])])
        try JSONEncoder().encode(proposal).write(to: result)
        if kind != "report" {
            try "Proposal ready".write(to: directory.appendingPathComponent("RESULT.md"), atomically: true, encoding: .utf8)
        }
        if kind == "symlink" {
            let other = x.f.root.appendingPathComponent("other.json")
            try FileManager.default.moveItem(at: result, to: other)
            try FileManager.default.createSymbolicLink(at: result, withDestinationURL: other)
        }
        if kind == "oversize" {
            try Data(repeating: 32, count: 65_537).write(to: result)
        }
        let applied = await x.call("vocabulary.applyResult", ["id": .string(id), "messageID": .string(mid.uuidString)])
        #expect(!applied.ok)
        #expect(!FileManager.default.fileExists(atPath: x.f.root.appendingPathComponent("vocabulary.json").path))
        try await x.f.cleanup()
    }

    @Test
    func presetAcceptsValidExpandedUnicodeResultAboveInputByteLimit() async throws {
        let x = try await Fixture()
        try await x.enableVocabulary()
        let token = UUID(), mid = UUID()
        let terms = (0..<64).map { String(repeating: "𠀀", count: 62) + String(format: "%02d", $0) }
        let input = VocabularyOrbiterInput(sourceID: "unicode-boundary", terms: terms)
        let p: [String: JSONValue] = try ["requestID": .string(token.uuidString), "messageID": .string(mid.uuidString), "pluginID": .string("codex"), "input": OrbieAPIParameters.encode(input)]
        let started = await x.call("vocabulary.collect", p)
        let id = try #require(started.result?["id"]?.stringValue)
        let message = try #require(try await x.f.interaction.store.message(mid))
        try await x.f.complete(message)
        let collection = VocabularyCollection(sourceID: input.sourceID, kind: .explicitCollection, words: terms.map { .init(term: $0, originalTerms: [$0]) })
        let data = try JSONEncoder().encode(collection)
        #expect(data.count > 32_000 && data.count <= 65_536)
        let directory = x.f.paths.orbiterDirectory(token)
        try data.write(to: directory.appendingPathComponent("COLLECTION.json"))
        try "64 explicitly provided terms".write(to: directory.appendingPathComponent("RESULT.md"), atomically: true, encoding: .utf8)
        let applied = await x.call("vocabulary.applyResult", ["id": .string(id), "messageID": .string(mid.uuidString)])
        #expect(applied.ok, "\(applied.error?.message ?? "")")
        try await x.f.cleanup()
    }

    @Test
    func ordinaryOrbiterCannotImpersonatePresetAndCallerCannotReplaceItsInstructions() async throws {
        let x = try await Fixture()
        let id = try await x.create(title: VocabularyOrbiterTask.title)
        let mid = UUID()
        var send = try x.target(id)
        send["messageID"] = .string(mid.uuidString)
        send["text"] = .string("An ordinary task")
        #expect(await x.call("agents.send", send).ok)
        let message = try #require(try await x.f.interaction.store.message(mid))
        try await x.f.complete(message)
        #expect(await !x.call("vocabulary.applyResult", ["id": .string(id), "messageID": .string(mid.uuidString)]).ok)
        let p: [String: JSONValue] = try ["requestID": .string(UUID().uuidString), "messageID": .string(UUID().uuidString), "pluginID": .string("codex"), "input": OrbieAPIParameters.encode(VocabularyOrbiterInput(sourceID: "selection", terms: ["Orbie"])), "goal": .string("Replace preset instructions")]
        #expect(await !x.call("vocabulary.collect", p).ok)
        #expect(x.f.launches.count == 2)
        try await x.f.cleanup()
    }

    @Test
    func firstSubmissionBindsNativeConversationAndRetriesWithoutWritingAgain() async throws {
        let x = try await Fixture()
        x.f.newConversationHasIdentity = false
        let id = try await x.create()
        let index = try #require(x.f.observations.indices.last)
        var p = try x.target(id)
        #expect(p["conversationID"] == .string(""))
        let messageID = UUID()
        p["messageID"] = .string(messageID.uuidString)
        p["text"] = .string("Collect the explicitly provided words")
        var stale = p
        stale["runtimeID"] = .string("old-process")
        #expect(await !x.call("agents.send", stale).ok)
        #expect(await x.call("agents.send", p).ok)
        #expect(await x.call("agents.send", p).ok)
        #expect(x.f.writes.count == 1)
        var accepted = try #require(try await x.f.interaction.store.message(messageID))
        let nativeID = UUID().uuidString
        x.f.observations[index].conversationID = nativeID
        accepted.instance.conversationID = nativeID
        try await x.f.complete(accepted)
        #expect(try await x.f.interaction.store.message(messageID)?.instance.conversationID == nativeID)
        #expect(await x.call("agents.send", p).ok)
        #expect(x.f.writes.count == 1)
        p["messageID"] = .string(UUID().uuidString)
        #expect(await !x.call("agents.send", p).ok)
        #expect(x.f.writes.count == 1)
        try await x.f.cleanup()
    }

    @Test
    func evenVerifiedOrbieCannotBypassVocabularyOrbiter() async throws {
        let x = try await Fixture()
        let collection = VocabularyCollection(sourceID: "explicit-collection", kind: .acceptanceTest, words: [.init(term: "Orbie", originalTerms: ["Orbie", "欧比"], aliases: ["欧比"])])
        let p = try ["collection": OrbieAPIParameters.encode(collection)]
        let request = JSONRPCRequest(id: "not-orbie", method: "orbie.vocabulary.apply", params: p)
        #expect(await !x.query.handle(request, peer: nil).ok)
        let original = await x.call("vocabulary.show")
        #expect(original.ok)
        #expect(!OrbieQueryService.methods.contains("orbie.vocabulary.apply"))
        #expect(await !x.call("vocabulary.apply", p).ok)
        #expect(await x.call("vocabulary.show").result == original.result)
        try await x.f.cleanup()
    }

    @Test
    func publishedDefinitionExampleResolvesStableTargets() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("plugin/ctrlx/skills/ctrlx-cli/references/workflow-example.json")
        let definition = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: Data(contentsOf: file))
        try AgentWorkflowWire.validate(definition)
        let participant = try #require(definition.nodes.first?.agentInstanceID)
        #expect(definition.agentTargets?[participant]?.hostID == definition.hostID)
        #expect(definition.agentTargets?.count == 1)
    }

    @Test
    func trackedDelegationIsIdempotentAndPreservesUIDraft() async throws {
        let x = try await Fixture()
        let token = UUID()
        let id = try await x.create(token)
        #expect(try await x.create(token) == id)
        #expect(x.f.launches.count == 2 && x.f.writes.isEmpty)
        let changed = await x.call("agents.create", ["requestID": .string(token.uuidString), "title": .string("Other"), "goal": .string("Inspect changes"), "directory": .string(x.f.root.path), "pluginID": .string("codex")])
        #expect(!changed.ok)
        x.orbiters.drafts[id] = "Human draft"
        let messageID = UUID()
        var p = try x.target(id)
        p["messageID"] = .string(messageID.uuidString)
        p["text"] = .string("Review now")
        #expect(await x.call("agents.send", p).ok)
        #expect(await x.call("agents.send", p).ok)
        #expect(x.f.writes.count == 1 && x.orbiters.drafts[id] == "Human draft")
        let receipt = await x.call("agents.receipt", ["id": .string(id), "messageID": .string(messageID.uuidString)])
        #expect(receipt.ok && receipt.result?["message"] != .null)
        let saved = try #require(try await x.f.interaction.store.message(messageID))
        try await x.f.complete(saved, answer: "Verified result")
        let secondID = UUID()
        p["messageID"] = .string(secondID.uuidString)
        p["text"] = .string("Follow up")
        #expect(await x.call("agents.send", p).ok)
        let show = await x.call("agents.show", ["id": .string(id)])
        let text = try String(decoding: JSONEncoder().encode(show.result), as: UTF8.self)
        #expect(text.contains("Verified result") && text.contains(messageID.uuidString) && text.contains(secondID.uuidString))
        let history = await x.call("agents.history", ["id": .string(id), "limit": .int(1)])
        #expect(history.result?["olderPageEndID"] == .string(messageID.uuidString))
        #expect(await x.call("agents.stopWaiting", ["id": .string(id), "messageID": .string(secondID.uuidString)]).ok)
        #expect(try await x.f.interaction.store.message(secondID)?.status == .cancelled)
        try await x.f.cleanup()
    }

    @Test
    func lostCreationResponseReconcilesWithoutLaunchingAgain() async throws {
        let x = try await Fixture()
        let token = UUID()
        let p: [String: JSONValue] = ["requestID": .string(token.uuidString), "title": .string("Expert"), "goal": .string("Inspect changes"), "directory": .string(x.f.root.path), "pluginID": .string("codex")]
        x.f.lostCreateReply = true
        #expect(await !x.call("agents.create", p).ok)
        x.f.lostCreateReply = false
        let retried = await x.call("agents.create", p)
        #expect(retried.ok && x.f.launches.count == 2 && x.f.writes.isEmpty)
        #expect(x.orbiters.agents.count == 1)
        try await x.f.cleanup()
    }

    @Test(arguments: ["reuse", "fork", "new"])
    func workflowBindsOnlyTheChosenAgentForThisRun(choice: String) async throws {
        let x = try await Fixture()
        let role = UUID(), step = AgentWorkflowNode(name: "Develop", agentInstanceID: role)
        var definition = AgentWorkflowDefinition(name: "Fix", hostID: x.f.hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Fix the regression"), participants: [.init(agentInstanceID: role, name: "Developer")])
        definition.usesRoles = true
        let saved = try await x.workflow.save(definition, expectedRevision: nil)
        let chosen: [String: JSONValue]
        if choice == "new" {
            _ = try await x.create()
            chosen = try await x.discover("Expert")
        } else {
            let original = try x.f.create(UUID(), pluginID: "codex", title: "Original", directory: x.f.root.path)
            if choice == "fork" {
                x.f.observations[1].readiness = .busy
                let source = try await x.discover("Original")
                #expect(source["associated"] == .bool(false) && source["state"] == .string("busy"))
                let args = x.forkParameters(source)
                x.orbiters.draft.goal = "Keep my UI draft"
                let fork = await x.call("agents.fork", args)
                #expect(fork.ok && fork.result?["sent"] == .bool(false))
                chosen = try await x.discover("Child")
                #expect(chosen["id"] == fork.result?["id"] && chosen["id"] != source["id"])
                let child = try #require(x.orbiters.agents.first)
                #expect(child.creation?.forkSource?.workspacePane == original)
                #expect(child.creation?.orbieForkCaller == x.main.instance?.agentID)
                #expect(child.draft.isEmpty && x.orbiters.draft.goal == "Keep my UI draft")
                #expect(x.f.observations[1].readiness == .busy && x.f.observations[1].workspacePane == original)
            } else {
                chosen = try await x.discover("Original")
            }
        }
        let start: [String: JSONValue] = [
            "id": .string(saved.id.uuidString), "revision": .int(saved.revision), "requestID": .string(UUID().uuidString),
            "expiresAt": .string(ISO8601DateFormatter().string(from: .now.addingTimeInterval(3_600))),
            "roleBindings": .object([role.uuidString: .object(chosen)]),
            "roomID": .string(UUID().uuidString),
        ]
        let response = await x.call("workflows.start", start)
        #expect(response.ok, "\(response.error?.message ?? "")")
        let archive = try await x.workflow.snapshot()
        let run = try #require(archive.runs.first)
        #expect(archive.definitions == [saved] && saved.agentTargets == nil)
        #expect(run.instances.count == 1 && run.instances.first?.workingDirectory == x.f.root.path)
        #expect(try OrbieAPIParameters.encode(run.definition.agentTargets?[role]) == chosen["target"])
        #expect(x.f.writes.isEmpty && x.f.launches.count == (choice == "fork" ? 3 : 2))
        x.f.observations.removeLast()
        #expect(await x.call("workflows.start", start).ok)
        #expect(try await x.workflow.snapshot().runs.count == 1)
        try await x.f.cleanup()
    }

    @Test
    func sameBugfixDefinitionCanRunWithTwoIndependentTeams() async throws {
        let x = try await Fixture()
        x.f.workflowStore = x.workflowStore
        let definition = try AgentWorkflowScenario.bugfix.definition(hostID: x.f.hostID)
        let saved = try await x.workflow.save(definition, expectedRevision: nil)
        let developer = try #require(saved.agents.first?.id)
        let reviewer = try #require(saved.agents.last?.id)
        _ = try x.f.create(UUID(), pluginID: "codex", title: "Implementer", directory: x.f.root.path)
        _ = try x.f.create(UUID(), pluginID: "codex", title: "Inspector", directory: x.f.root.path)
        func start(_ author: String, review: String) async throws -> AgentWorkflowRun {
            let bindings: [String: JSONValue] = try await [
                developer.uuidString: .object(x.discover(author)),
                reviewer.uuidString: .object(x.discover(review)),
            ]
            let token = UUID()
            let reply = try await x.call("workflows.start", [
                "id": .string(saved.id.uuidString), "revision": .int(saved.revision), "requestID": .string(token.uuidString),
                "expiresAt": .string(ISO8601DateFormatter().string(from: .now.addingTimeInterval(3_600))),
                "initialInput": OrbieAPIParameters.encode(AgentWorkflowInput(text: "Fix for \(author)")), "roleBindings": .object(bindings),
                "roomID": .string(UUID().uuidString),
            ])
            #expect(reply.ok, "\(reply.error?.message ?? "")")
            return try #require(try await x.workflow.snapshot().runs.first { $0.id == token })
        }
        let first = try await start("Implementer", review: "Inspector")
        let original = try await x.discover("Implementer")
        #expect(original["availability"] != nil)
        #expect(await x.call("agents.fork", x.forkParameters(original)).ok)
        _ = try await x.create(title: "Independent")
        let second = try await start("Child", review: "Independent")
        #expect(first.definition.id == second.definition.id && first.id != second.id)
        #expect(Set(first.instances.map(\.agentID)).isDisjoint(with: second.instances.map(\.agentID)))
        #expect(second.definition.instance(for: developer, in: second.instances)?.displayName == "Child")
        #expect(second.definition.instance(for: reviewer, in: second.instances)?.displayName == "Independent")
        let archive = try await x.workflow.snapshot()
        #expect(archive.definitions == [saved] && archive.runs.count == 2)
        #expect(archive.runs.first(where: { $0.id == first.id })?.definition == first.definition)
        #expect(x.f.writes.isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func startRetryUsesOriginalDiscoveryEvenAfterRestart() async throws {
        let x = try await Fixture()
        _ = try x.f.create(UUID(), pluginID: "codex", title: "Original", directory: x.f.root.path)
        let chosen = try await x.discover("Original")
        let role = UUID(), node = AgentWorkflowNode(name: "Inspect", agentInstanceID: role)
        var definition = AgentWorkflowDefinition(name: "Inspect", hostID: x.f.hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Inspect"), participants: [.init(agentInstanceID: role, name: "Inspector")])
        definition.usesRoles = true
        let saved = try await x.workflow.save(definition, expectedRevision: nil)
        let requestID = UUID()
        let start: [String: JSONValue] = [
            "id": .string(saved.id.uuidString), "revision": .int(saved.revision), "requestID": .string(requestID.uuidString),
            "expiresAt": .string(ISO8601DateFormatter().string(from: .now.addingTimeInterval(3_600))),
            "roleBindings": .object([role.uuidString: .object(chosen)]),
            "roomID": .string(UUID().uuidString),
        ]
        try #require(await x.call("workflows.start", start).ok)
        let original = x.f.observations[1]
        for key in ["conversationID", "project", "runtimeID"] {
            x.f.observations[1] = original
            switch key {
            case "conversationID": x.f.observations[1].conversationID = UUID().uuidString
            case "project": x.f.observations[1].workingDirectory += "/other"
            default: x.f.observations[1].processRuntimeID += "-replaced"
            }
            let replacement = try await x.discover("Original")
            #expect(replacement["target"] == chosen["target"] && replacement[key] != chosen[key])
            var retry = start
            retry["roleBindings"] = .object([role.uuidString: .object(replacement)])
            #expect(await !x.call("workflows.start", retry).ok, "Changed \(key)")
        }
        var unpinned = start
        unpinned["roleBindings"] = try .object([role.uuidString: #require(chosen["target"])])
        #expect(await !x.call("workflows.start", unpinned).ok)
        unpinned.removeValue(forKey: "roleBindings")
        #expect(await !x.call("workflows.start", unpinned).ok)
        x.f.observations.removeLast()
        _ = try await x.f.catalog.snapshot(refresh: true)
        let store = AgentWorkflowStore(fileURL: await x.workflowStore.fileURL, hostID: x.f.hostID)
        let reopened = AgentWorkflowService(store: store, scan: { _ in throw CancellationError() }, schedule: { _ in Issue.record("Duplicate start") })
        let manager = OrbieManagementService(orbiters: x.orbiters, interaction: x.f.interaction, workflows: { reopened })
        let caller = try #require(x.main.instance)
        _ = try await manager.handle(.init(id: "retry", method: "orbie.workflows.start", params: start), caller: caller)
        #expect(try await store.snapshot().runs.map(\.id) == [requestID])
        #expect(x.f.writes.isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func discoveredRoleIsRecheckedAtSelectionAndAtStart() async throws {
        let x = try await Fixture()
        _ = try x.f.create(UUID(), pluginID: "codex", title: "Original", directory: x.f.root.path)
        let chosen = try await x.discover("Original")
        let role = UUID(), node = AgentWorkflowNode(name: "Investigate", agentInstanceID: role)
        var definition = AgentWorkflowDefinition(name: "Inspect", hostID: x.f.hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Investigate"), participants: [.init(agentInstanceID: role, name: "Investigator")])
        definition.usesRoles = true
        let saved = try await x.workflow.save(definition, expectedRevision: nil)
        var params: [String: JSONValue] = [
            "id": .string(saved.id.uuidString), "revision": .int(saved.revision), "requestID": .string(UUID().uuidString),
            "expiresAt": .string(ISO8601DateFormatter().string(from: .now.addingTimeInterval(3_600))),
            "roomID": .string(UUID().uuidString),
        ]
        for key in ["conversationID", "runtimeID", "project", "instanceID"] {
            var stale = chosen
            stale[key] = .string(UUID().uuidString)
            params["roleBindings"] = .object([role.uuidString: .object(stale)])
            let response = await x.call("workflows.start", params)
            #expect(response.error?.message.contains("selected Agent changed") == true)
        }
        params["roleBindings"] = .object([role.uuidString: .object(chosen)])
        let caller = try #require(x.main.instance)
        for key in ["conversationID", "runtimeID", "project"] {
            var changed = x.f.observations[1]
            switch key {
            case "conversationID": changed.conversationID = UUID().uuidString
            case "runtimeID": changed.processRuntimeID += "-new"
            default: changed.workingDirectory = "/another"
            }
            let service = AgentWorkflowService(store: x.workflowStore, scan: { [changed] _ in [changed] }, schedule: { _ in Issue.record("Stale Agent was scheduled") })
            let manager = OrbieManagementService(orbiters: x.orbiters, interaction: x.f.interaction, workflows: { service })
            await #expect(throws: AgentWorkflowStartRejection.self) {
                try await manager.handle(.init(id: "start", method: "orbie.workflows.start", params: params), caller: caller)
            }
        }
        #expect(try await x.workflow.snapshot().runs.isEmpty)
        #expect(x.f.writes.isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func targetedForkRetriesOnlyKnownPrelaunchFailures() async throws {
        let x = try await Fixture()
        _ = try x.f.create(UUID(), pluginID: "codex", title: "Original", directory: x.f.root.path)
        let params = try await x.forkParameters(x.discover("Original"))
        let caller = try #require(x.main.instance)
        let store = OrbiterStore(paths: x.f.paths, hostID: x.f.hostID)
        var attempts = 0
        func manager() -> OrbieManagementService {
            let service = OrbiterService(store: store, interaction: x.f.interaction, enabled: { true }, forkSource: { throw CancellationError() }, launch: { creation in
                attempts += 1
                if attempts == 1 {
                    throw OrbieSessionPlacement.NotStarted(reason: "Room unavailable")
                }
                if attempts == 3 {
                    throw AgentForkError("Lost launch reply")
                }
                return try x.f.create(creation.id, pluginID: creation.pluginID, title: creation.title, directory: creation.directory)
            }, locateCreation: { x.f.launches[$0] })
            return OrbieManagementService(orbiters: service, interaction: x.f.interaction, workflows: { nil })
        }
        func fork(_ params: [String: JSONValue]) async throws -> JSONValue? {
            try await manager().handle(.init(id: "fork", method: "orbie.agents.fork", params: params), caller: caller)["id"]
        }
        await #expect(throws: OrbieSessionPlacement.NotStarted.self) { try await fork(params) }
        var changed = params
        changed["title"] = .string("Other")
        await #expect(throws: AgentWorkflowError.self) { try await fork(changed) }
        let child = try await fork(params)
        #expect(child?.stringValue?.hasPrefix("creation/") == false)
        #expect(try await fork(params) == child)
        #expect(attempts == 2)
        var uncertain = params
        uncertain["requestID"] = .string(UUID().uuidString)
        await #expect(throws: AgentForkError.self) { try await fork(uncertain) }
        #expect(try await fork(uncertain)?.stringValue?.hasPrefix("creation/") == true)
        #expect(attempts == 3 && x.f.writes.isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func targetedForkReconcilesLostLaunchAfterSourceClosesAndKeepsUIRestrictions() async throws {
        let x = try await Fixture()
        let id = try await x.create()
        let source = try #require(x.orbiters.agents.first?.binding)
        x.f.workflowOccupied = true
        let entry = try await x.discover("Expert")
        #expect(entry["state"] == .string("ready") && entry["availability"] != nil)
        let params = x.forkParameters(entry)
        await #expect(throws: AgentWorkflowError.self) {
            try await x.orbiters.create(pluginID: "codex", providerID: nil, fork: true, requestedSource: source, configuration: .init(title: "UI", goal: "Draft", directory: x.f.root.path))
        }
        x.f.lostCreateReply = true
        #expect(await !x.call("agents.fork", params).ok)
        #expect(x.f.launches.count == 3)
        x.f.lostCreateReply = false
        x.f.observations.remove(at: 1)
        let retry = await x.call("agents.fork", params)
        #expect(retry.ok && retry.result?["id"] != .string(id))
        #expect(await x.call("agents.fork", params).result == retry.result)
        var changed = params
        changed["title"] = .string("Different")
        #expect(await !x.call("agents.fork", changed).ok)
        #expect(x.f.launches.count == 3 && x.f.writes.isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func targetedForkRejectsUnsafeOrStaleSourcesBeforeRecordingIntent() async throws {
        let x = try await Fixture()
        _ = try x.f.create(UUID(), pluginID: "codex", title: "Source", directory: x.f.root.path)
        let params = try await x.forkParameters(x.discover("Source"))
        #expect(await !x.query.handle(.init(id: "no-peer", method: "orbie.agents.fork", params: params), peer: nil).ok)
        let caller = try #require(x.main.instance)
        var own = params
        own["id"] = .string("\(caller.hostID)/\(caller.agentID.paneID)")
        own["runtimeID"] = .string(caller.processRuntimeID)
        own["conversationID"] = .string(caller.conversationID)
        own["directory"] = .string(caller.workingDirectory)
        #expect(await !x.call("agents.fork", own).ok)
        for (key, value) in ["id": "\(UUID())/\(UUID())", "conversationID": UUID().uuidString, "runtimeID": "stale", "directory": "/wrong", "title": "\n", "goal": "Do not send"] {
            var invalid = params
            invalid[key] = .string(value)
            #expect(await !x.call("agents.fork", invalid).ok)
        }
        for state in [AgentWorkflowReadiness.draft, .awaitingHuman, .unavailable] {
            x.f.observations[1].readiness = state
            #expect(await !x.call("agents.fork", params).ok)
        }
        x.f.observations[1].readiness = .busy
        x.f.inspectReply = { instance in
            var changed = instance
            changed.conversationID = UUID().uuidString
            return changed
        }
        #expect(await !x.call("agents.fork", params).ok)
        #expect(x.orbiters.agents.isEmpty && x.f.launches.count == 2 && x.f.writes.isEmpty)
        try await x.f.cleanup()
    }

    @Test
    func unauthorizedAndStaleTargetsCannotWrite() async throws {
        let x = try await Fixture()
        let id = try await x.create()
        var p = try x.target(id)
        p["text"] = .string("Never send")
        p["messageID"] = .string(UUID().uuidString)
        #expect(await !x.query.handle(.init(id: "no-peer", method: "orbie.agents.send", params: p), peer: nil).ok)
        let other = try #require(x.orbiters.agents.first.flatMap { x.orbiters.currentInstance($0) })
        let otherPeer = try #require(PluginIngressPeer.capture(peerPID: other.processID, userID: 501) { pid in
            .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        })
        #expect(await !x.query.handle(.init(id: "wrong-peer", method: "orbie.agents.send", params: p), peer: otherPeer).ok)
        p["runtimeID"] = .string("stale")
        #expect(await !x.call("agents.send", p).ok)
        #expect(x.f.writes.isEmpty)
        #expect(await !x.call("agents.receipt", ["id": .string(id), "messageID": .string(UUID().uuidString)]).ok)
        #expect(await !x.call("agents.show", ["id": .string(id), "pane": .string("%1")]).ok)
        try await x.f.cleanup()
    }

    @Test
    func discoveryAssociationAndPaginationUseStableIdentities() async throws {
        let x = try await Fixture()
        for i in 0..<13 {
            _ = try x.f.create(UUID(), pluginID: "codex", title: "Candidate \(i)", directory: x.f.root.path)
        }
        let first = await x.call("agents.discover", ["limit": .int(12)])
        #expect(first.ok && first.result?["nextOffset"] == .int(12))
        let next = await x.call("agents.discover", ["limit": .int(12), "offset": .int(12)])
        #expect(next.ok && next.result?["nextOffset"] == .null)
        let candidate = try #require(try await x.f.catalog.snapshot().first { $0.agentID != x.main.instance?.agentID })
        let p: [String: JSONValue] = ["id": .string("\(candidate.hostID.uuidString)/\(candidate.agentID.paneID.uuidString)"), "conversationID": .string(candidate.conversationID), "runtimeID": .string(candidate.processRuntimeID)]
        #expect(await x.call("agents.associate", p).ok)
        #expect(await x.call("agents.associate", p).ok)
        #expect(x.orbiters.agents.count == 1 && x.f.writes.isEmpty)
        for other in try await x.f.catalog.snapshot() where other.agentID != x.main.instance?.agentID && other.agentID != candidate.agentID {
            _ = try await x.orbiters.associate(other)
        }
        let page1 = await x.call("agents.list", ["limit": .int(12)])
        let page2 = await x.call("agents.list", ["limit": .int(12), "offset": .int(12)])
        #expect(page1.ok && page1.result?["nextOffset"] == .int(12))
        #expect(page2.ok && page2.result?["nextOffset"] == .null)
        if case let .array(first)? = page1.result?["agents"], case let .array(last)? = page2.result?["agents"] {
            #expect(first.count == 12 && last.count == 1)
            let ids = (first + last).compactMap { value -> String? in
                guard case let .object(fields) = value else { return nil }
                return fields["id"]?.stringValue
            }
            #expect(Set(ids) == Set(x.orbiters.agents.map(\.id)))
        } else {
            Issue.record("Expected both Agent list pages")
        }
        try await x.f.cleanup()
    }

    @Test
    func workflowValidationControlsAndQueriesShareLedger() async throws {
        let x = try await Fixture()
        let node = AgentWorkflowNode(name: "Content", content: .init(text: "Task"))
        let definition = AgentWorkflowDefinition(name: "Orbie run", hostID: x.f.hostID, nodes: [node], edges: [], entryNodeID: node.id)
        let value = try OrbieAPIParameters.encode(definition)
        #expect(await x.call("workflows.validate", ["definition": value]).ok)
        #expect(try await x.workflow.snapshot().definitions.isEmpty)
        #expect(await x.call("workflows.save", ["definition": value]).ok)
        #expect(await !x.call("workflows.save", ["definition": value]).ok)
        #expect(await x.call("workflows.show", ["id": .string(definition.id.uuidString)]).ok)
        let parent = UUID()
        try await x.main.send(text: "Run this workflow", id: parent)
        try await x.f.interaction.store.update(parent) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: parent.uuidString, transcriptPath: "original", text: $0.prompt)
        }
        let token = UUID()
        let start: [String: JSONValue] = ["id": .string(definition.id.uuidString), "revision": .int(1), "requestID": .string(token.uuidString), "expiresAt": .string(ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))), "roomID": .string(UUID().uuidString)]
        #expect(await x.call("workflows.start", start).ok)
        #expect(await x.call("workflows.start", start).ok)
        #expect(try await x.workflow.snapshot().runs.count == 1)
        #expect(await x.call("workflows.pause", ["id": .string(token.uuidString), "revision": .int(1)]).ok)
        #expect(await !x.call("workflows.resume", ["id": .string(token.uuidString), "revision": .int(1)]).ok)
        let paused = try #require(try await x.workflow.snapshot().runs.first)
        #expect(paused.status == .paused)
        #expect(await x.call("workflows.resume", ["id": .string(token.uuidString), "revision": .int(paused.revision)]).ok)
        let running = try #require(try await x.workflow.snapshot().runs.first)
        #expect(await x.call("workflows.end", ["id": .string(token.uuidString), "revision": .int(running.revision)]).ok)
        let state = await x.call("workflows.run", ["id": .string(token.uuidString)])
        #expect(try String(decoding: JSONEncoder().encode(state.result), as: UTF8.self).contains("ended"))
        #expect(await x.call("workflows.runs", ["id": .string(definition.id.uuidString)]).ok)
        try await x.f.cleanup()
    }

    @Test
    func workflowRunOverridesBindRolesWithoutChangingTheSavedTemplate() async throws {
        let x = try await Fixture()
        let pane = try x.f.create(UUID(), pluginID: "codex", title: "Developer", directory: x.f.root.path)
        let observed = try #require(x.f.observations.last)
        let service = AgentWorkflowService(store: x.workflowStore, scan: { _ in [observed] }, schedule: { _ in })
        let role = UUID(), node = AgentWorkflowNode(name: "Develop", agentInstanceID: role)
        var definition = AgentWorkflowDefinition(name: "Roles", hostID: x.f.hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Template"), participants: [.init(agentInstanceID: role, name: "Developer")])
        definition.usesRoles = true
        let saved = try await service.save(definition, expectedRevision: nil)
        let target = AgentWorkflowTarget(hostID: x.f.hostID, windowID: pane.windowID, paneID: pane.paneID)
        let manager = OrbieManagementService(orbiters: x.orbiters, interaction: x.f.interaction, workflows: { service })
        let params: [String: JSONValue] = try ["id": .string(saved.id.uuidString), "revision": .int(saved.revision), "requestID": .string(UUID().uuidString), "expiresAt": .string(ISO8601DateFormatter().string(from: .now.addingTimeInterval(3_600))), "initialInput": OrbieAPIParameters.encode(AgentWorkflowInput(text: "This run only")), "roleBindings": .object([role.uuidString: OrbieAPIParameters.encode(target)]), "roomID": .string(UUID().uuidString)]
        let caller = try #require(x.main.instance)
        _ = try await manager.handle(.init(id: "start", method: "orbie.workflows.start", params: params), caller: caller)
        let archive = try await x.workflowStore.snapshot()
        let run = try #require(archive.runs.first)
        #expect(run.definition.initialInput.text == "This run only" && run.definition.agentTargets?[role] == target)
        #expect(archive.definitions.first?.initialInput.text == "Template" && archive.definitions.first?.agentTargets == nil)
        #expect(try await manager.handle(.init(id: "retry", method: "orbie.workflows.start", params: params), caller: caller)["run"] != nil)
        try await x.f.cleanup()
    }

    @Test
    func enginesQueryForwardsOptionsAndReturnsModelLaunchVersion() async throws {
        var received: [OrbieEnginesQuery] = []
        let x = try await Fixture(engines: { query in
            received.append(query)
            return .array([.object(["id": .string(query.pluginID ?? "codex"), "supportsModelSelection": .bool(true)])])
        })
        let basic = await x.call("engines")
        #expect(basic.ok)
        #expect(basic.result?["modelLaunchVersion"] == .int(1))
        #expect(received.last == OrbieEnginesQuery())

        let filtered = await x.call("engines", [
            "includeModels": .bool(true),
            "pluginID": .string("claude-code"),
            "providerID": .string("anthropic"),
            "refresh": .bool(true),
        ])
        #expect(filtered.ok)
        #expect(received.last == OrbieEnginesQuery(includeModels: true, pluginID: "claude-code", providerID: "anthropic", refresh: true))

        let badProvider = await x.call("engines", ["providerID": .string("anthropic")])
        #expect(!badProvider.ok)
        try await x.f.cleanup()
    }

    @Test
    func resolveCatalogModelHandlesExactAntigravityVariantsAndConflicts() throws {
        let models = [
            AgentModelOption(id: "gemini-4-neon-low", name: "Gemini 4 Neon", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high"),
            AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "medium"),
        ]
        let exact = try #require(AppCoordinator.resolveCatalogModel(.init(model: "gpt-5.4", effort: "high"), in: models, pluginID: "codex"))
        #expect(exact.option.id == "gpt-5.4" && exact.resolvedEffort == "high")

        let agyVariant = try #require(AppCoordinator.resolveCatalogModel(.init(model: "gemini-4-neon-xhigh", effort: nil), in: models, pluginID: "antigravity"))
        #expect(agyVariant.option.id == "gemini-4-neon-low" && agyVariant.resolvedEffort == "xhigh")

        let agyMatching = try #require(AppCoordinator.resolveCatalogModel(.init(model: "gemini-4-neon-xhigh", effort: "xhigh"), in: models, pluginID: "antigravity"))
        #expect(agyMatching.option.id == "gemini-4-neon-low" && agyMatching.resolvedEffort == "xhigh")

        #expect(AppCoordinator.resolveCatalogModel(.init(model: "gemini-4-neon-xhigh", effort: "low"), in: models, pluginID: "antigravity") == nil)
        #expect(AppCoordinator.resolveCatalogModel(.init(model: "unknown-model", effort: nil), in: models, pluginID: "codex") == nil)
    }

    @Test
    func orbieAccountMatchingScopesToBuiltInDefaultPrimaryPoolAndNeverBlocksCustomProviders() {
        let depletedPrimary = DashboardAccount(
            id: "/Users/me/.codex:codex",
            pluginID: "codex",
            providerName: "Codex",
            label: "me@example.com",
            configurationLabel: "Default",
            identity: .init(providerID: "openai", accountID: "u1", workspaceID: "w1", poolID: "codex"),
            authentication: .signedIn,
            availability: .available,
            limitReached: true
        )
        let healthySecondary = DashboardAccount(
            id: "/Users/me/.codex:codex_spark",
            pluginID: "codex",
            providerName: "Codex",
            label: "me@example.com",
            configurationLabel: "Default",
            identity: .init(providerID: "openai", accountID: "u1", workspaceID: "w1", poolID: "codex_spark"),
            authentication: .signedIn,
            availability: .available,
            limitReached: false
        )
        let workConfig = DashboardAccount(
            id: "/Users/me/.codex-work:codex",
            pluginID: "codex",
            providerName: "Codex",
            label: "work@example.com",
            configurationLabel: "Work",
            identity: .init(providerID: "openai", accountID: "u2", workspaceID: "w2", poolID: "codex"),
            authentication: .signedIn,
            availability: .available,
            limitReached: false
        )
        let claudeDefault = DashboardAccount(
            id: "/Users/me/.claude",
            pluginID: "claude-code",
            providerName: "Claude Code",
            label: "me@example.com",
            configurationLabel: "Default",
            identity: .init(providerID: "anthropic", accountID: "c1", workspaceID: "o1", poolID: "claude-code"),
            authentication: .signedIn,
            availability: .available,
            limitReached: true
        )

        // Independent custom API Providers must never inherit depleted built-in subscription quotas.
        #expect(AppCoordinator.matchingOrbieAccount(pluginID: "codex", effectiveProviderID: "openrouter", in: [depletedPrimary]) == nil)
        #expect(AppCoordinator.matchingOrbieAccount(pluginID: "claude-code", effectiveProviderID: "bedrock", in: [claudeDefault]) == nil)

        // Built-in default/explicit Providers still report their genuine primary default pool.
        #expect(AppCoordinator.matchingOrbieAccount(pluginID: "codex", effectiveProviderID: nil, in: [healthySecondary, workConfig, depletedPrimary])?.id == depletedPrimary.id)
        #expect(AppCoordinator.matchingOrbieAccount(pluginID: "codex", effectiveProviderID: "openai", in: [depletedPrimary])?.id == depletedPrimary.id)
        #expect(AppCoordinator.matchingOrbieAccount(pluginID: "codex", effectiveProviderID: "openai", in: [healthySecondary, depletedPrimary])?.limitReached == true)
        #expect(AppCoordinator.matchingOrbieAccount(pluginID: "claude-code", effectiveProviderID: "anthropic", in: [claudeDefault])?.limitReached == true)

        // A lone secondary Codex pool (with or without verified identity) must never masquerade as the primary subscription pool.
        let depletedSecondary = DashboardAccount(
            id: "/Users/me/.codex:codex_spark",
            pluginID: "codex",
            providerName: "Codex",
            label: "me@example.com",
            configurationLabel: "Default",
            identity: .init(providerID: "openai", accountID: "u1", workspaceID: "w1", poolID: "codex_spark"),
            authentication: .signedIn,
            availability: .available,
            limitReached: true
        )
        let unverifiedSecondary = DashboardAccount(
            id: "/Users/me/.codex:codex_spark",
            pluginID: "codex",
            providerName: "Codex",
            label: "Default",
            configurationLabel: "Default",
            identity: nil,
            authentication: .signedIn,
            availability: .available,
            limitReached: true
        )
        #expect(AppCoordinator.matchingOrbieAccount(pluginID: "codex", effectiveProviderID: "openai", in: [depletedSecondary]) == nil)
        #expect(AppCoordinator.matchingOrbieAccount(pluginID: "codex", effectiveProviderID: nil, in: [unverifiedSecondary]) == nil)

        // Lone or multiple non-Default configuration roots must not represent the Default built-in Provider.
        #expect(AppCoordinator.matchingOrbieAccount(pluginID: "codex", effectiveProviderID: "openai", in: [workConfig]) == nil)
        #expect(AppCoordinator.matchingOrbieAccount(pluginID: "codex", effectiveProviderID: "openai", in: [workConfig, DashboardAccount(id: "/other:codex", pluginID: "codex", providerName: "Codex", label: "x", configurationLabel: "Other")]) == nil)
    }

    @Test
    func orbieAccountSummaryMirrorsDashboardFreshnessAndCompleteness() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let identity = DashboardAccountIdentity(providerID: "openai", accountID: "u1", workspaceID: "w1", poolID: "codex")

        func makeHost(
            account: DashboardAccount,
            observedAge: TimeInterval = 30,
            receivedAge: TimeInterval = 10,
            error: String? = nil
        ) -> DashboardHost {
            let generated = now.addingTimeInterval(-receivedAge)
            var acct = account
            acct.quotaObservedAt = generated.addingTimeInterval(-max(0, observedAge - receivedAge))
            let snapshot = DashboardSnapshot(
                hostID: UUID(),
                generatedAt: generated,
                timeZoneIdentifier: "UTC",
                accounts: [acct]
            )
            return DashboardHost(
                id: "local",
                name: "This Mac",
                isLocal: true,
                isConnected: true,
                isSupported: true,
                snapshot: snapshot,
                requestedAt: generated.addingTimeInterval(-1),
                receivedAt: generated,
                error: error
            )
        }

        func encode(_ host: DashboardHost) throws -> [String: JSONValue] {
            let account = try #require(host.snapshot?.accounts.first)
            guard case let .object(dict) = AppCoordinator.encodeOrbieAccountSummary(account, on: host, at: now) else {
                throw AgentWorkflowError("Expected account JSON object")
            }
            return dict
        }

        // 1. Current primary pool with 80% remaining -> reports 80% and limitReached: false.
        let healthy = makeHost(account: DashboardAccount(
            id: "/Users/me/.codex:codex", pluginID: "codex", providerName: "Codex",
            label: "me@example.com", configurationLabel: "Default", identity: identity,
            authentication: .signedIn, availability: .available,
            windows: [
                .init(id: "primary", title: "5 hours", usedPercent: 20, durationMinutes: 300, resetsAt: now.addingTimeInterval(3_600)),
                .init(id: "secondary", title: "7 days", usedPercent: 10, durationMinutes: 10_080, resetsAt: now.addingTimeInterval(86_400)),
            ],
            limitReached: false
        ))
        let healthyJSON = try encode(healthy)
        #expect(healthyJSON["lowestRemainingPercent"] == .int(80))
        #expect(healthyJSON["limitReached"] == .bool(false))
        #expect(healthyJSON["lowestWindow"] == .string("5 hours"))

        // 2. Current primary pool truly depleted -> reports 0% and limitReached: true.
        let depleted = makeHost(account: DashboardAccount(
            id: "/Users/me/.codex:codex", pluginID: "codex", providerName: "Codex",
            label: "me@example.com", configurationLabel: "Default", identity: identity,
            authentication: .signedIn, availability: .available,
            windows: [
                .init(id: "primary", title: "5 hours", usedPercent: 100, durationMinutes: 300, resetsAt: now.addingTimeInterval(3_600)),
            ],
            limitReached: true
        ))
        let depletedJSON = try encode(depleted)
        #expect(depletedJSON["lowestRemainingPercent"] == .int(0))
        #expect(depletedJSON["limitReached"] == .bool(true))

        // 3. Stale 10-minute reading -> omits quota percentages and limitReached.
        let stale = makeHost(account: DashboardAccount(
            id: "/Users/me/.codex:codex", pluginID: "codex", providerName: "Codex",
            label: "me@example.com", configurationLabel: "Default", identity: identity,
            authentication: .signedIn, availability: .available,
            windows: [
                .init(id: "primary", title: "5 hours", usedPercent: 20, durationMinutes: 300, resetsAt: now.addingTimeInterval(3_600)),
            ],
            limitReached: false
        ), observedAge: 600)
        let staleJSON = try encode(stale)
        #expect(staleJSON["lowestRemainingPercent"] == nil && staleJSON["limitReached"] == nil && staleJSON["lowestWindow"] == nil && staleJSON["resetsAt"] == nil)

        // 4. Short window already reset while weekly window is 80% remaining and stale limitReached is true -> omits quota fields.
        let shortReset = makeHost(account: DashboardAccount(
            id: "/Users/me/.codex:codex", pluginID: "codex", providerName: "Codex",
            label: "me@example.com", configurationLabel: "Default", identity: identity,
            authentication: .signedIn, availability: .available,
            windows: [
                .init(id: "primary", title: "5 hours", usedPercent: 100, durationMinutes: 300, resetsAt: now.addingTimeInterval(-60)),
                .init(id: "secondary", title: "7 days", usedPercent: 20, durationMinutes: 10_080, resetsAt: now.addingTimeInterval(86_400)),
            ],
            limitReached: true
        ))
        let shortResetJSON = try encode(shortReset)
        #expect(shortResetJSON["lowestRemainingPercent"] == nil && shortResetJSON["limitReached"] == nil && shortResetJSON["lowestWindow"] == nil)

        // 5. Only window has reset -> omits stale limitReached: true.
        let onlyReset = makeHost(account: DashboardAccount(
            id: "/Users/me/.codex:codex", pluginID: "codex", providerName: "Codex",
            label: "me@example.com", configurationLabel: "Default", identity: identity,
            authentication: .signedIn, availability: .available,
            windows: [
                .init(id: "primary", title: "5 hours", usedPercent: 100, durationMinutes: 300, resetsAt: now.addingTimeInterval(-30)),
            ],
            limitReached: true
        ))
        let onlyResetJSON = try encode(onlyReset)
        #expect(onlyResetJSON["lowestRemainingPercent"] == nil && onlyResetJSON["limitReached"] == nil)

        // 6. Window reset AND refresh failed -> keeps availability="failed" & detail, omits stale limitReached and percentages.
        let failed = makeHost(account: DashboardAccount(
            id: "/Users/me/.codex:codex", pluginID: "codex", providerName: "Codex",
            label: "me@example.com", configurationLabel: "Default", identity: identity,
            authentication: .unknown, availability: .failed,
            detail: "Codex quota refresh timed out. Showing the last observation.",
            windows: [
                .init(id: "primary", title: "5 hours", usedPercent: 100, durationMinutes: 300, resetsAt: now.addingTimeInterval(-30)),
            ],
            limitReached: true
        ))
        let failedJSON = try encode(failed)
        #expect(failedJSON["availability"] == .string("failed"))
        #expect(failedJSON["detail"] == .string("Codex quota refresh timed out. Showing the last observation."))
        #expect(failedJSON["lowestRemainingPercent"] == nil && failedJSON["limitReached"] == nil && failedJSON["lowestWindow"] == nil)
    }

    @Test
    func agentsCreateRetryWithModelIsIdempotentEvenWhenCatalogBecomesUnavailable() async throws {
        var catalogAvailable = true
        var validationCalls = 0
        let x = try await Fixture(validateLaunchModel: { pluginID, _, _, selection in
            validationCalls += 1
            guard catalogAvailable else {
                throw AgentModelError("Model catalog unavailable")
            }
            if pluginID == "antigravity", selection.model == "gemini-4-neon-xhigh", selection.effort == nil {
                return AgentModelSelection(model: "gemini-4-neon-low", effort: "xhigh")
            }
            throw AgentModelError("Unsupported model")
        })

        let requestID = UUID()
        let params: [String: JSONValue] = [
            "requestID": .string(requestID.uuidString),
            "title": .string("Reviewer"),
            "goal": .string("Review changes"),
            "directory": .string(x.f.root.path),
            "pluginID": .string("antigravity"),
            "model": .string("gemini-4-neon-xhigh"),
        ]
        let first = await x.call("agents.create", params)
        #expect(first.ok, "\(first.error?.message ?? "")")
        let createdID = try #require(first.result?["id"]?.stringValue)
        #expect(validationCalls == 1 && x.f.launches.count == 2)
        #expect(x.f.launchedModels[requestID] == .init(model: "gemini-4-neon-low", effort: "xhigh"))

        // Catalog becomes unavailable; exact retry must return the existing ID without re-probing or relaunching.
        catalogAvailable = false
        let retry = await x.call("agents.create", params)
        #expect(retry.ok, "\(retry.error?.message ?? "")")
        #expect(retry.result?["id"] == .string(createdID))
        #expect(validationCalls == 1 && x.f.launches.count == 2)

        // Mutating model or effort under the same requestID must still be rejected.
        var mutatedModel = params
        mutatedModel["model"] = .string("gemini-4-neon-low")
        #expect(await !x.call("agents.create", mutatedModel).ok)
        var mutatedEffort = params
        mutatedEffort["effort"] = .string("low")
        #expect(await !x.call("agents.create", mutatedEffort).ok)

        // A brand-new requestID while catalog is unavailable must still fail closed before launching.
        var fresh = params
        fresh["requestID"] = .string(UUID().uuidString)
        #expect(await !x.call("agents.create", fresh).ok)
        #expect(x.f.launches.count == 2)

        try await x.f.cleanup()
    }

    @Test
    func warmCachedModelsNeverBorrowsOtherProviderLivePaneCatalog() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-orbie-warm-cache-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let now = Date(timeIntervalSince1970: 1_800_000_000)

            // Live pane for Provider A has an exclusive model catalog.
            coordinator.agentModelCatalogs["%1"] = AgentModelRuntimeCache(
                runtimeID: "501:10:100:0",
                models: [.init(id: "provider-a-only", name: "Provider A Only", efforts: [], defaultEffort: nil)],
                pluginID: "codex",
                conversationID: "conv-a"
            )

            // Cold query for default Provider B must NOT borrow Provider A's pane catalog.
            #expect(coordinator.warmCachedModels(pluginID: "codex", providerID: "provider-b", now: now) == nil)
            #expect(coordinator.warmCachedModels(pluginID: "codex", providerID: nil, now: now) == nil)

            // Valid cache for Provider B returns B's models only for B, within TTL and current settings revision.
            let bModels = [AgentModelOption(id: "provider-b-only", name: "Provider B Only", efforts: [], defaultEffort: nil)]
            coordinator.orbieModelCatalogCache["codex|provider-b"] = OrbieModelCatalogCacheEntry(
                settingsRevision: coordinator.pluginSettingsRevision,
                fetchedAt: now,
                models: bModels
            )
            #expect(coordinator.warmCachedModels(pluginID: "codex", providerID: "provider-b", now: now.addingTimeInterval(60)) == bModels)
            #expect(coordinator.warmCachedModels(pluginID: "codex", providerID: "provider-c", now: now.addingTimeInterval(60)) == nil)
            #expect(coordinator.warmCachedModels(pluginID: "codex", providerID: "provider-b", now: now.addingTimeInterval(301)) == nil)

            // Saving plugin settings bumps pluginSettingsRevision and invalidates the cached entry.
            #expect(await coordinator.setPluginSettings(id: "codex", Data("{}".utf8)) == nil)
            #expect(coordinator.warmCachedModels(pluginID: "codex", providerID: "provider-b", now: now.addingTimeInterval(10)) == nil)
        }
    }

    @Test
    func staleInFlightModelProbeCannotOverwriteNewerRevisionCacheOrApproveRemovedModel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-orbie-stale-probe-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin"), stateDir: root,
                appVersion: "test", settings: Data("{}".utf8), marketplaceSource: root
            ))
            coordinator.pluginRegistry = registry
            defer { Task { await registry.disable("codex") } }

            // 1. Stale probe returning after settings revision bump must NOT overwrite newer cache.
            var staleContinuation: CheckedContinuation<[AgentModelOption], any Error>?
            var staleStarted = false
            let staleTask = Task { @MainActor in
                try await coordinator.cachedOrbieProviderModels(pluginID: "codex", providerID: "openai", refresh: true) { _, _ in
                    staleStarted = true
                    return try await withCheckedThrowingContinuation { continuation in
                        staleContinuation = continuation
                    }
                }
            }
            while !staleStarted {
                await Task.yield()
            }
            #expect(await coordinator.setPluginSettings(id: "codex", Data("{}".utf8)) == nil)
            let freshModels = [AgentModelOption(id: "new-model", name: "New Model", efforts: ["high"], defaultEffort: "high")]
            let rev2 = coordinator.pluginSettingsRevision
            coordinator.orbieModelCatalogCache["codex|openai"] = OrbieModelCatalogCacheEntry(
                settingsRevision: rev2,
                fetchedAt: Date(),
                models: freshModels
            )
            staleContinuation?.resume(returning: [.init(id: "removed-model", name: "Removed Model", efforts: [], defaultEffort: nil)])
            await #expect(throws: AgentModelError.self) { _ = try await staleTask.value }
            #expect(coordinator.orbieModelCatalogCache["codex|openai"]?.models == freshModels)
            #expect(coordinator.orbieModelCatalogCache["codex|openai"]?.settingsRevision == rev2)

            // 2. validateOrbieLaunchModel must re-resolve against the newer revision and reject removed models.
            coordinator.orbieModelCatalogCache.removeAll()
            var callCount = 0
            await #expect(throws: AgentModelError.self) {
                _ = try await coordinator.validateOrbieLaunchModel(
                    pluginID: "codex",
                    providerID: "openai",
                    selection: .init(model: "removed-model", effort: nil)
                ) { _, _ in
                    callCount += 1
                    if callCount == 1 {
                        _ = await coordinator.setPluginSettings(id: "codex", Data("{}".utf8))
                        return [.init(id: "removed-model", name: "Removed Model", efforts: [], defaultEffort: nil)]
                    }
                    return freshModels
                }
            }
            #expect(callCount >= 2)
            #expect(coordinator.orbieModelCatalogCache["codex|openai"]?.models == freshModels)

            // Valid model under the new revision succeeds normally.
            let approved = try await coordinator.validateOrbieLaunchModel(
                pluginID: "codex",
                providerID: "openai",
                selection: .init(model: "new-model", effort: "high")
            ) { _, _ in freshModels }
            #expect(approved == .init(model: "new-model", effort: "high"))
        }
    }

    @Test
    func enginesExposesHomeDirectoryAndAgentsCreateGuardsOrbieDirectoryBeforeLaunch() async throws {
        let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-fake-home-\(UUID())")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeHome) }
        var validatedModels = 0
        let x = try await Fixture(
            homeDirectory: { fakeHome.path },
            validateLaunchModel: { _, _, _, selection in
                validatedModels += 1
                return selection
            }
        )

        // 1. orbie.engines returns the Host's absolute homeDirectory.
        let enginesReply = await x.call("engines")
        #expect(enginesReply.ok)
        #expect(enginesReply.result?["homeDirectory"] == .string(fakeHome.path))

        // 2. agents.create rejects exact orbieDirectory, subpath, symlink, symlink+`..`, and ~/symlink with zero launches.
        let orbieDir = x.f.paths.orbieDirectory.path
        let homeSymlink = fakeHome.appendingPathComponent("orbie-alias")
        try FileManager.default.createSymbolicLink(atPath: homeSymlink.path, withDestinationPath: orbieDir)
        let decoyNested = x.f.root.appendingPathComponent("decoy/nested")
        try FileManager.default.createDirectory(at: decoyNested, withIntermediateDirectories: true)
        let deepLink = x.f.root.appendingPathComponent("deep-link")
        try FileManager.default.createSymbolicLink(atPath: deepLink.path, withDestinationPath: decoyNested.path)
        let relativeOrbie = String(orbieDir.dropFirst(x.f.root.path.count))
        let symlinkDotDotToOrbie = deepLink.path + "/.." + relativeOrbie
        // Sibling directories (similar prefix or experts dir) must remain allowed.
        #expect(!OrbieDirectoryGuard.isOrbieRoleDirectory(orbieDir + "2", orbieDirectory: orbieDir, homeDirectory: fakeHome.path))
        #expect(!OrbieDirectoryGuard.isOrbieRoleDirectory(x.f.paths.orbiterDirectory(UUID()).path, orbieDirectory: orbieDir, homeDirectory: fakeHome.path))
        #expect(!OrbieDirectoryGuard.isOrbieRoleDirectory(fakeHome.path, orbieDirectory: orbieDir, homeDirectory: fakeHome.path))
        for badDirectory in [
            orbieDir,
            orbieDir + "/",
            orbieDir + "/nested",
            homeSymlink.path,
            "~/orbie-alias",
            "~/orbie-alias/sub",
            symlinkDotDotToOrbie,
            "/var/.." + orbieDir,
        ] {
            let reply = await x.call("agents.create", [
                "requestID": .string(UUID().uuidString),
                "title": .string("Forbidden"),
                "goal": .string("Inspect host"),
                "directory": .string(badDirectory),
                "pluginID": .string("codex"),
                "model": .string("gpt-5.4"),
            ])
            #expect(!reply.ok, "Expected rejection for \(badDirectory)")
            #expect(reply.error?.message.contains("Orbie's own role folder") == true)
        }
        #expect(x.f.launches.count == 1)
        #expect(validatedModels == 0)
        #expect(x.orbiters.agents.isEmpty)

        // 3. Valid homeDirectory creates once and retries idempotently without duplicate launches or model re-validation.
        let requestID = UUID()
        let validParams: [String: JSONValue] = [
            "requestID": .string(requestID.uuidString),
            "title": .string("Local Ops"),
            "goal": .string("Clean caches"),
            "directory": .string(fakeHome.path),
            "pluginID": .string("codex"),
            "model": .string("gpt-5.4"),
        ]
        let first = await x.call("agents.create", validParams)
        try #require(first.ok, "\(first.error?.message ?? "")")
        #expect(x.f.launches.count == 2 && validatedModels == 1)
        let retry = await x.call("agents.create", validParams)
        #expect(retry.ok && retry.result?["id"] == first.result?["id"])
        #expect(x.f.launches.count == 2 && validatedModels == 1)

        try await x.f.cleanup()
    }

    @Test
    func workflowDirectoryGuardCoversExplicitInheritedAndRoomSpecsWhilePreservingExistingRetries() async throws {
        let roomIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let roomRef = AgentWorkflowSessionReference(roomIdentity)
        let liveDirBox = SendableDirectoryBox("")
        let cachedDirBox = SendableDirectoryBox("")
        let x = try await Fixture(
            tabPanes: {
                guard !cachedDirBox.value.isEmpty else { return [:] }
                return [
                    "%9": PaneState(
                        paneId: "%9",
                        sessionName: "Existing",
                        currentPath: cachedDirBox.value,
                        windowName: "tab",
                        workspaceIdentity: roomIdentity
                    ),
                ]
            },
            livePaneSnapshot: {
                AgentWorkflowLivePaneSnapshot(
                    sessionDirectories: liveDirBox.value.isEmpty ? [:] : [roomRef: liveDirBox.value]
                )
            }
        )
        let orbieDir = x.f.paths.orbieDirectory.path
        let symlinkDir = x.f.root.appendingPathComponent("wf-orbie-link").path
        try FileManager.default.createSymbolicLink(atPath: symlinkDir, withDestinationPath: orbieDir)
        let validDir = x.f.root.appendingPathComponent("valid-project").path
        try FileManager.default.createDirectory(atPath: validDir, withIntermediateDirectories: true)

        func makeDefinition(
            id: UUID = UUID(),
            workingDirectory: String? = nil,
            launchSpec: AgentWorkflowAgentLaunchSpec? = nil
        ) throws -> (AgentWorkflowDefinition, UUID) {
            let roleID = UUID()
            let nodeID = UUID()
            var definition = AgentWorkflowDefinition(
                id: id,
                name: "Auto Role Flow",
                hostID: x.f.hostID,
                nodes: [AgentWorkflowNode(id: nodeID, name: "Run", agentInstanceID: roleID, input: .init(text: "Do the work"))],
                edges: [],
                entryNodeID: nodeID,
                initialInput: .init(text: "Task"),
                participants: [.init(agentInstanceID: roleID, name: "Worker")],
                workingDirectory: workingDirectory
            )
            definition.usesRoles = true
            if let launchSpec {
                definition.setLaunchSpec(launchSpec, for: roleID)
            }
            return (definition, roleID)
        }

        // 1. workflows.validate and workflows.save reject explicit spec.workingDirectory in orbieDirectory (and symlink/subpath).
        for badDir in [orbieDir, symlinkDir, orbieDir + "/child"] {
            let (def, _) = try makeDefinition(launchSpec: .init(pluginID: "codex", destination: .newRoom, workingDirectory: badDir))
            let encoded = try OrbieAPIParameters.encode(def)
            let validated = await x.call("workflows.validate", ["definition": encoded])
            #expect(!validated.ok, "Expected validate rejection for \(badDir)")
            let saved = await x.call("workflows.save", ["definition": encoded])
            #expect(!saved.ok, "Expected save rejection for \(badDir)")
        }

        // 2. Inherited definition.workingDirectory in orbieDirectory is rejected on validate & save.
        let (inheritedDef, _) = try makeDefinition(
            workingDirectory: orbieDir,
            launchSpec: .init(pluginID: "codex", destination: .newRoom, workingDirectory: nil)
        )
        let inheritedJSON = try OrbieAPIParameters.encode(inheritedDef)
        #expect(await !x.call("workflows.validate", ["definition": inheritedJSON]).ok)
        #expect(await !x.call("workflows.save", ["definition": inheritedJSON]).ok)

        // 3. Updating a legacy definition that already had workingDirectory == orbieDirectory:
        //    adding an auto-create spec with nil workingDirectory (inherits orbieDirectory) is rejected,
        //    while explicitly clearing workingDirectory succeeds.
        let (legacyDef, legacyRoleID) = try makeDefinition(workingDirectory: orbieDir, launchSpec: nil)
        let legacySaved = try await x.workflowStore.saveDefinition(legacyDef, expectedRevision: nil)
        var legacyWithSpec = legacySaved
        legacyWithSpec.workingDirectory = nil
        legacyWithSpec.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: nil), for: legacyRoleID)
        let badUpdate = try await x.call("workflows.save", [
            "definition": OrbieAPIParameters.encode(legacyWithSpec),
            "revision": .int(legacySaved.revision),
        ])
        #expect(!badUpdate.ok)

        // Starting that legacy workflow via orbie.workflows.start with roleLaunchSpecs inheriting workingDirectory == orbieDirectory is rejected with zero runs.
        let expiresAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        let badInheritedStart = try await x.call("workflows.start", [
            "id": .string(legacySaved.id.uuidString),
            "revision": .int(legacySaved.revision),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(UUID().uuidString),
            "roleLaunchSpecs": .object([
                legacyRoleID.uuidString: OrbieAPIParameters.encode(
                    AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: nil)
                ),
            ]),
        ])
        #expect(!badInheritedStart.ok)
        #expect(try await x.workflowStore.snapshot().runs.isEmpty)

        // Clearing legacy workingDirectory succeeds.
        var clearedLegacy = legacySaved
        clearedLegacy.workingDirectory = nil
        let clearReply = try await x.call("workflows.save", [
            "definition": OrbieAPIParameters.encode(clearedLegacy),
            "revision": .int(legacySaved.revision),
            "clearWorkingDirectory": .bool(true),
        ])
        #expect(clearReply.ok)

        // 4. workflows.start rejects explicit orbieDirectory in roleLaunchSpecs AND .existingRoom resolving to orbieDirectory via livePaneSnapshot.
        let (cleanDef, cleanRoleID) = try makeDefinition(workingDirectory: nil, launchSpec: nil)
        let savedClean = try await x.call("workflows.save", ["definition": OrbieAPIParameters.encode(cleanDef)])
        try #require(savedClean.ok, "\(savedClean.error?.message ?? "")")

        let badExplicitStart = try await x.call("workflows.start", [
            "id": .string(cleanDef.id.uuidString),
            "revision": .int(1),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(UUID().uuidString),
            "roleLaunchSpecs": .object([
                cleanRoleID.uuidString: OrbieAPIParameters.encode(
                    AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: symlinkDir)
                ),
            ]),
        ])
        #expect(!badExplicitStart.ok)
        #expect(try await x.workflowStore.snapshot().runs.isEmpty)

        // Cache valid, live forbidden: authoritative livePaneSnapshot MUST reject with zero runs.
        cachedDirBox.value = validDir
        liveDirBox.value = orbieDir
        let badRoomStart = try await x.call("workflows.start", [
            "id": .string(cleanDef.id.uuidString),
            "revision": .int(1),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(UUID().uuidString),
            "roleLaunchSpecs": .object([
                cleanRoleID.uuidString: OrbieAPIParameters.encode(
                    AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .existingRoom, session: roomRef, workingDirectory: nil)
                ),
            ]),
        ])
        #expect(!badRoomStart.ok)
        #expect(try await x.workflowStore.snapshot().runs.isEmpty)

        // 5. Cache forbidden (stale tabPanes points to orbieDir), live valid (livePaneSnapshot points to validDir):
        //    validate, save, and start MUST all succeed based on authoritative live state,
        //    and an already-started run preserves idempotent retry via existingStart without creating duplicate runs.
        cachedDirBox.value = orbieDir
        liveDirBox.value = validDir
        let (existingRoomDef, _) = try makeDefinition(
            workingDirectory: nil,
            launchSpec: .init(pluginID: "codex", destination: .existingRoom, session: roomRef, workingDirectory: nil)
        )
        let existingRoomJSON = try OrbieAPIParameters.encode(existingRoomDef)
        #expect(await x.call("workflows.validate", ["definition": existingRoomJSON]).ok)
        #expect(await x.call("workflows.save", ["definition": existingRoomJSON]).ok)

        let startRequestID = UUID()
        let validStartParams: [String: JSONValue] = try [
            "id": .string(cleanDef.id.uuidString),
            "revision": .int(1),
            "requestID": .string(startRequestID.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(UUID().uuidString),
            "roleLaunchSpecs": .object([
                cleanRoleID.uuidString: OrbieAPIParameters.encode(
                    AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .existingRoom, session: roomRef, workingDirectory: nil)
                ),
            ]),
        ]
        let started = await x.call("workflows.start", validStartParams)
        try #require(started.ok, "\(started.error?.message ?? "")")
        #expect(try await x.workflowStore.snapshot().runs.count == 1)

        // Even if the room directory later points into orbieDirectory, retrying the existing start requestID returns the original run.
        liveDirBox.value = orbieDir
        let idempotentRetry = await x.call("workflows.start", validStartParams)
        #expect(idempotentRetry.ok)
        #expect(idempotentRetry.result?["run"] == started.result?["run"])
        #expect(try await x.workflowStore.snapshot().runs.count == 1)

        // Verify direct store-level existingStart retry even for a pre-existing legacy run whose launchSpec directory is orbieDirectory.
        let legacyRunReqID = UUID()
        let (legacyRunDef, legacyRunRoleID) = try makeDefinition(
            workingDirectory: orbieDir,
            launchSpec: .init(pluginID: "codex", destination: .newRoom, workingDirectory: nil)
        )
        let savedLegacyRunDef = try await x.workflowStore.saveDefinition(legacyRunDef, expectedRevision: nil)
        let preExistingRun = try await x.workflowStore.start(
            definitionID: savedLegacyRunDef.id,
            expectedRevision: savedLegacyRunDef.revision,
            requestID: legacyRunReqID,
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(preExistingRun.id == legacyRunReqID)
        let retryLegacyRun = await x.call("workflows.start", [
            "id": .string(savedLegacyRunDef.id.uuidString),
            "revision": .int(savedLegacyRunDef.revision),
            "requestID": .string(legacyRunReqID.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(retryLegacyRun.ok)
        #expect(try await x.workflowStore.snapshot().runs.count == 2)
        // Meanwhile, a NEW start of that same legacy workflow via Orbie is rejected with zero new runs.
        let newStartOfLegacy = await x.call("workflows.start", [
            "id": .string(savedLegacyRunDef.id.uuidString),
            "revision": .int(savedLegacyRunDef.revision),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!newStartOfLegacy.ok)
        #expect(try await x.workflowStore.snapshot().runs.count == 2)
        _ = legacyRunRoleID

        try await x.f.cleanup()
    }

    @Test("R02: orbie.agents.create passes tilde-expanded workingDirectory into validateLaunchModel")
    func r02AgentsCreatePassesExpandedWorkingDirectoryToValidateLaunchModel() async throws {
        let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r02-home-\(UUID().uuidString.prefix(6))")
        let boundDir = fakeHome.appendingPathComponent("bound-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeHome) }

        var observed: [(pluginID: String, providerID: String?, workingDirectory: String?, model: String)] = []
        let x = try await Fixture(
            homeDirectory: { fakeHome.path },
            validateLaunchModel: { pluginID, providerID, workingDirectory, selection in
                observed.append((pluginID, providerID, workingDirectory, selection.model))
                let isBoundAccount = providerID == nil && workingDirectory == boundDir.path
                let allowedModel = isBoundAccount ? "bound-only" : "global-only"
                guard selection.model == allowedModel else {
                    throw AgentModelError("Model '\(selection.model)' is unavailable for \(isBoundAccount ? "bound" : "global") account.")
                }
                return selection
            }
        )

        // 1. Omitting providerID in `~/bound-proj`: rejects global-only model with zero launches.
        let rejected = await x.call("agents.create", [
            "requestID": .string(UUID().uuidString),
            "title": .string("Bound Reject"),
            "goal": .string("Check bound model"),
            "directory": .string("~/bound-proj"),
            "pluginID": .string("codex"),
            "model": .string("global-only"),
        ])
        #expect(!rejected.ok)
        #expect(x.f.launches.count == 1)
        #expect(observed.last?.workingDirectory == boundDir.path)
        #expect(observed.last?.providerID == nil)

        // 2. Omitting providerID in `~/bound-proj`: accepts bound-only model with expanded directory.
        let accepted = await x.call("agents.create", [
            "requestID": .string(UUID().uuidString),
            "title": .string("Bound Accept"),
            "goal": .string("Run with bound model"),
            "directory": .string("~/bound-proj"),
            "pluginID": .string("codex"),
            "model": .string("bound-only"),
        ])
        #expect(accepted.ok, "\(accepted.error?.message ?? "")")
        #expect(x.f.launches.count == 2)
        #expect(observed.last?.workingDirectory == boundDir.path)

        // 3. Preserved path: explicit providerID still overrides project binding.
        let explicit = await x.call("agents.create", [
            "requestID": .string(UUID().uuidString),
            "title": .string("Explicit Provider"),
            "goal": .string("Run with explicit provider"),
            "directory": .string("~/bound-proj"),
            "pluginID": .string("codex"),
            "providerID": .string("openai"),
            "model": .string("global-only"),
        ])
        #expect(explicit.ok, "\(explicit.error?.message ?? "")")
        #expect(observed.last?.providerID == "openai")
        #expect(observed.last?.workingDirectory == boundDir.path)

        try await x.f.cleanup()
    }

    @Test
    func orbieWorkflowsStartSupportsMaxRoundsRejectsConflictsAndNormalizesDelegationFingerprint() async throws {
        let x = try await Fixture()
        defer { Task { try? await x.f.cleanup() } }
        let devPane = try x.f.create(UUID(), pluginID: "codex", title: "Developer", directory: x.f.root.path)
        let revPane = try x.f.create(UUID(), pluginID: "claude-code", title: "Reviewer", directory: x.f.root.path)
        let roomID = UUID()
        let expiresAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        let feature = AgentWorkflowScenario.feature
        let bindings = try OrbieAPIParameters.encode([
            feature.leadRoleID.uuidString: AgentWorkflowTarget(hostID: x.f.hostID, windowID: devPane.windowID, paneID: devPane.paneID),
            feature.reviewerRoleID.uuidString: AgentWorkflowTarget(hostID: x.f.hostID, windowID: revPane.windowID, paneID: revPane.paneID),
        ])

        // 1. Top-level maximumRounds starts Feature with roundLimit == 5; next start without maximumRounds restores default 30.
        let customReq = UUID()
        let customStart = await x.call("workflows.start", [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(customReq.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "maximumRounds": .int(5),
        ])
        #expect(customStart.ok, "\(customStart.error?.message ?? "")")
        let customRun = try #require(try await x.workflowStore.snapshot().runs.first { $0.id == customReq })
        #expect(customRun.roundLimit == 5)
        _ = try await x.workflowStore.update(runID: customRun.id) { $0.end() }

        // 2. Conflict rejection: presetOptions + top-level maximumRounds or commit is rejected cleanly.
        let conflict1 = await x.call("workflows.start", [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "presetOptions": .object(["commit": .bool(true)]),
            "maximumRounds": .int(5),
        ])
        #expect(!conflict1.ok)
        let conflict2 = await x.call("workflows.start", [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "presetOptions": .object(["maximumRounds": .int(5)]),
            "commit": .bool(true),
        ])
        #expect(!conflict2.ok)

        // 3. Non-integer maximumRounds (bool, double, string) and non-looping presets are rejected.
        for badValue in [JSONValue.bool(true), .double(5.5), .string("5"), .int(0)] {
            let bad = await x.call("workflows.start", [
                "id": .string(feature.presetID.uuidString),
                "revision": .int(AgentWorkflowScenario.currentVersion),
                "requestID": .string(UUID().uuidString),
                "expiresAt": .string(expiresAt),
                "roomID": .string(roomID.uuidString),
                "roleBindings": bindings,
                "maximumRounds": badValue,
            ])
            #expect(!bad.ok)
        }
        let invBindings = try OrbieAPIParameters.encode([
            AgentWorkflowScenario.investigation.leadRoleID.uuidString: AgentWorkflowTarget(hostID: x.f.hostID, windowID: devPane.windowID, paneID: devPane.paneID),
        ])
        let nonLooping = await x.call("workflows.start", [
            "id": .string(AgentWorkflowScenario.investigation.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": invBindings,
            "maximumRounds": .int(5),
        ])
        #expect(!nonLooping.ok)

        // 4. Delegation fingerprint equivalence with parentMessageID: omitted <-> explicit default (30) <-> presetOptions default.
        let parentID = UUID()
        try await x.main.send(text: "Start feature workflow", id: parentID)
        try await x.f.interaction.store.update(parentID) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: parentID.uuidString, transcriptPath: "original", text: $0.prompt)
        }

        let reqA = UUID()
        let baseParamsA: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqA.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID.uuidString),
        ]
        let firstA = await x.call("workflows.start", baseParamsA)
        #expect(firstA.ok, "\(firstA.error?.message ?? "")")
        let runA = try #require(try await x.workflowStore.snapshot().runs.first { $0.id == reqA })
        #expect(runA.roundLimit == 30)

        // Retry reqA passing explicit default maximumRounds: 30 (top-level AND nested presetOptions) matches fingerprint & existingStart!
        var retryATop = baseParamsA
        retryATop["maximumRounds"] = .int(30)
        #expect(await x.call("workflows.start", retryATop).ok)
        var retryANested = baseParamsA
        retryANested["presetOptions"] = .object(["maximumRounds": .int(30)])
        #expect(await x.call("workflows.start", retryANested).ok)

        // Retrying reqA with non-default maximumRounds: 8 is rejected!
        var conflictA = baseParamsA
        conflictA["maximumRounds"] = .int(8)
        #expect(await !x.call("workflows.start", conflictA).ok)
        _ = try await x.workflowStore.update(runID: runA.id) { $0.end() }

        // Reverse direction: first start passes explicit default maximumRounds: 30, retry omits maximumRounds!
        let reqB = UUID()
        let baseParamsB: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqB.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID.uuidString),
        ]
        var firstBParams = baseParamsB
        firstBParams["maximumRounds"] = .int(30)
        let firstB = await x.call("workflows.start", firstBParams)
        #expect(firstB.ok, "\(firstB.error?.message ?? "")")
        let retryBOmitted = await x.call("workflows.start", baseParamsB)
        #expect(retryBOmitted.ok, "\(retryBOmitted.error?.message ?? "")")
        _ = try await x.workflowStore.update(runID: reqB) { $0.end() }

        // 4b (#1a): Equivalent non-default custom maximumRounds replays idempotently between top-level and nested presetOptions.
        let reqC = UUID()
        let baseParamsC: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqC.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID.uuidString),
        ]
        var firstCTop = baseParamsC
        firstCTop["maximumRounds"] = .int(5)
        let resC1 = await x.call("workflows.start", firstCTop)
        #expect(resC1.ok, "\(resC1.error?.message ?? "")")
        var retryCNested = baseParamsC
        retryCNested["presetOptions"] = .object(["maximumRounds": .int(5)])
        let resC2 = await x.call("workflows.start", retryCNested)
        #expect(resC2.ok, "\(resC2.error?.message ?? "")")
        var conflictCNested = baseParamsC
        conflictCNested["presetOptions"] = .object(["maximumRounds": .int(8)])
        #expect(await !x.call("workflows.start", conflictCNested).ok)
        _ = try await x.workflowStore.update(runID: reqC) { $0.end() }

        // Reverse direction with combined commit + custom maximumRounds: nested -> top-level!
        let reqD = UUID()
        let baseParamsD: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqD.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID.uuidString),
        ]
        var firstDNested = baseParamsD
        firstDNested["presetOptions"] = .object(["commit": .bool(true), "maximumRounds": .int(4)])
        #expect(await x.call("workflows.start", firstDNested).ok)
        var retryDTop = baseParamsD
        retryDTop["commit"] = .bool(true)
        retryDTop["maximumRounds"] = .int(4)
        let resD2 = await x.call("workflows.start", retryDTop)
        #expect(resD2.ok, "\(resD2.error?.message ?? "")")
        _ = try await x.workflowStore.update(runID: reqD) { $0.end() }

        // 4b-2 (#1a round 2): Equivalent default-rounds shapes replay idempotently in both directions:
        // (i) presetOptions: {} <-> presetOptions: {maximumRounds: 30} <-> omitted <-> commit: false
        let reqE = UUID()
        let baseParamsE: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqE.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID.uuidString),
        ]
        var firstEEmpty = baseParamsE
        firstEEmpty["presetOptions"] = .object([:])
        let resE1 = await x.call("workflows.start", firstEEmpty)
        #expect(resE1.ok, "\(resE1.error?.message ?? "")")
        var retryEDefaultNested = baseParamsE
        retryEDefaultNested["presetOptions"] = .object(["maximumRounds": .int(30)])
        let resE2 = await x.call("workflows.start", retryEDefaultNested)
        #expect(resE2.ok, "\(resE2.error?.message ?? "")")
        let resE3 = await x.call("workflows.start", baseParamsE)
        #expect(resE3.ok, "\(resE3.error?.message ?? "")")
        var retryEFalseCommit = baseParamsE
        retryEFalseCommit["commit"] = .bool(false)
        let resE4 = await x.call("workflows.start", retryEFalseCommit)
        #expect(resE4.ok, "\(resE4.error?.message ?? "")")
        var conflictE = baseParamsE
        conflictE["maximumRounds"] = .int(8)
        #expect(await !x.call("workflows.start", conflictE).ok)
        _ = try await x.workflowStore.update(runID: reqE) { $0.end() }

        // (ii) top-level commit: true <-> presetOptions: {commit: true, maximumRounds: 30} <-> presetOptions: {commit: true}
        let reqF = UUID()
        let baseParamsF: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqF.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID.uuidString),
        ]
        var firstFTopCommit = baseParamsF
        firstFTopCommit["commit"] = .bool(true)
        let resF1 = await x.call("workflows.start", firstFTopCommit)
        #expect(resF1.ok, "\(resF1.error?.message ?? "")")
        var retryFNestedCommitDefault = baseParamsF
        retryFNestedCommitDefault["presetOptions"] = .object(["commit": .bool(true), "maximumRounds": .int(30)])
        let resF2 = await x.call("workflows.start", retryFNestedCommitDefault)
        #expect(resF2.ok, "\(resF2.error?.message ?? "")")
        var retryFNestedCommit = baseParamsF
        retryFNestedCommit["presetOptions"] = .object(["commit": .bool(true)])
        let resF3 = await x.call("workflows.start", retryFNestedCommit)
        #expect(resF3.ok, "\(resF3.error?.message ?? "")")
        #expect(await !x.call("workflows.start", baseParamsF).ok)
        var conflictF = baseParamsF
        conflictF["presetOptions"] = .object(["commit": .bool(true), "maximumRounds": .int(8)])
        #expect(await !x.call("workflows.start", conflictF).ok)
        _ = try await x.workflowStore.update(runID: reqF) { $0.end() }

        // Reverse direction: nested commit + default maximumRounds -> top-level commit: true
        let reqG = UUID()
        let baseParamsG: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqG.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID.uuidString),
        ]
        var firstGNested = baseParamsG
        firstGNested["presetOptions"] = .object(["commit": .bool(true), "maximumRounds": .int(30)])
        #expect(await x.call("workflows.start", firstGNested).ok)
        var retryGTop = baseParamsG
        retryGTop["commit"] = .bool(true)
        let resG2 = await x.call("workflows.start", retryGTop)
        #expect(resG2.ok, "\(resG2.error?.message ?? "")")
        _ = try await x.workflowStore.update(runID: reqG) { $0.end() }

        // (iii) Pre-change persisted delegation fingerprints (raw top-level commit: true and raw presetOptions: {})
        // remain compatible on equivalent retries and still reject conflicting options.
        let legacyEncoder = JSONEncoder()
        legacyEncoder.outputFormatting = .sortedKeys
        let callerInstance = try #require(try await x.f.interaction.store.message(parentID)?.instance)

        let reqLegacyCommit = UUID()
        let legacyCommitBase: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqLegacyCommit.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID.uuidString),
        ]
        var legacyCommitRaw = legacyCommitBase
        legacyCommitRaw["commit"] = .bool(true)
        let legacyCommitHash = Data(SHA256.hash(data: try legacyEncoder.encode(legacyCommitRaw)))
        _ = try await x.f.interaction.store.reserveWorkflow(
            parentID: parentID,
            caller: callerInstance,
            request: .init(
                requestID: reqLegacyCommit,
                messageID: UUID(),
                fingerprint: legacyCommitHash,
                notify: false,
                summarize: true,
                workflowDefinitionID: feature.presetID
            )
        )
        var retryLegacyCommitNested = legacyCommitBase
        retryLegacyCommitNested["presetOptions"] = .object(["commit": .bool(true), "maximumRounds": .int(30)])
        let resLegacyCommit1 = await x.call("workflows.start", retryLegacyCommitNested)
        #expect(resLegacyCommit1.ok, "\(resLegacyCommit1.error?.message ?? "")")
        var retryLegacyCommitTopDefault = legacyCommitBase
        retryLegacyCommitTopDefault["commit"] = .bool(true)
        retryLegacyCommitTopDefault["maximumRounds"] = .int(30)
        #expect(await x.call("workflows.start", retryLegacyCommitTopDefault).ok)
        var conflictLegacyCommit = legacyCommitBase
        conflictLegacyCommit["commit"] = .bool(true)
        conflictLegacyCommit["maximumRounds"] = .int(8)
        #expect(await !x.call("workflows.start", conflictLegacyCommit).ok)
        #expect(await !x.call("workflows.start", legacyCommitBase).ok)
        _ = try await x.workflowStore.update(runID: reqLegacyCommit) { $0.end() }

        let reqLegacyEmpty = UUID()
        let legacyEmptyBase: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqLegacyEmpty.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID.uuidString),
        ]
        var legacyEmptyRaw = legacyEmptyBase
        legacyEmptyRaw["presetOptions"] = .object([:])
        let legacyEmptyHash = Data(SHA256.hash(data: try legacyEncoder.encode(legacyEmptyRaw)))
        _ = try await x.f.interaction.store.reserveWorkflow(
            parentID: parentID,
            caller: callerInstance,
            request: .init(
                requestID: reqLegacyEmpty,
                messageID: UUID(),
                fingerprint: legacyEmptyHash,
                notify: false,
                summarize: true,
                workflowDefinitionID: feature.presetID
            )
        )
        var retryLegacyEmptyDefault = legacyEmptyBase
        retryLegacyEmptyDefault["presetOptions"] = .object(["maximumRounds": .int(30)])
        let resLegacyEmpty1 = await x.call("workflows.start", retryLegacyEmptyDefault)
        #expect(resLegacyEmpty1.ok, "\(resLegacyEmpty1.error?.message ?? "")")
        #expect(await x.call("workflows.start", legacyEmptyRaw).ok)
        var conflictLegacyEmpty = legacyEmptyBase
        conflictLegacyEmpty["commit"] = .bool(true)
        #expect(await !x.call("workflows.start", conflictLegacyEmpty).ok)
        _ = try await x.workflowStore.update(runID: reqLegacyEmpty) { $0.end() }

        // 4c (#1b): Deterministic invalid preset max rounds under a valid parentMessageID MUST NOT consume delegation slots!
        let delegationsBeforeInvalid = try await x.f.interaction.store.message(parentID)?.delegations?.count ?? 0
        let invalidInvWithParent = await x.call("workflows.start", [
            "id": .string(AgentWorkflowScenario.investigation.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": invBindings,
            "parentMessageID": .string(parentID.uuidString),
            "maximumRounds": .int(5),
        ])
        #expect(!invalidInvWithParent.ok)
        let invalidZeroWithParent = await x.call("workflows.start", [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID.uuidString),
            "maximumRounds": .int(0),
        ])
        #expect(!invalidZeroWithParent.ok)
        let customNode = AgentWorkflowNode(name: "Content", content: .init(text: "Task"))
        let customSaved = try await x.workflow.save(
            AgentWorkflowDefinition(name: "Custom No Preset", hostID: x.f.hostID, nodes: [customNode], edges: [], entryNodeID: customNode.id),
            expectedRevision: nil
        )
        let invalidCustomWithParent = await x.call("workflows.start", [
            "id": .string(customSaved.id.uuidString),
            "revision": .int(customSaved.revision),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "parentMessageID": .string(parentID.uuidString),
            "maximumRounds": .int(5),
        ])
        #expect(!invalidCustomWithParent.ok)
        let delegationsAfterInvalid = try await x.f.interaction.store.message(parentID)?.delegations?.count ?? 0
        #expect(delegationsAfterInvalid == delegationsBeforeInvalid)

        // 5. Release with publish: true, requiresArtifacts: false, maximumRounds: 3 succeeds with roundLimit == 3.
        let rel = AgentWorkflowScenario.release
        let relBindings = try OrbieAPIParameters.encode([
            rel.leadRoleID.uuidString: AgentWorkflowTarget(hostID: x.f.hostID, windowID: devPane.windowID, paneID: devPane.paneID),
            rel.reviewerRoleID.uuidString: AgentWorkflowTarget(hostID: x.f.hostID, windowID: revPane.windowID, paneID: revPane.paneID),
        ])
        let relReq = UUID()
        let relStart = await x.call("workflows.start", [
            "id": .string(rel.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(relReq.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": relBindings,
            "publish": .bool(true),
            "requiresArtifacts": .bool(false),
            "maximumRounds": .int(3),
        ])
        #expect(relStart.ok, "\(relStart.error?.message ?? "")")
        let relRun = try #require(try await x.workflowStore.snapshot().runs.first { $0.id == relReq })
        #expect(relRun.roundLimit == 3)
        _ = try await x.workflowStore.update(runID: relReq) { $0.end() }

        // Release default-rounds combined replay: top-level publish: true, requiresArtifacts: true <-> presetOptions: {publish: true, maximumRounds: 10}
        let relDefaultReq = UUID()
        let relDefaultBase: [String: JSONValue] = [
            "id": .string(rel.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(relDefaultReq.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": relBindings,
            "parentMessageID": .string(parentID.uuidString),
        ]
        var relTopDefault = relDefaultBase
        relTopDefault["publish"] = .bool(true)
        relTopDefault["requiresArtifacts"] = .bool(true)
        let relDef1 = await x.call("workflows.start", relTopDefault)
        #expect(relDef1.ok, "\(relDef1.error?.message ?? "")")
        var relNestedDefault = relDefaultBase
        relNestedDefault["presetOptions"] = .object(["publish": .bool(true), "maximumRounds": .int(10)])
        let relDef2 = await x.call("workflows.start", relNestedDefault)
        #expect(relDef2.ok, "\(relDef2.error?.message ?? "")")
        _ = try await x.workflowStore.update(runID: relDefaultReq) { $0.end() }

        // 6 (#1a round 3): Pre-change persisted delegations with explicit default booleans (top-level & nested)
        // replay idempotently across upgraded presetOptions shapes while strictly rejecting option/round conflicts.
        try await x.f.interaction.store.update(parentID) { $0.status = .succeeded }
        let parentID2 = UUID()
        try await x.main.send(text: "Verify legacy default boolean delegations", id: parentID2)
        try await x.f.interaction.store.update(parentID2) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: parentID2.uuidString, transcriptPath: "original", text: $0.prompt)
        }

        func seedLegacyDelegation(
            requestID: UUID,
            definitionID: UUID,
            rawParams: [String: JSONValue]
        ) async throws {
            let fingerprint = Data(SHA256.hash(data: try legacyEncoder.encode(rawParams)))
            _ = try await x.f.interaction.store.reserveWorkflow(
                parentID: parentID2,
                caller: callerInstance,
                request: .init(
                    requestID: requestID,
                    messageID: UUID(),
                    fingerprint: fingerprint,
                    notify: false,
                    summarize: true,
                    workflowDefinitionID: definitionID
                )
            )
        }

        // (i) Legacy Feature top-level `commit: false` -> retry `presetOptions: {maximumRounds: 30}` & omitted.
        let reqLegacyCommitFalse = UUID()
        let legacyCommitFalseBase: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqLegacyCommitFalse.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID2.uuidString),
        ]
        var legacyCommitFalseRaw = legacyCommitFalseBase
        legacyCommitFalseRaw["commit"] = .bool(false)
        try await seedLegacyDelegation(requestID: reqLegacyCommitFalse, definitionID: feature.presetID, rawParams: legacyCommitFalseRaw)
        var retryCommitFalseNestedDefault = legacyCommitFalseBase
        retryCommitFalseNestedDefault["presetOptions"] = .object(["maximumRounds": .int(30)])
        let resLegacyCommitFalse1 = await x.call("workflows.start", retryCommitFalseNestedDefault)
        #expect(resLegacyCommitFalse1.ok, "\(resLegacyCommitFalse1.error?.message ?? "")")
        #expect(await x.call("workflows.start", legacyCommitFalseBase).ok)
        var conflictCommitFalseTrue = legacyCommitFalseBase
        conflictCommitFalseTrue["commit"] = .bool(true)
        #expect(await !x.call("workflows.start", conflictCommitFalseTrue).ok)
        var conflictCommitFalseRounds = legacyCommitFalseBase
        conflictCommitFalseRounds["maximumRounds"] = .int(8)
        #expect(await !x.call("workflows.start", conflictCommitFalseRounds).ok)
        _ = try await x.workflowStore.update(runID: reqLegacyCommitFalse) { $0.end() }

        // (ii) Legacy Feature nested `presetOptions: {commit: false}` -> retry `presetOptions: {maximumRounds: 30}` & omitted.
        let reqLegacyCommitFalseNested = UUID()
        let legacyCommitFalseNestedBase: [String: JSONValue] = [
            "id": .string(feature.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqLegacyCommitFalseNested.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": bindings,
            "parentMessageID": .string(parentID2.uuidString),
        ]
        var legacyCommitFalseNestedRaw = legacyCommitFalseNestedBase
        legacyCommitFalseNestedRaw["presetOptions"] = .object(["commit": .bool(false)])
        try await seedLegacyDelegation(requestID: reqLegacyCommitFalseNested, definitionID: feature.presetID, rawParams: legacyCommitFalseNestedRaw)
        var retryCommitFalseNested2 = legacyCommitFalseNestedBase
        retryCommitFalseNested2["presetOptions"] = .object(["maximumRounds": .int(30)])
        let resLegacyCommitFalseNested1 = await x.call("workflows.start", retryCommitFalseNested2)
        #expect(resLegacyCommitFalseNested1.ok, "\(resLegacyCommitFalseNested1.error?.message ?? "")")
        #expect(await x.call("workflows.start", legacyCommitFalseNestedBase).ok)
        var conflictCommitFalseNested = legacyCommitFalseNestedBase
        conflictCommitFalseNested["presetOptions"] = .object(["commit": .bool(true), "maximumRounds": .int(30)])
        #expect(await !x.call("workflows.start", conflictCommitFalseNested).ok)
        _ = try await x.workflowStore.update(runID: reqLegacyCommitFalseNested) { $0.end() }

        // (iii) Legacy Release top-level `publish: true, requiresArtifacts: true` -> retry `presetOptions: {publish: true, maximumRounds: 10}` & `publish: true`.
        let reqLegacyRelPubArt = UUID()
        let legacyRelPubArtBase: [String: JSONValue] = [
            "id": .string(rel.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqLegacyRelPubArt.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": relBindings,
            "parentMessageID": .string(parentID2.uuidString),
        ]
        var legacyRelPubArtRaw = legacyRelPubArtBase
        legacyRelPubArtRaw["publish"] = .bool(true)
        legacyRelPubArtRaw["requiresArtifacts"] = .bool(true)
        try await seedLegacyDelegation(requestID: reqLegacyRelPubArt, definitionID: rel.presetID, rawParams: legacyRelPubArtRaw)
        var retryRelPubDefaultNested = legacyRelPubArtBase
        retryRelPubDefaultNested["presetOptions"] = .object(["publish": .bool(true), "maximumRounds": .int(10)])
        let resLegacyRelPubArt1 = await x.call("workflows.start", retryRelPubDefaultNested)
        #expect(resLegacyRelPubArt1.ok, "\(resLegacyRelPubArt1.error?.message ?? "")")
        var retryRelPubTopOnly = legacyRelPubArtBase
        retryRelPubTopOnly["publish"] = .bool(true)
        #expect(await x.call("workflows.start", retryRelPubTopOnly).ok)
        var conflictRelNoArt = legacyRelPubArtBase
        conflictRelNoArt["presetOptions"] = .object(["publish": .bool(true), "requiresArtifacts": .bool(false), "maximumRounds": .int(10)])
        #expect(await !x.call("workflows.start", conflictRelNoArt).ok)
        var conflictRelRounds = legacyRelPubArtBase
        conflictRelRounds["presetOptions"] = .object(["publish": .bool(true), "maximumRounds": .int(3)])
        #expect(await !x.call("workflows.start", conflictRelRounds).ok)
        #expect(await !x.call("workflows.start", legacyRelPubArtBase).ok)
        _ = try await x.workflowStore.update(runID: reqLegacyRelPubArt) { $0.end() }

        // (iv) Legacy Release nested `presetOptions: {publish: true, requiresArtifacts: true}` -> retry `presetOptions: {publish: true, maximumRounds: 10}`.
        let reqLegacyRelPubArtNested = UUID()
        let legacyRelPubArtNestedBase: [String: JSONValue] = [
            "id": .string(rel.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqLegacyRelPubArtNested.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": relBindings,
            "parentMessageID": .string(parentID2.uuidString),
        ]
        var legacyRelPubArtNestedRaw = legacyRelPubArtNestedBase
        legacyRelPubArtNestedRaw["presetOptions"] = .object(["publish": .bool(true), "requiresArtifacts": .bool(true)])
        try await seedLegacyDelegation(requestID: reqLegacyRelPubArtNested, definitionID: rel.presetID, rawParams: legacyRelPubArtNestedRaw)
        var retryRelPubNested2 = legacyRelPubArtNestedBase
        retryRelPubNested2["presetOptions"] = .object(["publish": .bool(true), "maximumRounds": .int(10)])
        let resLegacyRelPubArtNested1 = await x.call("workflows.start", retryRelPubNested2)
        #expect(resLegacyRelPubArtNested1.ok, "\(resLegacyRelPubArtNested1.error?.message ?? "")")
        var conflictRelPubNestedNoArt = legacyRelPubArtNestedBase
        conflictRelPubNestedNoArt["presetOptions"] = .object(["publish": .bool(true), "requiresArtifacts": .bool(false)])
        #expect(await !x.call("workflows.start", conflictRelPubNestedNoArt).ok)
        _ = try await x.workflowStore.update(runID: reqLegacyRelPubArtNested) { $0.end() }

        // (v) Legacy Release top-level `publish: false` -> retry omitted & `presetOptions: {}`; `publish: true` rejected.
        let reqLegacyRelPubFalse = UUID()
        let legacyRelPubFalseBase: [String: JSONValue] = [
            "id": .string(rel.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqLegacyRelPubFalse.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": relBindings,
            "parentMessageID": .string(parentID2.uuidString),
        ]
        var legacyRelPubFalseRaw = legacyRelPubFalseBase
        legacyRelPubFalseRaw["publish"] = .bool(false)
        try await seedLegacyDelegation(requestID: reqLegacyRelPubFalse, definitionID: rel.presetID, rawParams: legacyRelPubFalseRaw)
        let resLegacyRelPubFalse1 = await x.call("workflows.start", legacyRelPubFalseBase)
        #expect(resLegacyRelPubFalse1.ok, "\(resLegacyRelPubFalse1.error?.message ?? "")")
        var conflictRelPubTrue = legacyRelPubFalseBase
        conflictRelPubTrue["publish"] = .bool(true)
        #expect(await !x.call("workflows.start", conflictRelPubTrue).ok)
        _ = try await x.workflowStore.update(runID: reqLegacyRelPubFalse) { $0.end() }

        // (vi) Legacy Release top-level `publish: true, requiresArtifacts: false` -> retry nested default max rounds; omitting requiresArtifacts rejected.
        let reqLegacyRelNoArt = UUID()
        let legacyRelNoArtBase: [String: JSONValue] = [
            "id": .string(rel.presetID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(reqLegacyRelNoArt.uuidString),
            "expiresAt": .string(expiresAt),
            "roomID": .string(roomID.uuidString),
            "roleBindings": relBindings,
            "parentMessageID": .string(parentID2.uuidString),
        ]
        var legacyRelNoArtRaw = legacyRelNoArtBase
        legacyRelNoArtRaw["publish"] = .bool(true)
        legacyRelNoArtRaw["requiresArtifacts"] = .bool(false)
        try await seedLegacyDelegation(requestID: reqLegacyRelNoArt, definitionID: rel.presetID, rawParams: legacyRelNoArtRaw)
        var retryRelNoArtNestedDefault = legacyRelNoArtBase
        retryRelNoArtNestedDefault["presetOptions"] = .object(["publish": .bool(true), "requiresArtifacts": .bool(false), "maximumRounds": .int(10)])
        let resLegacyRelNoArt1 = await x.call("workflows.start", retryRelNoArtNestedDefault)
        #expect(resLegacyRelNoArt1.ok, "\(resLegacyRelNoArt1.error?.message ?? "")")
        var conflictRelNoArtToTrue = legacyRelNoArtBase
        conflictRelNoArtToTrue["presetOptions"] = .object(["publish": .bool(true), "maximumRounds": .int(10)])
        #expect(await !x.call("workflows.start", conflictRelNoArtToTrue).ok)
        _ = try await x.workflowStore.update(runID: reqLegacyRelNoArt) { $0.end() }
    }

    @Test
    func orbieWorkflowShowAndStartRejectMixedPresetOptions() async throws {
        let x = try await Fixture()
        let featureID = AgentWorkflowScenario.feature.presetID.uuidString
        let mixedShow = await x.call("workflows.show", [
            "id": .string(featureID),
            "presetOptions": .object(["commit": .bool(true)]),
            "acceptance": .bool(true),
        ])
        #expect(!mixedShow.ok)
        #expect(mixedShow.error?.message.contains("not both") == true)

        let mixedStart = await x.call("workflows.start", [
            "id": .string(featureID),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(ISO8601DateFormatter().string(from: .now.addingTimeInterval(3_600))),
            "roomID": .string(UUID().uuidString),
            "presetOptions": .object(["commit": .bool(true)]),
            "acceptance": .bool(true),
        ])
        #expect(!mixedStart.ok)
        #expect(mixedStart.error?.message.contains("not both") == true)

        // Preserved path: standalone top-level acceptance succeeds cleanly on workflows.show.
        let standaloneShow = await x.call("workflows.show", [
            "id": .string(featureID),
            "acceptance": .bool(true),
        ])
        #expect(standaloneShow.ok, "\(standaloneShow.error?.message ?? "")")
        try await x.f.cleanup()
    }

    @Test
    func f1OrbieSchedulesAllNineMethodsAutoReviewAndWorkflowPreservation() async throws {
        var scheduleService: AgentScheduleService?
        let x = try await Fixture(schedules: { scheduleService })
        defer { Task { try? await x.f.cleanup() } }

        let targetAgent = AgentWorkflowInstance(
            hostID: x.f.hostID,
            pluginID: "codex",
            processID: 9001,
            processRuntimeID: "501:9001:100:0",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%90",
            conversationID: UUID().uuidString,
            displayName: "Worker",
            workingDirectory: x.f.root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let schedStore = AgentScheduleStore(
            fileURL: x.f.root.appendingPathComponent("Schedules/orbie-schedules.json"),
            hostID: x.f.hostID
        )
        let sentCount = LockIsolated(0)
        let service = AgentScheduleService(
            store: schedStore,
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
            refreshInstances: { [targetAgent] },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in nil },
            sendTrackedMessage: { _, _, _ in sentCount.withValue { $0 += 1 } },
            lookupMessage: { _ in nil },
            lookupWorkflowArchive: { try await x.workflowStore.snapshot() },
            startWorkflow: { _ in throw AgentScheduleError("unused") },
            orbieDirectoryPath: { x.f.paths.orbieDirectory.path }
        )
        scheduleService = service

        // 1. list (empty) succeeds without workflow id/revision checks!
        let initialList = await x.call("schedules.list")
        #expect(initialList.ok, "\(initialList.error?.message ?? "")")

        // 2. create message schedule succeeds with .orbieManaged scope.
        let created = await x.call("schedules.create", [
            "name": .string("Orbie Ping"),
            "action_type": .string("message"),
            "agent_id": .string(targetAgent.agentID.rawValue),
            "text": .string("Check status"),
            "every": .string("15m"),
        ])
        #expect(created.ok, "\(created.error?.message ?? "")")
        guard case let .object(createdSched)? = created.result?["schedule"],
              let schedID = createdSched["id"]?.stringValue,
              let rev1 = createdSched["revision"]?.intValue else {
            Issue.record("Missing created schedule payload")
            return
        }

        // 3. show & history succeed without revision.
        let shown = await x.call("schedules.show", ["id": .string(schedID)])
        #expect(shown.ok, "\(shown.error?.message ?? "")")
        let initialHistory = await x.call("schedules.history", ["id": .string(schedID)])
        #expect(initialHistory.ok, "\(initialHistory.error?.message ?? "")")

        // 4. update succeeds and bumps revision; stale revision returns revision_conflict.
        let staleUpdate = await x.call("schedules.update", [
            "id": .string(schedID),
            "revision": .int(rev1 + 9),
            "name": .string("Stale"),
        ])
        #expect(!staleUpdate.ok && staleUpdate.error?.code == "revision_conflict")

        let updated = await x.call("schedules.update", [
            "id": .string(schedID),
            "revision": .int(rev1),
            "name": .string("Orbie Ping Updated"),
        ])
        #expect(updated.ok, "\(updated.error?.message ?? "")")
        guard case let .object(updatedSched)? = updated.result?["schedule"],
              let rev2 = updatedSched["revision"]?.intValue else {
            Issue.record("Missing updated schedule payload")
            return
        }

        // 5. disable, enable, run_now, and history succeed.
        let disabled = await x.call("schedules.disable", ["id": .string(schedID), "revision": .int(rev2)])
        #expect(disabled.ok, "\(disabled.error?.message ?? "")")
        guard case let .object(disabledSched)? = disabled.result?["schedule"],
              let rev3 = disabledSched["revision"]?.intValue else {
            Issue.record("Missing disabled schedule payload")
            return
        }
        let enabled = await x.call("schedules.enable", ["id": .string(schedID), "revision": .int(rev3)])
        #expect(enabled.ok, "\(enabled.error?.message ?? "")")
        guard case let .object(enabledSched)? = enabled.result?["schedule"],
              let rev4 = enabledSched["revision"]?.intValue else {
            Issue.record("Missing enabled schedule payload")
            return
        }
        let runNow = await x.call("schedules.run_now", ["id": .string(schedID), "revision": .int(rev4)])
        #expect(runNow.ok, "\(runNow.error?.message ?? "")")
        #expect(sentCount.value == 1)

        // 6. Orbie rejects nested role_launch_specs attachment fields (F4) and rejects "host" parameter (F2 boundary).
        let feature = AgentWorkflowScenario.feature
        let nestedAttachment = await x.call("schedules.create", [
            "name": .string("Orbie Nested Attachment"),
            "action_type": .string("workflow"),
            "definition_id": .string(feature.presetID.uuidString),
            "room_id": .string(UUID().uuidString),
            "every": .string("15m"),
            "role_launch_specs": .object([
                feature.leadRoleID.uuidString: .object([
                    "pluginID": .string("codex"),
                    "destination": .string("newRoom"),
                    "workingDirectory": .string(x.f.root.path),
                    "attachmentIDs": .array([.string(UUID().uuidString)]),
                ]),
            ]),
        ])
        #expect(!nestedAttachment.ok && nestedAttachment.error?.code == "attachments_unsupported")

        let hostRejected = await x.call("schedules.list", ["host": .string("local")])
        #expect(!hostRejected.ok && hostRejected.error?.code == "invalid_params")

        // 7. Orbie automatic review keeps reads (list/show/history) allowed and blocks writes (create/delete).
        let caller = try #require(x.main.instance)
        var reviewMessage = AgentMessage(
            id: UUID(),
            instance: caller,
            text: "Automatic review summary",
            now: Date()
        )
        reviewMessage.summaryOf = UUID()
        try await x.f.interaction.store.insert(reviewMessage)
        let orbieStore = OrbieStore(paths: x.f.paths, hostID: x.f.hostID)
        var orbieRecord = try await orbieStore.load()
        orbieRecord.messageIDs.append(reviewMessage.id)
        try await orbieStore.save(orbieRecord)
        #expect(await x.call("schedules.list").ok)
        #expect(await x.call("schedules.show", ["id": .string(schedID)]).ok)
        #expect(await x.call("schedules.history", ["id": .string(schedID)]).ok)
        let blockedCreate = await x.call("schedules.create", [
            "name": .string("Blocked During Review"),
            "action_type": .string("message"),
            "agent_id": .string(targetAgent.agentID.rawValue),
            "text": .string("Should fail"),
            "every": .string("15m"),
        ])
        #expect(!blockedCreate.ok)
        #expect(blockedCreate.error?.message == "Automatic Orbie reviews are read-only.")
        let blockedDelete = await x.call("schedules.delete", ["id": .string(schedID), "revision": .int(rev4)])
        #expect(!blockedDelete.ok)
        #expect(blockedDelete.error?.message == "Automatic Orbie reviews are read-only.")

        // End the review so delete completes cleanly.
        try await x.f.interaction.store.update(reviewMessage.id) { $0.status = .succeeded }
        let refreshedShow = await x.call("schedules.show", ["id": .string(schedID)])
        guard case let .object(latestSched)? = refreshedShow.result?["schedule"],
              let latestRev = latestSched["revision"]?.intValue else {
            Issue.record("Missing latest schedule revision")
            return
        }
        let deleted = await x.call("schedules.delete", ["id": .string(schedID), "revision": .int(latestRev)])
        #expect(deleted.ok, "\(deleted.error?.message ?? "")")

        // 8. Preserved path: orbie.workflows.* still enforces Workflow parameter validation & listing.
        let wfList = await x.call("workflows.list")
        #expect(wfList.ok)
        let badWfPause = await x.call("workflows.pause", ["unexpected": .bool(true)])
        #expect(!badWfPause.ok)
    }
}

final private class SendableDirectoryBox: @unchecked Sendable {
    var value: String
    init(_ value: String) {
        self.value = value
    }
}
