import CtrlxLoopbackTestSupport
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCore

struct AgentWorkflowDiagramLayoutTests {
    @Test
    func branchesAreSeparatedAndJoinsFollowTheirInputs() throws {
        let nodes = ["Start", "Left", "Right", "Join"].map { AgentWorkflowNode(name: $0, content: .init()) }
        let definition = AgentWorkflowDefinition(name: "Branches", hostID: UUID(), nodes: nodes, edges: [
            .init(source: nodes[0].id, target: nodes[1].id), .init(source: nodes[0].id, target: nodes[2].id),
            .init(source: nodes[1].id, target: nodes[3].id), .init(source: nodes[2].id, target: nodes[3].id, includesResult: false),
        ], entryNodeID: nodes[0].id)
        let layout = AgentWorkflowDiagramLayout(definition: definition)
        let left = try #require(layout.frames[nodes[1].id]), right = try #require(layout.frames[nodes[2].id])
        #expect(left.minX == right.minX && !left.intersects(right))
        #expect(try #require(layout.frames[nodes[0].id]).maxX < left.minX)
        #expect(try #require(layout.frames[nodes[3].id]).minX > right.maxX)
        #expect(layout.connections.last?.kind == .completionOnly)
        #expect(AgentWorkflowDiagramLayout(definition: definition).frames == layout.frames)
    }

    @Test
    func loopApprovalAndReturnRemainDistinctFromTheFinalPhase() throws {
        var definition = AgentWorkflowDefinition(name: "Review", hostID: UUID(), nodes: [], edges: [], entryNodeID: UUID())
        TestReviewLoopDefinition.apply(to: &definition, developerID: UUID(), reviewerID: UUID())
        let layout = AgentWorkflowDiagramLayout(definition: definition)
        let after = definition.afterLoopNodeIDs
        let bodyRight = try #require(layout.frames.filter { !after.contains($0.key) }.values.map(\.maxX).max())
        #expect(layout.frames.filter { after.contains($0.key) }.values.allSatisfy { $0.minX > bodyRight })
        let approval = try #require(layout.connections.first { $0.kind == .approval })
        #expect(approval.source == definition.loopExit?.source && approval.target == definition.loop?.exitNodeID)
        let repeated = try #require(layout.connections.first { $0.kind == .repeatLoop })
        #expect(repeated.source == definition.loop?.finalNodeID && repeated.target == definition.loop?.entryNodeID)
        #expect(layout.frames.values.allSatisfy { $0.minY > 0 && $0.maxY < layout.size.height })
    }

    @Test(arguments: [false, true])
    func unfinishedDraftsAndCyclesStayVisibleWithoutOverlapping(cycle: Bool) {
        let nodes = ["One", "Two", "Unconnected"].map { AgentWorkflowNode(name: $0, content: .init()) }
        let edges: [AgentWorkflowEdge] = cycle ? [.init(source: nodes[0].id, target: nodes[1].id), .init(source: nodes[1].id, target: nodes[0].id)] : []
        let definition = AgentWorkflowDefinition(name: "Draft", hostID: UUID(), nodes: nodes, edges: edges, entryNodeID: nodes[0].id)
        let layout = AgentWorkflowDiagramLayout(definition: definition, nodeSize: CGSize(width: 220, height: 120))
        #expect(layout.frames.count == nodes.count && layout.size.width.isFinite && layout.size.height.isFinite)
        for (index, frame) in Array(layout.frames.values).enumerated() {
            #expect(Array(layout.frames.values).dropFirst(index + 1).allSatisfy { !frame.intersects($0) })
        }
    }
}
