import ConcurrencyExtras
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
                roleBindings: selections.mapValues(\.target), expectedInstances: expected,
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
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
        let run = try await f.store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: id, now: now, authorizationExpiresAt: now.addingTimeInterval(60), roleBindings: bindings, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        #expect(run.definition.nodes.map(\.agentInstanceID) == saved.nodes.map(\.agentInstanceID))
        #expect(run.definition.agents == saved.agents)
        #expect(run.definition.nodes[0].modelSelection == nil)
        #expect(run.definition.instance(for: role, in: run.instances)?.id == agent.id)
        #expect(try await f.store.snapshot().definitions == [saved])
        let retried = try await f.store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: id, now: now, authorizationExpiresAt: now.addingTimeInterval(60), roleBindings: bindings, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        #expect(retried == run)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: id, now: now, authorizationExpiresAt: now.addingTimeInterval(60), roleBindings: [role: f.instances[0].target], startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        }
        #expect(try await f.store.snapshot().runs.count == 1)
    }

    @Test(arguments: [false, true])
    func invalidRunRoleBindingsDoNotCreateARun(foreignHost: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let role = foreignHost ? try #require(f.definition.agents.first?.id) : UUID()
        let target = foreignHost ? AgentWorkflowTarget(hostID: UUID(), windowID: UUID(), paneID: UUID()) : f.instances[0].target
        await #expect(throws: (any Error).self) {
            try await f.store.start(definitionID: f.definition.id, expectedRevision: f.definition.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(60), roleBindings: [role: target], startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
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
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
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
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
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
        let run = try await f.store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(60), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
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
                roleBindings: [roles[0]: f.instances[0].target, roles[1]: backupRev.target],
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
        }

        // Starting Run 2 of the SAME definition with disjoint temporary roleBindings succeeds concurrently.
        let second = try await f.store.start(
            definitionID: f.definition.id,
            expectedRevision: f.definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(60),
            roleBindings: [roles[0]: backupDev.target, roles[1]: backupRev.target],
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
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

    @Test("AC1 / D1: v18 ledger migrates to v19 before validation, strips legacy config roomID & remote bindings, creates backup, and preserves historical runs")
    func ledgerV18MigratesToV19StrippingConfigRoomAndPreservingHistoricalRuns() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }

        let hostA = f.hostID
        let hostB = UUID()
        let legacyRoomID = UUID()
        let localRole = UUID()
        let remoteRole = UUID()
        let remoteAutoRole = UUID()
        let n1 = AgentWorkflowNode(name: "Implement", agentInstanceID: localRole, input: .init(text: "Write code"))
        let n2 = AgentWorkflowNode(name: "Review", agentInstanceID: remoteRole, input: .init(text: "Review code"))
        let n3 = AgentWorkflowNode(name: "Verify", agentInstanceID: remoteAutoRole, input: .init(text: "Verify code"))
        var def = AgentWorkflowDefinition(
            name: "Cross Host Legacy Config",
            hostID: hostA,
            nodes: [n1, n2, n3],
            edges: [
                .init(source: n1.id, target: n2.id),
                .init(source: n2.id, target: n3.id),
            ],
            entryNodeID: n1.id,
            initialInput: .init(text: "Ship"),
            participants: [
                .init(agentInstanceID: localRole, name: "Developer"),
                .init(agentInstanceID: remoteRole, name: "Reviewer"),
                .init(agentInstanceID: remoteAutoRole, name: "Verifier"),
            ]
        )
        def.usesRoles = true
        let remoteTarget = AgentWorkflowTarget(hostID: hostB, windowID: UUID(), paneID: UUID())
        def.agentTargets = [localRole: f.instances[0].target, remoteRole: remoteTarget]
        def.agentLaunchSpecs = [
            remoteAutoRole: .init(pluginID: "codex", destination: .newRoom, workingDirectory: "/remote/repo", hostID: hostB),
        ]

        let remoteInstance = AgentWorkflowInstance(
            hostID: hostB,
            pluginID: "codex",
            processID: 404,
            processRuntimeID: "rt-b",
            workspacePane: .init(serverID: "srv-b", sessionID: UUID(), windowID: remoteTarget.windowID, paneID: remoteTarget.paneID),
            paneID: "%9",
            conversationID: "conv-b",
            displayName: "Remote Rev",
            workingDirectory: "/remote/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        var legacyCrossRun = AgentWorkflowRun(
            definition: def,
            instances: [f.instances[0], remoteInstance],
            createdAt: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        legacyCrossRun.status = .completed

        var legacyNoRoomRun = AgentWorkflowRun(
            definition: f.definition,
            instances: f.instances,
            createdAt: now.addingTimeInterval(-60),
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        legacyNoRoomRun.status = .ended

        var archive = try await f.store.snapshot()
        archive.schemaVersion = 18
        archive.definitions = [def]
        archive.runs = [legacyCrossRun, legacyNoRoomRun]
        let encoded = try JSONEncoder().encode(archive)
        var rootObj = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        // Inject legacy v18 `"roomID"` on both the saved definition and historical run's frozen definition.
        var defsArray = try #require(rootObj["definitions"] as? [[String: Any]])
        defsArray[0]["roomID"] = legacyRoomID.uuidString
        rootObj["definitions"] = defsArray
        var runsArray = try #require(rootObj["runs"] as? [[String: Any]])
        var run0Def = try #require(runsArray[0]["definition"] as? [String: Any])
        run0Def["roomID"] = legacyRoomID.uuidString
        runsArray[0]["definition"] = run0Def
        runsArray[0].removeValue(forKey: "roomID")
        runsArray[1].removeValue(forKey: "roomID")
        rootObj["runs"] = runsArray
        let v18Data = try JSONSerialization.data(withJSONObject: rootObj)
        try v18Data.write(to: f.file, options: .atomic)

        // Loading upgrades v18 -> v19 cleanly BEFORE validating saved definitions.
        let migratedStore = AgentWorkflowStore(fileURL: f.file, hostID: hostA)
        let migrated = try await migratedStore.snapshot()
        #expect(migrated.schemaVersion == 19)

        // Backup file was written beside the ledger.
        let dirContents = try FileManager.default.contentsOfDirectory(atPath: f.file.deletingLastPathComponent().path)
        #expect(dirContents.contains { $0.hasSuffix(".schema-18.backup") })

        // Saved configuration stripped legacyRoomID and remote bindings while preserving graph, prompts, and local binding.
        let migratedDef = try #require(migrated.definitions.first { $0.id == def.id })
        #expect(migratedDef.legacyRoomID == nil)
        #expect(migratedDef.nodes == def.nodes)
        #expect(migratedDef.edges == def.edges)
        #expect(migratedDef.initialInput == def.initialInput)
        #expect(migratedDef.agentTargets?[localRole] == f.instances[0].target)
        #expect(migratedDef.agentTargets?[remoteRole] == nil)
        #expect(migratedDef.agentLaunchSpecs?[remoteAutoRole] == nil)
        try AgentWorkflowWire.validate(migratedDef)

        // Historical cross-Host run hoisted legacyRoomID -> run.roomID and kept its historical remote bindings.
        let migratedCrossRun = try #require(migrated.runs.first { $0.id == legacyCrossRun.id })
        #expect(migratedCrossRun.roomID == legacyRoomID)
        #expect(migratedCrossRun.isCrossHost)
        #expect(migratedCrossRun.instances.count == 2)

        // Historical pre-v19 run without Room stays viewable and deletable.
        let migratedNoRoomRun = try #require(migrated.runs.first { $0.id == legacyNoRoomRun.id })
        #expect(migratedNoRoomRun.roomID == nil)
        #expect(!migratedNoRoomRun.isCrossHost)
        try await migratedStore.deleteRun(id: migratedNoRoomRun.id, expectedRevision: migratedNoRoomRun.revision)
        #expect(try await migratedStore.snapshot().runs.contains { $0.id == migratedNoRoomRun.id } == false)
    }

    @Test("AC1 / D1: Starting without startRoomID is rejected for both custom and built-in configurations")
    func startWithoutStartRoomIDIsRejected() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }

        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await f.store.start(
                definitionID: f.definition.id,
                expectedRevision: f.definition.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: nil
            )
        }
        let feature = AgentWorkflowScenario.feature
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await f.store.start(
                definitionID: feature.presetID,
                expectedRevision: AgentWorkflowScenario.currentVersion,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: nil
            )
        }
        #expect(try await f.store.snapshot().runs.isEmpty)

        // Providing startRoomID + startRoomName succeeds and records both on run & summary.
        let roomID = UUID()
        let started = try await f.store.start(
            definitionID: f.definition.id,
            expectedRevision: f.definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: roomID,
            startRoomName: "ctrlx"
        )
        #expect(started.roomID == roomID)
        #expect(started.roomName == "ctrlx")
        #expect(started.isCrossHost == false)
        let summary = AgentWorkflowRunSummary(started)
        #expect(summary.roomID == roomID)
        #expect(summary.roomName == "ctrlx")
        #expect(summary.isCrossHost != true)
    }

    @Test("AC3 / D2: Resume enforces same-directory drift across multi-role workflows while preserving 1-role workflows without fixed target")
    func resumeEnforcesDirectoryDriftForMultiRoleAndPreservesSingleRoleWithoutTarget() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let roomID = UUID()
        let started = try await f.store.start(
            definitionID: f.definition.id,
            expectedRevision: f.definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: roomID
        )
        let paused = try await f.store.update(runID: started.id) { $0.pause(reason: "Paused") }

        // Reviewer cd's into another worktree while paused -> store.resume MUST reject!
        var drifted = f.observations
        drifted[1].workingDirectory = "/work/.worktrees/drifted"
        _ = try await f.store.reconcile(drifted)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await f.store.resume(
                runID: paused.id,
                expectedRevision: paused.revision,
                roundLimit: nil,
                now: now
            )
        }
        // Restoring the same directory lets resume succeed.
        _ = try await f.store.reconcile(f.observations)
        let resumed = try await f.store.resume(
            runID: paused.id,
            expectedRevision: paused.revision,
            roundLimit: nil,
            now: now
        )
        #expect(resumed.status == .running)
        _ = try await f.store.update(runID: resumed.id) { $0.end() }

        // Preserved path: 1-role workflow without fixed workflow target directory or pinned dir still resumes even if Agent changed directory.
        let soloNode = AgentWorkflowNode(name: "Solo", agentInstanceID: f.instances[0].id)
        let soloDef = try await f.store.saveDefinition(
            .init(name: "Solo Flow", hostID: f.hostID, nodes: [soloNode], edges: [], entryNodeID: soloNode.id),
            expectedRevision: nil
        )
        let soloRun = try await f.store.start(
            definitionID: soloDef.id,
            expectedRevision: soloDef.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: roomID
        )
        let soloPaused = try await f.store.update(runID: soloRun.id) { $0.pause(reason: "Solo pause") }
        var soloMoved = f.observations
        soloMoved[0].workingDirectory = "/work/subdir"
        _ = try await f.store.reconcile(soloMoved)
        let soloResumed = try await f.store.resume(
            runID: soloPaused.id,
            expectedRevision: soloPaused.revision,
            roundLimit: nil,
            now: now
        )
        #expect(soloResumed.status == .running)
    }

    @Test("Round 1 #1/#2/#7: Mid-run directory drift pauses before next step, unresolved empty directory blocks multi-role resume, and migrated v18 custom start retry stays idempotent")
    func midRunDriftUnresolvedResumeAndMigratedV18RetryIdempotency() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let roomID = UUID()

        // #1: Start A -> B in /work; while A is running, B switches directory -> reconcile MUST pause the run before B receives input.
        let started = try await f.store.start(
            definitionID: f.definition.id,
            expectedRevision: f.definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: roomID
        )
        let stepA = try #require(f.definition.nodes.first)
        let runWithA = try await f.store.update(runID: started.id) { execution in
            let callA = try execution.prepareInvocation(nodeID: stepA.id, now: now)
            try execution.beginWriting(invocationID: callA.id, instance: f.instances[0], now: now)
            try execution.didWrite(invocationID: callA.id)
            try execution.accept(invocationID: callA.id, instance: f.instances[0], nativeTurnID: "turn-a", transcriptPath: "/tmp/a.jsonl")
        }
        #expect(runWithA.status == .running)

        var driftedB = f.observations
        driftedB[1].workingDirectory = "/work/.worktrees/other"
        _ = try await f.store.reconcile(driftedB)
        let afterDrift = try #require(try await f.store.snapshot().runs.first { $0.id == started.id })
        #expect(afterDrift.status == .paused)
        #expect(afterDrift.issue?.contains("working directories") == true)

        // Direct beginWriting guard also rejects a live Agent whose workingDirectory drifted right before dispatch.
        _ = try await f.store.reconcile(f.observations)
        let resumed = try await f.store.resume(runID: afterDrift.id, expectedRevision: afterDrift.revision, roundLimit: nil, now: now)
        let readyForB = try await f.store.update(runID: resumed.id) { execution in
            let callA = try #require(execution.run.invocations.first { $0.nodeID == stepA.id })
            _ = try execution.succeed(
                .init(invocationID: callA.id, nativeTurnID: "turn-a", text: "A done", completedAt: now),
                instance: f.instances[0],
                now: now
            )
            let stepB = try #require(f.definition.nodes.dropFirst().first)
            _ = try execution.prepareInvocation(nodeID: stepB.id, now: now)
        }
        let callB = try #require(readyForB.invocations.last)
        var liveDriftedBMutable = f.instances[1]
        liveDriftedBMutable.workingDirectory = "/work/.worktrees/late-drift"
        let liveDriftedB = liveDriftedBMutable
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await f.store.update(runID: readyForB.id) { execution in
                try execution.beginWriting(invocationID: callB.id, instance: liveDriftedB, now: now)
            }
        }

        // #2: Multi-role resume MUST fail closed when a bound instance reports an empty/unresolved working directory.
        let pausedForUnresolved = try await f.store.update(runID: readyForB.id) { $0.pause(reason: "Check unresolved") }
        var emptyDirObs = f.observations
        emptyDirObs[1].workingDirectory = ""
        _ = try await f.store.reconcile(emptyDirObs)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await f.store.resume(
                runID: pausedForUnresolved.id,
                expectedRevision: pausedForUnresolved.revision,
                roundLimit: nil,
                now: now
            )
        }
        _ = try await f.store.update(runID: pausedForUnresolved.id) { $0.end() }

        // #7: Migrated v18 custom Room run (started with startRoomID == nil) preserves idempotency when retried with original request (startRoomID: nil).
        let v18Dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-v18-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: v18Dir) }
        try FileManager.default.createDirectory(at: v18Dir, withIntermediateDirectories: true)
        let v18File = v18Dir.appendingPathComponent("ledger.json")
        let legacyRoomID = UUID()
        let requestID = UUID()
        let legacyRole = UUID()
        let legacyNode = AgentWorkflowNode(name: "Work", agentInstanceID: legacyRole)
        var legacyDef = AgentWorkflowDefinition(
            id: f.definition.id,
            revision: 3,
            name: "Legacy Custom",
            hostID: f.hostID,
            nodes: [legacyNode],
            edges: [],
            entryNodeID: legacyNode.id,
            participants: [.init(agentInstanceID: legacyRole, name: "Dev")]
        )
        legacyDef.usesRoles = true
        legacyDef.bind(f.instances[0].target, to: legacyRole)
        let legacyRun = AgentWorkflowRun(
            id: requestID,
            definition: legacyDef,
            instances: [f.instances[0]],
            createdAt: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roomID: nil,
            roomName: nil
        )
        let seedArchive = AgentWorkflowArchive(
            schemaVersion: AgentWorkflowArchive.currentSchemaVersion,
            hostID: f.hostID,
            definitions: [legacyDef],
            instances: [f.instances[0]],
            runs: [legacyRun]
        )
        let encoded = try JSONEncoder().encode(seedArchive)
        var jsonObj = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        jsonObj["schemaVersion"] = 18
        jsonObj.removeValue(forKey: "startRoomIDs")
        var defsJSON = try #require(jsonObj["definitions"] as? [[String: Any]])
        defsJSON[0]["roomID"] = legacyRoomID.uuidString
        jsonObj["definitions"] = defsJSON
        var runsJSON = try #require(jsonObj["runs"] as? [[String: Any]])
        runsJSON[0].removeValue(forKey: "roomID")
        var runDefJSON = try #require(runsJSON[0]["definition"] as? [String: Any])
        runDefJSON["roomID"] = legacyRoomID.uuidString
        runsJSON[0]["definition"] = runDefJSON
        jsonObj["runs"] = runsJSON
        try JSONSerialization.data(withJSONObject: jsonObj).write(to: v18File)

        let migratedStore = AgentWorkflowStore(fileURL: v18File, hostID: f.hostID)
        let migratedSnap = try await migratedStore.snapshot()
        #expect(migratedSnap.runs.first?.roomID == legacyRoomID)

        // Retrying the exact pre-migration request (startRoomID: nil) returns the existing migrated run idempotently.
        let retried = try await migratedStore.start(
            definitionID: f.definition.id,
            expectedRevision: 3,
            requestID: requestID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: nil
        )
        #expect(retried.id == requestID)
        #expect(retried.roomID == legacyRoomID)

        // Passing a different startRoomID with the same requestID still throws mismatch!
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await migratedStore.start(
                definitionID: f.definition.id,
                expectedRevision: 3,
                requestID: requestID,
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID()
            )
        }
    }

    @Test("Round 2 #1: Approval rejects dispatch when a non-target role drifts directory during approval wait, while aligned approval succeeds")
    func round2ApprovalBlocksPeerDirectoryDriftAndPreservesAlignedApproval() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let roomID = UUID()
        let dev = f.instances[0]
        let rev = f.instances[1]

        let stepDev = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build"))
        let stepAction = AgentWorkflowNode(name: "Publish", agentInstanceID: rev.id, input: .init(text: "Publish once"))
        var draft = AgentWorkflowDefinition(
            name: "Approval Directory Guard",
            hostID: f.hostID,
            nodes: [stepDev, stepAction],
            edges: [.init(source: stepDev.id, target: stepAction.id)],
            entryNodeID: stepDev.id,
            participants: [.init(agentInstanceID: dev.id, name: "Dev"), .init(agentInstanceID: rev.id, name: "Publisher")]
        )
        draft.usesRoles = true
        draft.bind(dev.target, to: dev.id)
        draft.bind(rev.target, to: rev.id)
        try draft.insertApproval(before: stepAction.id)
        let savedDef = try await f.store.saveDefinition(draft, expectedRevision: nil)
        let approvalNode = try #require(savedDef.nodes.first { $0.kind == .approval })

        let liveObsBox = LockIsolated(f.observations)
        let scheduleCount = LockIsolated(0)
        let service = AgentWorkflowService(
            store: f.store,
            scan: { _ in liveObsBox.value },
            schedule: { _ in scheduleCount.withValue { $0 += 1 } },
            hostHomeDirectory: { "/Users/alice" },
            now: { now }
        )

        let started = try await service.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: roomID
        )
        let awaitingApproval = try await f.store.update(runID: started.id) { execution in
            let callDev = try execution.prepareInvocation(nodeID: stepDev.id, now: now)
            try execution.beginWriting(invocationID: callDev.id, instance: dev, now: now)
            try execution.didWrite(invocationID: callDev.id)
            try execution.accept(invocationID: callDev.id, instance: dev, nativeTurnID: "turn-dev", transcriptPath: "/tmp/dev.jsonl")
            _ = try execution.succeed(
                .init(invocationID: callDev.id, nativeTurnID: "turn-dev", text: "Done", completedAt: now),
                instance: dev,
                now: now
            )
            _ = try execution.prepareInvocation(nodeID: approvalNode.id, now: now)
        }
        let approvalCall = try #require(awaitingApproval.pendingApproval)
        #expect(awaitingApproval.status == .paused)

        // While waiting for approval on `rev`, non-target role `dev` drifts to another worktree!
        liveObsBox.withValue { $0[0].workingDirectory = "/work/.worktrees/drifted-dev" }
        let scheduleBefore = scheduleCount.value
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.decideApproval(
                runID: awaitingApproval.id,
                invocationID: approvalCall.id,
                expectedRevision: awaitingApproval.revision,
                approve: true
            )
        }
        let afterBlockedApproval = try #require(try await f.store.snapshot().runs.first { $0.id == awaitingApproval.id })
        #expect(afterBlockedApproval.status == .paused)
        #expect(afterBlockedApproval.pendingApproval?.id == approvalCall.id)
        #expect(scheduleCount.value == scheduleBefore)

        // Preserved path: once `dev` returns to `/work`, approval succeeds and the approved action can beginWriting.
        liveObsBox.withValue { $0[0].workingDirectory = "/work" }
        let approved = try await service.decideApproval(
            runID: afterBlockedApproval.id,
            invocationID: approvalCall.id,
            expectedRevision: afterBlockedApproval.revision,
            approve: true
        )
        #expect(approved.status == .running)
        #expect(scheduleCount.value == scheduleBefore + 1)

        // Defense-in-depth: even after approval, if `dev` drifts before `beginWriting` of the approved action,
        // `beginWriting` MUST still reject directory misalignment!
        let preparedAction = try await f.store.update(runID: approved.id) { execution in
            _ = try execution.prepareInvocation(nodeID: stepAction.id, now: now)
        }
        let actionCall = try #require(preparedAction.invocations.first { $0.nodeID == stepAction.id })
        var driftedDev = dev
        driftedDev.workingDirectory = "/work/.worktrees/late-dev-drift"
        var driftedRun = preparedAction
        driftedRun.instances[0] = driftedDev
        var execWithDriftedPeer = try AgentWorkflowExecution(validating: driftedRun)
        #expect(throws: AgentWorkflowError.self) {
            try execWithDriftedPeer.beginWriting(invocationID: actionCall.id, instance: rev, now: now)
        }

        // Aligned `beginWriting` on the approved action succeeds cleanly.
        let writingApproved = try await f.store.update(runID: preparedAction.id) { execution in
            try execution.beginWriting(invocationID: actionCall.id, instance: rev, now: now)
        }
        #expect(writingApproved.invocations.first { $0.id == actionCall.id }?.status == .writing)
    }

    @Test("Round 3 #1: Real AgentWorkflowRunner blocks approved dispatch when non-target peer drifts directory during suspended transport.prepare, and delivers when aligned")
    func round3RunnerBlocksApprovedDispatchWhenPeerDriftsDuringPrepare() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let roomID = UUID()
        let dev = f.instances[0]
        let rev = f.instances[1]

        let stepDev = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build"))
        let stepAction = AgentWorkflowNode(name: "Publish", agentInstanceID: rev.id, input: .init(text: "Publish once"))
        var draft = AgentWorkflowDefinition(
            name: "Runner Approval Drift Guard",
            hostID: f.hostID,
            nodes: [stepDev, stepAction],
            edges: [.init(source: stepDev.id, target: stepAction.id)],
            entryNodeID: stepDev.id,
            participants: [.init(agentInstanceID: dev.id, name: "Dev"), .init(agentInstanceID: rev.id, name: "Publisher")]
        )
        draft.usesRoles = true
        draft.bind(dev.target, to: dev.id)
        draft.bind(rev.target, to: rev.id)
        try draft.insertApproval(before: stepAction.id)
        let savedDef = try await f.store.saveDefinition(draft, expectedRevision: nil)
        let approvalNode = try #require(savedDef.nodes.first { $0.kind == .approval })

        let liveObsBox = LockIsolated(f.observations)
        let writesBox = LockIsolated(0)
        let suspendPrepareBox = LockIsolated(true)
        let prepareEnteredBox = LockIsolated(false)
        let prepareContinuation = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        let suspendNextScanBox = LockIsolated(false)
        let scanSuspendedBox = LockIsolated(false)
        let scanContinuation = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        let scanCountBox = LockIsolated(0)
        let serviceBox = LockIsolated<AgentWorkflowService?>(nil)

        let runtimeCatalog = AgentRuntimeCatalog(hostID: f.hostID) { _ in
            let current = liveObsBox.value
            scanCountBox.withValue { $0 += 1 }
            let shouldSuspend = suspendNextScanBox.withValue { flag -> Bool in
                if flag {
                    flag = false
                    return true
                }
                return false
            }
            if shouldSuspend {
                await withCheckedContinuation { cont in
                    scanContinuation.setValue(cont)
                    scanSuspendedBox.setValue(true)
                }
            }
            return current
        }

        let runner = AgentWorkflowRunner(
            store: f.store,
            transport: .init(
                inspect: { binding in
                    let currentObs = liveObsBox.value
                    let matched = currentObs.first { $0.workspacePane.isSamePane(as: binding.workspacePane) }
                    var updated = binding
                    if let matched {
                        updated.workingDirectory = matched.workingDirectory
                        updated.readiness = matched.readiness
                    }
                    return updated
                },
                prepare: { _, _ in
                    if suspendPrepareBox.value {
                        await withCheckedContinuation { cont in
                            prepareContinuation.setValue(cont)
                            prepareEnteredBox.setValue(true)
                        }
                    }
                },
                write: { _, _ in
                    writesBox.withValue { $0 += 1 }
                }
            ),
            refreshBeforeWrite: { run in
                guard let service = serviceBox.value else { throw CancellationError() }
                return try await service.refreshParticipatingDirectoryContext(for: run)
            },
            now: { now },
            onFailure: { Issue.record("\($0)") }
        )
        let service = AgentWorkflowService(
            store: f.store,
            scan: { confirmed in
                await runtimeCatalog.seedConfirmedConversations(confirmed)
                return try await runtimeCatalog.snapshotEntries(refresh: true, forceFresh: true).map { entry in
                    var observation = AgentWorkflowObservation(entry.instance)
                    observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                    return observation
                }
            },
            schedule: { await runner.schedule(runID: $0) },
            hostHomeDirectory: { "/Users/alice" },
            now: { now }
        )
        serviceBox.setValue(service)

        func runUntilApproval() async throws -> (run: AgentWorkflowRun, approvalID: UUID) {
            let started = try await service.start(
                definitionID: savedDef.id,
                expectedRevision: savedDef.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: roomID
            )
            let paused = try await f.store.update(runID: started.id) { execution in
                let callDev = try execution.prepareInvocation(nodeID: stepDev.id, now: now)
                try execution.beginWriting(invocationID: callDev.id, instance: dev, now: now)
                try execution.didWrite(invocationID: callDev.id)
                try execution.accept(invocationID: callDev.id, instance: dev, nativeTurnID: "turn-\(started.id.uuidString)", transcriptPath: "/tmp/dev.jsonl")
                _ = try execution.succeed(
                    .init(invocationID: callDev.id, nativeTurnID: "turn-\(started.id.uuidString)", text: "Done", completedAt: now),
                    instance: dev,
                    now: now
                )
                _ = try execution.prepareInvocation(nodeID: approvalNode.id, now: now)
            }
            let approvalID = try #require(paused.pendingApproval?.id)
            return (paused, approvalID)
        }

        // Case 1 (Round 3 + Round 4 #1): Approve while aligned -> suspend inside `transport.prepare` ->
        // start an in-flight background scan that captures the OLD aligned directory ("/work") and suspends ->
        // drift non-target `dev` -> release `prepare` and then release the stale background scan ->
        // `refreshBeforeWrite` MUST NOT reuse the stale in-flight scan; it must trigger a fresh scan, pause Run, and execute 0 writes!
        let first = try await runUntilApproval()
        _ = try await service.decideApproval(
            runID: first.run.id,
            invocationID: first.approvalID,
            expectedRevision: first.run.revision,
            approve: true
        )
        for _ in 0..<100 where !prepareEnteredBox.value {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(prepareEnteredBox.value)

        // Start a background scan on both AgentWorkflowService and AgentRuntimeCatalog capturing stale "/work".
        let freshWaitState = LockIsolated<(signaled: Bool, cont: CheckedContinuation<Bool, Never>?)>((false, nil))
        await service.setOnWaitingForStaleRefresh {
            let contToResume = freshWaitState.withValue { state -> CheckedContinuation<Bool, Never>? in
                state.signaled = true
                let cont = state.cont
                state.cont = nil
                return cont
            }
            contToResume?.resume(returning: true)
        }
        suspendNextScanBox.setValue(true)
        let staleBackgroundScan = Task { try await service.refreshInstancesCatalog() }
        for _ in 0..<100 where !scanSuspendedBox.value {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(scanSuspendedBox.value)
        let scansBeforeRelease = scanCountBox.value

        // Peer switches directory AFTER staleBackgroundScan already captured "/work".
        liveObsBox.withValue { $0[0].workingDirectory = "/work/.worktrees/drifted-mid-prepare" }
        prepareContinuation.value?.resume()
        prepareContinuation.setValue(nil)
        // Deterministically wait (with bounded 5s timeout) until `refreshBeforeWrite` enters the force-fresh wait loop.
        let freshWaitTimeout = Task {
            try? await Task.sleep(for: .seconds(5))
            let contToResume = freshWaitState.withValue { state -> CheckedContinuation<Bool, Never>? in
                let cont = state.cont
                state.cont = nil
                return cont
            }
            contToResume?.resume(returning: false)
        }
        let didWaitForStaleScan = await withCheckedContinuation { cont in
            let resumeNow = freshWaitState.withValue { state -> Bool in
                if state.signaled {
                    return true
                }
                state.cont = cont
                return false
            }
            if resumeNow {
                cont.resume(returning: true)
            }
        }
        freshWaitTimeout.cancel()
        scanContinuation.value?.resume()
        scanContinuation.setValue(nil)
        _ = try await staleBackgroundScan.value
        await service.setOnWaitingForStaleRefresh(nil)
        #expect(didWaitForStaleScan, "Expected refreshBeforeWrite to wait on the in-flight stale scan before re-scanning")

        var pausedAfterMidPrepareDrift: AgentWorkflowRun?
        for _ in 0..<100 {
            let current = try await f.store.snapshot().runs.first { $0.id == first.run.id }
            if current?.status == .paused {
                pausedAfterMidPrepareDrift = current
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(scanCountBox.value > scansBeforeRelease)
        #expect(pausedAfterMidPrepareDrift?.status == .paused)
        #expect(pausedAfterMidPrepareDrift?.issue?.contains("working directories") == true)
        #expect(writesBox.value == 0)
        _ = try await f.store.update(runID: first.run.id) { $0.end() }

        // Case 2 (Preserved path): Aligned `dev` during `prepare` approves and writes once cleanly through real Runner!
        liveObsBox.withValue { $0[0].workingDirectory = "/work" }
        suspendPrepareBox.setValue(false)
        let second = try await runUntilApproval()
        _ = try await service.decideApproval(
            runID: second.run.id,
            invocationID: second.approvalID,
            expectedRevision: second.run.revision,
            approve: true
        )
        for _ in 0..<100 where writesBox.value < 1 {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(writesBox.value == 1)
        await runner.shutdown()
    }

    @Test
    func builtInPresetMaxRoundsIsPerRunAndNormalizesDefaultVsOmittedIdempotently() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let roomID = UUID()
        let feature = AgentWorkflowScenario.feature
        let bindings: [UUID: AgentWorkflowTarget] = [
            feature.leadRoleID: f.instances[0].target,
            feature.reviewerRoleID: f.instances[1].target,
        ]

        // 1. Custom max rounds (5) applies to this run only; next start restores default (30).
        let customReqID = UUID()
        let customRun = try await f.store.start(
            definitionID: feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: customReqID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: bindings,
            presetOptions: .init(maximumRounds: 5),
            startRoomID: roomID
        )
        #expect(customRun.roundLimit == 5)
        #expect(customRun.definition.loop?.maximumRounds == 5)
        #expect(customRun.presetOptions == AgentWorkflowPresetOptions(maximumRounds: 5))

        // Idempotent retry with identical custom max rounds succeeds; different max rounds or omitted fails.
        let customRetry = try await f.store.start(
            definitionID: feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: customReqID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: bindings,
            presetOptions: .init(maximumRounds: 5),
            startRoomID: roomID
        )
        #expect(customRetry.id == customRun.id && customRetry.roundLimit == 5)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await f.store.start(
                definitionID: feature.presetID,
                expectedRevision: AgentWorkflowScenario.currentVersion,
                requestID: customReqID,
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                roleBindings: bindings,
                presetOptions: .init(maximumRounds: 8),
                startRoomID: roomID
            )
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await f.store.start(
                definitionID: feature.presetID,
                expectedRevision: AgentWorkflowScenario.currentVersion,
                requestID: customReqID,
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                roleBindings: bindings,
                presetOptions: nil,
                startRoomID: roomID
            )
        }
        _ = try await f.store.update(runID: customRun.id) { $0.end() }

        // 2. Omitted -> explicit default (30) retry is idempotent (and persists nil startPresetOptions).
        let omittedReqID = UUID()
        let omittedRun = try await f.store.start(
            definitionID: feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: omittedReqID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: bindings,
            presetOptions: nil,
            startRoomID: roomID
        )
        #expect(omittedRun.roundLimit == 30)
        #expect(try await f.store.snapshot().startPresetOptions?[omittedReqID] == nil)
        let explicitDefaultRetry = try await f.store.start(
            definitionID: feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: omittedReqID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: bindings,
            presetOptions: .init(maximumRounds: 30),
            startRoomID: roomID
        )
        #expect(explicitDefaultRetry.id == omittedRun.id)
        _ = try await f.store.update(runID: omittedRun.id) { $0.end() }

        // 3. Explicit default (30) -> omitted retry is ALSO idempotent, and commit+default <-> commit matches.
        let explicitReqID = UUID()
        let explicitRun = try await f.store.start(
            definitionID: feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: explicitReqID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: bindings,
            presetOptions: .init(maximumRounds: 30),
            startRoomID: roomID
        )
        #expect(explicitRun.roundLimit == 30)
        #expect(try await f.store.snapshot().startPresetOptions?[explicitReqID] == nil)
        let omittedRetry = try await f.store.start(
            definitionID: feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: explicitReqID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: bindings,
            presetOptions: nil,
            startRoomID: roomID
        )
        #expect(omittedRetry.id == explicitRun.id)
        _ = try await f.store.update(runID: explicitRun.id) { $0.end() }

        let commitReqID = UUID()
        let commitRun = try await f.store.start(
            definitionID: feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: commitReqID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: bindings,
            presetOptions: .init(commit: true, maximumRounds: 30),
            startRoomID: roomID
        )
        #expect(commitRun.roundLimit == 30 && commitRun.definition.nodes.last?.name == "Commit")
        let commitOmittedRetry = try await f.store.start(
            definitionID: feature.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: commitReqID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: bindings,
            presetOptions: .init(commit: true),
            startRoomID: roomID
        )
        #expect(commitOmittedRetry.id == commitRun.id)
        _ = try await f.store.update(runID: commitRun.id) { $0.end() }

        // 4. Custom workflow rejects presetOptions with maximumRounds.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await f.store.start(
                definitionID: f.definition.id,
                expectedRevision: f.definition.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                presetOptions: .init(maximumRounds: 5),
                startRoomID: roomID
            )
        }
    }
}
