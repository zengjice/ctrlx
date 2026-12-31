import CtrlxNetworking
import Foundation

/// Test-only 6-step loop fixture kept after removing `AgentWorkflowReviewTemplate`
/// from production code so graph-editing, reordering, diagram, and editor UI tests
/// continue verifying the same loop/after-loop invariants.
public enum TestReviewLoopDefinition {
    public static func apply(to definition: inout AgentWorkflowDefinition, developerID: UUID, reviewerID: UUID) {
        let prepare = AgentWorkflowNode(name: "Prepare", agentInstanceID: developerID, input: .init(text: "Prepare workspace."), initialTask: .omit, completion: .explicit)
        let develop = AgentWorkflowNode(name: "Initial development", agentInstanceID: developerID, allowsFinish: true, initialTask: .textAndAttachments, completion: .explicit)
        let review = AgentWorkflowNode(name: "Review", agentInstanceID: reviewerID, input: .init(text: "Review changes."), allowsFinish: true, initialTask: .omit)
        let judge = AgentWorkflowNode(name: "Judge findings", agentInstanceID: developerID, input: .init(text: "Judge findings."), initialTask: .omit, completion: .explicit)
        let repair = AgentWorkflowNode(name: "Repair", agentInstanceID: developerID, input: .init(text: "Fix accepted findings."), initialTask: .omit, completion: .explicit)
        let commit = AgentWorkflowNode(name: "Commit", agentInstanceID: developerID, input: .init(text: "Commit reviewed changes."), initialTask: .omit)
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
