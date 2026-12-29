#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    struct WorkspaceProjectNavigation: Hashable, Sendable {
        let projectID: UUID
    }

    @MainActor
    enum IOSProjectRouteResolver {
        static func routes(
            for project: WorkspaceProject,
            roomStore: RoomStore,
            connectionManager: ViewerConnectionManager,
            settings: IOSSettings,
            projectStore: WorkspaceProjectStore? = nil
        ) -> [ProjectPaneRoute] {
            var pairByHostID: [UUID: PairedHost] = [:]
            for host in settings.pairedHosts where projectStore?.allowsRemoteHost(pairID: host.id) != false {
                if let hostUUID = roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID {
                    pairByHostID[hostUUID] = host
                }
            }

            return project.members.map { member in
                if let host = pairByHostID[member.hostID] {
                    let isConnected = connectionManager.connection(for: host.id)?.isHostConnected == true
                    let pane = roomStore.panes(for: host.id).first { $0.workspaceIdentity?.paneID == member.paneID }
                    let window = pane.flatMap { livePane in
                        roomStore.windows(for: host.id).first { $0.panes.contains { $0.paneId == livePane.paneId } }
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
                    subtitle: "Host unavailable on this device",
                    isOnline: false
                )
            }
        }

        private static func nonEmpty(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
    }

    /// Root `Projects` tab list on iOS, sibling to `Rooms` and `Workflows`.
    struct IOSProjectsListView: View {
        @Binding var navigationPath: NavigationPath
        let onOpenSettings: () -> Void

        @Environment(RoomStore.self) private var roomStore
        @Environment(ViewerConnectionManager.self) private var connectionManager
        @Environment(IOSSettings.self) private var settings
        @Environment(WorkspaceProjectStore.self) private var projectStore: WorkspaceProjectStore?
        @Environment(\.hidesRootTabBar) private var hidesRootTabBar

        @State private var searchText = ""
        @State private var editMode: EditMode = .inactive
        @State private var showingCreateSheet = false
        @State private var renamingProject: WorkspaceProject?
        @State private var renameDraft = ""
        @State private var emojiEditingProject: WorkspaceProject?
        @State private var emojiDraft = ""
        @State private var deletingProject: WorkspaceProject?
        @State private var actionError: String?

        private var projects: [WorkspaceProject] {
            projectStore?.projects ?? []
        }

        private var filteredProjects: [WorkspaceProject] {
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return projects }
            return projects.filter { project in
                if project.name.localizedCaseInsensitiveContains(trimmed) {
                    return true
                }
                let routes = IOSProjectRouteResolver.routes(
                    for: project,
                    roomStore: roomStore,
                    connectionManager: connectionManager,
                    settings: settings,
                    projectStore: projectStore
                )
                return routes.contains {
                    $0.title.localizedCaseInsensitiveContains(trimmed)
                        || $0.hostDisplayName.localizedCaseInsensitiveContains(trimmed)
                }
            }
        }

        private var isSelfHostedMode: Bool {
            guard let source = projectStore?.source else { return false }
            if case .relayAccount = source {
                return false
            }
            return true
        }

        var body: some View {
            Group {
                if projects.isEmpty {
                    emptyStateView
                } else {
                    projectsList
                }
            }
            .navigationTitle("Projects")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "Search projects or hosts"
            )
            .environment(\.editMode, $editMode)
            .background {
                IOSRootTabBarVisibilityBridge(shouldHideTabBar: hidesRootTabBar ?? !navigationPath.isEmpty)
            }
            .navigationDestination(for: WorkspaceProjectNavigation.self) { destination in
                IOSProjectWorkspaceView(projectID: destination.projectID)
                    .id(destination)
                    .toolbarVisibility(.hidden, for: .tabBar)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onOpenSettings) {
                        Symbols.gearshape.image
                    }
                    .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingCreateSheet = true
                    } label: {
                        Symbols.plus.image
                    }
                    .disabled(projectStore?.canMutate != true)
                    .accessibilityIdentifier("ios-projects-add")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if editMode == .active {
                        Button("Done") { editMode = .inactive }
                    } else {
                        Menu {
                            Button {
                                Task { _ = await projectStore?.refresh() }
                            } label: {
                                Label("Refresh Projects", symbol: .arrowClockwise)
                            }
                            if projects.count > 1, projectStore?.canMutate == true {
                                Button {
                                    editMode = .active
                                } label: {
                                    Label("Reorder Projects", symbol: .arrowUpArrowDown)
                                }
                            }
                            if isSelfHostedMode, settings.pairedHosts.count > 1 {
                                Menu {
                                    ForEach(settings.pairedHosts) { host in
                                        Button {
                                            settings.primaryProjectHostPairID = host.id
                                        } label: {
                                            if settings.primaryProjectHostPairID == host.id {
                                                Label(host.displayName, symbol: .checkmark)
                                            } else {
                                                Text(host.displayName)
                                            }
                                        }
                                    }
                                } label: {
                                    Label("Primary Project Host", symbol: .laptopcomputer)
                                }
                            }
                        } label: {
                            Symbols.ellipsisCircle.image
                        }
                        .accessibilityIdentifier("ios-projects-more")
                    }
                }
            }
            .sheet(isPresented: $showingCreateSheet) {
                IOSProjectCreateSheet { name, emoji, color in
                    guard let projectStore else { return }
                    let created = try await projectStore.createProject(name: name, emoji: emoji, color: color?.rawValue)
                    navigationPath.append(WorkspaceProjectNavigation(projectID: created.id))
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
                        let nextName = renameDraft
                        renamingProject = nil
                        Task { await updateProject(project, name: nextName) }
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
            .refreshable {
                _ = await projectStore?.refresh()
            }
        }

        private var emptyStateView: some View {
            List {
                if let banner = projectStore?.offlineReadOnlyBannerText {
                    Section {
                        offlineBannerRow(banner)
                    }
                }
                Section {
                    ContentUnavailableView {
                        Label("No Projects", symbol: .folder)
                    } description: {
                        Text("Create a Project to organize Agents across your Macs and run cross-Host workflows.")
                    } actions: {
                        Button("New Project") {
                            showingCreateSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(projectStore?.canMutate != true)
                    }
                    .listRowBackground(Color.clear)
                }
            }
        }

        private var projectsList: some View {
            List {
                if let banner = projectStore?.offlineReadOnlyBannerText {
                    Section {
                        offlineBannerRow(banner)
                    }
                }

                Section {
                    ForEach(filteredProjects) { project in
                        let routes = IOSProjectRouteResolver.routes(
                            for: project,
                            roomStore: roomStore,
                            connectionManager: connectionManager,
                            settings: settings
                        )
                        let summary = ProjectLiveSummary(routes: routes)
                        NavigationLink(value: WorkspaceProjectNavigation(projectID: project.id)) {
                            projectRow(project: project, summary: summary)
                        }
                        .contextMenu {
                            projectContextMenu(project)
                        }
                        .accessibilityIdentifier("ios-project-row-\(project.id.uuidString)")
                    }
                    .onMove(perform: moveProjects)
                }
            }
        }

        private func offlineBannerRow(_ text: String) -> some View {
            HStack(alignment: .top, spacing: 8) {
                Symbols.wifiSlash.image
                    .foregroundStyle(.orange)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("ios-projects-offline-banner")
        }

        private func projectRow(project: WorkspaceProject, summary: ProjectLiveSummary) -> some View {
            let color = project.color.flatMap(RoomColor.init(rawValue:))
            return HStack(spacing: 10) {
                RoomColorBar(color: color)
                    .frame(height: 36)

                Group {
                    if let emoji = project.emoji, !emoji.isEmpty {
                        RoomEmojiBadge(emoji: emoji)
                            .font(.title3)
                    } else {
                        Symbols.folderFill.image
                            .font(.title3)
                            .foregroundStyle(color?.swiftUIColor ?? Color.accentColor)
                    }
                }
                .frame(width: 28)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(project.name)
                            .font(.headline)
                            .lineLimit(1)
                        if summary.attentionCount > 0 {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 8, height: 8)
                        }
                    }

                    HStack(spacing: 6) {
                        if summary.totalMembers == 0 {
                            Text("No Agents")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("\(summary.onlineCount)/\(summary.totalMembers) online")
                                .font(.caption)
                                .foregroundStyle(summary.hasOfflineMembers ? .orange : .secondary)
                            if summary.hostCount > 1 {
                                Text("· \(summary.hostCount) Hosts")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if summary.workingCount > 0 {
                                Text("· \(summary.workingCount) working")
                                    .font(.caption)
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }

        @ViewBuilder
        private func projectContextMenu(_ project: WorkspaceProject) -> some View {
            let disabled = projectStore?.canMutate != true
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

            Divider()
            Button(role: .destructive) {
                deletingProject = project
            } label: {
                Label("Delete Project…", symbol: .trash)
            }
            .disabled(disabled)
        }

        private func updateProject(
            _ project: WorkspaceProject,
            name: String? = nil,
            emoji: String? = nil,
            clearEmoji: Bool? = nil,
            color: String? = nil,
            clearColor: Bool? = nil
        ) async {
            guard let projectStore else { return }
            do {
                _ = try await projectStore.updateProject(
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

        private func deleteProject(_ project: WorkspaceProject) async {
            guard let projectStore else { return }
            do {
                try await projectStore.deleteProject(id: project.id, expectedRevision: project.revision)
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func moveProjects(from source: IndexSet, to destination: Int) {
            guard let projectStore, projectStore.canMutate, searchText.isEmpty else { return }
            var ids = projects.map(\.id)
            ids.move(fromOffsets: source, toOffset: destination)
            Task {
                do {
                    try await projectStore.reorderProjects(ids)
                } catch {
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private struct IOSProjectCreateSheet: View {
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
                    Section("Project") {
                        TextField("Project name", text: $name)
                        TextField("Emoji (optional)", text: $emoji)
                        Picker("Color", selection: $color) {
                            Text("None").tag(RoomColor?.none)
                            ForEach(RoomColor.allCases) { option in
                                Text(option.displayName).tag(Optional(option))
                            }
                        }
                    }
                    if let error {
                        Section {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .navigationTitle("New Project")
                .navigationBarTitleDisplayMode(.inline)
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
                    }
                }
            }
        }
    }
#endif
