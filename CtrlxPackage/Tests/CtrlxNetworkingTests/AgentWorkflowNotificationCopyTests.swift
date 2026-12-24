import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentWorkflowNotificationCopyTests {
    @Test
    func completionCapturesTaskAndLatestVerifiedResult() throws {
        var run = run(names: ["Developer", "Reviewer"])
        run.definition.initialInput = .init(text: "# Optimize previews\nLoad images faster")
        run.round = 3
        let invocationID = UUID()
        var call = AgentWorkflowInvocation(
            id: invocationID, nodeID: run.definition.entryNodeID, round: 3,
            delivery: .init(runID: run.id, round: 3, invocationID: invocationID, toAgentID: nil, sources: [], input: .init()), createdAt: .now
        )
        call.status = .succeeded
        call.result = .init(invocationID: call.id, nativeTurnID: "turn", text: "## Done\n- Fixed congestion\n- Tests passed", completedAt: .now)
        run.invocations = [call]
        let event = AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .completed, hostName: "Office Mac")
        run.definition.initialInput.text = "Changed later"
        run.invocations[0].result = nil
        #expect(event.title == "Workflow completed · Bugfix")
        #expect(event.subtitle == "Office Mac · 3 rounds")
        #expect(event.body == "Task: Optimize previews Load images faster\nResult: Done Fixed congestion Tests passed")
        #expect(try JSONDecoder().decode(AgentWorkflowNotification.self, from: JSONEncoder().encode(event)) == event)
    }

    @Test
    func failureContextPrefersFailedBranchAndPreservesTheReason() {
        var run = run(names: ["Developer", "Reviewer"])
        let failure = AgentWorkflowNode(name: "Review", agentInstanceID: run.instances[1].id)
        let pending = AgentWorkflowNode(name: "Develop", agentInstanceID: run.instances[0].id)
        run.definition.nodes += [failure, pending]
        for (node, status) in [(failure, AgentWorkflowInvocationStatus.failed), (pending, .running)] {
            let id = UUID()
            var call = AgentWorkflowInvocation(id: id, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: id, toAgentID: node.agentInstanceID, sources: [], input: .init()), createdAt: .now)
            call.status = status
            run.invocations.append(call)
        }
        run.issue = "The native turn was interrupted."
        var event = AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .attention, hostName: "Office Mac")
        #expect(event.title == "Workflow paused · Bugfix")
        #expect(event.subtitle == "Office Mac · Review · Reviewer")
        #expect(event.body == run.issue)
        let approval = AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .attention, hostName: "Office Mac", invocationID: run.invocations.last?.id)
        #expect(approval.subtitle == "Office Mac · Develop · Developer")
        event.approvalRequestID = "request"
        event.attentionDetail = "Allow editing /work/main.swift?"
        #expect(event.title == "Needs approval · Bugfix")
        #expect(event.body == "Allow editing /work/main.swift?")
    }

    @Test
    func olderSavedNotificationsRemainReadable() throws {
        let run = run(names: ["Developer"])
        let event = AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .completed)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        for key in ["subtitle", "taskSummary", "resultSummary", "attentionDetail"] {
            json.removeValue(forKey: key)
        }
        let oldEvent = try JSONDecoder().decode(AgentWorkflowNotification.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(oldEvent.subtitle == nil)
        #expect(oldEvent.target == event.target)
        #expect(oldEvent.body == "Completed in 1 round.")
    }

    @Test
    func longTextAndAttachmentOnlyTasksHaveBoundedPreviews() {
        var run = run(names: ["Developer"])
        run.definition.initialInput.text = String(repeating: "👩🏽‍💻修复", count: 200)
        let event = AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .completed)
        #expect(event.taskSummary?.utf8.count ?? 0 <= 240)
        #expect(event.taskSummary?.hasSuffix("…") == true)
        run.definition.initialInput = .init(attachmentIDs: [UUID()])
        #expect(AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .completed).body == "Task: 1 attachment")
    }

    @Test
    func notificationKindsAreAdditiveAndDoNotInferFailureFromReplyText() throws {
        let legacy = try JSONDecoder().decode(NotificationSpec.self, from: Data(#"{"title":"Session Idle","body":"Done"}"#.utf8))
        #expect(legacy.kind == nil)
        let notice = NotificationSpec(title: "Session Idle", body: "Discussed an error", kind: .replyEnded)
        #expect(try JSONDecoder().decode(NotificationSpec.self, from: JSONEncoder().encode(notice)) == notice)
        #expect(notice.kind?.title == "Turn ended")
        #expect(NotificationCopy.preview("# Result\n- --flag stays\n```swift\nprint(1)\n```", maximumUTF8Bytes: 100) == "Result --flag stays print(1)")
    }

    @Test
    func awaitingStepReplyNotificationAndPaneStatusSurfaceWaitingState() {
        var run = run(names: ["Developer"])
        let node = AgentWorkflowNode(name: "Define acceptance", agentInstanceID: run.instances[0].id, completion: .explicit)
        run.definition.nodes = [node]
        run.definition.entryNodeID = node.id
        let callID = UUID()
        var call = AgentWorkflowInvocation(id: callID, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: run.instances[0].id, sources: [], input: .init()), createdAt: .now)
        call.instance = run.instances[0]
        call.status = .running
        call.nativeTurnID = "t1"
        var turn = AgentWorkflowStepTurn(id: "t1", transcriptPath: "/mock", prompt: "Define")
        turn.stopped = true
        call.stepTurn = turn
        run.invocations = [call]
        #expect(run.hasAwaitingStepCompletion)
        let event = AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .attention, hostName: "Office Mac", invocationID: callID, awaitingStepReply: true, detail: "Which option do you prefer?")
        #expect(event.title == "Waiting for reply · Bugfix")
        #expect(event.body == "Which option do you prefer?")
        #expect(event.agentID == run.instances[0].agentID && event.paneID == run.instances[0].paneID)
        #expect(event.eventType == "agent.question")
        var legacyAwaiting = event
        legacyAwaiting.agentID = nil
        #expect(legacyAwaiting.eventType == NotificationDelivery.workflowAttentionEventType)
        let status = AgentWorkflowPaneStatus(run: run, hostID: run.definition.hostID, paneID: run.instances[0].workspacePane.paneID)
        #expect(status.awaitingStepCompletion == true && status.needsAttention && status.title == "Waiting for reply")
        var approvalRun = self.run(names: ["Repair"])
        approvalRun.status = .running
        let attentionStatus = AgentWorkflowPaneStatus(run: approvalRun, hostID: approvalRun.definition.hostID, needsAttention: true)
        #expect(attentionStatus.status == .running && attentionStatus.needsAttention && attentionStatus.title == "Needs attention")
        let normalStatus = AgentWorkflowPaneStatus(run: approvalRun, hostID: approvalRun.definition.hostID, needsAttention: false)
        #expect(normalStatus.title == "Running")
    }

    @Test
    func stalledStepNotificationAndPaneStatusSurfaceStalledState() throws {
        var run = run(names: ["Developer"])
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: run.instances[0].id, completion: .explicit)
        run.definition.nodes = [node]
        run.definition.entryNodeID = node.id
        let callID = UUID()
        var call = AgentWorkflowInvocation(id: callID, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: run.instances[0].id, sources: [], input: .init()), createdAt: .now)
        call.instance = run.instances[0]
        call.status = .running
        call.nativeTurnID = "t1"
        call.stalledSince = Date().addingTimeInterval(-300)
        call.stallReason = "No progress for 5m after 2 automatic progress check-ins."
        run.invocations = [call]
        #expect(run.hasStalledStep)

        let event = AgentWorkflowNotification(
            run: run,
            hostID: run.definition.hostID,
            kind: .attention,
            hostName: "Office Mac",
            invocationID: callID,
            stalledStep: true,
            detail: call.stallReason
        )
        #expect(event.title == "Step may be stuck · Bugfix")
        #expect(event.subtitle == "Office Mac · Implement · Developer")
        #expect(event.body == call.stallReason)
        #expect(event.agentID == run.instances[0].agentID && event.paneID == run.instances[0].paneID)
        #expect(event.eventType == "agent.question")
        #expect(try JSONDecoder().decode(AgentWorkflowNotification.self, from: JSONEncoder().encode(event)) == event)

        var legacyEvent = event
        legacyEvent.agentID = nil
        #expect(legacyEvent.eventType == NotificationDelivery.workflowAttentionEventType)

        let peerDowngraded = NotificationContent(
            title: event.title,
            subtitle: event.subtitle,
            body: event.body,
            eventType: event.eventType,
            pairId: "office",
            paneId: event.paneID,
            agentID: event.agentID,
            workflow: event.target
        ).forPeer(supportsStableAgentNotifications: false)
        #expect(peerDowngraded.agentID == nil && peerDowngraded.eventType == NotificationDelivery.workflowAttentionEventType)

        let status = AgentWorkflowPaneStatus(run: run, hostID: run.definition.hostID, paneID: run.instances[0].workspacePane.paneID)
        #expect(status.stalled == true && status.needsAttention && status.title == "May be stuck")
    }

    private func run(names: [String]) -> AgentWorkflowRun {
        let hostID = UUID()
        let node = AgentWorkflowNode(name: "Task", content: .init(text: "Done"))
        return AgentWorkflowRun(
            definition: .init(name: "Bugfix", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
            instances: names.enumerated().map { index, name in
                .init(
                    hostID: hostID, pluginID: "codex", processID: Int32(100 + index), processRuntimeID: "runtime-\(index)",
                    workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(index)", conversationID: "native-\(index)", displayName: name, workingDirectory: "/work",
                    capabilities: nil, readiness: .ready
                )
            }, createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600)
        )
    }
}
