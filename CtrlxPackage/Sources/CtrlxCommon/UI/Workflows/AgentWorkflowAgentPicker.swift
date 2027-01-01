import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowAgentPicker: View {
    enum Purpose {
        case role(UUID)

        var roleID: UUID {
            switch self {
            case let .role(id): id
            }
        }
    }

    private struct HighlightSyncKey: Equatable {
        let primary: [AgentID]
        let navigable: [AgentID]
    }

    let instances: [AgentWorkflowInstance]
    let definition: AgentWorkflowDefinition
    let purpose: Purpose
    var occupancy: AgentWorkflowOccupancy = .unknown
    var checkingOccupancy = false
    var sessions: [AgentWorkflowLaunchCatalog.Session] = []
    var sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    var homeDirectory: String?
    var homeDirectoriesByHostID: [UUID: String] = [:]
    var roomID: UUID?
    var allowedAgentIDs: Set<AgentID>?
    var explicitSelectedAgentID: AgentID?
    var preferredRoomID: String?
    var savedDefinition: AgentWorkflowDefinition?
    var historyAnchorAgentID: AgentID?
    var recentRuns: [AgentWorkflowRecentRun] = []
    var hostNamesByHostID: [UUID: String] = [:]
    var isPopover = false
    let refreshing: Bool
    let error: String?
    let refresh: () async -> Void
    var onAutoCreate: (() -> Void)?
    var onNewAgent: (() -> Void)?
    let choose: (AgentWorkflowInstance) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var availableOnly = true
    @State private var selectedPluginID: String?
    @State private var showUnavailableSection = false
    @State private var highlightedAgentID: AgentID?
    @State private var userMovedHighlight = false
    @FocusState private var searchFocused: Bool

    private var model: AgentWorkflowAgentPickerModel {
        AgentWorkflowAgentPickerModel.build(
            instances: instances,
            definition: definition,
            roleID: purpose.roleID,
            occupancy: occupancy,
            sessions: sessions,
            sessionDirectories: sessionDirectories,
            homeDirectory: homeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID,
            preferredRoomID: preferredRoomID,
            savedDefinition: savedDefinition,
            historyAnchorAgentID: historyAnchorAgentID,
            explicitSelectedAgentID: explicitSelectedAgentID,
            recentRuns: recentRuns,
            searchQuery: search,
            availableOnly: availableOnly,
            sameDirectoryOnly: true,
            selectedPluginID: selectedPluginID,
            hostNamesByHostID: hostNamesByHostID,
            allowedAgentIDs: allowedAgentIDs
        )
    }

    private var effectivelyShowingUnavailable: Bool {
        showUnavailableSection
    }

    var body: some View {
        let currentModel = model
        Group {
            if isPopover {
                popoverBody(currentModel)
            } else {
                sheetBody(currentModel)
            }
        }
        .onAppear {
            syncHighlight(in: model, preferTopWhenUnmoved: true)
        }
        .task {
            searchFocused = true
            await refresh()
        }
        .onChange(of: search) { _, _ in
            userMovedHighlight = false
            syncHighlight(in: model, preferTopWhenUnmoved: true)
        }
        .onChange(of: availableOnly) { _, _ in
            userMovedHighlight = false
            syncHighlight(in: model, preferTopWhenUnmoved: true)
        }
        .onChange(of: selectedPluginID) { _, _ in
            userMovedHighlight = false
            syncHighlight(in: model, preferTopWhenUnmoved: true)
        }
        .onChange(of: HighlightSyncKey(
            primary: currentModel.primaryVisibleInstances.map(\.agentID),
            navigable: currentModel.keyboardNavigableInstances(includingUnavailable: effectivelyShowingUnavailable).map(\.agentID)
        )) { _, _ in
            syncHighlight(in: model, preferTopWhenUnmoved: !userMovedHighlight)
        }
        #if os(macOS)
        .onKeyPress(.downArrow) {
            moveHighlight(delta: 1, in: model)
            return .handled
        }
        .onKeyPress(.upArrow) {
            moveHighlight(delta: -1, in: model)
            return .handled
        }
        .onKeyPress(.return) {
            selectHighlighted(in: model)
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        #endif
    }

    private func popoverBody(_ currentModel: AgentWorkflowAgentPickerModel) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Choose Agent")
                    .font(.headline)
                Spacer()
                Button { Task { await refresh() } } label: {
                    Label("Refresh Agents", symbol: .arrowClockwise).labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(refreshing)
                .help("Refresh Agents")
                .accessibilityIdentifier("workflow-agent-picker-refresh")
                Button { dismiss() } label: {
                    Label("Close", symbol: .xmark).labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Close")
                .accessibilityIdentifier("workflow-agent-picker-cancel")
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)

            searchFieldBar
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

            filterBar(currentModel)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

            Divider()
            pickerList(currentModel)
            footerActions
        }
        .frame(width: 440, height: 480)
    }

    private func sheetBody(_ currentModel: AgentWorkflowAgentPickerModel) -> some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchFieldBar
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                filterBar(currentModel)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                Divider()
                pickerList(currentModel)
                footerActions
            }
            .navigationTitle("Choose role's Agent")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("workflow-agent-picker-cancel")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await refresh() } } label: {
                        Label("Refresh Agents", symbol: .arrowClockwise)
                    }
                    .disabled(refreshing)
                    .accessibilityIdentifier("workflow-agent-picker-refresh")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 580, minHeight: 380, idealHeight: 520)
        #endif
    }

    private var searchFieldBar: some View {
        HStack(spacing: 6) {
            Symbols.magnifyingglass.image
                .foregroundStyle(.secondary)
                .font(.caption)
            TextField("Find by room, tab, engine or directory", text: $search)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .accessibilityIdentifier("workflow-agent-picker-search")
            if !search.isEmpty {
                Button { search = "" } label: {
                    Symbols.xmarkCircleFill.image
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
    }

    private func filterBar(_ currentModel: AgentWorkflowAgentPickerModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                filterChip(
                    title: "Available only",
                    isSelected: availableOnly,
                    identifier: "workflow-agent-filter-available"
                ) {
                    availableOnly.toggle()
                    showUnavailableSection = !availableOnly
                }
                if currentModel.availablePluginIDs.count >= 2 {
                    Divider().frame(height: 14)
                    filterChip(
                        title: "All engines",
                        isSelected: selectedPluginID == nil,
                        identifier: "workflow-agent-filter-plugin-all"
                    ) {
                        selectedPluginID = nil
                    }
                    ForEach(currentModel.availablePluginIDs, id: \.self) { pluginID in
                        filterChip(
                            title: pluginID,
                            isSelected: selectedPluginID == pluginID,
                            identifier: "workflow-agent-filter-plugin-\(pluginID)"
                        ) {
                            selectedPluginID = selectedPluginID == pluginID ? nil : pluginID
                        }
                    }
                }
            }
        }
    }

    private func filterChip(title: String, isSelected: Bool, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                .background(
                    isSelected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    private func pickerList(_ currentModel: AgentWorkflowAgentPickerModel) -> some View {
        List {
            if !currentModel.occupancyKnown {
                HStack(spacing: 8) {
                    Symbols.infoCircle.image
                        .foregroundStyle(.secondary)
                    Text(checkingOccupancy
                        ? "Checking Agent availability… Automatic recommendations are paused; you can still choose manually."
                        : "Agent availability is unverified. Automatic recommendations are paused; you can still choose manually.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("workflow-agent-picker-occupancy-unknown")
            }

            if currentModel.excludedByDirectoryCount > 0 || !currentModel.lockedDirectoryByHostID.isEmpty {
                HStack(spacing: 8) {
                    Symbols.folder.image
                        .foregroundStyle(.secondary)
                    let dirLabel = currentModel.referenceDisplayDirectory.map { "in \($0)" } ?? "matching the locked working directory"
                    let hiddenSuffix = currentModel.excludedByDirectoryCount > 0
                        ? " (\(currentModel.excludedByDirectoryCount) in other directories hidden)"
                        : ""
                    Text("Showing Agents \(dirLabel)\(hiddenSuffix). Clear other roles to switch directory.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("workflow-agent-picker-directory-locked")
            }

            if !currentModel.recommended.isEmpty {
                Section {
                    ForEach(currentModel.recommended) { instance in
                        agentRow(
                            instance,
                            showRoomName: true,
                            roomDirectory: nil,
                            reason: currentModel.reasonsByAgentID[instance.agentID]
                        )
                    }
                } header: {
                    HStack(spacing: 6) {
                        Label("Recommended", symbol: .wandAndStars)
                        if let dir = currentModel.referenceDisplayDirectory {
                            Text(dir)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }

            ForEach(currentModel.roomSections) { section in
                Section {
                    ForEach(section.instances) { instance in
                        agentRow(
                            instance,
                            showRoomName: false,
                            roomDirectory: section.displayDirectory,
                            reason: currentModel.reasonsByAgentID[instance.agentID]
                        )
                    }
                } header: {
                    HStack(spacing: 6) {
                        Text(section.roomName)
                            .font(.caption.weight(.semibold))
                        if let dir = section.displayDirectory {
                            Text(dir)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        if section.availableCount > 0 {
                            Text("\(section.availableCount) ready")
                                .font(.caption2)
                                .foregroundStyle(.green)
                        }
                    }
                }
            }

            if currentModel.primaryVisibleInstances.isEmpty && !currentModel.unavailableOrOccupied.isEmpty && !effectivelyShowingUnavailable {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No ready, free Agents available right now.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Button("Show busy or in-use (\(currentModel.unavailableOrOccupied.count))") {
                            showUnavailableSection = true
                            availableOnly = false
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("workflow-agent-picker-show-unavailable-empty")
                        if selectedPluginID != nil || !search.isEmpty {
                            Button("Clear filters") {
                                search = ""
                                selectedPluginID = nil
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("workflow-agent-picker-clear-filters")
                        }
                    }
                }
                .padding(.vertical, 6)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workflow-agent-picker-no-available")
            }

            if !currentModel.unavailableOrOccupied.isEmpty {
                Section {
                    HStack {
                        Text("Busy, in use, or unavailable · \(currentModel.unavailableOrOccupied.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(showUnavailableSection ? "Hide" : "Show") {
                            showUnavailableSection.toggle()
                            availableOnly = !showUnavailableSection
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("workflow-agent-picker-toggle-unavailable")
                    }
                    if effectivelyShowingUnavailable {
                        ForEach(currentModel.unavailableOrOccupied) { instance in
                            agentRow(
                                instance,
                                showRoomName: true,
                                roomDirectory: nil,
                                reason: currentModel.reasonsByAgentID[instance.agentID]
                            )
                        }
                    }
                }
            }

            if currentModel.primaryVisibleInstances.isEmpty && currentModel.unavailableOrOccupied.isEmpty {
                if refreshing {
                    ProgressView("Loading Agents…")
                } else if currentModel.excludedByDirectoryCount > 0 {
                    ContentUnavailableView(
                        "No Agents in this directory",
                        symbol: .folder,
                        description: "Clear other roles to switch directory, or use Auto-create below."
                    )
                    .accessibilityIdentifier("workflow-agent-picker-directory-empty")
                } else if currentModel.totalCandidateCount == 0 {
                    ContentUnavailableView(
                        "No more Agents available",
                        symbol: .sparkles,
                        description: "Start an Agent tab in this Room or use Auto-create below."
                    )
                    .accessibilityIdentifier("workflow-agent-picker-empty")
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No Agents match the current filters.")
                            .foregroundStyle(.secondary)
                        if availableOnly || selectedPluginID != nil || !search.isEmpty {
                            Button("Clear filters") {
                                search = ""
                                availableOnly = false
                                selectedPluginID = nil
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("workflow-agent-picker-clear-filters")
                        }
                    }
                    .padding(.vertical, 6)
                }
            }

            if let error {
                Text(error).foregroundStyle(.red)
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #endif
    }

    private func agentRow(
        _ instance: AgentWorkflowInstance,
        showRoomName: Bool,
        roomDirectory: String?,
        reason: AgentWorkflowAgentPickerModel.RecommendationReason?
    ) -> some View {
        let occupied = occupancy.occupyingRun(for: instance)
        let isHighlighted = highlightedAgentID == instance.agentID
        let tabTitle = AgentWorkflowRoomGroup.tabName(fromDisplayName: instance.displayName)
        let roomTitle = AgentWorkflowRoomGroup.roomName(fromDisplayName: instance.displayName)
        let effectiveHome = homeDirectoriesByHostID[instance.hostID] ?? (instance.hostID == definition.hostID ? homeDirectory : nil)
        let shortenedDir = AgentWorkflowRoomGroup.shortenedDisplayPath(instance.workingDirectory, homeDirectory: effectiveHome) ?? instance.workingDirectory
        let showDir = showRoomName || shortenedDir != roomDirectory
        let statusLabel = statusAccessibilityLabel(for: instance, occupied: occupied)
        let hostName = (hostNamesByHostID.count > 1 || (roomID != nil && instance.hostID != definition.hostID))
            ? hostNamesByHostID[instance.hostID]
            : nil
        var accessibilityParts = [
            instance.displayName,
            instance.workingDirectory,
            instance.paneID,
            instance.pluginID,
            statusLabel,
        ]
        if let hostName {
            accessibilityParts.append(hostName)
        }
        if let reason {
            accessibilityParts.append(reason.badgeTitle)
        }
        if let occupied {
            accessibilityParts.append("In use by “\(occupied.name)” (\(occupied.status.title))")
        } else if let issue = instance.capabilityIssue {
            accessibilityParts.append(issue)
        }
        let combinedAccessibilityLabel = accessibilityParts.joined(separator: ", ")

        return Button {
            choose(instance)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(showRoomName ? "\(roomTitle) · \(tabTitle)" : tabTitle)
                        .font(.body)
                        .lineLimit(1)
                    Text(instance.paneID)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    if let hostName {
                        HStack(spacing: 3) {
                            Symbols.laptopcomputer.image
                                .font(.caption2)
                            Text(hostName)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: .capsule)
                    }
                    Spacer(minLength: 4)
                    Text(instance.pluginID)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary, in: .capsule)
                    statusPill(for: instance, occupied: occupied)
                }
                if showDir || reason != nil {
                    HStack(spacing: 6) {
                        if let reason {
                            let emphasized = reason == .explicitSelection
                                || reason == .recentPartnerExactRole
                                || reason == .recentPartner
                                || reason == .nameAndRoleMatch
                            Text(reason.badgeTitle)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .foregroundStyle(emphasized ? Color.accentColor : Color.secondary)
                                .background(
                                    (emphasized
                                        ? Color.accentColor.opacity(0.14)
                                        : Color.secondary.opacity(0.12)),
                                    in: .capsule
                                )
                        }
                        if showDir {
                            Text(shortenedDir)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                if let occupied {
                    Text("In use by “\(occupied.name)” (\(occupied.status.title))")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if let issue = instance.capabilityIssue {
                    Text(issue)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isHighlighted ? Color.accentColor.opacity(0.16) : nil)
        .accessibilityLabel(combinedAccessibilityLabel)
        .accessibilityIdentifier("workflow-choose-agent-\(instance.id)")
    }

    private func statusAccessibilityLabel(
        for instance: AgentWorkflowInstance,
        occupied: AgentWorkflowRunSummary?
    ) -> String {
        if let occupied {
            return "In use · \(occupied.status.title)"
        }
        if instance.readiness != .ready {
            return instance.readiness.shortTitle
        }
        if occupancy.isKnown {
            return instance.readiness.shortTitle
        }
        return checkingOccupancy ? "Checking…" : "Status unverified"
    }

    @ViewBuilder
    private var footerActions: some View {
        if onAutoCreate != nil || onNewAgent != nil {
            Divider()
            HStack(spacing: 10) {
                if let onAutoCreate {
                    Button {
                        dismiss()
                        onAutoCreate()
                    } label: {
                        Label("Auto-create…", symbol: .sparkles)
                    }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .accessibilityIdentifier("workflow-agent-picker-autocreate")
                }
                if let onNewAgent {
                    Button {
                        dismiss()
                        onNewAgent()
                    } label: {
                        Label("New Agent…", symbol: .plus)
                    }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .accessibilityIdentifier("workflow-agent-picker-new-agent")
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func syncHighlight(in currentModel: AgentWorkflowAgentPickerModel, preferTopWhenUnmoved: Bool = false) {
        let primary = currentModel.primaryVisibleInstances
        if !preferTopWhenUnmoved, let highlightedAgentID {
            let navigable = currentModel.keyboardNavigableInstances(includingUnavailable: effectivelyShowingUnavailable)
            if navigable.contains(where: { $0.agentID == highlightedAgentID }) {
                return
            }
        }
        // Only auto-highlight verified primary candidates so Return never
        // accidentally selects a busy, occupied, or unavailable Agent.
        highlightedAgentID = primary.first?.agentID
    }

    private func moveHighlight(delta: Int, in currentModel: AgentWorkflowAgentPickerModel) {
        userMovedHighlight = true
        let items = currentModel.keyboardNavigableInstances(includingUnavailable: effectivelyShowingUnavailable)
        guard !items.isEmpty else {
            highlightedAgentID = nil
            return
        }
        guard
            let current = highlightedAgentID,
            let index = items.firstIndex(where: { $0.agentID == current }) else {
            highlightedAgentID = delta >= 0 ? items.first?.agentID : items.last?.agentID
            return
        }
        let nextIndex = (index + delta + items.count) % items.count
        highlightedAgentID = items[nextIndex].agentID
    }

    private func selectHighlighted(in currentModel: AgentWorkflowAgentPickerModel) -> KeyPress.Result {
        let navigable = currentModel.keyboardNavigableInstances(includingUnavailable: effectivelyShowingUnavailable)
        let target = highlightedAgentID.flatMap { id in navigable.first { $0.agentID == id } }
            ?? currentModel.primaryVisibleInstances.first
        guard let target else { return .ignored }
        choose(target)
        dismiss()
        return .handled
    }

    @ViewBuilder
    private func statusPill(for instance: AgentWorkflowInstance, occupied: AgentWorkflowRunSummary?) -> some View {
        if let occupied {
            Text("In use · \(occupied.status.title)")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(.orange)
                .background(Color.orange.opacity(0.14), in: .capsule)
        } else if instance.readiness != .ready {
            Text(instance.readiness.shortTitle)
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(instance.readiness.badgeColor)
                .background(instance.readiness.badgeColor.opacity(0.14), in: .capsule)
        } else if occupancy.isKnown {
            Text(instance.readiness.shortTitle)
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(instance.readiness.badgeColor)
                .background(instance.readiness.badgeColor.opacity(0.14), in: .capsule)
        } else {
            Text(checkingOccupancy ? "Checking…" : "Status unverified")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(.secondary)
                .background(.quaternary, in: .capsule)
        }
    }
}
