#if os(macOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI
    import UniformTypeIdentifiers

    /// Resolves live cross-Host routes for a `WorkspaceProject` on macOS (Local Mac + all paired remote Hosts).
    @MainActor
    enum MacProjectRouteResolver {
        static func routes(
            for project: WorkspaceProject,
            coordinator: AppCoordinator,
            tmuxService: TmuxService,
            windowManager: MirrorWindowManager,
            settings: AppSettings,
            isHostConnected: ((String) -> Bool)? = nil
        ) -> [ProjectPaneRoute] {
            let store = coordinator.workspaceProjectStore
            let localHostID = store.allowsLocalHostForProjects() ? coordinator.workspaceRecovery?.hostID : nil
            let localPanes = Array(windowManager.paneStates.values)
            let localWindows = tmuxService.windows

            let remoteStore = coordinator.remoteRoomStore
            let connectionManager = coordinator.viewerConnectionManager
            var pairByHostID: [UUID: PairedHost] = [:]
            if let remoteStore {
                for host in settings.pairedHosts where store.allowsRemoteHost(pairID: host.id) {
                    if let hostUUID = remoteStore.workspaceCatalogsByHost[host.id]?.scope.hostID {
                        pairByHostID[hostUUID] = host
                    }
                }
            }

            return project.members.map { member in
                if let localHostID, member.hostID == localHostID {
                    if let pane = localPanes.first(where: { $0.workspaceIdentity?.paneID == member.paneID }) {
                        let window = localWindows.first { $0.panes.contains { $0.paneId == pane.paneId } }
                        let title = nonEmpty(pane.windowName)
                            ?? nonEmpty(pane.agentSession?.displayName)
                            ?? pane.sessionName
                        return ProjectPaneRoute(
                            agentID: member.agentID,
                            host: .local,
                            pairID: nil,
                            hostID: member.hostID,
                            hostDisplayName: "This Mac",
                            sessionName: pane.sessionName,
                            roomID: pane.workspaceIdentity?.sessionID,
                            windowStableID: window?.stableId ?? pane.stableWindowId,
                            tmuxPaneID: pane.paneId,
                            title: title,
                            subtitle: pane.sessionName,
                            pluginID: pane.agentSession?.pluginID,
                            isOnline: window != nil,
                            isWorking: pane.agentSession?.state == .working,
                            needsAttention: pane.agentSession?.state.needsAttention == true || pane.workflow?.needsAttention == true,
                            hasPendingQuestions: pane.agentSession?.hasPendingQuestions == true,
                            hasActiveWorkflow: pane.workflow != nil
                        )
                    }
                    return ProjectPaneRoute(
                        agentID: member.agentID,
                        host: .local,
                        pairID: nil,
                        hostID: member.hostID,
                        hostDisplayName: "This Mac",
                        title: "Unavailable Agent",
                        subtitle: "Not running in tmux",
                        isOnline: false
                    )
                }

                if let host = pairByHostID[member.hostID] {
                    let isConnected = isHostConnected?(host.id) ?? (connectionManager?.connection(for: host.id)?.isHostConnected == true)
                    let pane = remoteStore?.panes(for: host.id).first { $0.workspaceIdentity?.paneID == member.paneID }
                    let window = pane.flatMap { livePane in
                        remoteStore?.windows(for: host.id).first { $0.panes.contains { $0.paneId == livePane.paneId } }
                    }
                    if isConnected, let pane, let window {
                        let title = nonEmpty(pane.windowName)
                            ?? nonEmpty(pane.agentSession?.displayName)
                            ?? pane.sessionName
                        return ProjectPaneRoute(
                            agentID: member.agentID,
                            host: .remote(hostID: host.id),
                            pairID: host.id,
                            hostID: member.hostID,
                            hostDisplayName: host.displayName,
                            sessionName: pane.sessionName,
                            roomID: pane.workspaceIdentity?.sessionID,
                            windowStableID: window.stableId,
                            tmuxPaneID: pane.paneId,
                            title: title,
                            subtitle: pane.sessionName,
                            pluginID: pane.agentSession?.pluginID,
                            isOnline: true,
                            isWorking: pane.agentSession?.state == .working,
                            needsAttention: pane.agentSession?.state.needsAttention == true || pane.workflow?.needsAttention == true,
                            hasPendingQuestions: pane.agentSession?.hasPendingQuestions == true,
                            hasActiveWorkflow: pane.workflow != nil
                        )
                    }
                    return ProjectPaneRoute(
                        agentID: member.agentID,
                        host: .remote(hostID: host.id),
                        pairID: host.id,
                        hostID: member.hostID,
                        hostDisplayName: host.displayName,
                        sessionName: pane?.sessionName,
                        roomID: pane?.workspaceIdentity?.sessionID,
                        windowStableID: pane?.stableWindowId,
                        tmuxPaneID: pane?.paneId,
                        title: nonEmpty(pane?.windowName) ?? "Offline Agent",
                        subtitle: isConnected ? "Not running on \(host.displayName)" : "\(host.displayName) offline",
                        pluginID: pane?.agentSession?.pluginID,
                        isOnline: false
                    )
                }

                return ProjectPaneRoute(
                    agentID: member.agentID,
                    host: .remote(hostID: member.hostID.uuidString),
                    pairID: nil,
                    hostID: member.hostID,
                    hostDisplayName: "Unpaired / Offline Host",
                    title: "Offline Agent",
                    subtitle: "Host unavailable on this Mac",
                    isOnline: false
                )
            }
        }

        enum DraggedAgentResolution: Equatable {
            case resolved(AgentID)
            case ambiguousMultiPane
            case disallowedAccount
            case unresolved
        }

        /// Resolves the exact durable `AgentID` for a tab dropped into a Project (#17).
        /// Honors an explicit `drag.agentID` from Project tab drags (verified against Host UUID)
        /// and refuses ambiguous multi-pane Room window drags that lack a pane-specific identity.
        static func resolveDraggedAgent(
            _ drag: WorkbenchTabDrag,
            allowsHost: Bool,
            expectedHostUUID: UUID?,
            windowPaneIDs: [UUID?]?
        ) -> DraggedAgentResolution {
            guard case .window = drag.tab else { return .unresolved }
            guard allowsHost else { return .disallowedAccount }
            if let explicit = drag.agentID {
                guard let expectedHostUUID, explicit.hostID == expectedHostUUID else {
                    return .unresolved
                }
                return .resolved(explicit)
            }
            guard let expectedHostUUID, let windowPaneIDs, !windowPaneIDs.isEmpty else {
                return .unresolved
            }
            guard windowPaneIDs.count == 1 else {
                return .ambiguousMultiPane
            }
            guard let onlyPaneID = windowPaneIDs[0] else {
                return .unresolved
            }
            return .resolved(AgentID(hostID: expectedHostUUID, paneID: onlyPaneID))
        }

        private static func nonEmpty(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
    }

    /// Left sidebar `Projects` tab on macOS, sibling to `Rooms` and `Workflows`.
    @MainActor
    struct MacProjectsSidebarView: View {
        @Environment(AppCoordinator.self) private var coordinator
        @Environment(AppSettings.self) private var settings
        @Environment(TmuxService.self) private var tmuxService
        @Environment(MirrorWindowManager.self) private var windowManager

        @State private var showingCreateSheet = false
        @State private var renamingProject: WorkspaceProject?
        @State private var renameDraft = ""
        @State private var emojiEditingProject: WorkspaceProject?
        @State private var emojiDraft = ""
        @State private var deletingProject: WorkspaceProject?
        @State private var dropTargetedProjectID: UUID?
        @State private var isDropTargetedForNewProject = false
        @State private var pendingDroppedTabForNewProject: WorkbenchTabDrag?
        @State private var actionError: String?

        private var store: WorkspaceProjectStore {
            coordinator.workspaceProjectStore
        }

        private var isSelfHostedMode: Bool {
            if case .relayAccount = store.source {
                return false
            }
            return true
        }

        var body: some View {
            VStack(spacing: 0) {
                headerBar
                if let banner = store.offlineReadOnlyBannerText {
                    offlineBanner(banner)
                }
                if isSelfHostedMode, !settings.pairedHosts.isEmpty {
                    primaryHostPickerBar
                }
                Divider()
                projectList
            }
            .sheet(isPresented: $showingCreateSheet, onDismiss: {
                pendingDroppedTabForNewProject = nil
            }) {
                MacProjectCreateSheet { name, emoji, color in
                    try await createProject(name: name, emoji: emoji, color: color)
                }
            }
            .alert("Rename Project", isPresented: Binding(
                get: { renamingProject != nil },
                set: {
                    if !$0 {
                        renamingProject = nil
                    }
                }
            )) {
                TextField("Project name", text: $renameDraft)
                Button("Rename") {
                    if let project = renamingProject {
                        let name = renameDraft
                        renamingProject = nil
                        Task { await updateProject(project, name: name) }
                    }
                }
                Button("Cancel", role: .cancel) { renamingProject = nil }
            }
            .alert("Set Project Emoji", isPresented: Binding(
                get: { emojiEditingProject != nil },
                set: {
                    if !$0 {
                        emojiEditingProject = nil
                    }
                }
            )) {
                TextField("Emoji", text: $emojiDraft)
                Button("Save") {
                    if let project = emojiEditingProject {
                        let trimmed = emojiDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        emojiEditingProject = nil
                        Task {
                            await updateProject(
                                project,
                                emoji: trimmed.isEmpty ? nil : trimmed,
                                clearEmoji: trimmed.isEmpty ? true : nil
                            )
                        }
                    }
                }
                Button("Cancel", role: .cancel) { emojiEditingProject = nil }
            }
            .confirmationDialog(
                "Delete Project “\(deletingProject?.name ?? "")”?",
                isPresented: Binding(
                    get: { deletingProject != nil },
                    set: {
                        if !$0 {
                            deletingProject = nil
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                if let project = deletingProject {
                    Button("Delete Project", role: .destructive) {
                        deletingProject = nil
                        Task { await deleteProject(project) }
                    }
                }
                Button("Cancel", role: .cancel) { deletingProject = nil }
            } message: {
                Text("Deleting this Project removes the grouping only. All Agents remain running in their Rooms.")
            }
            .alert("Project Action Failed", isPresented: Binding(
                get: { actionError != nil },
                set: {
                    if !$0 {
                        actionError = nil
                    }
                }
            )) {
                Button("OK") { actionError = nil }
            } message: {
                Text(actionError ?? "")
            }
            .task {
                if store.projects.isEmpty, !store.isLoading {
                    _ = await store.refresh()
                }
            }
        }

        private var headerBar: some View {
            HStack(spacing: 6) {
                Text("Projects")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { _ = await store.refresh() }
                } label: {
                    Symbols.arrowClockwise.image
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(store.isLoading)
                .help("Refresh Projects")
                .accessibilityIdentifier("projects-sidebar-refresh")

                Button {
                    showingCreateSheet = true
                } label: {
                    Symbols.plus.image
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .disabled(!store.canMutate)
                .help(store.canMutate ? "New Project" : "Reconnect to create Projects")
                .accessibilityIdentifier("projects-sidebar-add")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }

        private func offlineBanner(_ text: String) -> some View {
            HStack(alignment: .top, spacing: 6) {
                Symbols.wifiSlash.image
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(text)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.10))
            .accessibilityIdentifier("projects-offline-readonly-banner")
        }

        private var primaryHostPickerBar: some View {
            HStack(spacing: 6) {
                Text("Storage")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button {
                        settings.primaryProjectHostPairID = nil
                        Task { await coordinator.refreshWorkspaceProjectSource() }
                    } label: {
                        if settings.primaryProjectHostPairID == nil {
                            Label("This Mac", symbol: .checkmark)
                        } else {
                            Text("This Mac")
                        }
                    }
                    ForEach(settings.pairedHosts) { host in
                        Button {
                            settings.primaryProjectHostPairID = host.id
                            Task { await coordinator.refreshWorkspaceProjectSource() }
                        } label: {
                            if settings.primaryProjectHostPairID == host.id {
                                Label(host.displayName, symbol: .checkmark)
                            } else {
                                Text(host.displayName)
                            }
                        }
                    }
                } label: {
                    let activeName: String = if let pairID = settings.primaryProjectHostPairID,
                        let host = settings.pairedHosts.first(where: { $0.id == pairID }) {
                        host.displayName
                    } else {
                        "This Mac"
                    }
                    HStack(spacing: 4) {
                        Symbols.laptopcomputer.image
                            .font(.caption2)
                        Text(activeName)
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityIdentifier("projects-primary-host-picker")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }

        @ViewBuilder
        private var projectList: some View {
            if store.projects.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    ContentUnavailableView {
                        Label("No Projects", symbol: .folder)
                    } description: {
                        Text(
                            isDropTargetedForNewProject
                                ? "Release to create a new Project with this Agent."
                                : "Group Agents across your Macs into Projects to work together and run cross-Host workflows."
                        )
                    } actions: {
                        Button("New Project") {
                            showingCreateSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!store.canMutate)
                        .accessibilityIdentifier("projects-empty-create")
                    }
                    Spacer()
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: CtrlxCornerRadius.md, style: .continuous)
                        .fill(isDropTargetedForNewProject ? Color.accentColor.opacity(0.14) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: CtrlxCornerRadius.md, style: .continuous)
                        .strokeBorder(
                            isDropTargetedForNewProject ? Color.accentColor : Color.clear,
                            style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                        )
                        .padding(8)
                )
                .onDrop(of: [.ctrlxWorkbenchTab], isTargeted: $isDropTargetedForNewProject) { providers in
                    handleAgentTabDropForNewProject(providers: providers)
                }
                .accessibilityIdentifier("projects-empty-drop-target")
            } else {
                List {
                    ForEach(Array(store.projects.enumerated()), id: \.element.id) { index, project in
                        let routes = MacProjectRouteResolver.routes(
                            for: project,
                            coordinator: coordinator,
                            tmuxService: tmuxService,
                            windowManager: windowManager,
                            settings: settings
                        )
                        let summary = ProjectLiveSummary(routes: routes)
                        let isSelected = coordinator.activeWorkspaceMode == .project(project.id)
                        let isDropTargeted = dropTargetedProjectID == project.id

                        Button {
                            coordinator.activeWorkspaceMode = .project(project.id)
                        } label: {
                            projectRow(project: project, summary: summary, isSelected: isSelected)
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 4)
                        .padding(.horizontal, 6)
                        .background(
                            RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                                .fill(
                                    isDropTargeted
                                        ? Color.accentColor.opacity(0.24)
                                        : (isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                                .strokeBorder(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
                        )
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                        .listRowBackground(Color.clear)
                        .onDrop(of: [.ctrlxWorkbenchTab], isTargeted: Binding(
                            get: { dropTargetedProjectID == project.id },
                            set: { targeted in
                                if targeted {
                                    dropTargetedProjectID = project.id
                                } else if dropTargetedProjectID == project.id {
                                    dropTargetedProjectID = nil
                                }
                            }
                        )) { providers in
                            handleAgentTabDrop(providers: providers, into: project)
                        }
                        .contextMenu {
                            projectContextMenu(project: project, index: index, total: store.projects.count)
                        }
                        .accessibilityIdentifier("project-sidebar-row-\(project.id.uuidString)")
                    }

                    // #17b: Empty-space drop zone below rows lets users drag an Agent tab
                    // to create a new Project without accidentally triggering window detach.
                    HStack(spacing: 6) {
                        Symbols.plus.image
                            .font(.caption2)
                        Text(isDropTargetedForNewProject ? "Drop to Create New Project" : "Drop Agent here for New Project")
                            .font(.caption2)
                    }
                    .foregroundStyle(isDropTargetedForNewProject ? Color.accentColor : Color.secondary.opacity(0.75))
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                            .fill(isDropTargetedForNewProject ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                            .strokeBorder(
                                isDropTargetedForNewProject ? Color.accentColor : Color.secondary.opacity(0.25),
                                style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                            )
                    )
                    .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .onDrop(of: [.ctrlxWorkbenchTab], isTargeted: $isDropTargetedForNewProject) { providers in
                        handleAgentTabDropForNewProject(providers: providers)
                    }
                    .accessibilityIdentifier("projects-new-project-drop-zone")
                }
                .listStyle(.sidebar)
                .onDrop(of: [.ctrlxWorkbenchTab], isTargeted: $isDropTargetedForNewProject) { providers in
                    handleAgentTabDropForNewProject(providers: providers)
                }
            }
        }

        private func projectRow(
            project: WorkspaceProject,
            summary: ProjectLiveSummary,
            isSelected: Bool
        ) -> some View {
            let color = project.color.flatMap(RoomColor.init(rawValue:))
            return HStack(spacing: 8) {
                RoomColorBar(color: color)
                    .frame(height: 28)

                Group {
                    if let emoji = project.emoji, !emoji.isEmpty {
                        RoomEmojiBadge(emoji: emoji)
                            .font(.system(size: 15))
                    } else {
                        Symbols.folderFill.image
                            .font(.system(size: 14))
                            .foregroundStyle(color?.swiftUIColor ?? (isSelected ? Color.accentColor : Color.secondary))
                    }
                }
                .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(project.name)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .lineLimit(1)
                        if summary.attentionCount > 0 {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 6, height: 6)
                        }
                    }

                    HStack(spacing: 6) {
                        if summary.totalMembers == 0 {
                            Text("No Agents")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("\(summary.onlineCount)/\(summary.totalMembers) online")
                                .font(.caption2)
                                .foregroundStyle(summary.hasOfflineMembers ? .orange : .secondary)
                            if summary.hostCount > 1 {
                                Text("· \(summary.hostCount) Hosts")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if summary.workingCount > 0 {
                                Text("· \(summary.workingCount) working")
                                    .font(.caption2)
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                    .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }

        @ViewBuilder
        private func projectContextMenu(project: WorkspaceProject, index: Int, total: Int) -> some View {
            let disabled = !store.canMutate
            Button {
                renameDraft = project.name
                renamingProject = project
            } label: {
                Label("Rename…", symbol: .pencil)
            }
            .disabled(disabled)

            EmojiContextMenuButtons(
                currentEmoji: project.emoji,
                isDisabled: disabled,
                onEdit: {
                    emojiDraft = project.emoji ?? ""
                    emojiEditingProject = project
                },
                onRemove: {
                    Task { await updateProject(project, clearEmoji: true) }
                }
            )

            ColorContextMenuButtons(
                currentColor: project.color.flatMap(RoomColor.init(rawValue:)),
                isDisabled: disabled,
                onSetColor: { nextColor in
                    Task {
                        await updateProject(
                            project,
                            color: nextColor?.rawValue,
                            clearColor: nextColor == nil ? true : nil
                        )
                    }
                }
            )

            if total > 1 {
                Divider()
                if index > 0 {
                    Button {
                        Task { await moveProject(at: index, by: -1) }
                    } label: {
                        Label("Move Up", symbol: .arrowUp)
                    }
                    .disabled(disabled)
                }
                if index + 1 < total {
                    Button {
                        Task { await moveProject(at: index, by: 1) }
                    } label: {
                        Label("Move Down", symbol: .arrowDown)
                    }
                    .disabled(disabled)
                }
            }

            Divider()
            Button(role: .destructive) {
                deletingProject = project
            } label: {
                Label("Delete Project…", symbol: .trash)
            }
            .disabled(disabled)
        }

        private func createProject(name: String, emoji: String?, color: RoomColor?) async throws {
            let created = try await store.createProject(name: name, emoji: emoji, color: color?.rawValue)
            if let dropped = pendingDroppedTabForNewProject {
                pendingDroppedTabForNewProject = nil
                await assignDraggedTab(dropped, into: created)
            } else {
                coordinator.activeWorkspaceMode = .project(created.id)
            }
        }

        private func updateProject(
            _ project: WorkspaceProject,
            name: String? = nil,
            emoji: String? = nil,
            clearEmoji: Bool? = nil,
            color: String? = nil,
            clearColor: Bool? = nil
        ) async {
            do {
                _ = try await store.updateProject(
                    id: project.id,
                    name: name,
                    emoji: emoji,
                    clearEmoji: clearEmoji,
                    color: color,
                    clearColor: clearColor,
                    expectedRevision: project.revision
                )
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func moveProject(at index: Int, by delta: Int) async {
            var ids = store.projects.map(\.id)
            let target = index + delta
            guard ids.indices.contains(index), ids.indices.contains(target) else { return }
            let moved = ids.remove(at: index)
            ids.insert(moved, at: target)
            do {
                try await store.reorderProjects(ids)
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func deleteProject(_ project: WorkspaceProject) async {
            do {
                try await store.deleteProject(id: project.id, expectedRevision: project.revision)
                if coordinator.activeWorkspaceMode == .project(project.id) {
                    coordinator.activeWorkspaceMode = .room
                }
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func handleAgentTabDropForNewProject(providers: [NSItemProvider]) -> Bool {
            guard store.canMutate, let provider = providers.first else { return false }
            provider.loadDataRepresentation(forTypeIdentifier: UTType.ctrlxWorkbenchTab.identifier) { data, _ in
                guard let data, let drag = try? JSONDecoder().decode(WorkbenchTabDrag.self, from: data) else {
                    return
                }
                Task { @MainActor in
                    guard store.allowsProjectHost(pairID: drag.hostID) else {
                        actionError = "This Agent belongs to a Host on another Relay account and cannot be added to this account's Projects."
                        return
                    }
                    pendingDroppedTabForNewProject = drag
                    showingCreateSheet = true
                }
            }
            return true
        }

        private func handleAgentTabDrop(providers: [NSItemProvider], into project: WorkspaceProject) -> Bool {
            guard store.canMutate, let provider = providers.first else { return false }
            provider.loadDataRepresentation(forTypeIdentifier: UTType.ctrlxWorkbenchTab.identifier) { data, _ in
                guard let data, let drag = try? JSONDecoder().decode(WorkbenchTabDrag.self, from: data) else {
                    return
                }
                Task { @MainActor in
                    await assignDraggedTab(drag, into: project)
                }
            }
            return true
        }

        private func assignDraggedTab(_ drag: WorkbenchTabDrag, into project: WorkspaceProject) async {
            guard case let .window(stableWindowID) = drag.tab else { return }
            let allowsHost = store.allowsProjectHost(pairID: drag.hostID)
            let expectedHostUUID: UUID?
            let windowPaneIDs: [UUID?]?
            if let pairID = drag.hostID {
                expectedHostUUID = coordinator.remoteRoomStore?.workspaceCatalogsByHost[pairID]?.scope.hostID
                if let window = coordinator.remoteRoomStore?.windows(for: pairID).first(where: { $0.stableId == stableWindowID }) {
                    windowPaneIDs = window.panes.map { $0.workspaceIdentity?.paneID }
                } else {
                    windowPaneIDs = nil
                }
            } else {
                expectedHostUUID = coordinator.workspaceRecovery?.hostID
                if let window = tmuxService.windows.first(where: { $0.stableId == stableWindowID }) {
                    windowPaneIDs = window.panes.map { pane in
                        pane.workspaceIdentity?.paneID ?? windowManager.paneStates[pane.paneId]?.workspaceIdentity?.paneID
                    }
                } else {
                    windowPaneIDs = nil
                }
            }
            switch MacProjectRouteResolver.resolveDraggedAgent(
                drag,
                allowsHost: allowsHost,
                expectedHostUUID: expectedHostUUID,
                windowPaneIDs: windowPaneIDs
            ) {
            case let .resolved(agentID):
                do {
                    try await store.assignMember(hostID: agentID.hostID, paneID: agentID.paneID, to: project.id)
                    coordinator.activeWorkspaceMode = .project(project.id)
                } catch {
                    actionError = error.localizedDescription
                }
            case .disallowedAccount:
                actionError = "This Agent belongs to a Host on another Relay account and cannot be added to this account's Projects."
            case .ambiguousMultiPane:
                actionError = "This window has multiple panes. Use the Agent’s Move to Project menu to choose which pane to move."
            case .unresolved:
                actionError = "Could not identify the dropped Agent tab."
            }
        }
    }

    @MainActor
    private struct MacProjectCreateSheet: View {
        let onCreate: (String, String?, RoomColor?) async throws -> Void
        @Environment(\.dismiss) private var dismiss

        @State private var name = ""
        @State private var emoji = ""
        @State private var color: RoomColor?
        @State private var saving = false
        @State private var error: String?

        var body: some View {
            NavigationStack {
                Form {
                    TextField("Project name", text: $name)
                        .accessibilityIdentifier("project-create-name")
                    TextField("Emoji (optional)", text: $emoji)
                        .accessibilityIdentifier("project-create-emoji")
                    Picker("Color", selection: $color) {
                        Text("None").tag(RoomColor?.none)
                        ForEach(RoomColor.allCases) { option in
                            Text(option.displayName).tag(Optional(option))
                        }
                    }
                    if let error {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .formStyle(.grouped)
                .navigationTitle("New Project")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                            .disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create") {
                            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            let trimmedEmoji = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
                            saving = true
                            error = nil
                            Task {
                                defer { saving = false }
                                do {
                                    try await onCreate(trimmedName, trimmedEmoji.isEmpty ? nil : trimmedEmoji, color)
                                    dismiss()
                                } catch {
                                    self.error = error.localizedDescription
                                }
                            }
                        }
                        .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("project-create-submit")
                    }
                }
            }
            .frame(minWidth: 380, minHeight: 240)
        }
    }
#endif
