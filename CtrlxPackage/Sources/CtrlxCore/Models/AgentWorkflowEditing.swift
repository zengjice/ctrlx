import CtrlxNetworking
import Foundation

package enum AgentWorkflowConnectionMode: String, CaseIterable, Sendable {
    case none = "No connection"
    case completionOnly = "Completion only"
    case output = "Output and attachments"
}

extension AgentWorkflowDefinition {
    package func participantID(for instance: AgentWorkflowInstance, in instances: [AgentWorkflowInstance]) -> UUID? {
        agents.first(where: { self.instance(for: $0.id, in: instances)?.agentID == instance.agentID })?.id
    }

    @discardableResult
    package mutating func addAgent(_ instance: AgentWorkflowInstance, in instances: [AgentWorkflowInstance]) -> UUID {
        if let id = participantID(for: instance, in: instances) {
            return id
        }
        let id = UUID()
        participants = agents + [.init(agentInstanceID: id, name: AgentWorkflowWire.boundedName(instance.displayName))]
        agentTargets = agentTargets ?? [:]
        agentTargets?[id] = instance.target
        return id
    }

    package func duplicated() -> Self {
        duplicated(applying: nil)
    }

    package func duplicated(applying presetOptions: AgentWorkflowPresetOptions?) -> Self {
        var original: Self
        if isReadOnlyBuiltIn, let scenario = builtInScenario {
            let normalized = try? presetOptions?.normalized(for: scenario)
            original = (try? scenario.builtInDefinition(hostID: hostID, options: normalized)) ?? self
        } else {
            original = self
        }
        original.migrateToRoles(from: [])
        let steps = original.nodes.map { node in
            var step = node
            step.modelSelection = nil
            step.input.attachmentIDs = []
            return step
        }
        var copy = Self(
            name: AgentWorkflowWire.boundedName("Copy of \(original.name)"), hostID: original.hostID,
            nodes: steps, edges: original.edges, entryNodeID: original.entryNodeID,
            loop: original.loop, participants: original.agents
        )
        copy.usesRoles = true
        copy.tags = original.tags
        copy.template = original.template
        copy.isBuiltIn = nil
        return copy
    }

    @discardableResult
    package mutating func addRole(name: String? = nil) -> UUID {
        let id = UUID()
        participants = agents + [.init(agentInstanceID: id, name: name ?? "Role \(agents.count + 1)")]
        usesRoles = true
        return id
    }

    package var terminalSteps: [AgentWorkflowNode] {
        let sources = Set(edges.map(\.source))
        return nodes.filter { !sources.contains($0.id) }
    }

    package var appendAfterSteps: [AgentWorkflowNode] {
        let afterLoop = afterLoopNodeIDs
        return terminalSteps.filter { afterLoop.isEmpty || afterLoop.contains($0.id) }
    }

    /// Appending continues after every current branch, independent of display order.
    package mutating func appendStep(_ node: AgentWorkflowNode, afterLoopFrom source: UUID? = nil) {
        if let source, loop != nil, loop?.exitNodeID == nil {
            nodes.append(node)
            edges.append(.init(source: source, target: node.id))
            loop?.exitNodeID = node.id
            return
        }
        let previous = appendAfterSteps
        if nodes.isEmpty {
            entryNodeID = node.id
        }
        nodes.append(node)
        edges += previous.map { .init(source: $0.id, target: node.id) }
        if loop != nil, loop?.exitNodeID == nil {
            loop?.finalNodeID = node.id
        }
    }

