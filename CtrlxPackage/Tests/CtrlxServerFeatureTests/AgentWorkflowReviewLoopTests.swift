import CryptoKit
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

/// Test-only 6-step review-loop fixture kept after removing `AgentWorkflowReviewTemplate`
/// from production code so loop execution, restoration, and native review-loop tests keep
/// verifying the same graph invariants.
enum TestReviewLoopFixture {
    static func apply(to definition: inout AgentWorkflowDefinition, developerID: UUID, reviewerID: UUID) {
        let prepare = AgentWorkflowNode(name: "Prepare", agentInstanceID: developerID, input: .init(text: """
        If you are in the primary working tree, merge the commits from each other worktree's branch into the current branch separately.
        If you are in a linked worktree, merge main into your current branch.
        Preserve uncommitted changes and report the result.
        """), initialTask: .omit, completion: .explicit)
        let develop = AgentWorkflowNode(name: "Initial development", agentInstanceID: developerID, allowsFinish: true, initialTask: .textAndAttachments, completion: .explicit)
        let review = AgentWorkflowNode(
            name: "Review", agentInstanceID: reviewerID,
            input: .init(text: """
            Review the current implementation and tests for this workflow's changes only. Stay read-only and never modify or write files; reuse unchanged build/test evidence and run only read-only targeted checks (if static evidence is inconclusive and reproduction requires writing files, provide concrete reproduction steps for Repair). Check reachable edge/concurrency/state/failure bugs and sibling or bypass paths for shared logic or rules (skip unreachable hypotheticals), verify the current work isn't already right, and report actionable numbered P1–P3 findings with location, trigger and evidence.

            On follow-up rounds, keep original IDs, focus on open findings and regressions from the latest repair, never re-block on a Rejected finding without new evidence, and honor user rulings. When no P2 or higher-priority findings remain, approve the loop exit using the provided command to continue to Commit. Otherwise provide the findings for the Developer to judge.
            """), allowsFinish: true, initialTask: .omit
        )
        let judge = AgentWorkflowNode(
            name: "Judge findings", agentInstanceID: developerID,
            input: .init(text: """
            Read only; skip builds and broad test runs unless evidence conflicts. Check the Reviewer's findings against actual evidence and contracts, assessing each issue and proposed fix separately. Keep original IDs and list Accepted, Rejected and Needs context findings with brief reasons, sibling paths to close together, focused verification (rejecting unnecessary broad reruns) and a preserved path for shared changes.
            Only judge the findings in this turn. Do not fix them yet. If the same finding stays Rejected or Needs context for 2 consecutive rounds, or needs a user decision, do not complete—summarize both sides and ask the user to rule; otherwise complete and hand off.
            """), initialTask: .omit, completion: .explicit
        )
        let repair = AgentWorkflowNode(name: "Repair", agentInstanceID: developerID, input: .init(text: """
        Fix the Accepted findings from your preceding judgment using minimal root-cause changes; combine shared causes and close sibling paths in one pass. Iterate with focused checks, then run one consolidated affected regression plus a preserved path for shared changes, and report back by ID with fixes, checks and concise reasons for any Rejected, Needs context or user-ruled items (without edits if none were accepted).
        """), initialTask: .omit, completion: .explicit)
        let commit = AgentWorkflowNode(name: "Commit", agentInstanceID: developerID, input: .init(text: "Commit the reviewed changes using a Conventional Commit. Report the commit and verification results."), initialTask: .omit)
        definition.participants = [
            .init(agentInstanceID: developerID, name: "Developer"),
            .init(agentInstanceID: reviewerID, name: "Reviewer"),
        ]
        definition.nodes = [prepare, develop, review, judge, repair, commit]
        definition.edges = [
            .init(source: prepare.id, target: develop.id),
            .init(source: develop.id, target: review.id),
            .init(source: review.id, target: judge.id),
            .init(source: judge.id, target: repair.id, includesResult: false),
            .init(source: review.id, target: commit.id),
        ]
        definition.entryNodeID = prepare.id
        definition.loop = .init(finalNodeID: repair.id, maximumRounds: 100, entryNodeID: review.id, includesResult: true, exitNodeID: commit.id)
    }
}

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
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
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
}
