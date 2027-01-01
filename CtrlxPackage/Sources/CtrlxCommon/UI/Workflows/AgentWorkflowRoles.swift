import CtrlxNetworking
import SwiftUI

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
            return "All workflow roles must share the same working directory on each Host before starting."
        case .start:
            return "All workflow roles must share the same working directory on each Host. Choose matching Agents or clear roles to switch directory."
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
    var sessions: [AgentWorkflowLaunchCatalog.Session] = []
    var homeDirectory: String?
    var homeDirectoriesByHostID: [UUID: String] = [:]
    var roomID: UUID?
    var allowedAgentIDs: Set<AgentID>?
    var explicitSelectedAgentIDsByRoleID: [UUID: AgentID] = [:]
    var preferredRoomID: String?
    var savedDefinition: AgentWorkflowDefinition?
    var historyAnchorAgentID: ((UUID) -> AgentID?)?
    var recentRuns: [AgentWorkflowRecentRun] = []
    var hostNamesByHostID: [UUID: String] = [:]
    var editable = false
    var compact = false
    var unassignedRoleIDs: Set<UUID> = []
    var sameDirectorySuggestions: [UUID: AgentWorkflowInstance] = [:]
    var applySameDirectorySuggestion: ((UUID, AgentWorkflowInstance) -> Void)?
    var usePopoverPicker = false
    var refreshingPicker = false
    var pickerError: String?
    var refreshPicker: ((UUID) async -> Void)?
    var selectAgentInline: ((UUID, AgentWorkflowInstance) -> Void)?
    let chooseAgent: (AgentWorkflowParticipant) -> Void
    var configureAutoCreate: ((AgentWorkflowParticipant) -> Void)?
    var newAgent: ((AgentWorkflowParticipant) -> Void)?
    var onClearRole: ((UUID) -> Void)?
    var onRemoveRole: ((UUID) -> Void)?

    @State private var popoverRoleID: UUID?

    var body: some View {
        ForEach(definition.agents) { role in
            let instance = definition.instance(for: role.id, in: instances)
            let launchSpec = definition.launchSpec(for: role.id)
            let occupied = instance.flatMap { occupancy.occupyingRun(for: $0) }
            let roleDirectory = directoryCheck?.roles.first { $0.roleID == role.id }
            let directoryDiffers = roleDirectory?.differsFromTarget == true || roleDirectory?.differsFromPeers == true
            let needsAssignment = unassignedRoleIDs.contains(role.id) && instance == nil && launchSpec == nil

            if compact && !editable {
                compactRoleRow(
                    role: role,
                    instance: instance,
                    launchSpec: launchSpec,
                    occupied: occupied,
                    roleDirectory: roleDirectory,
                    directoryDiffers: directoryDiffers,
                    needsAssignment: needsAssignment
                )
            } else {
                standardRoleRow(
                    role: role,
                    instance: instance,
                    launchSpec: launchSpec,
                    occupied: occupied,
                    roleDirectory: roleDirectory,
                    directoryDiffers: directoryDiffers,
                    needsAssignment: needsAssignment
                )
            }
        }
        if editable {
            Button { definition.addRole() } label: { Label("Add role", symbol: .plus) }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("workflow-add-role")
        }
    }

    @ViewBuilder
    private func compactRoleRow(
        role: AgentWorkflowParticipant,
        instance: AgentWorkflowInstance?,
        launchSpec: AgentWorkflowAgentLaunchSpec?,
        occupied: AgentWorkflowRunSummary?,
        roleDirectory: AgentWorkflowDirectoryCheck.RoleDirectory?,
        directoryDiffers: Bool,
        needsAssignment: Bool
    ) -> some View {
        let openPicker: () -> Void = {
            if usePopoverPicker {
                popoverRoleID = role.id
            } else {
                chooseAgent(role)
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(role.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if let instance {
                    Text(instance.displayName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(instance.pluginID)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: .capsule)
                    if
                        hostNamesByHostID.count > 1 || (roomID != nil && instance.hostID != definition.hostID),
                        let hostName = hostNamesByHostID[instance.hostID] {
                        HStack(spacing: 3) {
                            Symbols.laptopcomputer.image
                                .font(.caption2)
                            Text(hostName)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: .capsule)
                    }
                    statusPill(for: instance, occupied: occupied)
                        .accessibilityIdentifier("workflow-role-status-\(role.id)")
                } else if let launchSpec {
                    Label(
                        launchSpec.effectiveMode == .fork ? "Auto-fork" : "Auto-create",
                        symbol: launchSpec.effectiveMode == .fork ? .arrowTriangleBranch : .sparkles
                    )
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .foregroundStyle(.blue)
                        .background(Color.blue.opacity(0.14), in: .capsule)
                        .accessibilityIdentifier("workflow-role-autocreate-badge-\(role.id)")
                    if
                        let specHostID = launchSpec.hostID,
                        let hostName = hostNamesByHostID[specHostID] {
                        HStack(spacing: 3) {
                            Symbols.laptopcomputer.image
                                .font(.caption2)
                            Text(hostName)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: .capsule)
                    }
                    Text(launchSpec.summaryText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if needsAssignment {
                    Text("Needs Agent")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .foregroundStyle(.orange)
                        .background(Color.orange.opacity(0.16), in: .capsule)
                        .accessibilityIdentifier("workflow-role-needs-agent-\(role.id)")
                } else {
                    Text(definition.agentTargets?[role.id] == nil ? "No Agent assigned" : "Agent unavailable")
                        .font(.caption)
                        .foregroundStyle(definition.agentTargets?[role.id] == nil ? Color.secondary : .orange)
                }

                Spacer(minLength: 4)
            }

            if let instance {
                let effectiveHome = homeDirectoriesByHostID[instance.hostID] ?? (instance.hostID == definition.hostID ? homeDirectory : nil)
                let dirDisplay = AgentWorkflowRoomGroup.shortenedDisplayPath(instance.workingDirectory, homeDirectory: effectiveHome) ?? instance.workingDirectory
                Text(dirDisplay)
                    .font(.caption)
                    .foregroundStyle(directoryDiffers ? Color.orange : Color.secondary)
                    .lineLimit(1)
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
                Text(launchDestinationSummary(launchSpec, roleID: role.id, roleDirectory: roleDirectory))
                    .font(.caption)
                    .foregroundStyle(directoryDiffers ? Color.orange : Color.secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier("workflow-role-directory-\(role.id)")
            } else if needsAssignment {
                let hasSavedDefaults = savedDefinition?.agentTargets?.isEmpty == false || savedDefinition?.agentLaunchSpecs?.isEmpty == false
                Text(hasSavedDefaults
                    ? "Choose an Agent, auto-create one, or reset to saved defaults before starting."
                    : "Choose an Agent or auto-create one before starting.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 12) {
                Button(instance == nil && launchSpec == nil ? "Choose Agent…" : "Change Agent…") {
                    openPicker()
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .accessibilityIdentifier("workflow-role-agent-\(role.id)")
                .popover(isPresented: Binding(
                    get: { usePopoverPicker && popoverRoleID == role.id },
                    set: {
                        if !$0 && popoverRoleID == role.id {
                            popoverRoleID = nil
                        }
                    }
                ), arrowEdge: .bottom) {
                    AgentWorkflowAgentPicker(
                        instances: instances,
                        definition: definition,
                        purpose: .role(role.id),
                        occupancy: occupancy,
                        checkingOccupancy: checkingOccupancy,
                        sessions: sessions,
                        sessionDirectories: sessionDirectories,
                        homeDirectory: homeDirectory,
                        homeDirectoriesByHostID: homeDirectoriesByHostID,
                        roomID: roomID,
                        allowedAgentIDs: allowedAgentIDs,
                        explicitSelectedAgentID: explicitSelectedAgentIDsByRoleID[role.id],
                        preferredRoomID: preferredRoomID,
                        savedDefinition: savedDefinition,
                        historyAnchorAgentID: historyAnchorAgentID?(role.id),
                        recentRuns: recentRuns,
                        hostNamesByHostID: hostNamesByHostID,
                        isPopover: true,
                        refreshing: refreshingPicker,
                        error: pickerError,
                        refresh: { await refreshPicker?(role.id) },
                        onAutoCreate: configureAutoCreate.map { action in { action(role) } },
                        onNewAgent: newAgent.map { action in { action(role) } }
                    ) { picked in
                        selectAgentInline?(role.id, picked)
                    }
                }

                if let configureAutoCreate {
                    Button(launchSpec == nil ? "Auto-create…" : "Edit auto-create…") {
                        configureAutoCreate(role)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .accessibilityIdentifier("workflow-role-autocreate-\(role.id)")
                }

                if let newAgent {
                    Button("New Agent…") {
                        newAgent(role)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .accessibilityIdentifier("workflow-role-new-agent-\(role.id)")
                }

                if let onClearRole, definition.agentTargets?[role.id] != nil || launchSpec != nil {
                    Button("Clear") {
                        onClearRole(role.id)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("workflow-role-clear-\(role.id)")
                }
            }

            if let suggestion = sameDirectorySuggestions[role.id], let apply = applySameDirectorySuggestion {
                Button {
                    apply(role.id, suggestion)
                } label: {
                    Label("Use \(suggestion.displayName) (same dir)", symbol: .wandAndStars)
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.accentColor)
                .accessibilityIdentifier("workflow-role-align-dir-\(role.id)")
            }
        }
        .padding(.vertical, 2)
    }

    private func standardRoleRow(
        role: AgentWorkflowParticipant,
        instance: AgentWorkflowInstance?,
        launchSpec: AgentWorkflowAgentLaunchSpec?,
        occupied: AgentWorkflowRunSummary?,
        roleDirectory: AgentWorkflowDirectoryCheck.RoleDirectory?,
        directoryDiffers: Bool,
        needsAssignment: Bool
    ) -> some View {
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
                    if
                        hostNamesByHostID.count > 1 || (roomID != nil && instance.hostID != definition.hostID),
                        let hostName = hostNamesByHostID[instance.hostID] {
                        HStack(spacing: 3) {
                            Symbols.laptopcomputer.image
                                .font(.caption2)
                            Text(hostName)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: .capsule)
                    }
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
                    Label(
                        launchSpec.effectiveMode == .fork ? "Auto-fork" : "Auto-create",
                        symbol: launchSpec.effectiveMode == .fork ? .arrowTriangleBranch : .sparkles
                    )
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(.blue)
                        .background(Color.blue.opacity(0.14), in: .capsule)
                        .accessibilityIdentifier("workflow-role-autocreate-badge-\(role.id)")
                    if
                        let specHostID = launchSpec.hostID,
                        let hostName = hostNamesByHostID[specHostID] {
                        HStack(spacing: 3) {
                            Symbols.laptopcomputer.image
                                .font(.caption2)
                            Text(hostName)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: .capsule)
                    }
                    Text(launchSpec.summaryText)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(launchDestinationSummary(launchSpec, roleID: role.id, roleDirectory: roleDirectory))
                    .font(.caption)
                    .foregroundStyle(directoryDiffers ? Color.orange : Color.secondary)
                    .accessibilityIdentifier("workflow-role-directory-\(role.id)")
            } else if needsAssignment {
                Text("Needs Agent — choose an Agent, auto-create one, or reset.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("workflow-role-needs-agent-\(role.id)")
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
            if let onClearRole, definition.agentTargets?[role.id] != nil || launchSpec != nil {
                Button("Clear assignment") { onClearRole(role.id) }
                    .accessibilityIdentifier("workflow-role-clear-\(role.id)")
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
