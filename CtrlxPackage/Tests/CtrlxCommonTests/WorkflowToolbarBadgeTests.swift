import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

struct WorkflowToolbarBadgeTests {
    @Test(arguments: [false, true], [false, true])
    func eitherLocalViewingOrHostAcknowledgementClearsCompletion(local: Bool, remote: Bool) {
        let node = AgentWorkflowNode(name: "Review", content: .init(text: "Task"))
        let definition = AgentWorkflowDefinition(name: "Fixture", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id)
        var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: .distantFuture)
        run.status = .completed
        var state = AgentWorkflowRunState(run, currentInstances: [])
        state.notification = .init(run: run, hostID: definition.hostID, kind: .completed)
        if remote {
            state.notification?.viewedAt = Date()
        }
        #expect(WorkflowToolbarBadge(run: state, viewedCompletion: local) == (local || remote ? nil : .completed))
    }

    @Test
    func readingAttentionClearsItsBadgeWithoutHidingThePausedState() {
        let node = AgentWorkflowNode(name: "Review", content: .init(text: "Task"))
        let definition = AgentWorkflowDefinition(name: "Fixture", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id)
        var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: .distantFuture)
        run.status = .paused
        var state = AgentWorkflowRunState(run, currentInstances: [])
        #expect(WorkflowToolbarBadge(run: state, viewedCompletion: true) == .paused)
        state.notification = .init(run: run, hostID: definition.hostID, kind: .attention)
        #expect(WorkflowToolbarBadge(run: state, viewedCompletion: true) == .attention)
        state.notification?.viewedAt = Date()
        #expect(WorkflowToolbarBadge(run: state, viewedCompletion: true) == .paused)
    }

    @Test
    func awaitingStepCompletionShowsAttentionBadgeWhileRunning() {
        let hostID = UUID()
        let instance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 42, processRuntimeID: "rt",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "c1", displayName: "Dev", workingDirectory: "/work",
            capabilities: nil, readiness: .ready
        )
        let node = AgentWorkflowNode(name: "Reproduce", agentInstanceID: instance.id, completion: .explicit)
        let definition = AgentWorkflowDefinition(name: "Bugfix", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
        var run = AgentWorkflowRun(definition: definition, instances: [instance], createdAt: Date(), authorizationExpiresAt: .distantFuture)
        let callID = UUID()
        var call = AgentWorkflowInvocation(id: callID, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: instance.id, sources: [], input: .init()), createdAt: Date())
        call.instance = instance
        call.status = .running
        call.nativeTurnID = "t1"
        var turn = AgentWorkflowStepTurn(id: "t1", transcriptPath: "/mock", prompt: "Reproduce")
        turn.stopped = true
        call.stepTurn = turn
        run.invocations = [call]
        let state = AgentWorkflowRunState(run, currentInstances: [instance])
        #expect(state.summary.awaitingStepCompletion == true)
        #expect(state.progressTitle == "Waiting for reply")
        #expect(WorkflowToolbarBadge(run: state, viewedCompletion: false) == .attention)
    }

    @Test
    func approvalNotificationShowsNeedsApprovalWhileRunningAndClearsBackToRunning() {
        let hostID = UUID()
        let node = AgentWorkflowNode(name: "Repair", content: .init(text: "Fix"))
        let definition = AgentWorkflowDefinition(name: "Bugfix", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
        let run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: .distantFuture)
        var state = AgentWorkflowRunState(run, currentInstances: [])
        #expect(state.progressTitle == "Running")
        #expect(WorkflowToolbarBadge(run: state, viewedCompletion: false) == .running)
        var approval = AgentWorkflowNotification(run: run, hostID: hostID, kind: .attention)
        approval.nodeName = "Repair"
        approval.approvalRequestID = "req-1"
        approval.attentionDetail = "Run command: ./scripts/unit-tests.sh"
        state.notification = approval
        #expect(state.hasPendingApprovalNotification)
        #expect(state.progressTitle == "Needs approval")
        #expect(state.pendingApprovalSummary == "Repair: approval required. Run command: ./scripts/unit-tests.sh")
        #expect(WorkflowToolbarBadge(run: state, viewedCompletion: false) == .attention)
        state.notification = nil
        #expect(!state.hasPendingApprovalNotification)
        #expect(state.progressTitle == "Running")
        #expect(WorkflowToolbarBadge(run: state, viewedCompletion: false) == .running)
    }

    @Test("Toolbar badge still hides ended runs and preserves icon mapping")
    func endedRunHidesToolbarBadge() {
        let node = AgentWorkflowNode(name: "Review", content: .init(text: "Task"))
        let definition = AgentWorkflowDefinition(name: "Fixture", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id)
        var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: .distantFuture)
        run.status = .ended
        let state = AgentWorkflowRunState(run, currentInstances: [])
        #expect(WorkflowToolbarBadge(run: state, viewedCompletion: false) == nil)
        #expect(WorkflowToolbarBadge.running.iconBadge == .running)
        #expect(WorkflowToolbarBadge.paused.iconBadge == .paused)
        #expect(WorkflowToolbarBadge.attention.iconBadge == .attention)
        #expect(WorkflowToolbarBadge.completed.iconBadge == .completed)
    }
}

