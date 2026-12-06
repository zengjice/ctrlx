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
}
