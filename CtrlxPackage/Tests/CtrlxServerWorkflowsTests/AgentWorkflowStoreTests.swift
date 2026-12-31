@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentWorkflowStoreTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func verifiedStartChecksEachRoleAgainInsideTheStore() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let requestID = UUID()
        let selections = Dictionary(uniqueKeysWithValues: f.instances.map { ($0.id, $0) })
        func start(_ expected: [UUID: AgentWorkflowInstance]) async throws -> AgentWorkflowRun {
            try await f.store.start(
                definitionID: f.definition.id, expectedRevision: f.definition.revision, requestID: requestID,
                now: now, authorizationExpiresAt: now.addingTimeInterval(60),
                roleBindings: selections.mapValues(\.target), expectedInstances: expected
            )
        }
        var changed = selections
        changed[f.instances[0].id]?.workingDirectory += "/other"
        await #expect(throws: AgentWorkflowStartRejection.self) { try await start(changed) }
        let original = try await start(selections)
        await #expect(throws: AgentWorkflowError.self) { try await start(changed) }
        #expect(try await start(selections) == original)
        let ended = try await f.store.update(runID: requestID) { $0.end() }
        try await f.store.deleteRun(id: requestID, expectedRevision: ended.revision)
        #expect(try await f.store.snapshot().startSelections?[requestID] == nil)
    }

    @Test
    func runRoleBindingsDoNotEditTheSavedConfigurationAndRetriesKeepTheirBindings() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let replacement = AgentWorkflowObservation(
            pluginID: "codex", processID: 900, processRuntimeID: "replacement",
            workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%9", conversationID: "replacement", displayName: "New Developer", workingDirectory: "/work",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let catalog = try await f.store.reconcile(f.observations + [replacement])
        let agent = try #require(catalog.first { $0.processID == 900 })
        let role = try #require(f.definition.nodes[0].agentInstanceID)
        var configured = f.definition
        configured.nodes[0].modelSelection = .init(model: "previous-provider-model", effort: "high")
        let saved = try await f.store.saveDefinition(configured, expectedRevision: configured.revision)
        let id = UUID()
        let bindings = [role: agent.target]
        let run = try await f.store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: id, now: now, authorizationExpiresAt: now.addingTimeInterval(60), roleBindings: bindings)
        #expect(run.definition.nodes.map(\.agentInstanceID) == saved.nodes.map(\.agentInstanceID))
        #expect(run.definition.agents == saved.agents)
        #expect(run.definition.nodes[0].modelSelection == nil)
        #expect(run.definition.instance(for: role, in: run.instances)?.id == agent.id)
        #expect(try await f.store.snapshot().definitions == [saved])
        let retried = try await f.store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: id, now: now, authorizationExpiresAt: now.addingTimeInterval(60), roleBindings: bindings)
        #expect(retried == run)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: id, now: now, authorizationExpiresAt: now.addingTimeInterval(60), roleBindings: [role: f.instances[0].target])
        }
        #expect(try await f.store.snapshot().runs.count == 1)
    }

    @Test(arguments: [false, true])
    func invalidRunRoleBindingsDoNotCreateARun(foreignHost: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let role = foreignHost ? try #require(f.definition.agents.first?.id) : UUID()
        let target = foreignHost ? AgentWorkflowTarget(hostID: UUID(), windowID: UUID(), paneID: UUID()) : f.instances[0].target
        await #expect(throws: AgentWorkflowError.self) {
            try await f.store.start(definitionID: f.definition.id, expectedRevision: f.definition.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(60), roleBindings: [role: target])
        }
        #expect(try await f.store.snapshot().runs.isEmpty)
    }

    @Test(arguments: [false, true])
    func savingPreservesRoleNamesWhenTheAssignedAgentChanges(restarted: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        var definition = f.definition
        definition.participants = f.instances.map { .init(agentInstanceID: $0.id, name: "Custom role") }
        var observations = f.observations
        if restarted {
            for index in observations.indices {
                observations[index].processID += 100
                observations[index].processRuntimeID = "restarted-\(index)"
                observations[index].conversationID = UUID().uuidString
                observations[index].displayName += " restarted"
            }
        }
        let current = try await f.store.reconcile(observations)
        let saved = try await f.store.saveDefinition(definition, expectedRevision: definition.revision)
        #expect(saved.agents.map(\.name) == definition.agents.map(\.name))
        #expect(saved.agents.compactMap { saved.instance(for: $0.id, in: current)?.id } == current.map(\.id))
        #expect(saved.nodes == definition.nodes)
        #expect(saved.edges == definition.edges)
        #expect(saved.agentInstanceIDs == definition.agentInstanceIDs)
        #expect(saved.agentTargets == definition.agentTargets)
    }

    @Test(arguments: [String(repeating: "a", count: 256), String(repeating: "a", count: 262), String(repeating: "中", count: 86), String(repeating: "🙂", count: 65), String(repeating: "a", count: 255) + "🙂"])
    func legacyRoleNamesRemainIndependentOfLongAgentNames(displayName: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        var archive = try await f.store.snapshot()
        archive.definitions[0].participants = f.instances.map { .init(agentInstanceID: $0.id, name: "Old role") }
        archive.instances[0].displayName = displayName
        archive.definitions[0].usesRoles = nil
        let original = archive.definitions[0]
        try JSONEncoder().encode(archive).write(to: f.file, options: .atomic)

        let store = AgentWorkflowStore(fileURL: f.file, hostID: f.hostID)
        let migrated = try #require(try await store.snapshot().definitions.first)
        try AgentWorkflowWire.validate(migrated)
        let storedName = try #require(migrated.agents.first?.name)
        #expect(storedName.utf8.count <= 256)
        #expect(storedName == "Old role")
        #expect(!storedName.contains("�"))
        #expect(migrated.nodes == original.nodes && migrated.edges == original.edges)
        #expect(migrated.revision == original.revision + 1)
        let reloaded = try await AgentWorkflowStore(fileURL: f.file, hostID: f.hostID).snapshot()
        #expect(reloaded.definitions == [migrated])

        var observations = f.observations
        observations[0].displayName = displayName
        _ = try await store.reconcile(observations)
        let saved = try await store.saveDefinition(migrated, expectedRevision: migrated.revision)
        try AgentWorkflowWire.validate(saved)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        #expect(run.definition.agents.first?.name == storedName)
        #expect(run.definition.agentInstanceIDs == original.agentInstanceIDs)
        #expect(run.instances.first?.displayName == displayName)
    }

    @Test(arguments: [false, true])
    func invalidFinalNamesAreRejectedBeforeSaving(existing: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        var definition = existing ? f.definition : AgentWorkflowDefinition(name: "New", hostID: f.hostID, nodes: f.definition.nodes, edges: f.definition.edges, entryNodeID: f.definition.entryNodeID)
        definition.nodes[0].name = String(repeating: "x", count: 257)
        let before = try Data(contentsOf: f.file)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.store.saveDefinition(definition, expectedRevision: existing ? definition.revision : nil)
        }
        #expect(try Data(contentsOf: f.file) == before)
    }

    @Test
    func chatNavigationReservationsFollowStartPauseEndAndReload() async throws {
        let gate = AgentWorkflowInputGate()
        let f = try await fixture(inputGate: gate)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let agent = f.instances[0]
        try gate.checkChatNavigation(agent)
        let run = try await start(f)
        #expect(throws: AgentWorkflowError.self) { try gate.checkChatNavigation(agent) }
        _ = try await f.store.update(runID: run.id) { $0.pause(reason: "test") }
        #expect(throws: AgentWorkflowError.self) { try gate.checkChatNavigation(agent) }
        let reloadedGate = AgentWorkflowInputGate()
        let reloaded = AgentWorkflowStore(fileURL: f.file, hostID: f.hostID, inputGate: reloadedGate)
        _ = try await reloaded.snapshot()
        #expect(throws: AgentWorkflowError.self) { try reloadedGate.checkChatNavigation(agent) }
        _ = try await f.store.update(runID: run.id) { $0.end() }
        try gate.checkChatNavigation(agent)
    }

    private struct Fixture: Sendable {
        let directory: URL
        let file: URL
        let hostID: UUID
        let store: AgentWorkflowStore
        let observations: [AgentWorkflowObservation]
        let instances: [AgentWorkflowInstance]
        let definition: AgentWorkflowDefinition
    }

    private func fixture(completion: AgentWorkflowNode.Completion = .replyEnded, inputGate: AgentWorkflowInputGate? = nil) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-tests-\(UUID())")
        let file = directory.appendingPathComponent("state/workflows.json")
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: file, hostID: hostID, inputGate: inputGate)
        let observations = ["Developer", "Reviewer"].enumerated().map { index, name in
            AgentWorkflowObservation(
                pluginID: "codex",
                processID: Int32(100 + index),
                processRuntimeID: "start-\(index)",
                workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index)",
                conversationID: UUID().uuidString,
                displayName: name,
                workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
        }
        let instances = try await store.reconcile(observations)
        let nodes = instances.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id, completion: completion) }
        let definition = try await store.saveDefinition(
            .init(
                name: "Review",
                hostID: hostID,
                nodes: nodes,
                edges: [.init(source: nodes[0].id, target: nodes[1].id)],
                entryNodeID: nodes[0].id
            ),
            expectedRevision: nil
        )
        return .init(
            directory: directory,
            file: file,
            hostID: hostID,
            store: store,
            observations: observations,
            instances: instances,
            definition: definition
        )
    }

    private func start(_ fixture: Fixture, requestID: UUID = UUID()) async throws -> AgentWorkflowRun {
        try await fixture.store.start(
            definitionID: fixture.definition.id,
            expectedRevision: fixture.definition.revision,
            requestID: requestID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
    }

    @Test(arguments: ["codex", "opencode"])
    func freshSupportedAgentKeepsItsInstanceIDWithoutNativeConversation(plugin: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        var observations = f.observations
        observations[0].pluginID = plugin
        observations[0].processRuntimeID = "new-process"
        observations[0].conversationID = ""
        let catalog = try await f.store.reconcile(observations)
        #expect(catalog.count == 2 && catalog[0].conversationID.isEmpty)
        #expect(catalog[0].id != f.instances[0].id)
        #expect(try await f.store.reconcile(observations).map(\.id) == catalog.map(\.id))
        var definition = f.definition
        try definition.bind(catalog[0].target, to: #require(definition.nodes[0].agentInstanceID))
        let saved = try await f.store.saveDefinition(definition, expectedRevision: definition.revision)
        let run = try await f.store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(60))
        #expect(run.instances[0].id == catalog[0].id)
        #expect(run.instances[0].conversationID.isEmpty)
        let restarted = AgentWorkflowStore(fileURL: f.file, hostID: f.hostID)
        let restored = try await restarted.snapshot()
        #expect(restored.instances[0].id == catalog[0].id)
        #expect(restored.runs[0].status == .paused)
        #expect(restored.runs[0].instances[0].conversationID.isEmpty)
    }

    @Test
    func emptyConversationDoesNotEnableOtherPlugins() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        var observations = f.observations
        observations[0].pluginID = "claude-code"
        observations[0].conversationID = ""
        await #expect(throws: AgentWorkflowError.self) { try await f.store.reconcile(observations) }
        #expect(try await f.store.snapshot().instances == f.instances)
    }

    @Test
    func sameProcessKeepsUUIDThroughMovesAndHostRestart() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        var moved = fixture.observations
        moved[0].workspacePane.windowID = UUID()
        moved[0].workspacePane.sessionID = UUID()
        moved[0].displayName = "New name"
        let updated = try await fixture.store.reconcile(moved)
        #expect(updated.map(\.id) == fixture.instances.map(\.id))
        let restarted = AgentWorkflowStore(fileURL: fixture.file, hostID: fixture.hostID)
        #expect(try await restarted.snapshot().instances.allSatisfy { $0.readiness == .unavailable })
        #expect(try await restarted.reconcile(moved).map(\.id) == fixture.instances.map(\.id))
    }

    @Test(arguments: ["process", "pane", "server", "conversation", "exited"])
    func changedProcessDoesNotPauseOrReplaceAcceptedReceipt(scenario: String) async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let run = try await start(fixture)
        try await fixture.store.update(runID: run.id) {
            let invocation = try $0.prepareInvocation(nodeID: run.definition.entryNodeID, now: now)
            try $0.beginWriting(invocationID: invocation.id, instance: fixture.instances[0], now: now)
            try $0.accept(invocationID: invocation.id, instance: fixture.instances[0], nativeTurnID: "accepted")
        }
        var observations = fixture.observations
        switch scenario {
        case "process": observations[0].processRuntimeID = "reused-pid"
        case "pane": observations[0].workspacePane.paneID = UUID()
        case "server": observations[0].workspacePane.serverID = "new-tmux"
        case "conversation": observations[0].conversationID = "new-conversation"
        default: observations.removeFirst()
        }
        let current = try await fixture.store.reconcile(observations)
        let snapshot = try await fixture.store.snapshot()
        #expect(snapshot.runs[0].status == .running)
        #expect(snapshot.runs[0].invocations[0].instance == fixture.instances[0])
        #expect(snapshot.runs[0].invocations[0].nativeTurnID == "accepted")
        if scenario != "conversation" {
            #expect(!current.contains { $0.id == fixture.instances[0].id })
        }
        if scenario == "pane" || scenario == "exited" {
            #expect(snapshot.runs[0].issue?.contains("Waiting for Agent") == true)
            #expect(snapshot.runs[0].instances[0].target == fixture.instances[0].target)
        }
    }

    @Test
    func missingEvidenceWaitsAndRecoversWithoutPausing() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        _ = try await start(fixture)
        var observations = fixture.observations
        observations[0].readiness = .unavailable
        #expect(try await fixture.store.reconcile(observations).map(\.id) == fixture.instances.map(\.id))
        #expect(try await fixture.store.snapshot().runs[0].status == .running)
        #expect(try await fixture.store.snapshot().runs[0].issue?.contains("Waiting for Agent") == true)
        let current = try await fixture.store.reconcile(fixture.observations)
        #expect(current.map(\.id) == fixture.instances.map(\.id))
        let resumed = try await fixture.store.snapshot().runs[0]
        #expect(resumed.status == .running && resumed.issue == nil)
    }

    @Test(arguments: ["same", "moving", "unavailable", "process", "conversation", "exited"])
    func backgroundTurnLosingItsWriterPausesWithoutAttributingAnotherTurn(change: String) async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let run = try await start(f)
        let writer = f.instances[0]
        let accepted = try await f.store.update(runID: run.id) {
            let call = try $0.prepareInvocation(nodeID: run.definition.entryNodeID, now: now)
            try $0.beginWriting(invocationID: call.id, instance: writer, now: now)
            try $0.accept(invocationID: call.id, instance: writer, nativeTurnID: "original", transcriptPath: "/fixture/turn.jsonl")
            try $0.requestStepCompletion(invocationID: call.id, instance: writer, turnID: "original", now: now)
        }
        let call = try #require(accepted.invocations.first)
        _ = try await f.store.recordCompletionEvidence(.init(
            runID: run.id, invocation: call, instance: writer,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "original", transcriptPath: "/fixture/turn.jsonl", text: "Still working", hasPendingWork: true)
        ))
        var observations = f.observations
        switch change {
        case "moving": observations[0].workspacePane.windowID = UUID()
        case "unavailable": observations[0].readiness = .unavailable
        case "process": observations[0].processRuntimeID = "replacement"
        case "conversation": observations[0].conversationID = "another-turns-conversation"
        case "exited": observations.removeFirst()
        default: break
        }
        _ = try await f.store.reconcile(observations)
        let archive = try await f.store.snapshot()
        let current = try #require(archive.runs.first)
        let lost = ["process", "conversation", "exited"].contains(change)
        #expect(current.status == (lost ? .paused : .running))
        #expect(current.invocations[0].status == (lost ? .uncertain : .running))
        #expect(current.invocations[0].instance == writer)
        #expect(current.invocations[0].nativeTurnID == "original")
        #expect(current.invocations.count == 1 && current.invocations[0].result == nil)
        #expect(archive.pendingReceipts?[call.id]?.backgroundTurn?.nativeTurnID == "original")
        #expect(AgentWorkflowRetryPolicy.candidate(in: current) == nil)
        if lost {
            #expect(current.issue?.contains("background turn") == true)
            #expect(current.issue?.contains("not be resent") == true)
        }
    }

    @Test
    func runtimeCapabilityLossPreservesInstanceButPreventsDispatch() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let run = try await start(fixture)
        var observations = fixture.observations
        observations[0].capabilities = nil
        observations[0].capabilityIssue = "CLI build is not verified."
        observations[0].readiness = .unavailable
        let unsupported = try await fixture.store.reconcile(observations)
        #expect(unsupported.map(\.id) == fixture.instances.map(\.id))
        #expect(unsupported[0].capabilityIssue == observations[0].capabilityIssue)
        #expect(unsupported[1].readiness == .ready)
        let paused = try #require(await fixture.store.snapshot().runs.first)
        #expect(paused.status == .paused)
        #expect(try paused.issue?.contains(#require(observations[0].capabilityIssue)) == true)
        await #expect(throws: AgentWorkflowError.self) {
            try await fixture.store.update(runID: run.id) { try $0.resume(instances: unsupported, now: now) }
        }
        let restored = try await fixture.store.reconcile(fixture.observations)
        #expect(restored[0].id == unsupported[0].id && restored[0].capabilityIssue == nil)
        #expect(try await fixture.store.snapshot().runs[0].status == .paused)
        let resumed = try await fixture.store.update(runID: run.id) { try $0.resume(instances: restored, now: now) }
        #expect(resumed.status == .running)
    }

    @Test
    func duplicateStartsAreIdempotentAndDoNotReserveTwice() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let requestID = UUID()
        async let first = start(fixture, requestID: requestID)
        async let second = start(fixture, requestID: requestID)
        let (a, b) = try await (first, second)
        #expect(a == b)
        #expect(try await fixture.store.snapshot().runs.count == 1)
    }

    @Test
    func activeAndPausedRunsReserveInstancesUntilEnded() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let run = try await start(fixture)
        await #expect(throws: AgentWorkflowStartRejection.self) { try await start(fixture) }
        try await fixture.store.update(runID: run.id) { $0.pause(reason: "Manual pause") }
        await #expect(throws: AgentWorkflowStartRejection.self) { try await start(fixture) }
        try await fixture.store.update(runID: run.id) { $0.end() }
        let next = try await start(fixture)
        #expect(next.id != run.id)
    }

    @Test
    func concurrentRunsOfSameDefinitionSucceedWithDisjointAgentsAndRejectOverlap() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let extraObservations = ["Backup Dev", "Backup Rev"].enumerated().map { index, name in
            AgentWorkflowObservation(
                pluginID: "codex",
                processID: Int32(300 + index),
                processRuntimeID: "extra-\(index)",
                workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(30 + index)",
                conversationID: UUID().uuidString,
                displayName: name,
                workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
        }
        let catalog = try await f.store.reconcile(f.observations + extraObservations)
        let backupDev = try #require(catalog.first { $0.processID == 300 })
        let backupRev = try #require(catalog.first { $0.processID == 301 })
        let roles = f.definition.agents.map(\.id)
        try #require(roles.count == 2)

        // Start Run 1 using saved default Agents.
        let first = try await start(f)
        #expect(first.status == .running)

        // Overlapping even one Agent from Run 1 must still be rejected.
        await #expect(throws: AgentWorkflowStartRejection.self) {
            try await f.store.start(
                definitionID: f.definition.id,
                expectedRevision: f.definition.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(60),
                roleBindings: [roles[0]: f.instances[0].target, roles[1]: backupRev.target]
            )
        }

        // Starting Run 2 of the SAME definition with disjoint temporary roleBindings succeeds concurrently.
        let second = try await f.store.start(
            definitionID: f.definition.id,
            expectedRevision: f.definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(60),
            roleBindings: [roles[0]: backupDev.target, roles[1]: backupRev.target]
        )
        #expect(second.id != first.id)
        #expect(second.definition.id == f.definition.id)
        #expect(second.status == .running)
        let snapshot = try await f.store.snapshot()
        #expect(snapshot.runs.map(\.id) == [first.id, second.id])
        #expect(snapshot.definitions == [f.definition])

        // Pausing Run 1 continues reserving its Agents while Run 2 remains unaffected.
        try await f.store.update(runID: first.id) { $0.pause(reason: "Manual pause") }
        await #expect(throws: AgentWorkflowStartRejection.self) {
            try await start(f)
        }
        let afterPause = try await f.store.snapshot()
        #expect(afterPause.runs.first { $0.id == second.id }?.status == .running)
    }

    @Test
    func multiViewerEditsUseRevisionAndRunKeepsFrozenConfiguration() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let run = try await start(fixture)
        var changed = fixture.definition
        changed.nodes[0].input.text = "New instructions"
        let saved = try await fixture.store.saveDefinition(changed, expectedRevision: fixture.definition.revision)
        #expect(saved.revision == 2)
        let snapshot = try await fixture.store.snapshot()
        #expect(snapshot.runs[0].definition == fixture.definition)
        await #expect(throws: AgentWorkflowError.self) {
            try await fixture.store.saveDefinition(changed, expectedRevision: fixture.definition.revision)
        }
        let paused = try await fixture.store.update(runID: run.id, expectedRevision: run.revision) { $0.pause(reason: "From Viewer A") }
        #expect(paused.revision > run.revision)
        await #expect(throws: AgentWorkflowError.self) {
            try await fixture.store.update(runID: run.id, expectedRevision: run.revision) { $0.end() }
        }
    }

    @Test
    func committedWriteIntentSurvivesRestartAsUncertain() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let run = try await start(fixture)
        let written = try await fixture.store.update(runID: run.id) { execution in
            let invocation = try execution.prepareInvocation(nodeID: fixture.definition.entryNodeID, now: now)
            try execution.beginWriting(invocationID: invocation.id, instance: fixture.instances[0], now: now)
        }
        let persisted = try JSONDecoder().decode(AgentWorkflowArchive.self, from: Data(contentsOf: fixture.file))
        #expect(persisted.runs[0] == written)
        let restarted = AgentWorkflowStore(fileURL: fixture.file, hostID: fixture.hostID)
        let restored = try await restarted.snapshot()
        #expect(restored.runs[0].status == .paused)
        #expect(restored.runs[0].invocations[0].status == .uncertain)
        #expect(restored.runs[0].invocations[0].delivery == written.invocations[0].delivery)
        #expect(try JSONDecoder().decode(AgentWorkflowArchive.self, from: Data(contentsOf: fixture.file)) == restored)
    }

    @Test
    func failedPersistenceDoesNotExposeAnUnsavedMutation() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let original = try await fixture.store.snapshot()
        try FileManager.default.removeItem(at: fixture.file.deletingLastPathComponent())
        try Data("not a directory".utf8).write(to: fixture.file.deletingLastPathComponent())
        var changed = fixture.definition
        changed.name = "Must not be exposed"
        await #expect(throws: (any Error).self) {
            try await fixture.store.saveDefinition(changed, expectedRevision: fixture.definition.revision)
        }
        #expect(try await fixture.store.snapshot() == original)
    }

    @Test
    func badArchiveFailsWithoutSilentlyReplacingHistory() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let otherHost = AgentWorkflowStore(fileURL: fixture.file, hostID: UUID())
        await #expect(throws: AgentWorkflowError.self) { try await otherHost.snapshot() }
        let bytes = Data("broken JSON".utf8)
        try bytes.write(to: fixture.file)
        let broken = AgentWorkflowStore(fileURL: fixture.file, hostID: fixture.hostID)
        await #expect(throws: (any Error).self) { try await broken.snapshot() }
        #expect(try Data(contentsOf: fixture.file) == bytes)
    }
}
