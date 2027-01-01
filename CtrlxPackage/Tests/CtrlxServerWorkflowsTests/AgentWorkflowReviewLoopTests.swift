@testable import CtrlxCore
import CryptoKit
import CtrlxNetworking
import CtrlxServerWorkflowsTestSupport
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

private actor ReviewLoopDeliveryProbe {
    var writes: [AgentWorkflowInvocation] = []
    func record(_ invocation: AgentWorkflowInvocation) {
        writes.append(invocation)
    }
}

struct AgentWorkflowReviewLoopTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func observations() -> [AgentWorkflowObservation] {
        ["Developer", "Reviewer"].enumerated().map { index, name in
            .init(
                pluginID: index == 0 ? "codex" : "claude-code",
                processID: Int32(index + 42),
                processRuntimeID: "runtime-\(index)",
                workspacePane: .init(serverID: "private-tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index)",
                conversationID: "conversation-\(index)",
                displayName: name,
                workingDirectory: "/private/workflow-sample",
                capabilities: .init(maximumInputBytes: 100_000, mediaTypes: ["image/png"]),
                readiness: .ready
            )
        }
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<500 {
            if try await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AgentWorkflowError("Timed out waiting for the review-loop sample.")
    }

    @Test
    func imageTaskReviewJudgmentRepairAndReviewAgainCompleteWithTwoAgents() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-review-loop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), imageID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID)
        let agents = try await store.reconcile(observations())
        let image = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl6iYQAAAAASUVORK5CYII="))
        _ = try await store.uploadAttachment(.begin(id: imageID, name: "task.png", mediaType: "image/png", size: image.count))
        _ = try await store.uploadAttachment(.append(id: imageID, offset: 0, data: image))
        _ = try await store.uploadAttachment(.finish(id: imageID, sha256: SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()))
        var definition = AgentWorkflowDefinition(name: "Requested sample", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID(), initialInput: .init(text: "USER_IMAGE_TASK: implement this image", attachmentIDs: [imageID]))
        TestReviewLoopFixture.apply(to: &definition, developerID: agents[0].id, reviewerID: agents[1].id)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        #expect(run.instances.count == 2)
        #expect(try await store.snapshot().schemaVersion == AgentWorkflowArchive.currentSchemaVersion)
        let probe = ReviewLoopDeliveryProbe()
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { invocation, _ in
            let snapshot = try await store.snapshot().runs[0]
            #expect(snapshot.invocations.first { $0.id == invocation.id }?.status == .writing)
            await probe.record(invocation)
        }), now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        do {
            await runner.schedule(runID: run.id)
            let steps = saved.nodes
            let order = [steps[0], steps[1], steps[2], steps[3], steps[4], steps[2], steps[5]]
            let answers = ["PREPARE_DONE", "DEVELOPMENT_DONE", "P2 REVIEW_FINDING: missing validation", "Accepted: REVIEW_FINDING. Rejected: none.", "REPAIR_DONE", "No P2 or higher-priority findings.", "COMMIT_DONE"]
            for (index, step) in order.enumerated() {
                try await waitUntil { await probe.writes.count > index }
                let invocation = await probe.writes[index]
                let agent = try #require(run.instances.first { $0.id == invocation.delivery.toAgentID })
                #expect(invocation.nodeID == step.id && invocation.delivery.toAgentID == step.agentInstanceID)
                #expect(invocation.round == (index >= 5 ? 2 : 1))
                let input = invocation.delivery.input
                #expect(input.attachmentIDs == (index == 1 ? [imageID] : []))
                if index == 1 {
                    #expect(input.text.contains("USER_IMAGE_TASK"))
                    #expect(input.text.contains("PREPARE_DONE") && input.text.contains("Answer from Prepare (round 1)"))
                } else {
                    #expect(!input.text.contains("USER_IMAGE_TASK"))
                }
                if index == 0 {
                    #expect(input.text.contains("merge main") && !input.text.contains("Answer from"))
                } else if index == 2 || index == 5 {
                    #expect(input.text.contains("Review the current implementation"))
                    let source = index == 2 ? "Initial development (round 1)" : "Repair (round 1)"
                    #expect(input.text.contains("Answer from \(source)"))
                    #expect(input.text.contains(index == 2 ? "DEVELOPMENT_DONE" : "REPAIR_DONE"))
                    #expect(!input.text.contains("Content from"))
                } else if index == 3 {
                    #expect(input.text.contains("P2 REVIEW_FINDING") && input.text.contains("Do not fix them yet"))
                } else if index == 4 {
                    #expect(input.text.contains("Fix the Accepted findings"))
                    #expect(!input.text.contains("Accepted: REVIEW_FINDING"))
                    #expect(await probe.writes[3].delivery.toAgentID == agent.id)
                } else if index == 6 {
                    #expect(input.text.contains("Answer from Review (round 2)") && input.text.contains(answers[5]))
                }
                let turn = "native-\(invocation.id)"
                try await runner.accepted(runID: run.id, invocationID: invocation.id, instance: agent, nativeTurnID: turn, transcriptPath: "/fixture/native.jsonl")
                if step.completion == .explicit {
                    try await store.update(runID: run.id) { try $0.requestStepCompletion(invocationID: invocation.id, instance: agent, turnID: turn, now: now) }
                }
                if index == 1 {
                    let files = try await store.invocationAttachments(invocation, instance: agent, status: .running, now: now)
                    #expect(try Data(contentsOf: #require(files.first?.url)) == image)
                }
                if index == 5 {
                    try await store.update(runID: run.id) {
                        try $0.requestFinish(invocationID: invocation.id, instance: agent, reason: "No P2 or higher-priority findings", now: now, exitsLoop: true)
                    }
                }
                try await runner.succeeded(runID: run.id, result: .init(invocationID: invocation.id, nativeTurnID: turn, text: answers[index], completedAt: now), instance: agent)
            }
            try await waitUntil { try await store.snapshot().runs[0].status == .completed }
            await runner.shutdown()
            let complete = try await store.snapshot().runs[0]
            #expect(await probe.writes.count == 7)
            #expect(complete.invocations.count == 7)
            #expect(complete.hasExitedLoop && complete.finishRequest == nil)
            #expect(complete.invocations.filter { $0.nodeID == steps[0].id }.count == 1)
            #expect(complete.invocations.filter { $0.nodeID == steps[1].id }.count == 1)
            #expect(complete.instances == run.instances)
            _ = try AgentWorkflowExecution(validating: complete)
            let state = AgentWorkflowRunState(complete, currentInstances: run.instances)
            #expect(state.nodes[0].isSkipped && state.nodes[0].invocation == nil)
            #expect(state.nodes[1].isSkipped && state.nodes[1].invocation == nil)
            #expect(state.nodes[5].invocation?.status == .succeeded)
            if let output = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_STEP_EVIDENCE"] {
                let destination = URL(fileURLWithPath: output)
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(complete).write(to: destination.appendingPathComponent("sample-run.json"))
                try encoder.encode(await probe.writes).write(to: destination.appendingPathComponent("sample-deliveries.json"))
            }
        } catch {
            await runner.shutdown()
            throw error
        }
    }

    @Test
    func passingFirstReviewRunsCommitWithoutDispatchingJudgmentOrRepair() throws {
        let hostID = UUID()
        let agents = observations().map { $0.instance(hostID: hostID, id: UUID()) }
        var definition = AgentWorkflowDefinition(name: "Already correct", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID())
        TestReviewLoopFixture.apply(to: &definition, developerID: agents[0].id, reviewerID: agents[1].id)
        var execution = try AgentWorkflowExecution(definition: definition, instances: agents, now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        for node in [definition.nodes[0], definition.nodes[1], definition.nodes[2], definition.nodes[5]] {
            #expect(execution.readyNodeIDs == [node.id])
            let task = try execution.prepareInvocation(nodeID: node.id, now: now)
            let agent = try #require(agents.first { $0.id == node.agentInstanceID })
            try execution.beginWriting(invocationID: task.id, instance: agent, now: now)
            try execution.didWrite(invocationID: task.id)
            try execution.accept(invocationID: task.id, instance: agent, nativeTurnID: task.id.uuidString, transcriptPath: "/fixture/native.jsonl")
            if node.completion == .explicit {
                try execution.requestStepCompletion(invocationID: task.id, instance: agent, turnID: task.id.uuidString, now: now)
            }
            if node.id != definition.nodes[1].id {
                #expect(throws: AgentWorkflowError.self) { try execution.requestFinish(invocationID: task.id, instance: agent, reason: "Cannot skip the remaining steps", now: now) }
            }
            if node.id == definition.nodes[2].id {
                try execution.requestFinish(invocationID: task.id, instance: agent, reason: "No P2 or higher-priority findings", now: now, exitsLoop: true)
            }
            try execution.succeed(.init(invocationID: task.id, nativeTurnID: task.id.uuidString, text: node.name, completedAt: now), instance: agent, now: now)
        }
        #expect(execution.run.status == .completed && execution.run.round == 1)
        #expect(execution.run.invocations.count == 4 && execution.readyNodeIDs.isEmpty)
        #expect(Set(execution.run.invocations.map(\.nodeID)).isDisjoint(with: Set(definition.nodes[3...4].map(\.id))))
        #expect(execution.run.hasExitedLoop && execution.run.finishRequest == nil)
    }

    @Test
    func initialDevelopmentCanFinishAfterPreparationWithoutStartingReview() throws {
        let hostID = UUID()
        let agents = observations().map { $0.instance(hostID: hostID, id: UUID()) }
        var definition = AgentWorkflowDefinition(name: "No review needed", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID())
        TestReviewLoopFixture.apply(to: &definition, developerID: agents[0].id, reviewerID: agents[1].id)
        var execution = try AgentWorkflowExecution(definition: definition, instances: agents, now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        let agent = agents[0]
        for node in definition.nodes.prefix(2) {
            let task = try execution.prepareInvocation(nodeID: node.id, now: now)
            try execution.beginWriting(invocationID: task.id, instance: agent, now: now)
            try execution.didWrite(invocationID: task.id)
            try execution.accept(invocationID: task.id, instance: agent, nativeTurnID: task.id.uuidString, transcriptPath: "/fixture/native.jsonl")
            if node.id == definition.nodes[1].id {
                try execution.requestFinish(invocationID: task.id, instance: agent, reason: "The task was already resolved", now: now)
            } else {
                try execution.requestStepCompletion(invocationID: task.id, instance: agent, turnID: task.id.uuidString, now: now)
            }
            try execution.succeed(.init(invocationID: task.id, nativeTurnID: task.id.uuidString, text: node.name, completedAt: now), instance: agent, now: now)
        }
        #expect(execution.run.status == .completed && execution.run.invocations.count == 2)
        #expect(execution.readyNodeIDs.isEmpty)
    }

    @Test
    func savedStepRunResumesTheSamePendingReviewWithoutReplayingInitialDevelopment() throws {
        let hostID = UUID()
        let agents = observations().map { $0.instance(hostID: hostID, id: UUID()) }
        var definition = AgentWorkflowDefinition(name: "Restore", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID())
        TestReviewLoopFixture.apply(to: &definition, developerID: agents[0].id, reviewerID: agents[1].id)
        var execution = try AgentWorkflowExecution(definition: definition, instances: agents, now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        for node in definition.nodes.prefix(5) {
            let task = try execution.prepareInvocation(nodeID: node.id, now: now)
            if node.kind == .content {
                continue
            }
            let agent = try #require(agents.first { $0.id == node.agentInstanceID })
            try execution.beginWriting(invocationID: task.id, instance: agent, now: now)
            try execution.didWrite(invocationID: task.id)
            try execution.accept(invocationID: task.id, instance: agent, nativeTurnID: task.id.uuidString, transcriptPath: "/fixture/native.jsonl")
            if node.completion == .explicit {
                try execution.requestStepCompletion(invocationID: task.id, instance: agent, turnID: task.id.uuidString, now: now)
            }
            try execution.succeed(.init(invocationID: task.id, nativeTurnID: task.id.uuidString, text: node.name, completedAt: now), instance: agent, now: now)
        }
        #expect(execution.run.round == 2 && execution.readyNodeIDs == [definition.nodes[2].id])
        let review = try execution.prepareInvocation(nodeID: definition.nodes[2].id, now: now)
        var restored = try AgentWorkflowExecution(restoring: execution.run)
        #expect(restored.run.status == .paused)
        try restored.resume(instances: agents, now: now)
        #expect(try restored.prepareInvocation(nodeID: review.nodeID, now: now).id == review.id)
        #expect(Set(restored.readyNodeIDs).isDisjoint(with: definition.nodes.prefix(2).map(\.id)))
        #expect(restored.run.invocations.count == 6)
    }

    @Test
    func builtInFeatureCustomMaxRoundsExhaustsPausesResumesAndExitsLoopCleanly() throws {
        let hostID = UUID()
        let agents = observations().map { $0.instance(hostID: hostID, id: UUID()) }
        let feature = AgentWorkflowScenario.feature
        let bindings: [UUID: AgentWorkflowTarget] = [
            feature.leadRoleID: agents[0].target,
            feature.reviewerRoleID: agents[1].target,
        ]
        func completeStep(_ node: AgentWorkflowNode, in execution: inout AgentWorkflowExecution, exitLoop: Bool = false) throws {
            let task = try execution.prepareInvocation(nodeID: node.id, now: now)
            let agent = try #require(agents.first { $0.target == bindings[node.agentInstanceID ?? UUID()] })
            try execution.beginWriting(invocationID: task.id, instance: agent, now: now)
            try execution.didWrite(invocationID: task.id)
            try execution.accept(invocationID: task.id, instance: agent, nativeTurnID: task.id.uuidString, transcriptPath: "/fixture/native.jsonl")
            if node.completion == .explicit {
                try execution.requestStepCompletion(invocationID: task.id, instance: agent, turnID: task.id.uuidString, now: now)
            }
            if exitLoop {
                try execution.requestFinish(invocationID: task.id, instance: agent, reason: "Approved", now: now, exitsLoop: true)
            }
            try execution.succeed(.init(invocationID: task.id, nativeTurnID: task.id.uuidString, text: "Result for \(node.name)", completedAt: now), instance: agent, now: now)
        }

        // Case 1: Feature with maximumRounds == 1 exhausts after round 1 Repair and pauses; Continue(roundLimit: 2) enters round 2.
        var oneRoundDef = try feature.builtInDefinition(hostID: hostID, options: .init(maximumRounds: 1))
        oneRoundDef = try oneRoundDef.applyingRoleOverrides(bindings: bindings, launchSpecs: nil, allowsCrossHost: true)
        var exec1 = try AgentWorkflowExecution(definition: oneRoundDef, instances: agents, now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        #expect(exec1.run.roundLimit == 1)
        for slug in ["define-acceptance", "review-design", "implement-and-verify", "review", "judge-findings", "repair"] {
            let node = try #require(oneRoundDef.nodes.first { $0.id == feature.nodeID(slug: slug) })
            try completeStep(node, in: &exec1)
        }
        #expect(exec1.run.status == .paused)
        #expect(exec1.run.round == 1 && exec1.run.roundLimit == 1)
        try exec1.resume(instances: agents, roundLimit: 2, now: now)
        #expect(exec1.run.status == .running && exec1.run.round == 2 && exec1.run.roundLimit == 2)
        #expect(exec1.readyNodeIDs == [feature.nodeID(slug: "review")])

        // Case 2: Feature with maximumRounds == 5 still completes normally on round 1 exit-loop.
        var fiveRoundDef = try feature.builtInDefinition(hostID: hostID, options: .init(maximumRounds: 5))
        fiveRoundDef = try fiveRoundDef.applyingRoleOverrides(bindings: bindings, launchSpecs: nil, allowsCrossHost: true)
        var exec5 = try AgentWorkflowExecution(definition: fiveRoundDef, instances: agents, now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        #expect(exec5.run.roundLimit == 5)
        for slug in ["define-acceptance", "review-design", "implement-and-verify"] {
            let node = try #require(fiveRoundDef.nodes.first { $0.id == feature.nodeID(slug: slug) })
            try completeStep(node, in: &exec5)
        }
        let reviewNode = try #require(fiveRoundDef.nodes.first { $0.id == feature.nodeID(slug: "review") })
        try completeStep(reviewNode, in: &exec5, exitLoop: true)
        let deliveryNode = try #require(fiveRoundDef.nodes.first { $0.id == feature.nodeID(slug: "delivery") })
        try completeStep(deliveryNode, in: &exec5)
        #expect(exec5.run.status == .completed && exec5.run.round == 1 && exec5.run.roundLimit == 5)

        // Case 3: Release with publish: true, requiresArtifacts: false, maximumRounds: 2 reaches Approve publication cleanly.
        let release = AgentWorkflowScenario.release
        let releaseBindings: [UUID: AgentWorkflowTarget] = [
            release.leadRoleID: agents[0].target,
            release.reviewerRoleID: agents[1].target,
        ]
        var relDef = try release.builtInDefinition(hostID: hostID, options: .init(publish: true, requiresArtifacts: false, maximumRounds: 2))
        relDef = try relDef.applyingRoleOverrides(bindings: releaseBindings, launchSpecs: nil, allowsCrossHost: true)
        var relExec = try AgentWorkflowExecution(definition: relDef, instances: agents, now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        #expect(relExec.run.roundLimit == 2)
        for (slug, exitLoop) in [("confirm-scope", false), ("prepare-candidate", false), ("verify-candidate", true)] {
            let node = try #require(relDef.nodes.first { $0.id == release.nodeID(slug: slug) })
            let task = try relExec.prepareInvocation(nodeID: node.id, now: now)
            let agent = try #require(agents.first { $0.target == releaseBindings[node.agentInstanceID ?? UUID()] })
            try relExec.beginWriting(invocationID: task.id, instance: agent, now: now)
            try relExec.didWrite(invocationID: task.id)
            try relExec.accept(invocationID: task.id, instance: agent, nativeTurnID: task.id.uuidString, transcriptPath: "/fixture/native.jsonl")
            if node.completion == .explicit {
                try relExec.requestStepCompletion(invocationID: task.id, instance: agent, turnID: task.id.uuidString, now: now)
            }
            if exitLoop {
                try relExec.requestFinish(invocationID: task.id, instance: agent, reason: "Verified candidate", now: now, exitsLoop: true)
            }
            try relExec.succeed(.init(invocationID: task.id, nativeTurnID: task.id.uuidString, text: "Verified", completedAt: now), instance: agent, now: now)
        }
        let approveNodeID = release.nodeID(slug: "approve-publication")
        let approvalTask = try relExec.prepareInvocation(nodeID: approveNodeID, now: now)
        #expect(approvalTask.approval != nil && approvalTask.approval?.approved == nil)
        #expect(relExec.run.status == .paused && relExec.run.roundLimit == 2)
    }
}
