import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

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

    @Test("Routine states omit Workflow and status words while mapping to matching flowchart badges")
    func routineStatesShowCompactTextAndExpectedBadges() {
        let running = makeStatus(runStatus: .running, round: 1, nodeName: "Reproduce")
        #expect(WorkflowPaneStatusLabel.displayText(for: running) == "ctrlx Bugfix · R1 · Reproduce")
        #expect(WorkflowPaneStatusLabel.badge(for: running) == .running)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: running) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: running) == "Workflow · Running · ctrlx Bugfix · Round 1 · Reproduce")

        let verifying = makeStatus(runStatus: .running, round: 2, nodeName: "Implement and verify", verifying: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: verifying) == "ctrlx Bugfix · R2 · Implement and verify")
        #expect(WorkflowPaneStatusLabel.badge(for: verifying) == .running)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: verifying) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: verifying) == "Workflow · Verifying · ctrlx Bugfix · Round 2 · Implement and verify")

        let finishing = makeStatus(runStatus: .finishing, round: 3, nodeName: "Commit")
        #expect(WorkflowPaneStatusLabel.displayText(for: finishing) == "ctrlx Bugfix · R3 · Commit")
        #expect(WorkflowPaneStatusLabel.badge(for: finishing) == .running)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: finishing) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: finishing) == "Workflow · Finishing · ctrlx Bugfix · Round 3 · Commit")

        let paused = makeStatus(runStatus: .paused, round: 2, nodeName: "Review")
        #expect(WorkflowPaneStatusLabel.displayText(for: paused) == "ctrlx Bugfix · R2 · Review")
        #expect(WorkflowPaneStatusLabel.badge(for: paused) == .paused)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: paused) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: paused) == "Workflow · Paused · ctrlx Bugfix · Round 2 · Review")

        let completed = makeStatus(runStatus: .completed, round: 3, nodeName: "Commit", needsAttention: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: completed) == "ctrlx Bugfix · R3 · Commit")
        #expect(WorkflowPaneStatusLabel.badge(for: completed) == .completed)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: completed) == .green)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: completed) == "Workflow · Completed · ctrlx Bugfix · Round 3 · Commit")

        let ended = makeStatus(runStatus: .ended, round: 1, nodeName: nil, needsAttention: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: ended) == "ctrlx Bugfix · R1")
        #expect(WorkflowPaneStatusLabel.badge(for: ended) == .ended)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: ended) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: ended) == "Workflow · Ended · ctrlx Bugfix · Round 1")
    }

    @MainActor
    @Test("Attention states prepend concise reason and preserve VoiceOver reason even while verifying")
    func attentionStatesKeepReasonAndBeatVerifying() {
        let awaiting = makeStatus(runStatus: .running, round: 1, nodeName: "Reproduce", awaitingStepCompletion: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: awaiting) == "Waiting for reply · ctrlx Bugfix · R1 · Reproduce")
        #expect(WorkflowPaneStatusLabel.badge(for: awaiting) == .attention)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: awaiting) == .orange)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: awaiting) == "Workflow · Waiting for reply · ctrlx Bugfix · Round 1 · Reproduce")

        let stalled = makeStatus(name: "ctrlx performance", runStatus: .running, round: 1, nodeName: "Optimize", stalled: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: stalled) == "May be stuck · ctrlx performance · R1 · Optimize")
        #expect(WorkflowPaneStatusLabel.badge(for: stalled) == .attention)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: stalled) == .orange)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: stalled) == "Workflow · May be stuck · ctrlx performance · Round 1 · Optimize")

        let pausedAttention = makeStatus(runStatus: .paused, round: 2, nodeName: "Repair", needsAttention: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: pausedAttention) == "Needs attention · ctrlx Bugfix · R2 · Repair")
        #expect(WorkflowPaneStatusLabel.badge(for: pausedAttention) == .attention)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: pausedAttention) == .orange)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: pausedAttention) == "Workflow · Needs attention · ctrlx Bugfix · Round 2 · Repair")

        // D3: Verifying + attention simultaneously must keep specific attention reason in both text and VoiceOver.
        let verifyingWithAttention = makeStatus(runStatus: .running, round: 1, nodeName: "Repair", verifying: true, needsAttention: true)
        #expect(WorkflowPaneStatusLabel.displayText(for: verifyingWithAttention) == "Needs attention · ctrlx Bugfix · R1 · Repair")
        #expect(WorkflowPaneStatusLabel.badge(for: verifyingWithAttention) == .attention)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: verifyingWithAttention) == .orange)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: verifyingWithAttention) == "Workflow · Needs attention · ctrlx Bugfix · Round 1 · Repair")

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
        #expect(WorkflowPaneStatusLabel.displayText(for: verifyingAndAwaiting) == "Waiting for reply · ctrlx Bugfix · R1 · Review, Implement")
        #expect(WorkflowPaneStatusLabel.badge(for: verifyingAndAwaiting) == .attention)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: verifyingAndAwaiting) == .orange)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: verifyingAndAwaiting) == "Workflow · Waiting for reply · ctrlx Bugfix · Round 1 · Review, Implement")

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
        #expect(WorkflowPaneStatusLabel.displayText(for: bgPane) == "Waiting on background · ctrlx Bugfix · R1 · Implement")
        #expect(WorkflowPaneStatusLabel.badge(for: bgPane) == .running)
        #expect(WorkflowPaneStatusLabel.foregroundColor(for: bgPane) == .secondary)
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: bgPane) == "Workflow · Waiting on background · ctrlx Bugfix · Round 1 · Implement")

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
        #expect(WorkflowPaneStatusLabel.displayText(for: parallelBgPane) == "Waiting on background · ctrlx Bugfix · R1 · Implement, Review")
        #expect(WorkflowPaneStatusLabel.accessibilityText(for: parallelBgPane) == "Workflow · Waiting on background · ctrlx Bugfix · Round 1 · Implement, Review")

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
        #expect(WorkflowPaneStatusLabel.displayText(for: finishingBgPane) == "Waiting on background · ctrlx Bugfix · R1 · Implement")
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
