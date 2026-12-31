@testable import CtrlxCore
import ConcurrencyExtras
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentWorkflowInterruptionTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func fixture(explicit: Bool) throws -> (AgentWorkflowExecution, AgentWorkflowInstance, AgentWorkflowInvocation) {
        let hostID = UUID()
        let agents = (0..<2).map { index in
            AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: Int32(42 + index), processRuntimeID: "runtime-\(index)", workspacePane: .init(serverID: "test", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%\(index)", conversationID: "session-\(index)", displayName: "Agent \(index)", workingDirectory: "/test", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
        }
        let nodes = agents.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id, completion: explicit ? .explicit : .replyEnded) }
        let definition = AgentWorkflowDefinition(name: "Interrupted workflow", hostID: hostID, nodes: nodes, edges: [.init(source: nodes[0].id, target: nodes[1].id)], entryNodeID: nodes[0].id)
        var execution = try AgentWorkflowExecution(definition: definition, instances: agents, now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        let call = try execution.prepareInvocation(nodeID: nodes[0].id, now: now)
        try execution.beginWriting(invocationID: call.id, instance: agents[0], now: now)
        try execution.didWrite(invocationID: call.id)
        try execution.accept(invocationID: call.id, instance: agents[0], nativeTurnID: "A", transcriptPath: "/fixture.jsonl")
        return (execution, agents[0], call)
    }

    @Test(arguments: [false, true], [false, true])
    func interruptedStepContinuesWithoutRedeliveringTheTask(explicit: Bool, alreadyWorking: Bool) throws {
        var (execution, agent, original) = try fixture(explicit: explicit)
        try execution.interrupt(invocationID: original.id, instance: agent, nativeTurnID: "A", reason: "Interrupted")
        #expect(execution.run.status == .paused)
        #expect(execution.run.invocations[0].status == .running)
        #expect(execution.readyNodeIDs.isEmpty)
        let pane = AgentWorkflowPaneStatus(run: execution.run, hostID: agent.hostID, paneID: agent.workspacePane.paneID)
        #expect(pane.canContinueInterruptedStep == true)
        #expect(AgentWorkflowPaneStatus(run: execution.run, hostID: agent.hostID, paneID: UUID()).canContinueInterruptedStep == nil)
        if alreadyWorking {
            try execution.observeStepTurn(invocationID: original.id, instance: agent, turn: .init(id: "B", transcriptPath: "/fixture.jsonl", prompt: "Continue"))
            #expect(execution.run.status == .paused)
        }
        try execution.resume(instances: execution.run.instances, now: now)
        #expect(execution.run.invocations.count == 1 && execution.run.invocations[0].id == original.id)
        #expect(execution.readyNodeIDs.isEmpty)
        if !alreadyWorking {
            try execution.beginContinuation(execution.run.invocations[0], instance: agent, now: now)
            #expect(throws: AgentWorkflowError.self) { try execution.beginContinuation(execution.run.invocations[0], instance: agent, now: now) }
            try execution.observeStepTurn(invocationID: original.id, instance: agent, turn: .init(id: "B", transcriptPath: "/fixture.jsonl", prompt: "Continue"))
        }
        try execution.interrupt(invocationID: original.id, instance: agent, nativeTurnID: "A", reason: "Late interruption")
        #expect(execution.run.status == .running)
        if explicit {
            try execution.requestStepCompletion(invocationID: original.id, instance: agent, turnID: "B", now: now)
        }
        try execution.succeed(.init(invocationID: original.id, nativeTurnID: "B", text: "Done", completedAt: now), instance: agent, now: now)
        #expect(execution.readyNodeIDs == [execution.run.definition.nodes[1].id])
        _ = try AgentWorkflowExecution(validating: execution.run)
    }

    @Test
    func aSecondInterruptionWithAReusedIDCanBeContinuedAgain() throws {
        var (execution, agent, original) = try fixture(explicit: false)
        try execution.interrupt(invocationID: original.id, instance: agent, nativeTurnID: "A", reason: "Interrupted")
        try execution.resume(instances: execution.run.instances, now: now)
        try execution.beginContinuation(execution.run.invocations[0], instance: agent, now: now)
        try execution.observeStepTurn(invocationID: original.id, instance: agent, turn: .init(id: "A", transcriptPath: "/fixture.jsonl", prompt: "Continue"), confirmsContinuation: true)
        try execution.interrupt(invocationID: original.id, instance: agent, nativeTurnID: "A", reason: "Interrupted again")
        #expect(execution.run.status == .paused)
        let revision = execution.run.revision
        try execution.interrupt(invocationID: original.id, instance: agent, nativeTurnID: "A", reason: "Duplicate")
        #expect(execution.run.revision == revision)
        try execution.resume(instances: execution.run.instances, now: now)
        try execution.beginContinuation(execution.run.invocations[0], instance: agent, now: now)
        #expect(execution.run.invocations.count == 1)
    }

    @Test(arguments: [false, true])
    func interruptionRevokesTheAbortedTurnsCompletionDecision(exitsLoop: Bool) throws {
        var (execution, agent, call) = try fixture(explicit: true)
        var configured = execution.run
        if exitsLoop {
            configured.definition.loop = .init(finalNodeID: call.nodeID, exitNodeID: configured.definition.nodes[1].id)
        } else {
            configured.definition.nodes[0].allowsFinish = true
        }
        execution = try AgentWorkflowExecution(validating: configured)
        try execution.requestFinish(invocationID: call.id, instance: agent, reason: "Approved", now: now, exitsLoop: exitsLoop)
        try execution.interrupt(invocationID: call.id, instance: agent, nativeTurnID: "A", reason: "Interrupted")
        #expect(execution.run.finishRequest == nil && execution.run.loopExitRequest == nil)
        #expect(execution.run.invocations[0].stepTurn?.completionRequested == false)
        _ = try AgentWorkflowExecution(validating: execution.run)
    }

    @Test
    func ordinaryFailureAndOperatorPauseDoNotBecomeInterruptedSteps() throws {
        var (execution, agent, call) = try fixture(explicit: true)
        execution.pause(reason: "Operator pause", operatorInitiated: true)
        #expect(AgentWorkflowPaneStatus(run: execution.run, hostID: agent.hostID).canContinueInterruptedStep == nil)
        try execution.fail(invocationID: call.id, instance: agent, nativeTurnID: "A", reason: "Authentication failed")
        #expect(execution.run.invocations[0].status == .failed)
        #expect(execution.run.invocations[0].interruptedTurnID == nil)
    }

    @Test(arguments: ["idle", "manual", "manual-busy", "draft", "unverified-busy", "changed-process"])
    func serviceContinueValidatesTheAgentAndAvoidsDuplicateInput(mode: String) async throws {
        let alreadyWorking = mode.hasPrefix("manual")
        var (execution, agent, call) = try fixture(explicit: false)
        try execution.interrupt(invocationID: call.id, instance: agent, nativeTurnID: "A", reason: "Interrupted")
        if alreadyWorking {
            try execution.observeStepTurn(invocationID: call.id, instance: agent, turn: .init(id: "B", transcriptPath: "/fixture.jsonl", prompt: "Continue"))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-interruption-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var archive = AgentWorkflowArchive(hostID: agent.hostID)
        archive.instances = execution.run.instances
        archive.definitions = [execution.run.definition]
        archive.runs = [execution.run]
        let file = root.appendingPathComponent("ledger.json")
        try JSONEncoder().encode(archive).write(to: file)
        let store = AgentWorkflowStore(fileURL: file, hostID: agent.hostID)
        let observations = archive.instances.map { instance in
            var observation = AgentWorkflowObservation(instance)
            if instance.id == agent.id {
                if mode == "draft" {
                    observation.readiness = .draft
                }
                if mode.hasSuffix("busy") {
                    observation.readiness = .busy
                }
                if mode == "changed-process" {
                    observation.processRuntimeID = "replacement"
                }
            }
            return observation
        }
        let reminders = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(store: store, scan: { _ in observations }, schedule: { _ in }, resumeStep: { call, agent in
            let permit = try #require(await store.authorizeContinuation(call, instance: agent))
            try permit.perform { reminders.withValue { $0.append(call.id) } }
            try await store.finishContinuation(call, authorization: permit, written: true)
        }, now: { now })
        let before = try await store.snapshot().runs[0]
        if ["draft", "unverified-busy", "changed-process"].contains(mode) {
            await #expect(throws: AgentWorkflowError.self) { try await service.resume(runID: before.id, expectedRevision: before.revision) }
            #expect(try await store.snapshot().runs[0].status == .paused)
            #expect(reminders.value.isEmpty)
            return
        }
        let resumed = try await service.resume(runID: before.id, expectedRevision: before.revision)
        #expect(resumed.status == .running)
        #expect(resumed.invocations.count == 1 && resumed.invocations[0].id == call.id)
        #expect(reminders.value == (alreadyWorking ? [] : [call.id]))
        await #expect(throws: AgentWorkflowError.self) { try await service.resume(runID: resumed.id, expectedRevision: resumed.revision) }
        #expect(reminders.value.count == (alreadyWorking ? 0 : 1))
    }
}
