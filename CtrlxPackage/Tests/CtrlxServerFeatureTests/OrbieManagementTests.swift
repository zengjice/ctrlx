import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerFeature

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
        init() async throws {
            let f = try await AgentInteractionTestSupport()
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
            let service = AgentWorkflowService(store: store, scan: { _ in [] }, schedule: { _ in })
            self.workflow = service
            let management = OrbieManagementService(orbiters: orbiters, interaction: f.interaction, workflows: { service }, vocabulary: .fileBacked(url: f.root.appendingPathComponent("vocabulary.json")))
            self.query = OrbieQueryService(orbie: .init(paths: f.paths, hostID: f.hostID), orbiters: .init(paths: f.paths, hostID: f.hostID), interaction: f.interaction, workflows: { try await service.snapshot() }, inspect: { $0 }, manage: { request, caller in
                try await management.handle(request, caller: caller)
            })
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
    }

    @Test
    func scenarioDiscoveryReturnsLocalEditableDraftsWithoutMutations() async throws {
        let x = try await Fixture()
        let list = await x.call("workflows.templates")
        guard case let .array(templates)? = list.result?["templates"] else {
            Issue.record("Missing template catalog")
            return
        }
        #expect(templates.count == 8)
        for scenario in AgentWorkflowScenario.allCases {
            let response = await x.call("workflows.template", ["scenario": .string(scenario.id), "publish": .bool(scenario == .release)])
            let value = try #require(response.result?["definition"])
            let draft = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONEncoder().encode(value))
            #expect(draft.hostID == x.f.hostID && draft.agentTargets == nil)
            #expect(await x.call("workflows.validate", ["definition": value]).ok)
            #expect(draft.nodes.contains(where: { $0.kind == .approval }) == (scenario == .release))
        }
        #expect(await !x.call("workflows.template", ["scenario": .string("code-review"), "commit": .bool(true)]).ok)
        #expect(await !x.call("workflows.template", ["scenario": .string("release"), "autoApprove": .bool(true)]).ok)
        #expect(await !x.call("workflows.decideApproval").ok)
        let snapshot = try await x.workflow.snapshot()
        #expect(snapshot.definitions.isEmpty && snapshot.runs.isEmpty)
        try await x.f.cleanup()
    }

    @Test(arguments: ["none", "native-failure", "auth-reply"])
    func builtInVocabularyOwnsInstructionsAndVerifiesResultBeforeApplying(recoveryMode: String) async throws {
        let x = try await Fixture()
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
            let recovery = AgentMessageAutoResume(file: x.f.root.appendingPathComponent("automatic-resume.json"), store: await x.f.interaction.store, eligible: { _ in true }, restart: { failed, retryID, resumed in
                try await Task { @MainActor in
                    let claim = x.f.gate.claim(paneID: failed.instance.paneID)
                    let index = try #require(x.f.observations.firstIndex { $0.matchesProcess(failed.instance) })
                    x.f.observations[index].processID += 1_000
                    x.f.observations[index].processRuntimeID = "501:\(x.f.observations[index].processID):100:0"
                    let live = try #require(try await x.f.catalog.snapshot(refresh: true).first { $0.agentID == failed.agentID })
                    try await resumed()
                    try await x.orbiters.send(id, text: failed.text, messageID: retryID, expected: live, automaticRetryOf: failed.id, inputClaim: claim)
                }.value
            }, onFailure: { Issue.record(Comment(rawValue: $0)) })
            await recovery.completed(original)
            await recovery.completed(original)
            let saved = try #require(try await x.f.interaction.store.message(messageID))
            #expect(saved.status == original.status && saved.nativeEvent == original.nativeEvent)
            #expect(saved.recovery?.phase == .completed)
            let retryID = try #require(saved.recovery?.retryMessageID)
            #expect(await !x.call("vocabulary.applyResult", apply).ok)
            let retry = try #require(try await x.f.interaction.store.message(retryID))
            try await x.f.complete(retry)
            #expect(await !x.call("vocabulary.applyResult", ["id": .string(id), "messageID": .string(retryID.uuidString)]).ok)
        }
        let updated = await x.call("vocabulary.applyResult", apply)
        #expect(updated.ok, "\(updated.error?.message ?? "")")
        #expect(await x.call("vocabulary.applyResult", apply).result == updated.result)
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
    func vocabularyUsesAuthenticatedHostWriterAndSharedVoiceSnapshot() async throws {
        let x = try await Fixture()
        let collection = VocabularyCollection(sourceID: "explicit-collection", kind: .acceptanceTest, words: [.init(term: "Orbie", originalTerms: ["Orbie", "欧比"], aliases: ["欧比"])])
        let p = try ["collection": OrbieAPIParameters.encode(collection)]
        let request = JSONRPCRequest(id: "not-orbie", method: "orbie.vocabulary.apply", params: p)
        #expect(await !x.query.handle(request, peer: nil).ok)
        let applied = await x.call("vocabulary.apply", p)
        #expect(applied.ok)
        #expect(await x.call("vocabulary.apply", p).result == applied.result)
        #expect(await x.call("vocabulary.show").result == applied.result)
        let snapshot = await x.call("vocabulary.snapshot")
        let value = try #require(snapshot.result?["snapshot"])
        let decoded = try JSONDecoder().decode(VoiceInputVocabulary.Snapshot.self, from: JSONEncoder().encode(value))
        #expect(decoded.terms.contains("Orbie") && decoded.aliasHints == ["欧比 → Orbie"])
        let malformed = await x.call("vocabulary.apply", ["collection": .object([:])])
        #expect(!malformed.ok)
        #expect(await x.call("vocabulary.show").result == applied.result)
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
        let token = UUID()
        let start: [String: JSONValue] = ["id": .string(definition.id.uuidString), "revision": .int(1), "requestID": .string(token.uuidString), "expiresAt": .string(ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600)))]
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
        let params: [String: JSONValue] = try ["id": .string(saved.id.uuidString), "revision": .int(saved.revision), "requestID": .string(UUID().uuidString), "expiresAt": .string(ISO8601DateFormatter().string(from: .now.addingTimeInterval(3_600))), "initialInput": OrbieAPIParameters.encode(AgentWorkflowInput(text: "This run only")), "roleBindings": .object([role.uuidString: OrbieAPIParameters.encode(target)])]
        let caller = try #require(x.main.instance)
        _ = try await manager.handle(.init(id: "start", method: "orbie.workflows.start", params: params), caller: caller)
        let archive = try await x.workflowStore.snapshot()
        let run = try #require(archive.runs.first)
        #expect(run.definition.initialInput.text == "This run only" && run.definition.agentTargets?[role] == target)
        #expect(archive.definitions.first?.initialInput.text == "Template" && archive.definitions.first?.agentTargets == nil)
        #expect(try await manager.handle(.init(id: "retry", method: "orbie.workflows.start", params: params), caller: caller)["run"] != nil)
        try await x.f.cleanup()
    }
}
