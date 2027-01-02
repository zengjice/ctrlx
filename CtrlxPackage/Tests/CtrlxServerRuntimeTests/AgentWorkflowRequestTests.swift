import ConcurrencyExtras
import CryptoKit
import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

struct AgentWorkflowRequestTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    final private class WriteBoundary {
        var entered = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            entered = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    private struct Fixture {
        let root: URL
        let store: AgentWorkflowStore
        let service: AgentWorkflowService
        let hostID: UUID
        let definition: AgentWorkflowDefinition
        let instances: [AgentWorkflowInstance]
    }

    private func fixture(count: Int = 1) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-request-\(UUID())")
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let observations = (0..<count).map { index in
            AgentWorkflowObservation(
                pluginID: "codex", processID: Int32(100 + index), processRuntimeID: "start-\(index)",
                workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index)", conversationID: UUID().uuidString,
                displayName: "Agent \(index)", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
        }
        let service = AgentWorkflowService(store: store, scan: { _ in observations }, schedule: { _ in }, now: { now })
        let instances = try await service.refreshInstancesCatalog()
        let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instances[0].id, input: .init(text: "$skill\nDo the task"))
        let definition = try await service.save(.init(
            name: "Workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
            initialInput: .init(text: "Initial task")
        ), expectedRevision: nil)
        return .init(root: root, store: store, service: service, hostID: hostID, definition: definition, instances: instances)
    }

    private func start(_ f: Fixture, id: UUID = UUID()) async throws -> AgentWorkflowRunState {
        try #require(try await f.service.handle(.init(.start(
            definitionID: f.definition.id, expectedRevision: f.definition.revision,
            requestID: id, authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        ), expectedHostID: f.hostID)).run)
    }

    @Test
    func longVerbatimTaskPrefixesPageWithinTheEncodedResponseBudget() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let text = "# Original task\n" + String(repeating: "\\\"\n", count: 3_000)
        var ids: [UUID] = []
        for _ in 0..<20 {
            let run = try await f.service.start(
                definitionID: f.definition.id, expectedRevision: f.definition.revision, requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600), initialInput: .init(text: text),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            _ = try await f.service.end(runID: run.id, expectedRevision: run.revision)
            ids.append(run.id)
        }
        var listed: [UUID] = [], offset = 0, pages = 0
        for _ in 0..<ids.count {
            let response = try await f.service.handle(.init(.runs(offset: offset), expectedHostID: f.hostID))
            #expect(try JSONEncoder().encode(response).count <= AgentWorkflowWire.maximumEncodedBytes)
            let page = try #require(response.runs)
            try #require(!page.items.isEmpty)
            pages += 1
            for item in page.items {
                let prefix = try #require(item.initialTaskPreview)
                #expect(prefix.hasPrefix("# Original task\n") && prefix.hasSuffix("…"))
                #expect(text.hasPrefix(String(prefix.dropLast())) && prefix.utf8.count <= 4 * 1_024)
            }
            listed += page.items.map(\.id)
            guard let next = page.nextOffset else { break }
            try #require(next > offset)
            offset = next
        }
        #expect(pages > 1)
        #expect(listed == Array(ids.reversed()))
    }

    @Test
    func maximumStartConflictsOmitTasksAndStayWithinTheResponseBudget() async throws {
        let f = try await fixture(count: AgentWorkflowWire.maximumNodes)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let text = "# Original task\n" + String(repeating: "\\\"\n", count: 3_000)
        var occupied: [AgentWorkflowRun] = []
        for (index, instance) in f.instances.enumerated() {
            let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instance.id)
            let definition = try await f.service.save(.init(
                name: "Occupied \(index)", hostID: f.hostID, nodes: [node], edges: [], entryNodeID: node.id,
                initialInput: .init(text: text)
            ), expectedRevision: nil)
            var run = try await f.service.start(
                definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            if index.isMultiple(of: 2) {
                run = try await f.service.pause(runID: run.id, expectedRevision: run.revision)
            }
            occupied.append(run)
        }
        var unbounded = AgentWorkflowResponse(hostID: f.hostID)
        unbounded.startRejection = .init("Occupied", conflicts: occupied.map {
            .init(run: .init($0), agentNames: $0.instances.map(\.displayName))
        })
        #expect(try JSONEncoder().encode(unbounded).count > AgentWorkflowWire.maximumEncodedBytes)

        let nodes = f.instances.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id) }
        let definition = try await f.service.save(.init(
            name: "All Agents", hostID: f.hostID, nodes: nodes,
            edges: zip(nodes, nodes.dropFirst()).map { .init(source: $0.0.id, target: $0.1.id) },
            entryNodeID: nodes[0].id
        ), expectedRevision: nil)
        let requestID = UUID()
        let response = try await f.service.handle(.init(.start(
            definitionID: definition.id, expectedRevision: definition.revision, requestID: requestID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        ), expectedHostID: f.hostID))
        let conflicts = try #require(response.startRejection).conflicts
        #expect(response.run == nil && conflicts.count == AgentWorkflowWire.maximumNodes)
        #expect(conflicts.map(\.id) == occupied.map(\.id))
        #expect(conflicts.map { $0.run.name } == occupied.map { $0.definition.name })
        #expect(conflicts.map { $0.run.status } == occupied.map(\.status))
        #expect(conflicts.map(\.agentNames) == f.instances.map { [$0.displayName] })
        #expect(conflicts.allSatisfy { $0.run.initialTaskPreview == nil })
        #expect(try JSONEncoder().encode(response).count <= AgentWorkflowWire.maximumEncodedBytes)
        let saved = try await f.store.snapshot()
        #expect(saved.runs.count == occupied.count && !saved.runs.contains { $0.id == requestID })
        #expect(saved.runs.flatMap(\.invocations).isEmpty)

        let list = try await f.service.handle(.init(.runs(offset: 0), expectedHostID: f.hostID))
        let prefix = try #require(list.runs?.items.first?.initialTaskPreview)
        #expect(prefix.hasPrefix("# Original task\n") && prefix.utf8.count > 4 * 1_024 - 64)
    }

    @Test
    func targetlessLegacyParticipantStillDetectsOccupiedInstance() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let occupied = try await start(f)
        var archive = try await f.store.snapshot()
        archive.schemaVersion = 7
        archive.definitions[0].agentTargets = nil
        archive.definitions[0].usesRoles = nil
        archive.instances = []
        let file = f.root.appendingPathComponent("ledger.json")
        try JSONEncoder().encode(archive).write(to: file, options: .atomic)
        let reopened = AgentWorkflowStore(fileURL: file, hostID: f.hostID)
        let legacy = try #require(try await reopened.snapshot().definitions.first)
        #expect(legacy.agentTargets == [f.instances[0].id: f.instances[0].target])
        let service = AgentWorkflowService(store: reopened, scan: { _ in [] }, schedule: { _ in }, now: { now })
        let response = try await service.handle(.init(.start(definitionID: legacy.id, expectedRevision: legacy.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!), expectedHostID: f.hostID))
        #expect(response.run == nil)
        #expect(response.startRejection?.conflicts.map(\.id) == [occupied.summary.id])
        #expect(response.startRejection?.conflicts.first?.agentNames == [f.instances[0].displayName])
        #expect(try await reopened.snapshot().definitions.first?.agentTargets == legacy.agentTargets)
    }

    @Test(arguments: [false, true], [false, true])
    func reboundLegacyParticipantChecksOnlyItsCurrentTarget(targetOccupied: Bool, targetRestarted: Bool) async throws {
        let f = try await fixture(count: 2)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let originalRun = try await start(f)
        let a = f.instances[0], b = f.instances[1]
        var occupyingTargetRunID: UUID?
        if targetOccupied {
            let node = AgentWorkflowNode(name: "Use B", agentInstanceID: b.id)
            let definition = try await f.service.save(.init(name: "Occupying B", hostID: f.hostID, nodes: [node], edges: [], entryNodeID: node.id), expectedRevision: nil)
            let run = try await f.service.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            _ = try await f.service.pause(runID: run.id, expectedRevision: run.revision)
            occupyingTargetRunID = run.id
        }
        var rebound = f.definition
        rebound.agentTargets?[a.id] = b.target
        let saved = try await f.service.save(rebound, expectedRevision: f.definition.revision)
        #expect(saved.agentInstanceIDs == [a.id])
        #expect(saved.instance(for: a.id, in: f.instances)?.id == b.id)
        var observations = f.instances.map(AgentWorkflowObservation.init)
        if targetRestarted {
            observations[1].processID += 100
            observations[1].processRuntimeID = "restarted-B"
            observations[1].conversationID = "resumed-B"
        }
        let current = observations
        let service = AgentWorkflowService(store: f.store, scan: { _ in current }, schedule: { _ in }, now: { now })
        let response = try await service.handle(.init(.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!), expectedHostID: f.hostID))
        let after = try await f.store.snapshot()
        #expect(after.runs.first { $0.id == originalRun.summary.id }?.instances.map(\.agentID) == [a.agentID])
        if targetOccupied {
            #expect(response.run == nil)
            let rejection = try #require(response.startRejection)
            #expect(try rejection.conflicts.map(\.id) == [#require(occupyingTargetRunID)])
            #expect(rejection.conflicts.first?.agentNames == [b.displayName])
            #expect(after.runs.count == 2)
        } else {
            #expect(response.startRejection == nil)
            let runID = try #require(response.run?.summary.id)
            let started = try #require(after.runs.first { $0.id == runID })
            #expect(started.instances.map(\.agentID) == [b.agentID])
            #expect(started.definition.agentInstanceIDs == [a.id])
            #expect((started.instances.first?.id != b.id) == targetRestarted)
        }
    }

    @Test
    func unusedParticipantTargetIsSavedWithoutReservingItsAgent() async throws {
        let f = try await fixture(count: 2)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let occupied = try await start(f)
        let activeID = UUID(), unusedID = UUID()
        let node = AgentWorkflowNode(name: "Use B", agentInstanceID: activeID)
        var draft = AgentWorkflowDefinition(name: "B with unused A", hostID: f.hostID, nodes: [node], edges: [], entryNodeID: node.id, participants: [
            .init(agentInstanceID: activeID, name: "B"),
            .init(agentInstanceID: unusedID, name: "A"),
        ])
        draft.agentTargets = [activeID: f.instances[1].target, unusedID: f.instances[0].target]
        let saved = try await f.service.save(draft, expectedRevision: nil)
        #expect(saved.agentTargets == draft.agentTargets)
        let reopened = AgentWorkflowStore(fileURL: f.root.appendingPathComponent("ledger.json"), hostID: f.hostID)
        let loaded = try #require(try await reopened.snapshot().definitions.first { $0.id == saved.id })
        #expect(loaded.agentTargets == draft.agentTargets)
        let started = try await f.service.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        #expect(started.instances.map(\.agentID) == [f.instances[1].agentID])
        var used = saved
        used.nodes[0].agentInstanceID = unusedID
        let updated = try await f.service.save(used, expectedRevision: saved.revision)
        let response = try await f.service.handle(.init(.start(definitionID: updated.id, expectedRevision: updated.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!), expectedHostID: f.hostID))
        #expect(response.startRejection?.conflicts.map(\.id) == [occupied.summary.id])
    }

    @Test
    func startRejectionIdentifiesAllOccupyingRunsAndRetryStillFindsAcceptedRequest() async throws {
        let f = try await fixture(count: 3)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let first = try await start(f)
        let secondNode = AgentWorkflowNode(name: "Reviewer", agentInstanceID: f.instances[1].id)
        let secondDefinition = try await f.service.save(.init(
            name: "Other workflow", hostID: f.hostID, nodes: [secondNode], edges: [], entryNodeID: secondNode.id
        ), expectedRevision: nil)
        let second = try await f.service.start(definitionID: secondDefinition.id, expectedRevision: secondDefinition.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        _ = try await f.service.pause(runID: second.id, expectedRevision: second.revision)
        let nodes = f.instances.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id) }
        let combined = try await f.service.save(.init(
            name: "New workflow", hostID: f.hostID, nodes: nodes,
            edges: [.init(source: nodes[0].id, target: nodes[1].id), .init(source: nodes[1].id, target: nodes[2].id)], entryNodeID: nodes[0].id
        ), expectedRevision: nil)
        let attempt = ManageAgentWorkflows(.start(definitionID: combined.id, expectedRevision: combined.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!), expectedHostID: f.hostID)
        let response = try await f.service.handle(attempt)
        #expect(response.run == nil)
        let rejection = try #require(response.startRejection)
        #expect(rejection.conflicts.map(\.id) == [first.summary.id, second.id])
        #expect(rejection.conflicts.map { $0.run.name } == ["Workflow", "Other workflow"])
        #expect(rejection.conflicts.map { $0.run.status } == [.running, .paused])
        #expect(rejection.conflicts.map(\.agentNames) == [[f.instances[0].displayName], [f.instances[1].displayName]])
        let busy = f.instances.map { instance in
            var observation = AgentWorkflowObservation(instance)
            observation.readiness = .busy
            return observation
        }
        let busyService = AgentWorkflowService(store: f.store, scan: { _ in busy }, schedule: { _ in }, now: { now })
        let busyRejection = try #require(await busyService.handle(attempt).startRejection)
        #expect(busyRejection.conflicts.map(\.id) == rejection.conflicts.map(\.id))
        #expect(busyRejection.conflicts.map(\.agentNames) == rejection.conflicts.map(\.agentNames))
        #expect(busyRejection.conflicts.map { $0.run.status } == rejection.conflicts.map { $0.run.status })
        #expect(try await f.store.snapshot().runs.count == 2)
        #expect(try await start(f, id: first.summary.id).summary.id == first.summary.id)
        for run in try await f.store.snapshot().runs {
            _ = try await f.service.end(runID: run.id, expectedRevision: run.revision)
        }
        let accepted = try await f.service.handle(attempt)
        #expect(accepted.run?.summary.name == combined.name)
        #expect(accepted.startRejection == nil)
        #expect(try await f.store.snapshot().runs.count == 3)
    }

    @Test(arguments: ["version", "hook", "missing-support", "zero-limit", "missing-agent"], [false, true])
    func agentStartRejectionPreservesInspectionReasonAndDoesNotCreateRun(scenario: String, withImage: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var observation = AgentWorkflowObservation(f.instances[0])
        let expected: String
        switch scenario {
        case "version":
            observation.capabilityIssue = "Unsupported CLI version: codex-cli 0.300.0. Supported range: codex-cli 0.160.x–0.299.x (stable)."
            observation.capabilities = nil
            observation.readiness = .unavailable
            expected = try "Agent 0: \(#require(observation.capabilityIssue))"
        case "hook":
            observation.capabilityIssue = try await f.store.bridgeIssue(for: f.instances[0])
            observation.capabilities = nil
            observation.readiness = .unavailable
            expected = try "Agent 0: \(#require(observation.capabilityIssue))"
        case "missing-support",
             "zero-limit":
            observation.capabilities = scenario == "zero-limit" ? .init(maximumInputBytes: 0) : nil
            expected = "Agent 0: Workflow support could not be confirmed. Check the Agent's CtrlX plugin and CLI version, then try again."
        default:
            expected = "A participating Agent is no longer available. Edit the workflow and select a live Agent."
        }
        let observations = scenario == "missing-agent" ? [] : [observation]
        let service = AgentWorkflowService(store: f.store, scan: { _ in observations }, schedule: { _ in Issue.record("A rejected start must not schedule a task") }, now: { now })
        var input = AgentWorkflowInput(text: "This task must not be sent")
        if withImage {
            let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let image = try #require(await f.store.uploadAttachment(.image(id: UUID(), name: "Task.png", mediaType: "image/png", data: bytes, sha256: hash)).attachment)
            input.attachmentIDs = [image.id]
        }
        let request = ManageAgentWorkflows(.start(
            definitionID: f.definition.id, expectedRevision: f.definition.revision,
            requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), initialInput: input,
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        ), expectedHostID: f.hostID)
        let response = try await service.handle(request)
        #expect(response.run == nil)
        #expect(response.startRejection == AgentWorkflowStartRejection(expected))
        #expect(try await f.store.snapshot().runs.isEmpty)
        #expect(try await f.store.attachmentMetadata(input.attachmentIDs).map(\.id) == input.attachmentIDs)
        if scenario == "version", withImage {
            // Recovering the CLI must still validate the image before creating a run.
            await #expect(throws: AgentWorkflowError.self) { try await f.service.handle(request) }
            #expect(try await f.store.snapshot().runs.isEmpty)
            var supported = AgentWorkflowObservation(f.instances[0])
            supported.capabilities?.mediaTypes = ["image/png"]
            let ready = supported
            let recovered = AgentWorkflowService(store: f.store, scan: { _ in [ready] }, schedule: { _ in }, now: { now })
            let accepted = try await recovered.handle(request)
            #expect(accepted.run != nil && accepted.startRejection == nil)
            #expect(try await f.store.snapshot().runs.first?.definition.initialInput == input)
        }
        await f.store.shutdownAttachmentUploads()
    }

    @Test
    func acceptedRequestWithChangedInputIsNotReportedAsNeverStarted() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let accepted = try await start(f)
        let request = ManageAgentWorkflows(.start(
            definitionID: f.definition.id, expectedRevision: f.definition.revision, requestID: accepted.summary.id,
            authorizationExpiresAt: now.addingTimeInterval(3_600), initialInput: .init(text: "Different task"),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        ), expectedHostID: f.hostID)
        await #expect(throws: AgentWorkflowError.self) { try await f.service.handle(request) }
        #expect(try await f.store.snapshot().runs.count == 1)
    }

    @Test
    func terminalControlIsScopedToStablePaneAndUsesTheCurrentRun() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let pane = f.instances[0].workspacePane
        #expect(try await f.service.handle(.init(.terminal(pane))).run == nil)
        let run = try await start(f)
        let state = try #require(await f.service.handle(.init(.terminal(pane))).run)
        #expect(state.summary.id == run.summary.id)
        var other = pane
        other.paneID = UUID()
        #expect(try await f.service.handle(.init(.terminal(other))).run == nil)
        let paused = try #require(await f.service.handle(.init(.pause(run.summary.id, expectedRevision: state.summary.revision), expectedHostID: f.hostID)).run)
        #expect(paused.summary.status == .paused)
        let current = try #require(await f.service.handle(.init(.terminal(pane))).run)
        let resumed = try #require(await f.service.handle(.init(.resume(run.summary.id, expectedRevision: current.summary.revision, roundLimit: nil), expectedHostID: f.hostID)).run)
        #expect(resumed.summary.status == .running)
        _ = try await f.service.handle(.init(.end(run.summary.id, expectedRevision: resumed.summary.revision), expectedHostID: f.hostID))
        let ended = try #require(await f.service.handle(.init(.terminal(pane))).run)
        #expect(ended.summary.id == run.summary.id && ended.summary.status == .ended)
    }

    @Test
    func listMembershipKeepsSavedRoleBindingsSeparateFromAnActiveRun() async throws {
        let f = try await fixture(count: 2)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let active = try await start(f)
        var rebound = f.definition
        let role = try #require(rebound.nodes.first?.agentInstanceID)
        rebound.agentTargets = [role: f.instances[1].target]
        let saved = try await f.service.save(rebound, expectedRevision: rebound.revision)
        let definitions = try #require(await f.service.handle(.init(.definitions(offset: 0))).definitions)
        #expect(definitions.items.first { $0.id == saved.id }?.agentIDs == [f.instances[1].agentID])
        let runs = try #require(await f.service.handle(.init(.runs(offset: 0))).runs)
        #expect(runs.items.first { $0.id == active.summary.id }?.agentIDs == [f.instances[0].agentID])
        let paused = try await f.service.pause(runID: active.summary.id, expectedRevision: active.summary.revision)
        let duplicate = try await f.service.handle(.init(.start(
            definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600), roleBindings: [role: f.instances[0].target],
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        ), expectedHostID: f.hostID))
        #expect(paused.status == .paused && duplicate.run == nil)
        #expect(duplicate.startRejection?.conflicts.map(\.id) == [active.summary.id])
    }

    @Test
    func participatingDefinitionPagesKeepTheResponseWithinItsByteBudget() async throws {
        let f = try await fixture(count: 32)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let nodes = f.instances.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id) }
        for _ in 0..<41 {
            let definition = AgentWorkflowDefinition(
                name: String(repeating: "\"", count: 256),
                hostID: f.hostID,
                nodes: nodes,
                edges: zip(nodes, nodes.dropFirst()).map { .init(source: $0.0.id, target: $0.1.id) },
                entryNodeID: nodes[0].id
            )
            _ = try await f.service.save(definition, expectedRevision: nil)
        }
        var offset: Int? = 0, received = 0, pages = 0
        while let current = offset {
            let response = try await f.service.handle(.init(.definitions(offset: current)))
            let page = try #require(response.definitions)
            #expect(try JSONEncoder().encode(response).count <= AgentWorkflowWire.maximumEncodedBytes)
            #expect(page.items.allSatisfy { $0.agentIDs != nil })
            received += page.items.count
            pages += 1
            offset = page.nextOffset
        }
        #expect(received == 42 + AgentWorkflowScenario.allCases.count && pages > 1)
    }

    @Test(arguments: [false, true])
    func terminalControlKeepsTheTargetReservationUntilTheOldRunEnds(reusesPID: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let original = f.instances[0]
        let oldRun = try await start(f)
        _ = try await f.store.reconcile([])
        #expect(try await f.service.handle(.init(.terminal(original.workspacePane))).run?.summary.id == oldRun.summary.id)

        var observation = AgentWorkflowObservation(original)
        if !reusesPID {
            observation.processID += 1
        }
        observation.processRuntimeID += ":replacement"
        observation.conversationID = UUID().uuidString
        let replacement = observation
        let service = AgentWorkflowService(store: f.store, scan: { _ in [replacement] }, schedule: { _ in }, now: { now })
        let live = try #require(await service.refreshInstancesCatalog().first)
        #expect(live.id != original.id && live.workspacePane == original.workspacePane)
        let reserved = try #require(await service.handle(.init(.terminal(original.workspacePane))).run)
        #expect(reserved.summary.id == oldRun.summary.id && reserved.summary.status == .running)
        _ = try await service.end(runID: oldRun.summary.id, expectedRevision: reserved.summary.revision)
        let node = AgentWorkflowNode(name: "Replacement", agentInstanceID: live.id)
        let definition = try await service.save(.init(name: "New workflow", hostID: f.hostID, nodes: [node], edges: [], entryNodeID: node.id), expectedRevision: nil)
        let newRun = try await service.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let oldState = try #require(await f.store.snapshot().runs.first { $0.id == oldRun.summary.id })
        #expect(oldState.status == .ended)

        let current = try #require(await service.handle(.init(.terminal(original.workspacePane))).run)
        #expect(current.summary.id == newRun.id && current.summary.status == .running)
        let paused = try #require(await service.handle(.init(.pause(current.summary.id, expectedRevision: current.summary.revision), expectedHostID: f.hostID)).run)
        #expect(paused.summary.id == newRun.id && paused.summary.status == .paused)
        let manual = try #require(await service.handle(.init(.terminal(original.workspacePane))).run)
        #expect(manual.summary.id == newRun.id)
        let resumed = try #require(await service.handle(.init(.resume(manual.summary.id, expectedRevision: manual.summary.revision, roundLimit: nil), expectedHostID: f.hostID)).run)
        #expect(resumed.summary.id == newRun.id && resumed.summary.status == .running)
        _ = try await service.handle(.init(.end(newRun.id, expectedRevision: resumed.summary.revision), expectedHostID: f.hostID))
        let ended = try #require(await service.handle(.init(.terminal(original.workspacePane))).run)
        #expect(ended.summary.id == newRun.id && ended.summary.status == .ended)
        #expect(try await f.store.snapshot().runs.first { $0.id == oldRun.summary.id } == oldState)
    }

    @Test
    func mutationsRequireObservedHostAndSupportedProtocolBeforeWriting() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let before = try await f.service.snapshot()
        for hostID in [nil, UUID()] {
            await #expect(throws: AgentWorkflowError.self) {
                try await f.service.handle(.init(.deleteDefinition(f.definition.id, expectedRevision: 1), expectedHostID: hostID))
            }
        }
        for version in [1, 2] {
            await #expect(throws: AgentWorkflowError.self) {
                try await f.service.handle(.init(.deleteDefinition(f.definition.id, expectedRevision: 1), expectedHostID: f.hostID, version: version))
            }
        }
        #expect(try await f.service.snapshot() == before)
    }

    @Test
    func operatorControlUsesRevisionAndLostStartReplyIsRetryable() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let state = try await start(f)
        #expect(try await start(f, id: state.summary.id) == state)
        let paused = try #require(try await f.service.handle(.init(.pause(state.summary.id, expectedRevision: state.summary.revision), expectedHostID: f.hostID)).run)
        #expect(paused.summary.status == .paused)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.service.handle(.init(.end(state.summary.id, expectedRevision: state.summary.revision), expectedHostID: f.hostID))
        }
        let ended = try #require(try await f.service.handle(.init(.end(state.summary.id, expectedRevision: paused.summary.revision), expectedHostID: f.hostID)).run)
        #expect(ended.summary.status == .ended)
        _ = try await f.service.handle(.init(.deleteRun(state.summary.id, expectedRevision: ended.summary.revision), expectedHostID: f.hostID))
        #expect(try await f.service.snapshot().runs.isEmpty)
    }

    @Test
    func removedArtifactAPIIsNeitherAdvertisedNorHandled() async throws {
        let router = LiveAPIRequestRouter()
        let capabilities = await router.handleRequest(.init(id: "capabilities", method: "system.capabilities", params: [:]))
        let value = try #require(capabilities.result?["methods"])
        guard case let .array(methods) = value else { Issue.record("Missing capability methods")
            return
        }
        #expect(!methods.contains(.string("workflow.artifact")))
        let store = AgentWorkflowStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("removed-artifact-\(UUID()).json"), hostID: UUID())
        let service = AgentWorkflowAgentService(store: store, inspect: { $0 }, synchronizeEvents: { _ in })
        let response = await service.handle(.init(id: "removed", method: "workflow.artifact", params: [:]), peer: nil)
        #expect(response.error?.code == "method_not_found")
    }

    @MainActor
    @Test
    func terminalsAllowInputWhileRunningPausedAndResumed() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let running = try await start(f)
        let before = try await f.store.snapshot()
        let writes = LockIsolated(0)
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in
                writes.withValue { $0 += 1 }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let gate = AgentWorkflowInputGate()
            let tmux = TmuxService(tmuxPath: "/unused")
            tmux.workflowInputGate = gate
            let control = TmuxControlClientManager(tmuxPath: "/must/not/run")
            control.workflowInputGate = gate
            let claim = gate.claim(paneID: "%0")
            for _ in 0..<4 {
                try await tmux.sendKeys("%0", keys: "a", literal: true)
            }
            // A disconnected pipe returns false for the ordinary fallback,
            // without denying input based on the workflow state.
            #expect(try await !control.sendKeystrokesIfConnected(paneId: "%0", sessionName: "missing", keys: [.enter]))
            try await tmux.sendRawBytes("%0", data: Data("\u{1b}[<0;10;20M".utf8))
            #expect(writes.value == 5)
            #expect(throws: AgentWorkflowError.self) { try gate.validate(claim) }
            let beforeScroll = gate.claim(paneID: "%0")
            try await tmux.sendRawBytes("%0", data: Data("\u{1b}[<64;10;20M".utf8))
            #expect(writes.value == 6)
            try gate.validate(beforeScroll)
            #expect(try await f.store.snapshot() == before)

            let paused = try await f.service.pause(runID: running.summary.id, expectedRevision: running.summary.revision)
            try await tmux.sendKeys("%0", keys: "a", literal: true)
            #expect(try await f.store.snapshot().runs[0].status == .paused)
            let resumed = try await f.service.resume(runID: paused.id, expectedRevision: paused.revision)
            try await tmux.sendKeys("%0", keys: "Enter")
            #expect(try await f.store.snapshot().runs[0].status == .running)
            _ = try await f.service.end(runID: resumed.id, expectedRevision: resumed.revision)
            try await tmux.sendKeys("%0", keys: "a", literal: true)
            #expect(writes.value == 9)
        }
    }

    @MainActor
    @Test(arguments: [false, true])
    func continuingDoesNotDiscardQueuedHumanInput(pauseAgain: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let running = try await start(f)
        let paused = try await f.service.pause(runID: running.summary.id, expectedRevision: running.summary.revision)
        let boundary = WriteBoundary()
        let writes = LockIsolated(0)
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in
                await boundary.wait()
                writes.withValue { $0 += 1 }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let tmux = TmuxService(tmuxPath: "/must/not/run")
            tmux.workflowInputGate = AgentWorkflowInputGate()
            let pending = Task { try await tmux.sendKeys("%0", keys: "C-c") }
            defer { boundary.release()
                pending.cancel()
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !boundary.entered, ContinuousClock.now < deadline {
                await Task.yield()
            }
            try #require(boundary.entered)
            let resumed = try await f.service.resume(runID: paused.id, expectedRevision: paused.revision)
            if pauseAgain {
                _ = try await f.service.pause(runID: resumed.id, expectedRevision: resumed.revision)
            }
            boundary.release()
            try await pending.value
            #expect(writes.value == 1)
            #expect(try await f.store.snapshot().runs[0].status == (pauseAgain ? .paused : .running))
        }
    }

    @Test
    func oversizedConfigurationIsRejectedBeforeSave() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var edited = f.definition
        edited.initialInput.text = String(repeating: "x", count: AgentWorkflowWire.maximumDefinitionBytes)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.service.handle(.init(.save(edited, expectedRevision: 1), expectedHostID: f.hostID))
        }
        #expect(try await f.service.snapshot().definitions == [f.definition])
    }

    @Test
    func catalogPagesReturnEveryInstanceWithoutRepeating() async throws {
        let f = try await fixture(count: 85)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let scans = LockIsolated(0)
        let service = AgentWorkflowService(store: f.store, scan: { _ in
            scans.withValue { $0 += 1 }
            return f.instances.map(AgentWorkflowObservation.init)
        }, schedule: { _ in })
        var offset: Int? = 0
        var ids: [UUID] = []
        while let current = offset {
            let response = try await service.handle(.init(.catalog(offset: current)))
            let page = try #require(response.instances)
            #expect(page.items.count <= AgentWorkflowWire.maximumPageItems)
            ids += page.items.map(\.id)
            offset = page.nextOffset
        }
        #expect(ids == f.instances.map(\.id))
        #expect(scans.value == 1)
        await #expect(throws: AgentWorkflowError.self) {
            try await service.handle(.init(.catalog(offset: -1)))
        }
        #expect(scans.value == 1)
    }

    @Test
    func longResultsStayOutOfStateAndRoundTripThroughUTF8Pages() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let state = try await start(f)
        let runID = state.summary.id
        let prepared = try await f.store.update(runID: runID) {
            _ = try $0.prepareInvocation(nodeID: f.definition.entryNodeID, now: now)
        }
        let invocationID = try #require(prepared.invocations.first?.id)
        let body = "secret-output-marker\n" + String(repeating: "中🙂/\"\u{0000}\n", count: 30_000)
        try await f.store.update(runID: runID) {
            try $0.beginWriting(invocationID: invocationID, instance: f.instances[0], now: now)
            try $0.didWrite(invocationID: invocationID)
            try $0.accept(invocationID: invocationID, instance: f.instances[0], nativeTurnID: "turn", transcriptPath: "/private/native-log")
            try $0.succeed(.init(invocationID: invocationID, nativeTurnID: "turn", text: body, completedAt: now), instance: f.instances[0], now: now)
        }
        for operation in [ManageAgentWorkflows.Operation.runs(offset: 0), .run(runID), .invocations(runID: runID, offset: 0)] {
            var response = try await f.service.handle(.init(operation))
            #expect(try JSONEncoder().encode(response).count < 32 * 1_024)
            if let preview = response.run?.notification?.resultSummary {
                #expect(preview == NotificationCopy.preview(body, maximumUTF8Bytes: 480))
                #expect(preview.utf8.count <= 480)
            }
            // Notifications deliberately include a bounded result preview.
            response.run?.notification = nil
            let json = try String(decoding: JSONEncoder().encode(response), as: UTF8.self)
            #expect(!json.contains("secret-output-marker"))
            #expect(!json.contains("native-log"))
        }
        var restored = ""
        var offset: Int? = 0
        while let current = offset {
            let response = try await f.service.handle(.init(.text(runID: runID, invocationID: invocationID, part: .result, offset: current)))
            let page = try #require(response.text)
            #expect(page.totalBytes == body.utf8.count)
            #expect(try JSONEncoder().encode(response).count <= AgentWorkflowWire.maximumEncodedBytes)
            restored += page.text
            offset = page.nextOffset
        }
        #expect(restored == body)
    }

    @Test
    func inputIsReadableBeforeResultAndFrozenConfigurationSurvivesEdits() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let state = try await start(f)
        let prepared = try await f.store.update(runID: state.summary.id) {
            _ = try $0.prepareInvocation(nodeID: f.definition.entryNodeID, now: now)
        }
        let invocation = try #require(prepared.invocations.first)
        let input = try await f.service.handle(.init(.text(runID: state.summary.id, invocationID: invocation.id, part: .input, offset: 0)))
        #expect(input.text?.text == invocation.delivery.input.text)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.service.handle(.init(.text(runID: state.summary.id, invocationID: invocation.id, part: .result, offset: 0)))
        }
        var changed = f.definition
        changed.initialInput.text = "Changed goal"
        _ = try await f.service.handle(.init(.save(changed, expectedRevision: 1), expectedHostID: f.hostID))
        #expect(try await f.service.handle(.init(.runDefinition(state.summary.id))).definition == f.definition)
    }
}
