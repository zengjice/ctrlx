import Foundation

public enum AgentWorkflowReviewTemplate {
    public static func apply(to definition: inout AgentWorkflowDefinition) {
        apply(to: &definition, developerID: UUID(), reviewerID: UUID())
        definition.usesRoles = true
        definition.agentTargets = nil
    }

    public static func apply(to definition: inout AgentWorkflowDefinition, developerID: UUID, reviewerID: UUID) {
        let prepare = AgentWorkflowNode(name: "Prepare", agentInstanceID: developerID, input: .init(text: """
        If you are in the primary working tree, merge the commits from each other worktree's branch into the current branch separately.
        If you are in a linked worktree, merge main into your current branch.
        Preserve uncommitted changes and report the result.
        """), initialTask: .omit, completion: .explicit)
        let develop = AgentWorkflowNode(name: "Initial development", agentInstanceID: developerID, allowsFinish: true, initialTask: .textAndAttachments, completion: .explicit)
        let review = AgentWorkflowNode(
            name: "Review", agentInstanceID: reviewerID,
            input: .init(text: """
            Review the current implementation and tests for this workflow's changes only. Check sibling or bypass paths for shared logic or rules, verify the current work isn't already right, and report numbered P1–P3 findings with location, trigger and evidence. Do not modify files.

            On follow-up rounds, keep original IDs, never re-block on a Rejected finding without new evidence, and honor user rulings. When no P2 or higher-priority findings remain, approve the loop exit using the provided command to continue to Commit. Otherwise provide the findings for the Developer to judge.
            """), allowsFinish: true, initialTask: .omit
        )
        let judge = AgentWorkflowNode(
            name: "Judge findings", agentInstanceID: developerID,
            input: .init(text: """
            Check the Reviewer's findings against actual evidence and contracts, assessing each issue and proposed fix separately. Keep original IDs and list Accepted, Rejected and Needs context findings with brief reasons, plus verification and a preserved path for shared changes.
            Only judge the findings in this turn. Do not fix them yet. If the same finding stays Rejected or Needs context for 2 consecutive rounds, or needs a user decision, do not complete—summarize both sides and ask the user to rule; otherwise complete and hand off.
            """), initialTask: .omit, completion: .explicit
        )
        let repair = AgentWorkflowNode(name: "Repair", agentInstanceID: developerID, input: .init(text: """
        Fix the Accepted findings from your preceding judgment using minimal root-cause changes; combine shared causes and check sibling paths on repeats. Run the relevant checks plus a preserved path for shared changes, and report back by ID with fixes, checks and concise reasons for any Rejected, Needs context or user-ruled items (without edits if none were accepted).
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
