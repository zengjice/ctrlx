import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowRoles: View {
    @Binding var definition: AgentWorkflowDefinition
    let instances: [AgentWorkflowInstance]
    var editable = false
    let chooseAgent: (AgentWorkflowParticipant) -> Void
    var newAgent: ((AgentWorkflowParticipant) -> Void)?

    var body: some View {
        ForEach(definition.agents) { role in
            VStack(alignment: .leading, spacing: 8) {
                if editable {
                    TextField("Role name", text: Binding(get: {
                        definition.agents.first { $0.id == role.id }?.name ?? ""
                    }, set: { value in
                        guard let index = definition.participants?.firstIndex(where: { $0.id == role.id }) else { return }
                        definition.participants?[index].name = value
                    }))
                    .accessibilityIdentifier("workflow-role-name-\(role.id)")
                } else {
                    Text(role.name).font(.headline)
                }
                Text(definition.instance(for: role.id, in: instances)?.displayName ?? (definition.agentTargets?[role.id] == nil ? "No Agent assigned" : "Agent unavailable"))
                    .font(.caption).foregroundStyle(.secondary)
                Button(definition.agentTargets?[role.id] == nil ? "Add existing Agent" : "Change Agent…") { chooseAgent(role) }
                    .accessibilityIdentifier("workflow-role-agent-\(role.id)")
                if let newAgent {
                    Button("New Agent…") { newAgent(role) }
                        .accessibilityIdentifier("workflow-role-new-agent-\(role.id)")
                }
                if editable {
                    Button("Remove role", role: .destructive) {
                        definition.participants?.removeAll { $0.id == role.id }
                        definition.agentTargets?[role.id] = nil
                    }
                    .disabled(definition.nodes.contains { $0.agentInstanceID == role.id })
                }
            }
            .buttonStyle(.borderless)
        }
        if editable {
            Button { definition.addRole() } label: { Label("Add role", symbol: .plus) }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("workflow-add-role")
        }
    }
}

@MainActor
struct AgentWorkflowRolePicker: View {
    let roles: [AgentWorkflowParticipant]
    let choose: (AgentWorkflowParticipant) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(roles) { role in
                    Button(role.name) {
                        choose(role)
                        dismiss()
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("workflow-choose-role-\(role.id)")
                }
                if roles.isEmpty {
                    Text("Add a role before adding an Agent step.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Choose role")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("workflow-role-picker-cancel")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 280)
        #endif
    }
}
