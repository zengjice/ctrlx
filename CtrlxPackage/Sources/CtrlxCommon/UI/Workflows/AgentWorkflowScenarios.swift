import CtrlxNetworking
import SwiftUI

struct AgentWorkflowStepPreviewHeader: View {
    let index: Int
    let node: AgentWorkflowNode
    let definition: AgentWorkflowDefinition

    private var subtitle: String {
        if node.kind != .agent {
            return node.kind.stepTitle
        }
        let role = definition.agents.first { $0.id == node.agentInstanceID }?.name ?? "Agent"
        let mode = node.completion == .explicit ? "Multi-turn" : "Auto"
        return "\(role) · \(mode)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(index + 1). \(node.name)")
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension AgentWorkflowNode.Kind {
    var stepSymbol: Symbols {
        switch self {
        case .agent: .terminal
        case .content: .docTextFill
        case .approval: .shield
        }
    }

    var stepTitle: String {
        switch self {
        case .agent: "Agent"
        case .content: "Content"
        case .approval: "Human approval"
        }
    }
}

extension AgentWorkflowDefinition {
    /// Pre-binds the first role to `target` (adding a default role if none exist)
    /// when creating a workflow directly from an Agent's panel.
    func prebindingFirstRole(to target: AgentWorkflowTarget, defaultRoleName: String = "Developer") -> Self {
        var copy = self
        if copy.agents.isEmpty {
            copy.addRole(name: defaultRoleName)
        }
        if let role = copy.agents.first {
            copy.bind(target, to: role.id)
        }
        return copy
    }
}
