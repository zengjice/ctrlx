import CtrlxLoopbackTestSupport
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCore

struct AgentWorkflowReorderingTests {
    private func sequence() -> AgentWorkflowDefinition {
        let nodes = ["First", "Middle", "Last"].map { AgentWorkflowNode(name: $0, content: .init(text: $0)) }
        return .init(name: "Sequence", hostID: UUID(), nodes: nodes, edges: [
            .init(source: nodes[0].id, target: nodes[1].id), .init(source: nodes[1].id, target: nodes[2].id),
        ], entryNodeID: nodes[0].id)
    }

    private func reviewLoop() -> AgentWorkflowDefinition {
        var definition = AgentWorkflowDefinition(name: "Review loop", hostID: UUID(), nodes: [], edges: [], entryNodeID: UUID())
        TestReviewLoopDefinition.apply(to: &definition, developerID: UUID(), reviewerID: UUID())
        return definition
    }

    @Test
    func movingTheFirstStepToTheEndChangesExecutionAndPreservesStepContent() throws {
        var definition = sequence()
        let original = definition
        try definition.moveStep(original.nodes[0].id, to: 2)
        #expect(definition.nodes == [original.nodes[1], original.nodes[2], original.nodes[0]])
        #expect(definition.entryNodeID == original.nodes[1].id)
        #expect(Set(definition.edges) == [
            .init(source: original.nodes[1].id, target: original.nodes[2].id),
            .init(source: original.nodes[2].id, target: original.nodes[0].id),
        ])
        try AgentWorkflowWire.validate(definition)
    }

    @Test
    func aNewStepCanBeInsertedBetweenExistingStepsAndKeepWaitOnlyInput() throws {
        var definition = sequence()
        let original = definition
        definition.edges[0].includesResult = false
        let added = AgentWorkflowNode(name: "Inserted", content: .init(text: "$check"))
        definition.appendStep(added)
        try definition.moveStep(added.id, to: 1)
        #expect(definition.nodes == [original.nodes[0], added, original.nodes[1], original.nodes[2]])
        #expect(definition.upstream(of: added.id).map(\.id) == [original.nodes[0].id])
        #expect(definition.connectionMode(from: original.nodes[0].id, to: added.id) == .completionOnly)
        #expect(definition.upstream(of: original.nodes[1].id).map(\.id) == [added.id])
        #expect(definition.terminalSteps.map(\.id) == [original.nodes[2].id])
    }

    @Test
    func insertionBeforeAJoinPreservesBothBranches() throws {
        let nodes = ["Start", "Left", "Right", "Join", "New"].map { AgentWorkflowNode(name: $0, content: .init(text: $0)) }
        var definition = AgentWorkflowDefinition(name: "Branches", hostID: UUID(), nodes: nodes, edges: [
            .init(source: nodes[0].id, target: nodes[1].id), .init(source: nodes[0].id, target: nodes[2].id),
            .init(source: nodes[1].id, target: nodes[3].id), .init(source: nodes[2].id, target: nodes[3].id, includesResult: false),
            .init(source: nodes[3].id, target: nodes[4].id),
        ], entryNodeID: nodes[0].id)
        try definition.moveStep(nodes[4].id, to: 3)
        #expect(Set(definition.upstream(of: nodes[4].id).map(\.id)) == [nodes[1].id, nodes[2].id])
        #expect(definition.upstream(of: nodes[3].id).map(\.id) == [nodes[4].id])
        #expect(definition.connectionMode(from: nodes[2].id, to: nodes[4].id) == .completionOnly)
        #expect(definition.edges.filter { $0.source == nodes[0].id }.count == 2)
        try AgentWorkflowWire.validate(definition)
    }

    @Test(arguments: [false, true], [0, 2])
    func movingMixedBranchesKeepsConnectionTypesIndependentOfEdgeOrder(reverseEdges: Bool, destination: Int) throws {
        let nodes = ["A", "B", "C", "D", "E"].map { AgentWorkflowNode(name: $0, content: .init(text: $0)) }
        let edges: [AgentWorkflowEdge] = [
            .init(source: nodes[0].id, target: nodes[1].id),
            .init(source: nodes[1].id, target: nodes[2].id),
            .init(source: nodes[1].id, target: nodes[3].id, includesResult: false),
            .init(source: nodes[2].id, target: nodes[4].id), .init(source: nodes[3].id, target: nodes[4].id),
        ]
        var definition = AgentWorkflowDefinition(name: "Mixed branches", hostID: UUID(), nodes: nodes, edges: reverseEdges ? edges.reversed() : edges, entryNodeID: nodes[0].id)
        try AgentWorkflowWire.validate(definition)
        try definition.moveStep(nodes[1].id, to: destination)
        let expected: [AgentWorkflowEdge] = [
            .init(source: nodes[0].id, target: nodes[2].id),
            .init(source: nodes[2].id, target: nodes[4].id), .init(source: nodes[3].id, target: nodes[4].id),
        ] + (destination == 2 ? [
            .init(source: nodes[0].id, target: nodes[1].id),
            .init(source: nodes[1].id, target: nodes[3].id, includesResult: false),
        ] : [
            .init(source: nodes[1].id, target: nodes[0].id),
            .init(source: nodes[0].id, target: nodes[3].id, includesResult: false),
        ])
        #expect(Set(definition.edges) == Set(expected))
        #expect(definition.nodes[destination].id == nodes[1].id)
        try AgentWorkflowWire.validate(definition)
    }

    @Test(arguments: [false, true], [false, true])
    func movingToEndPreservesExistingIncomingAndOutgoingTypes(hasSuccessor: Bool, reverseEdges: Bool) throws {
        let nodes = ["A", "B", "C", "D"].map { AgentWorkflowNode(name: $0, content: .init(text: $0)) }
        let edges: [AgentWorkflowEdge] = [
            .init(source: nodes[0].id, target: nodes[2].id),
            .init(source: nodes[2].id, target: nodes[1].id, includesResult: false),
        ] + (hasSuccessor ? [.init(source: nodes[1].id, target: nodes[3].id)] : [])
        var definition = AgentWorkflowDefinition(
            name: "Display order differs", hostID: UUID(),
            nodes: hasSuccessor ? [nodes[0], nodes[1], nodes[3], nodes[2]] : Array(nodes.prefix(3)),
            edges: reverseEdges ? edges.reversed() : edges, entryNodeID: nodes[0].id
        )
        try AgentWorkflowWire.validate(definition)
        try definition.moveStep(nodes[1].id, to: definition.nodes.count - 1)
        #expect(definition.nodes.last?.id == nodes[1].id)
        #expect(Set(definition.edges) == Set(edges))
        try AgentWorkflowWire.validate(definition)
    }

    @Test
    func movingBeforeAnExistingSuccessorPreservesTheOriginalIncomingType() throws {
        let nodes = ["A", "B", "C"].map { AgentWorkflowNode(name: $0, content: .init(text: $0)) }
        let edges: [AgentWorkflowEdge] = [
            .init(source: nodes[0].id, target: nodes[1].id),
            .init(source: nodes[1].id, target: nodes[2].id, includesResult: false),
        ]
        var definition = AgentWorkflowDefinition(name: "Display order differs", hostID: UUID(), nodes: [nodes[0], nodes[2], nodes[1]], edges: edges, entryNodeID: nodes[0].id)
        try AgentWorkflowWire.validate(definition)
        try definition.moveStep(nodes[1].id, to: 1)
        #expect(definition.nodes == nodes)
        #expect(Set(definition.edges) == Set(edges))
        try AgentWorkflowWire.validate(definition)
    }

    @Test(arguments: Array(0...6))
    func aNewStepCanBeInsertedAcrossLoopPhases(destination: Int) throws {
        var definition = reviewLoop()
        let original = definition
        let added = AgentWorkflowNode(name: "New check", content: .init(text: "Check before handoff"))
        definition.appendStep(added)
        try definition.moveStep(added.id, to: destination)
        #expect(definition.nodes[destination] == added)
        #expect(definition.nodes.filter { $0.id != added.id } == original.nodes)
        #expect(definition.loop?.finalNodeID == original.loop?.finalNodeID)
        #expect(definition.loop?.entryNodeID == original.loop?.entryNodeID)
        #expect(definition.loopExit?.source == original.loopExit?.source)
        if destination == 5 {
            #expect(definition.loop?.exitNodeID == added.id)
        }
        try AgentWorkflowWire.validate(definition)
    }

    @Test
    func repeatedMovesIntoTheLoopMatchDirectInsertion() throws {
        var direct = reviewLoop()
        let added = AgentWorkflowNode(name: "New check", content: .init(text: "Check"))
        direct.appendStep(added)
        var incremental = direct
        try direct.moveStep(added.id, to: 4)
        for destination in [6, 5, 4] {
            try incremental.moveStep(added.id, to: destination)
        }
        #expect(incremental.nodes == direct.nodes)
        #expect(Set(incremental.edges) == Set(direct.edges))
        #expect(incremental.loop == direct.loop)
        #expect(incremental.afterLoopNodeIDs == direct.afterLoopNodeIDs)
    }

    @Test
    func movingTheReviewerKeepsItsApprovalAuthorityInsideTheLoop() throws {
        var definition = reviewLoop()
        let original = definition
        let reviewer = original.nodes[2]
        try definition.moveStep(reviewer.id, to: 3)
        #expect(definition.nodes[3] == reviewer)
        #expect(definition.loop?.entryNodeID == original.nodes[3].id)
        #expect(definition.loopExit == original.loopExit)
        try AgentWorkflowWire.validate(definition)
    }

    @Test
    func invalidMovesAreAtomicAndDoNotRemoveApprovalOrBranches() throws {
        var definition = reviewLoop()
        let original = definition
        #expect(throws: AgentWorkflowError.self) { try definition.moveStep(original.nodes[2].id, to: 0) }
        #expect(definition == original)
        let nodes = ["Start", "Left", "Right"].map { AgentWorkflowNode(name: $0, content: .init()) }
        definition = .init(name: "Branches", hostID: UUID(), nodes: nodes, edges: [
            .init(source: nodes[0].id, target: nodes[1].id), .init(source: nodes[0].id, target: nodes[2].id),
        ], entryNodeID: nodes[0].id)
        let branched = definition
        #expect(throws: AgentWorkflowError.self) { try definition.moveStep(nodes[0].id, to: 2) }
        #expect(definition == branched)
    }

    @Test(arguments: ["", " \t\u{3000} ", "  " + String(repeating: "a", count: AgentWorkflowWire.maximumNameBytes) + "  "])
    func unnamedWhitespaceAndPaddedDraftsMatchNamedTemplateReordering(rawName: String) throws {
        let hostID = UUID()
        var templates = try AgentWorkflowScenario.allCases.map { try $0.definition(hostID: hostID) }
        templates.append(reviewLoop())

        var checkedValid = 0
        var checkedInvalid = 0
        for titled in templates where titled.nodes.count >= 2 {
            var draft = titled
            draft.name = rawName
            for origin in titled.nodes.indices {
                for destination in titled.nodes.indices where origin != destination {
                    var expected = titled
                    let titledAllowed: Bool
                    do {
                        try expected.moveStep(titled.nodes[origin].id, to: destination)
                        titledAllowed = true
                    } catch {
                        titledAllowed = false
                    }

                    var actual = draft
                    if titledAllowed {
                        checkedValid += 1
                        try actual.moveStep(draft.nodes[origin].id, to: destination)
                        #expect(actual.name == rawName)
                        #expect(actual.nodes == expected.nodes)
                        #expect(Set(actual.edges) == Set(expected.edges))
                        #expect(actual.entryNodeID == expected.entryNodeID)
                        #expect(actual.loop == expected.loop)
                        // Wire validation remains strict on raw untrimmed/empty draft names until saved.
                        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(actual) }
                    } else {
                        checkedInvalid += 1
                        #expect(throws: AgentWorkflowError.self) { try actual.moveStep(draft.nodes[origin].id, to: destination) }
                        #expect(actual == draft)
                    }
                }
            }
        }
        #expect(checkedValid > 0 && checkedInvalid > 0)
    }

    @Test
    func unnamedTemplateSupportsAppendingAndMovingANewStep() throws {
        var definition = try AgentWorkflowScenario.feature.definition(hostID: UUID())
        definition.name = ""
        let added = AgentWorkflowNode(name: "New check", content: .init(text: "Verify edge cases"))
        definition.appendStep(added)
        try definition.moveStep(added.id, to: 1)
        #expect(definition.name.isEmpty)
        #expect(definition.nodes[1] == added)
        #expect(throws: AgentWorkflowError.self) { try AgentWorkflowWire.validate(definition) }
    }
}
