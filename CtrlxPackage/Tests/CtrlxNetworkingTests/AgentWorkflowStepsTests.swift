import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentWorkflowStepsTests {
    private func sample() -> AgentWorkflowDefinition {
        var definition = AgentWorkflowDefinition(name: "Develop and review", hostID: UUID(), nodes: [], edges: [], entryNodeID: UUID(), initialInput: .init(text: "Implement the original task", attachmentIDs: [UUID()]))
        AgentWorkflowReviewTemplate.apply(to: &definition, developerID: UUID(), reviewerID: UUID())
        return definition
    }

    @Test
    func oldNodesDefaultToReplyCompletionAndNewPromptsDescribeOnlySelectedMode() throws {
        let definition = sample()
        var raw = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(definition.nodes[0])) as? [String: Any])
        raw.removeValue(forKey: "completion")
        let old = try JSONDecoder().decode(AgentWorkflowNode.self, from: JSONSerialization.data(withJSONObject: raw))
        #expect(old.completion == .replyEnded)
        for node in definition.nodes {
            let prompt = AgentWorkflowPrompt.preview(definition: definition, node: node, round: 1).text
            #expect(prompt.contains("ctrlx workflow complete-step") == (node.completion == .explicit))
        }
    }

    @Test
    func templateUsesTwoParticipantsAndRepeatsOnlyTheReviewRepairSection() throws {
        let definition = sample()
        try definition.validate()
        #expect(definition.nodes.map(\.name) == ["Prepare", "Initial development", "Review", "Judge findings", "Repair", "Commit"])
        #expect(definition.nodes.map(\.completion) == [.explicit, .explicit, .replyEnded, .explicit, .explicit, .replyEnded])
        #expect(definition.nodes.map(\.allowsFinish) == [false, true, true, false, false, false])
        #expect(definition.nodes.allSatisfy { $0.kind == .agent })
        #expect(definition.agents.map(\.name) == ["Developer", "Reviewer"])
        #expect(definition.agentInstanceIDs.count == 2)
        #expect(definition.nodes.filter { $0.agentInstanceID == definition.agents[0].id }.count == 5)
        #expect(definition.activeNodeIDs(round: 1).count == 5)
        #expect(definition.entryNodeID == definition.nodes[0].id)
        #expect(definition.activeNodeIDs(round: 2) == Set(definition.nodes[2...4].map(\.id)))
        #expect(definition.entryNodeID(round: 2) == definition.nodes[2].id)
        #expect(definition.loop?.includesResult == true)
        #expect(definition.loop?.maximumRounds == 100)
        #expect(definition.loop?.finalNodeID == definition.nodes[4].id)
        #expect(definition.loopExit == .init(source: definition.nodes[2].id, target: definition.nodes[5].id))
        #expect(definition.afterLoopNodeIDs == [definition.nodes[5].id])
        #expect(Set(definition.edges) == [
            .init(source: definition.nodes[0].id, target: definition.nodes[1].id),
            .init(source: definition.nodes[1].id, target: definition.nodes[2].id),
            .init(source: definition.nodes[2].id, target: definition.nodes[3].id),
            .init(source: definition.nodes[3].id, target: definition.nodes[4].id, includesResult: false),
            .init(source: definition.nodes[2].id, target: definition.nodes[5].id),
        ])
        #expect(try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONEncoder().encode(definition)) == definition)
    }

    @Test
    func templatePreparesBeforeDevelopmentAndCommitsAfterApprovalWithGenericInstructions() {
        let definition = sample()
        let prepare = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[0], round: 1).text
        #expect(prepare.contains("primary working tree") && prepare.contains("linked worktree") && prepare.contains("merge main"))
        let review = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[2], round: 1).text
        #expect(review.contains("Review the current implementation and tests"))
        #expect(review.contains("this workflow's changes only"))
        #expect(review.contains("never modify or write files"))
        #expect(review.contains("reachable edge/concurrency/state/failure bugs"))
        #expect(review.contains("skip unreachable hypotheticals"))
        #expect(review.contains("provide concrete reproduction steps for Repair"))
        #expect(review.contains("focus on open findings and regressions from the latest repair"))
        #expect(review.contains("never re-block on a Rejected finding without new evidence"))
        #expect(review.contains("no P2 or higher-priority findings"))
        #expect(review.contains("ctrlx workflow exit-loop") && review.contains("continue to Commit"))
        #expect(!review.contains("ctrlx workflow finish"))
        #expect(definition.nodes[3].input.text.contains("skip builds and broad test runs"))
        #expect(definition.nodes[3].input.text.contains("sibling paths to close together"))
        #expect(definition.nodes[3].input.text.contains("List Accepted, Rejected and Needs context findings") || definition.nodes[3].input.text.contains("list Accepted, Rejected and Needs context findings"))
        #expect(definition.nodes[3].input.text.contains("2 consecutive rounds"))
        #expect(definition.nodes[4].input.text.contains("Fix the Accepted findings"))
        #expect(definition.nodes[4].input.text.contains("close sibling paths in one pass"))
        #expect(definition.nodes[4].input.text.contains("one consolidated affected regression"))
        #expect(definition.nodes[4].input.text.contains("Rejected, Needs context or user-ruled"))
        #expect(definition.nodes.allSatisfy { !$0.input.text.localizedCaseInsensitiveContains("skill") })
        let commit = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[5], round: 1).text
        #expect(commit.contains("Answer from Review") && !commit.contains("Initial task:"))
    }

    @Test(arguments: [
        "使用 $review-changes 审查当前工作区。直至没有P3及以上问题项就退出workflow。",
        "使用 $review-changes 审查当前工作区，评审报告保存为review.md，直至没有P3及以上问题项就退出workflow。",
    ])
    func reviewTaskKeepsReportAndCompletionInstructionsTogether(_ task: String) throws {
        var definition = sample()
        definition.nodes[2].input.text = task
        let saved = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONEncoder().encode(definition))
        #expect(saved.nodes[2].input.text == task)
        for round in [1, 2] {
            for node in saved.nodes {
                let input = AgentWorkflowPrompt.preview(definition: saved, node: node, round: round)
                #expect(input.text.contains(task) == (node.id == saved.nodes[2].id))
            }
        }
    }

    @Test
    func crossRoleInputsIncludeUpstreamOutputAndSameRoleWaitOnlyKeepsContext() {
        let definition = sample()
        let prepare = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[0], round: 1)
        #expect(!prepare.text.contains("Initial task:") && prepare.attachmentIDs.isEmpty)
        let initial = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[1], round: 1)
        #expect(initial.text.contains(definition.initialInput.text))
        #expect(initial.attachmentIDs == definition.initialInput.attachmentIDs)
        #expect(initial.text.contains("Answer from Prepare (round 1)"))
        for round in [1, 2] {
            let review = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[2], round: round)
            #expect(review.text.contains("Review the current implementation"))
            #expect(!review.text.contains("Initial task:") && !review.text.contains("Content from"))
            let source = round == 1 ? "Initial development (round 1)" : "Repair (round 1)"
            #expect(review.text.contains("Answer from \(source)"))
            #expect(review.attachmentIDs.isEmpty)
        }
        let judge = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[3], round: 1)
        #expect(judge.text.contains("Answer from Review (round 1)"))
        #expect(!judge.text.contains("Initial task:"))
        let repair = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[4], round: 1)
        #expect(repair.text.contains("Fix the Accepted findings"))
        #expect(!repair.text.contains("Initial task:") && !repair.text.contains("Answer from") && !repair.text.contains("Content from"))
        #expect(repair.attachmentIDs.isEmpty)
    }

    @Test(arguments: ["parallel-agent", "duplicate-participant", "unknown-participant", "unknown-loop-entry", "external-loop-dependency", "duplicate-edge-mode"])
    func invalidStepConfigurationsFailBeforeAnyTerminalInput(scenario: String) {
        var definition = sample()
        let nodes = definition.nodes
        switch scenario {
        case "parallel-agent": definition.edges.removeAll { $0.source == nodes[3].id && $0.target == nodes[4].id }
            definition.edges.append(.init(source: nodes[2].id, target: nodes[4].id))
        case "duplicate-participant":
            let participant = definition.agents[0]
            definition.participants?.append(participant)
        case "unknown-participant": definition.nodes[3].agentInstanceID = UUID()
        case "unknown-loop-entry": definition.loop?.entryNodeID = UUID()
        case "external-loop-dependency": definition.edges.append(.init(source: nodes[0].id, target: nodes[4].id))
        default: definition.edges.append(.init(source: nodes[1].id, target: nodes[2].id, includesResult: false))
        }
        #expect(throws: AgentWorkflowError.self) { try definition.validate() }
    }

    @Test
    func legacyConfigurationsKeepTheirOriginalInputAndLoopPolicies() throws {
        let a = AgentWorkflowNode(name: "A", agentInstanceID: UUID()), b = AgentWorkflowNode(name: "B", agentInstanceID: UUID())
        let definition = AgentWorkflowDefinition(name: "Legacy", hostID: UUID(), nodes: [a, b], edges: [.init(source: a.id, target: b.id)], entryNodeID: a.id, initialInput: .init(text: "Initial", attachmentIDs: [UUID()]), loop: .init(finalNodeID: b.id))
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(definition)) as? [String: Any])
        var edges = try #require(json["edges"] as? [[String: Any]])
        edges[0].removeValue(forKey: "includesResult")
        json["edges"] = edges
        var loop = try #require(json["loop"] as? [String: Any])
        loop.removeValue(forKey: "includesResult")
        json["loop"] = loop
        let old = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONSerialization.data(withJSONObject: json))
        try old.validate()
        #expect(!old.usesSteps && old.participants == nil)
        #expect(old.initialTask(for: a) == .textAndAttachments && old.initialTask(for: b) == .text)
        #expect(old.entryNodeID(round: 2) == a.id && old.loop?.includesResult == true && old.edges[0].includesResult)
        #expect(AgentWorkflowPrompt.preview(definition: old, node: b, round: 1).attachmentIDs.isEmpty)
        #expect(AgentWorkflowPrompt.preview(definition: old, node: a, round: 2).text.contains("Answer from B"))
    }
}
