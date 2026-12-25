import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentWorkflowModelTests {
    @Test
    func backgroundReviewIsAdditiveAndConfirmationIsAnOperatorMutation() throws {
        let runID = UUID(), callID = UUID()
        let read = ManageAgentWorkflows.Operation.backgroundResult(runID: runID, invocationID: callID, offset: 0)
        let confirm = ManageAgentWorkflows.Operation.acceptBackgroundResult(runID: runID, invocationID: callID, expectedRevision: 7, sha256: "digest")
        #expect(!read.isMutation && confirm.isMutation)
        for operation in [read, confirm] {
            #expect(try JSONDecoder().decode(ManageAgentWorkflows.Operation.self, from: JSONEncoder().encode(operation)) == operation)
        }
        let old = AgentWorkflowResponse(hostID: UUID())
        let decoded = try JSONDecoder().decode(AgentWorkflowResponse.self, from: JSONEncoder().encode(old))
        #expect(decoded.backgroundResultInvocationIDs == nil && decoded.backgroundResult == nil)
        let original = AgentWorkflowResult(invocationID: callID, nativeTurnID: "turn", text: "Reply", completedAt: Date())
        #expect(try JSONDecoder().decode(AgentWorkflowResult.self, from: JSONEncoder().encode(original)).operatorConfirmedAt == nil)
        let confirmed = AgentWorkflowResult(invocationID: callID, nativeTurnID: "turn", text: "Reply", completedAt: Date(), operatorConfirmedAt: Date())
        #expect(try JSONDecoder().decode(AgentWorkflowResult.self, from: JSONEncoder().encode(confirmed)) == confirmed)
    }

    @Test
    func notificationReadsAreAdditiveAndScopedToOneEvent() throws {
        let node = AgentWorkflowNode(name: "Task", content: .init(text: "Task"))
        let definition = AgentWorkflowDefinition(name: "Work", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id)
        var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        run.status = .paused
        let original = AgentWorkflowNotification(run: run, hostID: definition.hostID, kind: .attention)
        #expect(try JSONDecoder().decode(AgentWorkflowNotification.self, from: JSONEncoder().encode(original)).viewedAt == nil)
        var viewed = original
        viewed.viewedAt = Date()
        #expect(!viewed.needsAttention && original.needsAttention)
        #expect(try JSONDecoder().decode(AgentWorkflowNotification.self, from: JSONEncoder().encode(viewed)) == viewed)
        let operation = ManageAgentWorkflows.Operation.acknowledgeNotification(runID: run.id, eventID: original.id)
        #expect(operation.isMutation)
        #expect(try JSONDecoder().decode(ManageAgentWorkflows.Operation.self, from: JSONEncoder().encode(operation)) == operation)
        let oldResponse = AgentWorkflowResponse(hostID: definition.hostID)
        #expect(try JSONDecoder().decode(AgentWorkflowResponse.self, from: JSONEncoder().encode(oldResponse)).supportsNotificationRead == nil)
    }

    private func graph() -> AgentWorkflowDefinition {
        let nodes = ["Developer", "Reviewer A", "Reviewer B", "Summary"].map {
            AgentWorkflowNode(name: $0, agentInstanceID: UUID())
        }
        return .init(name: "Review", hostID: UUID(), nodes: nodes, edges: [
            .init(source: nodes[0].id, target: nodes[1].id),
            .init(source: nodes[0].id, target: nodes[2].id),
            .init(source: nodes[1].id, target: nodes[3].id),
            .init(source: nodes[2].id, target: nodes[3].id),
        ], entryNodeID: nodes[0].id)
    }

    @Test
    func diamondSupportsFanOutAndOrderedFanIn() throws {
        let definition = graph()
        try definition.validate()
        #expect(definition.upstream(of: definition.nodes[3].id).map(\.name) == ["Reviewer A", "Reviewer B"])
        var reordered = definition
        reordered.edges.reverse()
        #expect(reordered.upstream(of: definition.nodes[3].id) == definition.upstream(of: definition.nodes[3].id))
    }

    @Test(arguments: ["cycle", "self", "unknown", "duplicate-edge", "disconnected", "duplicate-node", "duplicate-instance", "missing-entry", "empty-role", "zero-revision"])
    func rejectsInvalidGraphs(scenario: String) {
        var definition = graph()
        let nodes = definition.nodes
        switch scenario {
        case "cycle": definition.edges.append(.init(source: nodes[3].id, target: nodes[1].id))
        case "self": definition.edges.append(.init(source: nodes[1].id, target: nodes[1].id))
        case "unknown": definition.edges.append(.init(source: nodes[1].id, target: UUID()))
        case "duplicate-edge": definition.edges.append(definition.edges[0])
        case "disconnected": definition.edges.removeAll { $0.target == nodes[2].id }
        case "duplicate-node": definition.nodes.append(nodes[0])
        case "duplicate-instance": definition.nodes[2].agentInstanceID = nodes[1].agentInstanceID
        case "missing-entry": definition.entryNodeID = UUID()
        case "empty-role": definition.nodes[0].name = " \n"
        default: definition.revision = 0
        }
        #expect(throws: AgentWorkflowError.self) { try definition.validate() }
    }

    @Test
    func loopMustWaitForAllBranches() throws {
        var definition = graph()
        definition.loop = .init(finalNodeID: definition.nodes[3].id)
        try definition.validate()
        definition.loop?.finalNodeID = definition.nodes[1].id
        #expect(throws: AgentWorkflowError.self) { try definition.validate() }
        definition.loop?.finalNodeID = definition.nodes[3].id
        definition.edges.removeAll { $0.source == definition.nodes[2].id }
        #expect(throws: AgentWorkflowError.self) { try definition.validate() }
    }

    @Test
    func entryCannotHaveAnIncomingLoopEdge() {
        var definition = graph()
        definition.edges.append(.init(source: definition.nodes[3].id, target: definition.entryNodeID))
        #expect(throws: AgentWorkflowError.self) { try definition.validate() }
    }

    @Test
    func configuredSkillsMediaAndGraphSurviveWireRoundTrip() throws {
        var definition = graph()
        definition.nodes[1].input = .init(text: "$review-changes\n检查功能、边界和测试。", attachmentIDs: [UUID()])
        definition.nodes[3].allowsFinish = true
        definition.loop = .init(finalNodeID: definition.nodes[3].id)
        let data = try JSONEncoder().encode(definition)
        #expect(try JSONDecoder().decode(AgentWorkflowDefinition.self, from: data) == definition)
    }

    @Test
    func creationDestinationIsOptionalAndUsesStableSessionIdentity() throws {
        var definition = graph()
        let oldData = try JSONEncoder().encode(definition)
        #expect(try JSONDecoder().decode(AgentWorkflowDefinition.self, from: oldData).creationSession == nil)
        let identity = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        definition.creationSession = .init(identity)
        #expect(try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONEncoder().encode(definition)) == definition)
        var moved = identity
        moved.windowID = UUID()
        moved.paneID = UUID()
        #expect(AgentWorkflowSessionReference(moved) == definition.creationSession)
        moved.serverID = "replacement-server"
        #expect(AgentWorkflowSessionReference(moved) != definition.creationSession)
    }

    @Test
    func legacyAgentNodesAndContentNodesRoundTrip() throws {
        let node = AgentWorkflowNode(name: "Developer", agentInstanceID: UUID())
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(node)) as? [String: Any])
        legacy.removeValue(forKey: "kind")
        #expect(try JSONDecoder().decode(AgentWorkflowNode.self, from: JSONSerialization.data(withJSONObject: legacy)) == node)
        let content = AgentWorkflowNode(name: "Review instructions", content: .init(text: "$review-changes", attachmentIDs: [UUID()]))
        #expect(try JSONDecoder().decode(AgentWorkflowNode.self, from: JSONEncoder().encode(content)) == content)
        let definition = AgentWorkflowDefinition(name: "Content", hostID: UUID(), nodes: [content], edges: [], entryNodeID: content.id)
        try definition.validate()
        #expect(definition.agentInstanceIDs.isEmpty)
    }

    @Test(arguments: ["content-binding", "content-finish", "missing-agent"])
    func nodeKindsEnforceIdentityAndFinishPermissions(scenario: String) {
        var node = AgentWorkflowNode(name: "Content", content: .init())
        switch scenario {
        case "content-binding": node.agentInstanceID = UUID()
        case "content-finish": node.allowsFinish = true
        default:
            node = .init(name: "Agent", agentInstanceID: UUID())
            node.agentInstanceID = nil
        }
        let definition = AgentWorkflowDefinition(name: "Invalid", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id)
        #expect(throws: AgentWorkflowError.self) { try definition.validate() }
    }

    @Test
    func protectedApprovedActionForbidsContinuationTakeoverWhileKeepingStepTurnValidationCompatible() throws {
        let hostID = UUID()
        let publisher = AgentWorkflowInstance(
            hostID: hostID, pluginID: "antigravity", processID: 42, processRuntimeID: "rt-1",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: UUID().uuidString, displayName: "Publisher", workingDirectory: "/work",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let action = AgentWorkflowNode(name: "Publish", agentInstanceID: publisher.id, input: .init(text: "Publish release"))
        var definition = AgentWorkflowDefinition(name: "Release", hostID: hostID, nodes: [action], edges: [], entryNodeID: action.id)
        try definition.insertApproval(before: action.id)
        let run = AgentWorkflowRun(definition: definition, instances: [publisher], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        let callID = UUID()
        var call = AgentWorkflowInvocation(
            id: callID, nodeID: action.id, round: 1,
            delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: publisher.id, sources: [], input: .init(text: "Publish")),
            createdAt: Date()
        )
        call.nativeTurnID = "step-1"
        call.interruptedTurnID = "step-1"
        call.checkInPending = true
        call.pendingCheckInPrompt = "Check progress"
        #expect(definition.requiresApproval(action.id))
        #expect(!run.isMultiTurnStep(for: call))
        #expect(!run.allowsStepContinuation(for: call))
        #expect(!run.acceptsStepContinuation(for: call, submittedText: "Check progress"))
        #expect(!run.acceptsStepContinuation(for: call, submittedText: "Human follow-up"))
        #expect(run.allowsStepTurn(for: call))
        var paneRun = run
        paneRun.status = .paused
        call.status = .running
        paneRun.invocations = [call]
        #expect(AgentWorkflowPaneStatus(run: paneRun, hostID: hostID, paneID: publisher.workspacePane.paneID).canContinueInterruptedStep == nil)
    }

    @Test
    func defaultLoopAndScenarioRoundLimitsMatchV5TableAndDecodeLegacyValues() throws {
        #expect(AgentWorkflowLoop.defaultMaximumRounds == 20)
        #expect(AgentWorkflowLoop(finalNodeID: UUID()).maximumRounds == 20)
        #expect(AgentWorkflowScenario.currentVersion == 6)
        #expect(AgentWorkflowScenario.feature.defaultMaximumRounds() == 30)
        #expect(AgentWorkflowScenario.bugfix.defaultMaximumRounds() == 20)
        #expect(AgentWorkflowScenario.refactor.defaultMaximumRounds() == 20)
        #expect(AgentWorkflowScenario.performance.defaultMaximumRounds() == 20)
        #expect(AgentWorkflowScenario.hotfix.defaultMaximumRounds() == 10)
        #expect(AgentWorkflowScenario.release.defaultMaximumRounds() == nil)
        #expect(AgentWorkflowScenario.release.defaultMaximumRounds(publish: true) == 10)
        #expect(AgentWorkflowScenario.investigation.defaultMaximumRounds() == nil)
        #expect(AgentWorkflowScenario.codeReview.defaultMaximumRounds() == nil)

        for legacyRounds in [2, 3, 5] {
            let original = AgentWorkflowLoop(finalNodeID: UUID(), maximumRounds: legacyRounds)
            let decoded = try JSONDecoder().decode(AgentWorkflowLoop.self, from: JSONEncoder().encode(original))
            #expect(decoded.maximumRounds == legacyRounds)
        }
    }
}
