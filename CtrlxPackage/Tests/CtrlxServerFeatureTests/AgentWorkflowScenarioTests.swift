import ConcurrencyExtras
import CryptoKit
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

struct AgentWorkflowScenarioTests {
    private let now = Date()
    private let hostID = UUID()

    private func observations(directory: String = "/work") -> [AgentWorkflowObservation] {
        (0..<2).map { index in
            .init(
                pluginID: "codex",
                processID: Int32(index + 42),
                processRuntimeID: "runtime-\(index)",
                workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index)",
                conversationID: UUID().uuidString,
                displayName: "Agent \(index)",
                workingDirectory: directory,
                capabilities: .init(maximumInputBytes: 100_000, mediaTypes: ["image/png"]),
                readiness: .ready
            )
        }
    }

    @Test(arguments: AgentWorkflowScenario.allCases)
    func defaultStepsKeepFullReportingAtDelivery(_ scenario: AgentWorkflowScenario) throws {
        let draft = try scenario.definition(hostID: hostID)
        let final = try #require(draft.nodes.last)
        let reportSteps = draft.nodes.filter { $0.input.text.contains(scenario.deliverable) }
        #expect(reportSteps.map(\.id) == [final.id])
        for node in draft.nodes {
            #expect(node.input.text.split(whereSeparator: \.isWhitespace).count <= 40, "\(node.name)")
        }
        guard scenario.group == .development else { return }
        #expect(draft.nodes.allSatisfy { $0.input.text.contains("Read only") || $0.input.text.contains("Do not commit") })
        let withCommit = try scenario.definition(hostID: hostID, commit: true)
        #expect(withCommit.nodes.dropLast().map(\.input.text) == draft.nodes.dropLast().map(\.input.text))
        let commit = try #require(withCommit.nodes.last)
        #expect(commit.input.text.contains("re-review") && commit.input.text.contains(scenario.deliverable))
    }

    @Test
    func publicationPromptKeepsTheManifestRequiredByTheApprovalGate() throws {
        let draft = try AgentWorkflowScenario.release.definition(hostID: hostID, publish: true)
        let gate = try #require(draft.nodes.first { $0.requiresArtifacts == true })
        let verifier = try #require(draft.upstream(of: gate.id).first)
        #expect(verifier.completion == .explicit)
        let example = try #require(verifier.input.text.split(separator: "\n").first { $0.hasPrefix("{") })
        let candidate = try JSONDecoder().decode(AgentWorkflowCandidate.self, from: Data(example.utf8))
        #expect(!candidate.artifacts.isEmpty)
        let action = try #require(draft.approvalAction(for: gate.id))
        #expect(action.input.text.contains("Never retry"))
    }

    @Test(arguments: AgentWorkflowScenario.allCases)
    func saveReloadBindAndStart(_ scenario: AgentWorkflowScenario) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AgentWorkflowStore(fileURL: file, hostID: hostID)
        let first = try scenario.definition(hostID: hostID)
        let second = try scenario.definition(hostID: hostID)
        #expect(first.id != second.id && first.agentInstanceIDs.isDisjoint(with: second.agentInstanceIDs))
        #expect(first.agentTargets == nil && first.initialInput == .init())
        #expect(first.agents.count == (scenario.group == .analysis ? 1 : 2))
        #expect(!first.nodes.contains { ["Commit", "Merge", "Publish once"].contains($0.name) })
        #expect(first.nodes.first?.initialTask == .textAndAttachments)
        #expect(first.loop?.maximumRounds == (scenario.group == .development ? (scenario == .hotfix ? 2 : 5) : nil))
        if scenario.group == .analysis {
            #expect(first.nodes.allSatisfy { $0.input.text.contains("Read only") })
        }
        let saved = try await store.saveDefinition(first, expectedRevision: nil)
        let reopened = AgentWorkflowStore(fileURL: file, hostID: hostID)
        let agents = try await reopened.reconcile(observations())
        let roles = Dictionary(uniqueKeysWithValues: zip(saved.agents.map(\.id), agents.map(\.target)))
        let id = UUID()
        let input = AgentWorkflowInput(text: "Task \(scenario.id)")
        let service = AgentWorkflowService(store: reopened, scan: { _ in agents.map(AgentWorkflowObservation.init) }, schedule: { _ in }, now: { now })
        for _ in 0..<2 {
            let run = try await service.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: id, authorizationExpiresAt: now.addingTimeInterval(600), initialInput: input, roleBindings: roles)
            #expect(run.definition.initialInput == input && run.instances.count == roles.count)
        }
        let snapshot = try await reopened.snapshot()
        #expect(snapshot.runs.count == 1 && snapshot.definitions == [saved])
        var execution = try AgentWorkflowExecution(validating: #require(snapshot.runs.first))
        for node in saved.nodes where execution.readyNodeIDs.contains(node.id) {
            try execute(node, in: &execution, exit: saved.loopExit?.source == node.id)
        }
        let firstCall = try #require(execution.run.invocations.first)
        #expect(firstCall.delivery.input.text.contains(input.text))
        #expect(execution.run.status == .completed && execution.run.round == 1)
        #expect(execution.run.invocations.last?.nodeID == saved.nodes.last?.id)
        #expect(!execution.run.invocations.contains { $0.nodeID == saved.loop?.finalNodeID })
    }

    private func execute(_ node: AgentWorkflowNode, in execution: inout AgentWorkflowExecution, result: String = "Verified.", exit: Bool = false) throws {
        let call = try execution.prepareInvocation(nodeID: node.id, now: now)
        let agent = try #require(call.instance)
        let turn = call.id.uuidString
        try execution.beginWriting(invocationID: call.id, instance: agent, now: now)
        try execution.didWrite(invocationID: call.id)
        try execution.accept(invocationID: call.id, instance: agent, nativeTurnID: turn, transcriptPath: "/mock/session.jsonl")
        if node.completion == .explicit {
            try execution.requestStepCompletion(invocationID: call.id, instance: agent, turnID: turn, now: now)
        }
        if exit {
            try execution.requestFinish(invocationID: call.id, instance: agent, reason: "Verified", now: now, exitsLoop: true)
        }
        try execution.succeed(.init(invocationID: call.id, nativeTurnID: turn, text: result, completedAt: now), instance: agent, now: now)
    }

    private func bound(_ scenario: AgentWorkflowScenario, commit: Bool = false, publish: Bool = false, directory: String = "/work") throws -> AgentWorkflowExecution {
        let agents = observations(directory: directory).map { $0.instance(hostID: hostID, id: UUID()) }
        var draft = try scenario.definition(hostID: hostID, commit: commit, publish: publish)
        for (role, agent) in zip(draft.agents, agents) {
            draft.bind(agent.target, to: role.id)
        }
        draft.initialInput = .init(text: "New task", attachmentIDs: [UUID()])
        return try .init(definition: draft, instances: agents, now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
    }

    @Test(arguments: [false, true])
    func onlyReviewRepeatsAndCommitIsOptional(_ commit: Bool) throws {
        var execution = try bound(.bugfix, commit: commit)
        let nodes = execution.run.definition.nodes
        for node in nodes.prefix(5) {
            try execute(node, in: &execution)
        }
        #expect(execution.run.round == 2 && execution.readyNodeIDs == [nodes[2].id])
        try execute(nodes[2], in: &execution, exit: true)
        #expect(execution.readyNodeIDs == [nodes[5].id] && nodes[5].name == (commit ? "Commit" : "Delivery"))
        try execute(nodes[5], in: &execution)
        #expect(execution.run.status == .completed)
    }

    @Test
    func roundLimitPausesAfterTwoHotfixReviews() throws {
        var execution = try bound(.hotfix)
        let nodes = execution.run.definition.nodes
        for node in nodes.prefix(5) + nodes[2...4] {
            try execute(node, in: &execution)
        }
        #expect(execution.run.round == 2 && execution.run.status == .paused)
        #expect(execution.run.invocations.filter { $0.nodeID == nodes[0].id }.count == 1)
    }

    @Test
    func approvalKeepsUpstreamTextWithoutForwardingImages() throws {
        let agent = observations()[0].instance(hostID: hostID, id: UUID())
        let screenshot = UUID(), initialImage = UUID()
        let brief = AgentWorkflowNode(name: "Brief", content: .init(text: "Evidence", attachmentIDs: [screenshot]), initialTask: .textAndAttachments)
        let proposal = AgentWorkflowNode(name: "Proposal", content: .init(text: "Review this change"))
        let action = AgentWorkflowNode(name: "Action", agentInstanceID: agent.id, input: .init(text: "Execute once"), initialTask: .omit)
        var definition = AgentWorkflowDefinition(
            name: "Protected", hostID: hostID, nodes: [brief, proposal, action],
            edges: [.init(source: brief.id, target: proposal.id), .init(source: proposal.id, target: action.id)],
            entryNodeID: brief.id, initialInput: .init(text: "Task", attachmentIDs: [initialImage])
        )
        try definition.insertApproval(before: action.id)
        var execution = try AgentWorkflowExecution(definition: definition, instances: [agent], now: now, authorizationExpiresAt: now.addingTimeInterval(600))
        _ = try execution.prepareInvocation(nodeID: brief.id, now: now)
        let content = try execution.prepareInvocation(nodeID: proposal.id, now: now)
        let upstream = try #require(content.result)
        #expect(upstream.attachmentIDs == [screenshot, initialImage])
        let review = try #require(definition.nodes.first { $0.kind == .approval })
        for node in try [review, #require(definition.nodes.last)] {
            let preview = AgentWorkflowPrompt.preview(definition: definition, node: node, round: 1)
            #expect(preview.text.contains("without attachments"))
        }
        let gate = try execution.prepareInvocation(nodeID: review.id, now: now)
        #expect(execution.run.pendingApproval?.id == gate.id)
        #expect(gate.delivery.sources.first?.resultID == upstream.id)
        #expect(gate.delivery.input.text.contains(upstream.text))
        #expect(gate.delivery.input.attachmentIDs.isEmpty)
        try execution.decideApproval(id: gate.id, approve: true, live: agent, now: now)
        let approved = try execution.prepareInvocation(nodeID: action.id, now: now)
        #expect(approved.delivery.input.text.contains(gate.delivery.input.text))
        #expect(approved.delivery.input.attachmentIDs.isEmpty)
    }

    @Test
    func onlyOneViewerCanDecideTheRestoredRequest() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AgentWorkflowStore(fileURL: file, hostID: hostID)
        let observations = observations()
        let agents = try await store.reconcile(observations)
        let action = AgentWorkflowNode(name: "Action", agentInstanceID: agents[0].id, input: .init(text: "Execute exactly once"), initialTask: .text)
        var definition = AgentWorkflowDefinition(name: "Protected", hostID: hostID, nodes: [action], edges: [], entryNodeID: action.id, initialInput: .init(text: "Task"))
        try definition.insertApproval(before: action.id)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        let paused = try await store.update(runID: run.id) { _ = try $0.prepareInvocation(nodeID: saved.entryNodeID, now: now) }
        let request = try #require(paused.pendingApproval)
        #expect(request.delivery.input.text.contains("Execute exactly once") && request.delivery.input.text.contains("Task"))
        let restored = AgentWorkflowStore(fileURL: file, hostID: hostID)
        let service = AgentWorkflowService(store: restored, scan: { _ in observations }, schedule: { _ in }, now: { now })
        let snapshot = try await restored.snapshot()
        let pending = try #require(snapshot.runs.first)
        #expect(pending.pendingApproval?.id == request.id)
        await #expect(throws: AgentWorkflowError.self) {
            try await service.resume(runID: run.id, expectedRevision: pending.revision, authorizationExpiresAt: now.addingTimeInterval(7_200))
        }
        let winners = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<2 {
                group.addTask {
                    let command = ManageAgentWorkflows(.decideApproval(runID: run.id, invocationID: request.id, expectedRevision: pending.revision, approve: true), expectedHostID: hostID)
                    return (try? await service.handle(command, operatorName: "Viewer \(index)")) != nil
                }
            }
            var count = 0
            for await won in group where won {
                count += 1
            }
            return count
        }
        #expect(winners == 1)
        let after = try await restored.snapshot()
        var execution = try AgentWorkflowExecution(validating: #require(after.runs.first))
        #expect(execution.run.invocations.first?.approval?.decidedBy?.hasPrefix("Viewer ") == true)
        let call = try execution.prepareInvocation(nodeID: action.id, now: now)
        #expect(call.delivery.input.text.contains(request.delivery.input.text))
        try execution.beginWriting(invocationID: call.id, instance: agents[0], now: now)
        try execution.writeUncertain(invocationID: call.id, reason: "Response lost")
        var reopened = try AgentWorkflowExecution(restoring: execution.run)
        #expect(throws: AgentWorkflowError.self) { try reopened.resume(instances: [agents[0]], now: now) }
        #expect(reopened.readyNodeIDs.isEmpty)
    }

    @Test
    func protectedActionCannotLoseItsGateWhenEditing() throws {
        var draft = try AgentWorkflowScenario.release.definition(hostID: hostID, publish: true)
        let gate = draft.nodes.remove(at: 3)
        draft.edges.removeAll { $0.source == gate.id || $0.target == gate.id }
        draft.edges.append(.init(source: draft.nodes[2].id, target: draft.nodes[3].id))
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(draft) }
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowScenario.investigation.definition(hostID: hostID, commit: true) }
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowScenario.feature.definition(hostID: hostID, publish: true) }
    }

    @Test
    func releaseDenialExpiryAndTargetMismatchDoNotPublish() throws {
        var execution = try bound(.release, publish: true)
        for node in execution.run.definition.nodes.prefix(3) {
            try execute(node, in: &execution)
        }
        let gate = execution.run.definition.nodes[3]
        let pending = try execution.prepareInvocation(nodeID: gate.id, now: now)
        let agent = try #require(pending.approval?.target)
        var moved = agent
        moved.workingDirectory = "/different"
        #expect(throws: AgentWorkflowError.self) { try execution.decideApproval(id: pending.id, approve: true, live: moved, now: now) }
        #expect(throws: AgentWorkflowError.self) { try execution.decideApproval(id: pending.id, approve: true, live: agent, now: now.addingTimeInterval(3_600)) }
        try execution.decideApproval(id: pending.id, approve: false, live: nil, now: now)
        #expect(execution.run.status == .ended && execution.readyNodeIDs.isEmpty)
        _ = try AgentWorkflowExecution(validating: execution.run)
        #expect(throws: AgentWorkflowError.self) { try execution.decideApproval(id: pending.id, approve: true, live: agent, now: now) }
    }

    enum CandidateChange: CaseIterable {
        case duringPreparation
        case artifactDuringConfiguration
        case headDuringConfiguration
        case unchanged
    }

    @Test(arguments: CandidateChange.allCases)
    func runnerNeverRepeatsPublicationAfterRestart(_ change: CandidateChange) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = directory.appendingPathComponent("ledger.json")
        let artifact = directory.appendingPathComponent("candidate.zip")
        let data = Data("candidate".utf8)
        try data.write(to: artifact)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let commit = String(repeating: "a", count: 40)
        let manifest = """
        {"target":"test","artifacts":[{"path":"candidate.zip","sha256":"\(hash)"}],"commit":"\(commit)","evidence":"checks","risk":"low","rollback":"revert"}
        """
        let store = AgentWorkflowStore(fileURL: ledger, hostID: hostID)
        let observations = observations(directory: directory.path)
        let agents = try await store.reconcile(observations)
        var definition = try AgentWorkflowScenario.release.definition(hostID: hostID, publish: true)
        for (role, agent) in zip(definition.agents, agents) {
            definition.bind(agent.target, to: role.id)
        }
        definition.nodes[4].modelSelection = .init(model: "publisher", effort: "high")
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(600), initialInput: .init(text: "Release"))
        let paused = try await store.update(runID: run.id) { execution in
            for node in saved.nodes.prefix(3) {
                try execute(node, in: &execution, result: manifest)
            }
            _ = try execution.prepareInvocation(nodeID: saved.nodes[3].id, now: now)
        }
        let request = try #require(paused.pendingApproval)
        let head = LockIsolated(commit)
        let configured = LockIsolated(false)
        let writes = LockIsolated(0)
        var transport = await AgentWorkflowTerminalTransport(
            store: store, gate: .init(), temporaryDirectory: directory.appendingPathComponent("input"), inspect: { $0 },
            configureModel: { _, _, input in
                try input.authorization.performConfiguration {
                    configured.setValue(true)
                    if change == .artifactDuringConfiguration {
                        try Data("changed".utf8).write(to: artifact)
                    } else if change == .headDuringConfiguration {
                        head.setValue(String(repeating: "b", count: 40))
                    }
                }
            }, submit: { _, _, _, launch, _ in
                try launch { writes.withValue { $0 += 1 } }
                throw AgentWorkflowError("Receipt lost")
            }, onFailure: { Issue.record("\($0)") }
        ).transport
        let prepare = transport.prepare
        transport.prepare = { call, live in
            try await prepare(call, live)
            if change == .duringPreparation {
                try Data("changed".utf8).write(to: artifact)
            }
        }
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(head.value.utf8), stderr: Data()) }
        } operation: {
            let runner = AgentWorkflowRunner(store: store, transport: transport, now: { now }, onFailure: { Issue.record("\($0)") })
            let service = AgentWorkflowService(store: store, scan: { _ in observations }, schedule: { await runner.schedule(runID: $0) }, now: { now })
            _ = try await service.decideApproval(runID: run.id, invocationID: request.id, expectedRevision: paused.revision, approve: true)
            await runner.schedule(runID: run.id)
            for _ in 0..<500 {
                if try await store.snapshot().runs.first?.status == .paused {
                    break
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            await runner.shutdown()
        }
        let restored = AgentWorkflowStore(fileURL: ledger, hostID: hostID)
        let state = try await restored.snapshot()
        let stopped = try #require(state.runs.first)
        #expect(stopped.status == .paused)
        #expect(configured.value == (change != .duringPreparation))
        #expect(stopped.invocations.last?.status == (change == .unchanged ? .uncertain : .failed))
        #expect(writes.value == (change == .unchanged ? 1 : 0))
        #expect((AgentWorkflowRunSummary(stopped).blockedApprovedAction == true) == (change != .unchanged))
        let service = AgentWorkflowService(store: restored, scan: { _ in observations }, schedule: { _ in Issue.record("Unexpected retry") }, now: { now })
        await #expect(throws: AgentWorkflowError.self) {
            try await service.resume(runID: run.id, expectedRevision: stopped.revision)
        }
    }

    @Test(arguments: [false, true])
    func publicationChecksTheOriginalEvidenceAgainAndDoesNotReplayFailures(_ succeeds: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("artifact")
        let data = Data("verified".utf8)
        try data.write(to: file)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let commit = String(repeating: "a", count: 40)
        let manifest = """
        {"target":"test channel","artifacts":[{"path":"artifact","sha256":"\(hash)"}],"commit":"\(commit)","evidence":"verified","risk":"test","rollback":"revert"}
        """
        var execution = try bound(.release, publish: true, directory: dir.path)
        let nodes = execution.run.definition.nodes
        for node in nodes.prefix(3) {
            try execute(node, in: &execution, result: manifest)
        }
        let request = try execution.prepareInvocation(nodeID: nodes[3].id, now: now)
        let agent = try #require(request.approval?.target)
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(commit.utf8), stderr: Data()) }
        } operation: {
            try await execution.run.verifyCandidate(for: request)
        }
        try execution.decideApproval(id: request.id, approve: true, live: agent, now: now)
        let action = try execution.prepareInvocation(nodeID: nodes[4].id, now: now)
        try Data("modified".utf8).write(to: file)
        await #expect(throws: AgentWorkflowError.self) { try await execution.run.verifyCandidate(for: request) }
        try data.write(to: file)
        await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(String(repeating: "b", count: 40).utf8), stderr: Data()) }
        } operation: {
            await #expect(throws: AgentWorkflowError.self) { try await execution.run.verifyCandidate(for: request) }
        }
        var observation = AgentWorkflowObservation(agent)
        observation.processID += 1
        let replacement = observation.instance(hostID: hostID, id: UUID())
        #expect(throws: AgentWorkflowError.self) { try execution.beginWriting(invocationID: action.id, instance: replacement, now: now) }
        try execution.beginWriting(invocationID: action.id, instance: agent, now: now)
        try execution.didWrite(invocationID: action.id)
        try execution.accept(invocationID: action.id, instance: agent, nativeTurnID: "publish")
        if succeeds {
            try execution.succeed(.init(invocationID: action.id, nativeTurnID: "publish", text: "Publication receipt.", completedAt: now), instance: agent, now: now)
            #expect(execution.readyNodeIDs == [nodes[5].id])
            try execute(nodes[5], in: &execution)
            #expect(execution.run.status == .completed)
            #expect(execution.run.invocations.last?.delivery.input.text.contains("Publication receipt.") == true)
            return
        }
        try execution.fail(invocationID: action.id, instance: agent, nativeTurnID: "publish", reason: "network timeout")
        #expect(execution.run.hasUnresolvedApprovedAction)
        #expect(AgentWorkflowAutoResume.candidate(in: execution.run) == nil)
        #expect(throws: AgentWorkflowError.self) { try execution.resume(instances: execution.run.instances, now: now) }
    }
}
