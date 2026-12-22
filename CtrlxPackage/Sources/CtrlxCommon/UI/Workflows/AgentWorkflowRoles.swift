import CtrlxNetworking
import SwiftUI

enum AgentWorkflowOccupancy: Equatable {
    case unknown
    case known([AgentWorkflowRunSummary])

    init(runs: [AgentWorkflowRunSummary]?) {
        guard let runs else {
            self = .unknown
            return
        }
        let unfinished = runs.filter { !$0.status.isTerminal }
        guard unfinished.allSatisfy({ $0.agentIDs != nil }) else {
            self = .unknown
            return
        }
        self = .known(unfinished)
    }

    var isKnown: Bool {
        if case .known = self {
            return true
        }
        return false
    }

    func occupyingRun(for instance: AgentWorkflowInstance) -> AgentWorkflowRunSummary? {
        guard case let .known(runs) = self else { return nil }
        return runs.first { $0.agentIDs?.contains(instance.agentID) == true }
    }
}

@MainActor
struct AgentWorkflowRoles: View {
    @Binding var definition: AgentWorkflowDefinition
    let instances: [AgentWorkflowInstance]
    var occupancy: AgentWorkflowOccupancy = .unknown
    var checkingOccupancy = false
    var editable = false
    let chooseAgent: (AgentWorkflowParticipant) -> Void
    var newAgent: ((AgentWorkflowParticipant) -> Void)?
    var onRemoveRole: ((UUID) -> Void)?

    var body: some View {
        ForEach(definition.agents) { role in
            let instance = definition.instance(for: role.id, in: instances)
            let occupied = instance.flatMap { occupancy.occupyingRun(for: $0) }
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
                if let instance {
                    HStack(spacing: 6) {
                        Text(instance.displayName)
                            .font(.caption).foregroundStyle(.secondary)
                        Text(instance.pluginID)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.quaternary, in: .capsule)
                        statusPill(for: instance, occupied: occupied)
                            .accessibilityIdentifier("workflow-role-status-\(role.id)")
                    }
                    if let occupied {
                        Text("Reserved by “\(occupied.name)” (\(occupied.status.title)). Choose another Agent or finish that run first.")
                            .font(.caption).foregroundStyle(.orange)
                    } else if let issue = instance.capabilityIssue {
                        Text(issue).font(.caption).foregroundStyle(.orange)
                    } else if instance.readiness != .ready {
                        Text(instance.readiness.title).font(.caption).foregroundStyle(.orange)
                    }
                } else {
                    Text(definition.agentTargets?[role.id] == nil ? "No Agent assigned" : "Agent unavailable")
                        .font(.caption)
                        .foregroundStyle(definition.agentTargets?[role.id] == nil ? Color.secondary : .orange)
                }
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
                        onRemoveRole?(role.id)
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

    @ViewBuilder
    private func statusPill(for instance: AgentWorkflowInstance, occupied: AgentWorkflowRunSummary?) -> some View {
        if let occupied {
            Text("In use · \(occupied.status.title)")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .foregroundStyle(.orange)
                .background(Color.orange.opacity(0.14), in: .capsule)
        } else if instance.readiness != .ready {
            Text(instance.readiness.shortTitle)
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .foregroundStyle(instance.readiness.badgeColor)
                .background(instance.readiness.badgeColor.opacity(0.14), in: .capsule)
        } else if occupancy.isKnown {
            Text(instance.readiness.shortTitle)
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .foregroundStyle(instance.readiness.badgeColor)
                .background(instance.readiness.badgeColor.opacity(0.14), in: .capsule)
        } else {
            Text(checkingOccupancy ? "Checking…" : "Status unverified")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .foregroundStyle(.secondary)
                .background(.quaternary, in: .capsule)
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
