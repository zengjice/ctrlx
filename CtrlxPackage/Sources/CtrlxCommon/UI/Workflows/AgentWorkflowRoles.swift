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
struct AgentWorkflowDirectoryWarningBanner: View {
    enum Context {
        case editor
        case detail
        case start
    }

    let check: AgentWorkflowDirectoryCheck
    let context: Context

    private var title: String {
        check.deviatesFromTargetDirectory
            ? "Role directories differ from workflow target"
            : "Roles are in different directories"
    }

    private var guidance: String {
        switch context {
        case .editor:
            return "You can still save this configuration and adjust Agents before starting."
        case .detail:
            return check.requiresConfirmation
                ? "Starting will require confirmation or matching directories."
                : "Verify these directories are intentional before starting."
        case .start:
            return check.requiresConfirmation
                ? "Choose Agents in the same directory or confirm running across different directories below."
                : "Verify these directories are intentional before starting."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, symbol: .exclamationmarkTriangle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            if let target = check.targetDirectory {
                Text("Target: \(target)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
            ForEach(check.roles) { role in
                let isDifferent = role.differsFromTarget || role.differsFromPeers
                let pathText = role.rawDirectory ?? "Directory unknown (resolved on Host)"
                Text("\(role.roleName): \(pathText)")
                    .font(.caption)
                    .foregroundStyle(isDifferent ? Color.orange : Color.secondary)
                    .textSelection(.enabled)
            }
            Text(guidance)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workflow-directory-warning")
    }
}

@MainActor
struct AgentWorkflowRoles: View {
    @Binding var definition: AgentWorkflowDefinition
    let instances: [AgentWorkflowInstance]
    var occupancy: AgentWorkflowOccupancy = .unknown
    var checkingOccupancy = false
    var directoryCheck: AgentWorkflowDirectoryCheck?
    var sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    var editable = false
    let chooseAgent: (AgentWorkflowParticipant) -> Void
    var configureAutoCreate: ((AgentWorkflowParticipant) -> Void)?
    var newAgent: ((AgentWorkflowParticipant) -> Void)?
    var onRemoveRole: ((UUID) -> Void)?

    var body: some View {
        ForEach(definition.agents) { role in
            let instance = definition.instance(for: role.id, in: instances)
            let launchSpec = definition.launchSpec(for: role.id)
            let occupied = instance.flatMap { occupancy.occupyingRun(for: $0) }
            let roleDirectory = directoryCheck?.roles.first { $0.roleID == role.id }
            let directoryDiffers = roleDirectory?.differsFromTarget == true || roleDirectory?.differsFromPeers == true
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
                    Text(instance.workingDirectory)
                        .font(.caption)
                        .foregroundStyle(directoryDiffers ? Color.orange : Color.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("workflow-role-directory-\(role.id)")
                    if let occupied {
                        Text("Reserved by “\(occupied.name)” (\(occupied.status.title)). Choose another Agent or finish that run first.")
                            .font(.caption).foregroundStyle(.orange)
                    } else if let issue = instance.capabilityIssue {
                        Text(issue).font(.caption).foregroundStyle(.orange)
                    } else if instance.readiness != .ready {
                        Text(instance.readiness.title).font(.caption).foregroundStyle(.orange)
                    }
                } else if let launchSpec {
                    HStack(spacing: 6) {
                        Label("Auto-create", symbol: .sparkles)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .foregroundStyle(.blue)
                            .background(Color.blue.opacity(0.14), in: .capsule)
                            .accessibilityIdentifier("workflow-role-autocreate-badge-\(role.id)")
                        Text(launchSpec.summaryText)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(launchDestinationSummary(launchSpec, roleID: role.id, roleDirectory: roleDirectory))
                        .font(.caption)
                        .foregroundStyle(directoryDiffers ? Color.orange : Color.secondary)
                        .accessibilityIdentifier("workflow-role-directory-\(role.id)")
                } else {
                    Text(definition.agentTargets?[role.id] == nil ? "No Agent assigned" : "Agent unavailable")
                        .font(.caption)
                        .foregroundStyle(definition.agentTargets?[role.id] == nil ? Color.secondary : .orange)
                }
                Button(definition.agentTargets?[role.id] == nil ? "Add existing Agent" : "Change Agent…") { chooseAgent(role) }
                    .accessibilityIdentifier("workflow-role-agent-\(role.id)")
                if let configureAutoCreate {
                    Button(launchSpec == nil ? "Auto-create…" : "Edit auto-create…") { configureAutoCreate(role) }
                        .accessibilityIdentifier("workflow-role-autocreate-\(role.id)")
                }
                if let newAgent {
                    Button("New Agent…") { newAgent(role) }
                        .accessibilityIdentifier("workflow-role-new-agent-\(role.id)")
                }
                if editable {
                    Button("Remove role", role: .destructive) {
                        definition.setLaunchSpec(nil, for: role.id)
                        definition.agentTargets?[role.id] = nil
                        if definition.agentTargets?.isEmpty == true {
                            definition.agentTargets = nil
                        }
                        definition.participants?.removeAll { $0.id == role.id }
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

    private func launchDestinationSummary(
        _ spec: AgentWorkflowAgentLaunchSpec,
        roleID: UUID,
        roleDirectory: AgentWorkflowDirectoryCheck.RoleDirectory?
    ) -> String {
        let explicit = spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let workflowTarget = definition.normalizedWorkingDirectoryInput
        let resolvedDir = roleDirectory?.rawDirectory
            ?? definition.resolvedWorkingDirectory(for: roleID, in: instances, sessionDirectories: sessionDirectories)
        let dirSuffix = if let explicit, !explicit.isEmpty {
            " · \(explicit)"
        } else if let workflowTarget {
            " · workflow target \(workflowTarget)"
        } else if let resolvedDir, !resolvedDir.isEmpty {
            " · \(resolvedDir)"
        } else {
            ""
        }
        switch spec.destination {
        case .followBoundRole:
            return dirSuffix.isEmpty
                ? "Creates on demand · same Room & directory as bound role (resolved on Host)"
                : "Creates on demand · same Room\(dirSuffix)"
        case .existingRoom:
            return dirSuffix.isEmpty
                ? "Creates on demand · existing Room (directory resolved on Host)"
                : "Creates on demand · existing Room\(dirSuffix)"
        case .newRoom:
            let room = spec.roomName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let roomLabel = (room?.isEmpty == false) ? "new Room “\(room!)”" : "new Room"
            return "Creates on demand · \(roomLabel)\(dirSuffix)"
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
