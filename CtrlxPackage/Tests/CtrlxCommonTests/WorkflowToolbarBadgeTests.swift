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
}
