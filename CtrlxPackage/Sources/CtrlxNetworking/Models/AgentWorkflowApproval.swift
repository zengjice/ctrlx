import Foundation

/// The invocation ID is the one-shot request ID. The exact evidence and proposed
/// action are stored as its immutable input, available through paginated reads.
public struct AgentWorkflowApproval: Codable, Sendable, Equatable {
    public let actionID: UUID
    public let target: AgentWorkflowInstance
    public let expiresAt: Date
    public var approved: Bool?
    public var decidedAt: Date?
    public var decidedBy: String?

    public init(actionID: UUID, target: AgentWorkflowInstance, expiresAt: Date) {
        self.actionID = actionID
        self.target = target
        self.expiresAt = expiresAt
    }

    public func matches(_ instance: AgentWorkflowInstance) -> Bool {
        target.matchesBinding(instance) && target.agentID == instance.agentID &&
            target.paneID == instance.paneID && target.workingDirectory == instance.workingDirectory
    }
}

public extension AgentWorkflowDefinition {
    func approvalAction(for id: UUID) -> AgentWorkflowNode? {
        guard let target = edges.first(where: { $0.source == id })?.target else { return nil }
        return nodes.first { $0.id == target }
    }

    func requiresApproval(_ id: UUID) -> Bool {
        nodes.first { $0.id == id }?.approvalID != nil
    }

    mutating func insertApproval(before id: UUID) throws {
        guard let index = nodes.firstIndex(where: { $0.id == id && $0.kind == .agent }), !requiresApproval(id) else {
            throw AgentWorkflowError("Choose an Agent action without an existing approval.")
        }
        var copy = self
        let gate = AgentWorkflowNode(name: "Approve \(nodes[index].name)", approval: "Review the action, target, risks and recovery plan before authorizing this step.")
        copy.nodes[index].approvalID = gate.id
        copy.nodes[index].initialTask = initialTask(for: nodes[index]) == .omit ? .omit : .text
        copy.nodes.insert(gate, at: index)
        for i in copy.edges.indices where copy.edges[i].target == id {
            copy.edges[i].target = gate.id
        }
        if entryNodeID == id {
            copy.entryNodeID = gate.id
        }
        if loop?.exitNodeID == id {
            copy.loop?.exitNodeID = gate.id
        }
        copy.edges.append(.init(source: gate.id, target: id))
        try copy.validateApprovals()
        self = copy
    }

    /// A decision has a single downstream recipient. No parallel branch may
    /// race ahead, add unreviewed input or repeat the action in a later round.
    internal func validateApprovals() throws {
        guard !nodes.contains(where: { $0.requiresArtifacts == true && $0.kind != .approval }) else {
            throw AgentWorkflowError("Only an approval can require a candidate manifest.")
        }
        for action in nodes where action.approvalID != nil {
            guard action.kind == .agent, upstream(of: action.id).contains(where: { $0.kind == .approval && $0.id == action.approvalID }) else {
                throw AgentWorkflowError("Keep the approval directly connected to its protected action.")
            }
        }
        for node in nodes where node.kind == .approval {
            let following = descendants(of: node.id)
            let beforeExit = loopExit.map { descendants(of: $0.source) } ?? []
            guard
                loop == nil || afterLoopNodeIDs.contains(node.id),
                nodes.allSatisfy({ following.contains($0.id) || descendants(of: $0.id).contains(node.id) || beforeExit.contains($0.id) && !afterLoopNodeIDs.contains($0.id) }),
                edges.filter({ $0.source == node.id }).count == 1,
                let action = approvalAction(for: node.id), action.kind == .agent, action.approvalID == node.id,
                upstream(of: action.id).count == 1,
                edges.contains(.init(source: node.id, target: action.id)),
                !node.input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                node.input.attachmentIDs.isEmpty, action.input.attachmentIDs.isEmpty,
                initialTask(for: node) != .textAndAttachments, initialTask(for: action) != .textAndAttachments,
                action.completion == .replyEnded, !action.allowsFinish,
                !action.input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentWorkflowError("Place approval on a serial path outside the loop, directly before one text-only Agent action with instructions and reply-end completion. Forward the approval result.")
            }
            if node.requiresArtifacts == true {
                guard
                    upstream(of: node.id).count == 1, let source = upstream(of: node.id).first, source.kind == .agent,
                    edges.contains(.init(source: source.id, target: node.id)) else {
                    throw AgentWorkflowError("Artifact approval requires one upstream Agent supplying the candidate manifest.")
                }
            }
        }
    }
}

public extension AgentWorkflowRun {
    var pendingApproval: AgentWorkflowInvocation? {
        invocations.first { $0.status == .pending && $0.approval != nil }
    }

    func approvalRequest(for actionID: UUID) -> AgentWorkflowInvocation? {
        invocations.last { $0.approval?.actionID == actionID && $0.round == round }
    }

    /// A missing receipt can still be verified on Continue. A failed or
    /// interrupted action cannot be submitted again, even by an operator.
    var hasBlockedApprovedAction: Bool {
        invocations.contains { call in
            (call.status == .failed || call.interruptedTurnID != nil && call.status != .succeeded)
                && definition.requiresApproval(call.nodeID)
        }
    }

    var hasUnresolvedApprovedAction: Bool {
        hasBlockedApprovedAction || invocations.contains { $0.status == .uncertain && definition.requiresApproval($0.nodeID) }
    }
}