struct WorkflowPaneStatusLabelTests {
    private func makeStatus(
        name: String = "ctrlx Bugfix",
        runStatus: AgentWorkflowRunStatus = .running,
        round: Int = 1,
        nodeName: String? = "Reproduce",
        verifying: Bool = false,
        awaitingStepCompletion: Bool = false,
        stalled: Bool = false,
        needsAttention: Bool = false
    ) -> AgentWorkflowPaneStatus {
        let hostID = UUID()
        let paneID = UUID()
        let instance = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "rt",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: paneID),
            paneID: "%1",
            conversationID: "c1",
            displayName: "Dev",
            workingDirectory: "/work",
            capabilities: nil,
            readiness: .ready
        )
        let node = AgentWorkflowNode(
            name: nodeName ?? "Placeholder",
            agentInstanceID: instance.id,
            completion: awaitingStepCompletion ? .explicit : .replyEnded
        )
        let definition = AgentWorkflowDefinition(
            name: name,
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        )
        var run = AgentWorkflowRun(
            definition: definition,
            instances: [instance],
            createdAt: Date(),
            authorizationExpiresAt: .distantFuture
        )
        run.status = runStatus
        run.round = round
        if nodeName != nil {
            let callID = UUID()
            var call = AgentWorkflowInvocation(
                id: callID,
                nodeID: node.id,
                round: round,
                delivery: .init(runID: run.id, round: round, invocationID: callID, toAgentID: instance.id, sources: [], input: .init()),
                createdAt: Date()
            )
            call.instance = instance
            call.status = verifying ? .awaitingAcceptance : .running
            call.nativeTurnID = "t1"
            if awaitingStepCompletion {
                var turn = AgentWorkflowStepTurn(id: "t1", transcriptPath: "/mock", prompt: "Reproduce")
                turn.stopped = true
                call.stepTurn = turn
            }
            if stalled {
                call.stalledSince = Date().addingTimeInterval(-300)
                call.stallReason = "No progress for 5m."
            }
            run.invocations = [call]
        }
        return AgentWorkflowPaneStatus(run: run, hostID: hostID, needsAttention: needsAttention, paneID: paneID)
    }

    @Test("Routine states show active executing Agent name instead of workflow name and map to matching flowchart badges")
    func routineStatesShowCompactTextAndExpectedBadges() {
        let running = makeStatus(runStatus: .running, round: 1, nodeName: "Reproduce")
        #expect(WorkflowPaneStatusLabel.displayText(for: running) == "Dev · R1 · Reproduce")
        #expect(WorkflowPaneStatusLabel.badge(for: running) == .running)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: running) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: running) == "Workflow · Running · Dev · Round 1 · Reproduce")

        let verifying = makeStatus(runStatus: .running, round: 2, nodeName: "Implement and verify", verifying: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: verifying) == "Dev · R2 · Implement and verify")
        #expect(WorkflowPaneStatusLabel.badge(for: verifying) == .running)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: verifying) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: verifying) == "Workflow · Verifying · Dev · Round 2 · Implement and verify")

        let finishing = makeStatus(runStatus: .finishing, round: 3, nodeName: "Commit")
        #expect(WorkflowPaneStatusLabel.displayText(for: finishing) == "Dev · R3 · Commit")
        #expect(WorkflowPaneStatusLabel.badge(for: finishing) == .running)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: finishing) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: finishing) == "Workflow · Finishing · Dev · Round 3 · Commit")

        let paused = makeStatus(runStatus: .paused, round: 2, nodeName: "Review")
        #expect(WorkflowPaneStatusLabel.displayText(for: paused) == "Dev · R2 · Review")
        #expect(WorkflowPaneStatusLabel.badge(for: paused) == .paused)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: paused) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: paused) == "Workflow · Paused · Dev · Round 2 · Review")

        let completed = makeStatus(runStatus: .completed, round: 3, nodeName: "Commit", needsAttention: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: completed) == "Dev · R3 · Commit")
        #expect(WorkflowPaneStatusLabel.badge(for: completed) == .completed)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: completed) == .green)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: completed) == "Workflow · Completed · Dev · Round 3 · Commit")

        let ended = makeStatus(runStatus: .ended, round: 1, nodeName: nil, needsAttention: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: ended) == "R1")
        #expect(WorkflowPaneStatusLabel.badge(for: ended) == .ended)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: ended) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: ended) == "Workflow · Ended · Round 1")
    }

    @Test("Executing Agent name omits current room prefix, preserves cross-room names, handles empty active invocations, and falls back for legacy Hosts")
    func activeAgentFormattingRoomPrefixEmptyAndLegacyHost() throws {
        let hostID = UUID()
        let dev = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "r1",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "c1", displayName: "ctrlx · ux dev",
            workingDirectory: "/work", capabilities: nil, readiness: .ready
        )
        let rev = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 2, processRuntimeID: "r2",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%2", conversationID: "c2", displayName: "other · ux review",
            workingDirectory: "/work", capabilities: nil, readiness: .ready
        )
        let devNode = AgentWorkflowNode(name: "Repair", agentInstanceID: dev.id)
        let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: rev.id)
        var run = AgentWorkflowRun(
            definition: .init(name: "general feature", hostID: hostID, nodes: [devNode, revNode], edges: [], entryNodeID: devNode.id),
            instances: [dev, rev], createdAt: Date(), authorizationExpiresAt: .distantFuture
        )

        // Active same-room Agent strips current room prefix.
        var devCall = AgentWorkflowInvocation(
            id: UUID(), nodeID: devNode.id, round: 2,
            delivery: .init(runID: run.id, round: 2, invocationID: UUID(), toAgentID: dev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        devCall.instance = dev
        devCall.status = .running
        run.round = 2
        run.invocations = [devCall]
        let sameRoomStatus = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: dev.workspacePane.paneID)
        #expect(sameRoomStatus.activeAgentNames == ["ctrlx · ux dev"])
        #expect(WorkflowPaneStatusLabel.displayText(for: sameRoomStatus, roomName: "ctrlx") == "ux dev · R2 · Repair")
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: sameRoomStatus, roomName: "ctrlx") == "Workflow · Running · ux dev · Round 2 · Repair")

        // Parallel active Agents: same-room stripped, cross-room kept, duplicate agent deduplicated in order.
        var revCall = AgentWorkflowInvocation(
            id: UUID(), nodeID: revNode.id, round: 2,
            delivery: .init(runID: run.id, round: 2, invocationID: UUID(), toAgentID: rev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        revCall.instance = rev
        revCall.status = .running
        var duplicateDevCall = AgentWorkflowInvocation(
            id: UUID(), nodeID: devNode.id, round: 2,
            delivery: .init(runID: run.id, round: 2, invocationID: UUID(), toAgentID: dev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        duplicateDevCall.instance = dev
        duplicateDevCall.status = .running
        run.invocations = [devCall, revCall, duplicateDevCall]
        let parallelStatus = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: dev.workspacePane.paneID)
        #expect(parallelStatus.activeAgentNames == ["ctrlx · ux dev", "other · ux review"])
        #expect(WorkflowPaneStatusLabel.displayText(for: parallelStatus, roomName: "ctrlx") == "ux dev, other · ux review · R2 · Repair, Review, Repair")

        // Updated Host with no currently active invocation (previous call succeeded) omits both Agent and workflow name in visual & VoiceOver.
        var completedCall = devCall
        completedCall.status = .succeeded
        run.status = .paused
        run.invocations = [completedCall]
        let idleUpdatedStatus = AgentWorkflowPaneStatus(run: run, hostID: hostID, needsAttention: true, paneID: dev.workspacePane.paneID)
        #expect(idleUpdatedStatus.activeAgentNames == [])
        #expect(WorkflowPaneStatusLabel.displayText(for: idleUpdatedStatus, roomName: "ctrlx") == "Needs attention · R2 · Repair")
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: idleUpdatedStatus, roomName: "ctrlx") == "Workflow · Needs attention · Round 2 · Repair")

        // Legacy Host payload (missing activeAgentNames key) falls back to workflow name in visual & VoiceOver.
        let legacyJSON = """
        {
          "hostID": "\(hostID.uuidString)",
          "runID": "\(run.id.uuidString)",
          "name": "general feature",
          "status": "running",
          "round": 1,
          "nodeName": "Repair",
          "verifying": false,
          "needsAttention": false
        }
        """
        let legacyStatus = try JSONDecoder().decode(AgentWorkflowPaneStatus.self, from: Data(legacyJSON.utf8))
        #expect(legacyStatus.activeAgentNames == nil)
        #expect(WorkflowPaneStatusLabel.displayText(for: legacyStatus, roomName: "ctrlx") == "general feature · R1 · Repair")
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: legacyStatus, roomName: "ctrlx") == "Workflow · Running · general feature · Round 1 · Repair")
    }

    @Test("Executing Agent rename and cross-room move reflect live display name without altering invocation audit snapshot or adopting mismatched bindings (F04)")
    func activeAgentReflectsLiveRenameAndCrossRoomMove() {
        let hostID = UUID()
        let paneID = UUID()
        let original = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 77, processRuntimeID: "rt-77",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: paneID),
            paneID: "%7", conversationID: "conv-77", displayName: "ctrlx · old dev",
            workingDirectory: "/work", capabilities: nil, readiness: .busy
        )
        let node = AgentWorkflowNode(name: "Repair", agentInstanceID: original.id)
        var run = AgentWorkflowRun(
            definition: .init(name: "general feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
            instances: [original], createdAt: Date(), authorizationExpiresAt: .distantFuture
        )
        var call = AgentWorkflowInvocation(
            id: UUID(), nodeID: node.id, round: 1,
            delivery: .init(runID: run.id, round: 1, invocationID: UUID(), toAgentID: original.id, sources: [], input: .init()),
            createdAt: Date()
        )
        call.instance = original
        call.status = .running
        run.invocations = [call]

        // 1. Mid-step rename in the same room updates run.instances while invocation.instance keeps original snapshot.
        var renamed = original
        renamed.displayName = "ctrlx · ux polish"
        run.instances = [renamed]
        let renamedStatus = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: paneID)
        #expect(renamedStatus.activeAgentNames == ["ctrlx · ux polish"])
        #expect(WorkflowPaneStatusLabel.displayText(for: renamedStatus, roomName: "ctrlx") == "ux polish · R1 · Repair")
        #expect(run.invocations[0].instance?.displayName == "ctrlx · old dev")

        // 2. Mid-step cross-room move updates sessionID/windowID/displayName while keeping same pane/process/conversation binding.
        var moved = renamed
        moved.workspacePane.sessionID = UUID()
        moved.workspacePane.windowID = UUID()
        moved.displayName = "other-room · ux polish"
        run.instances = [moved]
        let movedStatus = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: paneID)
        #expect(movedStatus.activeAgentNames == ["other-room · ux polish"])
        #expect(WorkflowPaneStatusLabel.displayText(for: movedStatus, roomName: "ctrlx") == "other-room · ux polish · R1 · Repair")
        #expect(WorkflowPaneStatusLabel.displayText(for: movedStatus, roomName: "other-room") == "ux polish · R1 · Repair")

        // 3. A mismatched process/conversation occupying the same slot must NOT overwrite the executing Agent's displayed name.
        let replaced = AgentWorkflowInstance(
            id: original.id, hostID: hostID, pluginID: "codex", processID: 99, processRuntimeID: "rt-99",
            workspacePane: moved.workspacePane, paneID: "%7", conversationID: "conv-other",
            displayName: "other-room · hijacked", workingDirectory: "/work", capabilities: nil, readiness: .ready
        )
        run.instances = [replaced]
        let mismatchedStatus = AgentWorkflowPaneStatus(run: run, hostID: hostID, paneID: paneID)
        #expect(mismatchedStatus.activeAgentNames == ["ctrlx · old dev"])
    }

    @MainActor
    @Test("Attention states prepend concise reason and preserve VoiceOver reason even while verifying")
    func attentionStatesKeepReasonAndBeatVerifying() {
        let awaiting = makeStatus(runStatus: .running, round: 1, nodeName: "Reproduce", awaitingStepCompletion: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: awaiting) == "Waiting for reply · Dev · R1 · Reproduce")
        #expect(WorkflowPaneStatusLabel.badge(for: awaiting) == .attention)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: awaiting) == .orange)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: awaiting) == "Workflow · Waiting for reply · Dev · Round 1 · Reproduce")

        let stalled = makeStatus(name: "ctrlx performance", runStatus: .running, round: 1, nodeName: "Optimize", stalled: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: stalled) == "May be stuck · Dev · R1 · Optimize")
        #expect(WorkflowPaneStatusLabel.badge(for: stalled) == .attention)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: stalled) == .orange)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: stalled) == "Workflow · May be stuck · Dev · Round 1 · Optimize")

        let pausedAttention = makeStatus(runStatus: .paused, round: 2, nodeName: "Repair", needsAttention: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: pausedAttention) == "Needs attention · Dev · R2 · Repair")
        #expect(WorkflowPaneStatusLabel.badge(for: pausedAttention) == .attention)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: pausedAttention) == .orange)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: pausedAttention) == "Workflow · Needs attention · Dev · Round 2 · Repair")

        // D3: Verifying + attention simultaneously must keep specific attention reason in both text and VoiceOver.
        let verifyingWithAttention = makeStatus(runStatus: .running, round: 1, nodeName: "Repair", verifying: true, needsAttention: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: verifyingWithAttention) == "Needs attention · Dev · R1 · Repair")
        #expect(WorkflowPaneStatusLabel.badge(for: verifyingWithAttention) == .attention)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: verifyingWithAttention) == .orange)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: verifyingWithAttention) == "Workflow · Needs attention · Dev · Round 1 · Repair")

        // Parallel steps: one verifying while another awaits reply or is stalled must still surface the specific reason.
        let hostID = UUID()
        let dev = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "r1",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "c1", displayName: "Dev", workingDirectory: "/work", capabilities: nil, readiness: .ready
        )
        let rev = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 2, processRuntimeID: "r2",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%2", conversationID: "c2", displayName: "Rev", workingDirectory: "/work", capabilities: nil, readiness: .ready
        )
        let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, completion: .explicit)
        let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: rev.id, completion: .explicit)
        var parallelRun = AgentWorkflowRun(
            definition: .init(name: "ctrlx Bugfix", hostID: hostID, nodes: [devNode, revNode], edges: [], entryNodeID: devNode.id),
            instances: [dev, rev], createdAt: Date(), authorizationExpiresAt: .distantFuture
        )
        var verifyingCall = AgentWorkflowInvocation(
            id: UUID(), nodeID: revNode.id, round: 1,
            delivery: .init(runID: parallelRun.id, round: 1, invocationID: UUID(), toAgentID: rev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        verifyingCall.instance = rev
        verifyingCall.status = .awaitingAcceptance
        var awaitingCall = AgentWorkflowInvocation(
            id: UUID(), nodeID: devNode.id, round: 1,
            delivery: .init(runID: parallelRun.id, round: 1, invocationID: UUID(), toAgentID: dev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        awaitingCall.instance = dev
        awaitingCall.status = .running
        awaitingCall.nativeTurnID = "t-await"
        var stoppedTurn = AgentWorkflowStepTurn(id: "t-await", transcriptPath: "/mock", prompt: "Fix")
        stoppedTurn.stopped = true
        awaitingCall.stepTurn = stoppedTurn
        parallelRun.invocations = [verifyingCall, awaitingCall]
        let verifyingAndAwaiting = AgentWorkflowPaneStatus(run: parallelRun, hostID: hostID, paneID: dev.workspacePane.paneID)
        #expect(verifyingAndAwaiting.verifying && verifyingAndAwaiting.awaitingStepCompletion == true)
        #expect(WorkflowPaneStatusLabel.displayText(for: verifyingAndAwaiting) == "Waiting for reply · Rev, Dev · R1 · Review, Implement")
        #expect(WorkflowPaneStatusLabel.badge(for: verifyingAndAwaiting) == .attention)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: verifyingAndAwaiting) == .orange)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: verifyingAndAwaiting) == "Workflow · Waiting for reply · Rev, Dev · Round 1 · Review, Implement")

        // Background wait stays informational blue (.running badge, .secondary color, needsAttention == false)
        // and escalates to orange "May be stuck" once stalled.
        var bgRun = AgentWorkflowRun(
            definition: .init(name: "ctrlx Bugfix", hostID: hostID, nodes: [devNode], edges: [], entryNodeID: devNode.id),
            instances: [dev], createdAt: Date(), authorizationExpiresAt: .distantFuture
        )
        let bgCallID = UUID()
        var bgCall = AgentWorkflowInvocation(
            id: bgCallID, nodeID: devNode.id, round: 1,
            delivery: .init(runID: bgRun.id, round: 1, invocationID: bgCallID, toAgentID: dev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        bgCall.instance = dev
        bgCall.status = .running
        bgCall.nativeTurnID = "t-bg"
        bgRun.invocations = [bgCall]
        let bgState = AgentWorkflowRunState(bgRun, currentInstances: [dev], backgroundWaitingInvocationIDs: [bgCallID])
        #expect(bgState.summary.waitingForBackgroundWork == true)
        #expect(bgState.progressTitle == "Waiting on background")
        #expect(WorkflowToolbarBadge(run: bgState, viewedCompletion: false) == .running)
        #expect(AgentWorkflowDiagram.statusTitle(bgState.nodes[0], in: bgState) == "Waiting on background")

        let bgPane = AgentWorkflowPaneStatus(run: bgRun, hostID: hostID, paneID: dev.workspacePane.paneID, backgroundWaitingInvocationIDs: [bgCallID])
        #expect(bgPane.waitingForBackgroundWork == true && !bgPane.needsAttention)
        #expect(WorkflowPaneStatusLabel.displayText(for: bgPane) == "Waiting on background · Dev · R1 · Implement")
        #expect(WorkflowPaneStatusLabel.badge(for: bgPane) == .running)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: bgPane) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: bgPane) == "Workflow · Waiting on background · Dev · Round 1 · Implement")

        // Paused run clears waitingForBackgroundWork on both summary and pane status, and exposes backgroundResultInvocation for paused `.running`.
        bgRun.status = .paused
        let pausedState = AgentWorkflowRunState(bgRun, currentInstances: [dev], backgroundWaitingInvocationIDs: [bgCallID])
        #expect(pausedState.summary.waitingForBackgroundWork == nil)
        #expect(pausedState.nodes[0].invocation?.waitingForBackgroundWork == nil)
        var pausedResponse = AgentWorkflowResponse(hostID: hostID)
        pausedResponse.run = pausedState
        pausedResponse.backgroundResultInvocationIDs = [bgCallID]
        #expect(pausedResponse.backgroundResultInvocation?.id == bgCallID)

        // R7: Parallel step A waiting on background + step B awaitingAcceptance (verifying)
        // must consistently show "Waiting on background" across Run State, Pane Status, displayText, and VoiceOver.
        var parallelBgRun = AgentWorkflowRun(
            definition: .init(name: "ctrlx Bugfix", hostID: hostID, nodes: [devNode, revNode], edges: [], entryNodeID: devNode.id),
            instances: [dev, rev], createdAt: Date(), authorizationExpiresAt: .distantFuture
        )
        let parallelBgCallID = UUID()
        var parallelBgCall = AgentWorkflowInvocation(
            id: parallelBgCallID, nodeID: devNode.id, round: 1,
            delivery: .init(runID: parallelBgRun.id, round: 1, invocationID: parallelBgCallID, toAgentID: dev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        parallelBgCall.instance = dev
        parallelBgCall.status = .running
        parallelBgCall.nativeTurnID = "t-bg-parallel"
        parallelBgRun.invocations = [parallelBgCall, verifyingCall]
        let parallelBgState = AgentWorkflowRunState(parallelBgRun, currentInstances: [dev, rev], backgroundWaitingInvocationIDs: [parallelBgCallID])
        #expect(parallelBgState.summary.waitingForBackgroundWork == true)
        #expect(parallelBgState.progressTitle == "Waiting on background")
        let parallelBgPane = AgentWorkflowPaneStatus(
            run: parallelBgRun, hostID: hostID, paneID: dev.workspacePane.paneID, backgroundWaitingInvocationIDs: [parallelBgCallID]
        )
        #expect(parallelBgPane.verifying && parallelBgPane.waitingForBackgroundWork == true)
        #expect(parallelBgPane.title == "Waiting on background")
        #expect(WorkflowPaneStatusLabel.displayText(for: parallelBgPane) == "Waiting on background · Dev, Rev · R1 · Implement, Review")
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: parallelBgPane) == "Workflow · Waiting on background · Dev, Rev · Round 1 · Implement, Review")

        // R6: `.finishing` run waiting on background shows "Waiting on background" (blue),
        // and once stalled escalates to orange "May be stuck".
        bgRun.status = .finishing
        let finishingBgState = AgentWorkflowRunState(bgRun, currentInstances: [dev], backgroundWaitingInvocationIDs: [bgCallID])
        #expect(finishingBgState.summary.waitingForBackgroundWork == true)
        #expect(finishingBgState.progressTitle == "Waiting on background")
        #expect(AgentWorkflowDiagram.statusTitle(finishingBgState.nodes[0], in: finishingBgState) == "Waiting on background")
        let finishingBgPane = AgentWorkflowPaneStatus(run: bgRun, hostID: hostID, paneID: dev.workspacePane.paneID, backgroundWaitingInvocationIDs: [bgCallID])
        #expect(finishingBgPane.waitingForBackgroundWork == true && !finishingBgPane.needsAttention)
        #expect(finishingBgPane.title == "Waiting on background")
        #expect(WorkflowPaneStatusLabel.displayText(for: finishingBgPane) == "Waiting on background · Dev · R1 · Implement")
        #expect(WorkflowPaneStatusLabel.badge(for: finishingBgPane) == .running)

        bgRun.invocations[0].stalledSince = Date()
        bgRun.invocations[0].stallReason = "No progress while waiting on background work after a completion request."
        let finishingStalledState = AgentWorkflowRunState(bgRun, currentInstances: [dev], backgroundWaitingInvocationIDs: [bgCallID])
        #expect(finishingStalledState.summary.stalledStep == true)
        #expect(finishingStalledState.progressTitle == "May be stuck")
        let finishingStalledPane = AgentWorkflowPaneStatus(run: bgRun, hostID: hostID, paneID: dev.workspacePane.paneID, backgroundWaitingInvocationIDs: [bgCallID])
        #expect(finishingStalledPane.stalled == true && finishingStalledPane.needsAttention)
        #expect(finishingStalledPane.title == "May be stuck")
        #expect(WorkflowPaneStatusLabel.badge(for: finishingStalledPane) == .attention)
        #expect(AgentWorkflowContinuationBanner.shouldDisplay(for: finishingStalledPane))
    }
}