    /// Relocate a step by splicing its old neighbors together, then inserting it at the new position.
    package mutating func moveStep(_ id: UUID, to destination: Int) throws {
        guard let origin = nodes.firstIndex(where: { $0.id == id }), nodes.indices.contains(destination), origin != destination else { return }
        var moved = self
        let exit = loopExit
        let incoming = edges.filter { $0.target == id && $0 != exit }
        let outgoing = edges.filter { $0.source == id && $0 != exit }
        if entryNodeID == id {
            guard outgoing.count == 1 else { throw AgentWorkflowError("The first step must have a single next step before it can be moved.") }
            moved.entryNodeID = outgoing[0].target
        }
        if loop?.entryNodeID == id {
            guard outgoing.count == 1 else { throw AgentWorkflowError("Choose a single next step for the start of the loop before moving it.") }
            moved.loop?.entryNodeID = outgoing[0].target
        }
        if loop?.finalNodeID == id {
            guard incoming.count == 1 else { throw AgentWorkflowError("Join the loop's branches before moving its final step.") }
            moved.loop?.finalNodeID = incoming[0].source
        }
        moved.edges.removeAll { $0.source == id || $0.target == id }
        for previous in incoming {
            for next in outgoing {
                moved.joinStepConnection(.init(source: previous.source, target: next.target, includesResult: previous.includesResult && next.includesResult))
            }
        }
        if let exit, exit.source == id {
            moved.edges.append(exit)
        } else if let exit, exit.target == id {
            guard outgoing.count == 1 else { throw AgentWorkflowError("Keep a single next step after loop approval before moving this step.") }
            moved.loop?.exitNodeID = outgoing[0].target
            moved.joinStepConnection(.init(source: exit.source, target: outgoing[0].target, includesResult: exit.includesResult))
        }

        let step = moved.nodes.remove(at: origin)
        moved.nodes.insert(step, at: destination)
        if destination + 1 < moved.nodes.count {
            let next = moved.nodes[destination + 1].id
            let connections = moved.edges.filter { $0.target == next }
            moved.edges.removeAll { $0.target == next }
            for connection in connections {
                moved.joinStepConnection(.init(source: connection.source, target: id, includesResult: incoming.first(where: { $0.source == connection.source })?.includesResult ?? connection.includesResult))
            }
            moved.joinStepConnection(.init(source: id, target: next, includesResult: outgoing.first(where: { $0.target == next })?.includesResult ?? true))
            if moved.entryNodeID == next {
                moved.entryNodeID = id
            }
            if moved.loop?.exitNodeID == next {
                moved.loop?.exitNodeID = id
            }
        } else {
            let previous = moved.nodes[destination - 1].id
            let connections = moved.edges.filter { $0.source == previous && $0 != moved.loopExit }
            moved.edges.removeAll { connections.contains($0) }
            moved.joinStepConnection(.init(source: previous, target: id, includesResult: incoming.first(where: { $0.source == previous })?.includesResult ?? true))
            for connection in connections {
                moved.joinStepConnection(.init(source: id, target: connection.target, includesResult: outgoing.first(where: { $0.target == connection.target })?.includesResult ?? connection.includesResult))
            }
            if moved.loop?.finalNodeID == previous {
                moved.loop?.finalNodeID = id
            }
        }
        // Validate graph/loop/approval/wire invariants while allowing unnamed drafts to reorder before naming.
        var candidate = moved
        let trimmedName = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.name = trimmedName.isEmpty ? "_" : trimmedName
        try AgentWorkflowWire.validate(candidate)
        self = moved
    }

    private mutating func joinStepConnection(_ edge: AgentWorkflowEdge) {
        if let index = edges.firstIndex(where: { $0.source == edge.source && $0.target == edge.target }) {
            edges[index].includesResult = edges[index].includesResult || edge.includesResult
        } else {
            edges.append(edge)
        }
    }

    package var canRemoveLoopExit: Bool {
        loopExit != nil && appendAfterSteps.count == 1
    }

    package mutating func removeLoopExit(keepingLoop: Bool = true) {
        guard let exit = loopExit, let final = loop?.finalNodeID else { return }
        let terminals = appendAfterSteps
        guard !keepingLoop || terminals.count == 1 else { return }
        edges.removeAll { $0 == exit }
        edges.append(.init(source: final, target: exit.target))
        if keepingLoop, let terminal = terminals.first {
            loop?.exitNodeID = nil
            loop?.finalNodeID = terminal.id
        } else {
            loop = nil
        }
    }

    package func upstreamCandidates(for target: UUID) -> [AgentWorkflowNode] {
        let downstream = descendants(of: target)
        let reachable = descendants(of: entryNodeID)
        let afterLoop = afterLoopNodeIDs
        return nodes.filter { source in
            !downstream.contains(source.id)
                && (!reachable.contains(target) || afterLoop.contains(source.id) == afterLoop.contains(target))
        }
    }

    package func connectionMode(from source: UUID, to target: UUID) -> AgentWorkflowConnectionMode {
        guard let edge = edges.first(where: { $0.source == source && $0.target == target }) else { return .none }
        return edge.includesResult ? .output : .completionOnly
    }

    package mutating func setConnectionMode(_ mode: AgentWorkflowConnectionMode, from source: UUID, to target: UUID) {
        if mode == .none {
            edges.removeAll { $0.source == source && $0.target == target }
        } else if let index = edges.firstIndex(where: { $0.source == source && $0.target == target }) {
            edges[index].includesResult = mode == .output
        } else {
            edges.append(.init(source: source, target: target, includesResult: mode == .output))
        }
    }
}
