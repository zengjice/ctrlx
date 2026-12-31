#if os(macOS)
    import CtrlxCommon
    import CtrlxNetworking
    import CtrlxServerCore
    import CtrlxServerRuntime
    import SwiftUI
    import UniformTypeIdentifiers

    /// Resolves live cross-Host routes and Notes storage host candidates for a unified
    /// `WorkspaceRoom` on macOS (Local Mac + all paired remote Hosts).
    @MainActor
    enum MacWorkspaceRoomRouteResolver {
        static func orderedRooms(_ rooms: [WorkspaceRoom]) -> [WorkspaceRoom] {
            let pinned = rooms.filter(\.isPinned)
            let unpinned = rooms.filter { !$0.isPinned }
            return pinned + unpinned
        }

        static func routes(
            for room: WorkspaceRoom,
            coordinator: AppCoordinator,
            tmuxService: TmuxService,
            windowManager: MirrorWindowManager,
            settings: AppSettings,
            isHostConnected: ((String) -> Bool)? = nil
        ) -> [WorkspaceRoomPaneRoute] {
            let store = coordinator.workspaceRoomStore
            let localHostID = store.allowsLocalHostForRooms() ? coordinator.workspaceRecovery?.hostID : nil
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

            return room.members.map { member in
                if let localHostID, member.hostID == localHostID {
                    if let pane = localPanes.first(where: { $0.workspaceIdentity?.paneID == member.paneID }) {
                        let window = localWindows.first { $0.panes.contains { $0.paneId == pane.paneId } }
                        let title = nonEmpty(pane.windowName)
                            ?? nonEmpty(pane.agentSession?.displayName)
                            ?? pane.sessionName
                        return WorkspaceRoomPaneRoute(
                            agentID: member.agentID,
                            host: .local,
                            pairID: nil,
                            hostID: member.hostID,
                            hostDisplayName: "This Mac",
                            sessionName: pane.sessionName,
                            directorySessionID: pane.workspaceIdentity?.sessionID,
                            workingDirectory: pane.currentPath,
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
                    return WorkspaceRoomPaneRoute(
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
                        return WorkspaceRoomPaneRoute(
                            agentID: member.agentID,
                            host: .remote(hostID: host.id),
                            pairID: host.id,
                            hostID: member.hostID,
                            hostDisplayName: host.displayName,
                            sessionName: pane.sessionName,
                            directorySessionID: pane.workspaceIdentity?.sessionID,
                            workingDirectory: pane.currentPath,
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
                    return WorkspaceRoomPaneRoute(
                        agentID: member.agentID,
                        host: .remote(hostID: host.id),
                        pairID: host.id,
                        hostID: member.hostID,
                        hostDisplayName: host.displayName,
                        sessionName: pane?.sessionName,
                        directorySessionID: pane?.workspaceIdentity?.sessionID,
                        workingDirectory: pane?.currentPath,
                        windowStableID: pane?.stableWindowId,
                        tmuxPaneID: pane?.paneId,
                        title: nonEmpty(pane?.windowName) ?? "Offline Agent",
                        subtitle: isConnected ? "Not running on \(host.displayName)" : "\(host.displayName) offline",
                        pluginID: pane?.agentSession?.pluginID,
                        isOnline: false
                    )
                }

                return WorkspaceRoomPaneRoute(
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

        /// Available Mac Hosts eligible to store durable Room Notes under the active account/scope.
        /// Pass `fixedNotesHostID` when opening/accessing a Room whose `notesHostID` is already set
        /// (including a non-primary Host's session promoted in place in self-hosted mode).
        static func availableNotesHosts(
            coordinator: AppCoordinator,
            settings: AppSettings,
            fixedNotesHostID: UUID? = nil
        ) -> [WorkspaceRoomNotesHostOption] {
            let store = coordinator.workspaceRoomStore
            var options: [WorkspaceRoomNotesHostOption] = []
            if
                let localHostID = coordinator.workspaceRecovery?.hostID,
                store.allowsNotesStorageHost(hostID: localHostID, pairID: nil, fixedNotesHostID: fixedNotesHostID) {
                options.append(WorkspaceRoomNotesHostOption(
                    hostID: localHostID,
                    pairID: nil,
                    displayName: "This Mac"
                ))
            }
            let remoteStore = coordinator.remoteRoomStore
            let connectionManager = coordinator.viewerConnectionManager
            for host in settings.pairedHosts where store.allowsRemoteHost(pairID: host.id) {
                guard
                    let connection = connectionManager?.connection(for: host.id),
                    connection.isHostConnected,
                    connection.relayClient.hostSupportsRoomNotes,
                    connection.relayClient.hostSupportsWorkspaceRooms,
                    let hostUUID = remoteStore?.workspaceCatalogsByHost[host.id]?.scope.hostID,
                    store.allowsNotesStorageHost(hostID: hostUUID, pairID: host.id, fixedNotesHostID: fixedNotesHostID) else {
                    continue
                }
                if !options.contains(where: { $0.hostID == hostUUID }) {
                    options.append(WorkspaceRoomNotesHostOption(
                        hostID: hostUUID,
                        pairID: host.id,
                        displayName: host.displayName
                    ))
                }
            }
            return options
        }

        /// Best-effort display names for known Mac Hosts (including currently offline paired Hosts)
        /// used when reporting an unavailable fixed Notes storage Host.
        static func knownHostNamesByID(
            coordinator: AppCoordinator,
            settings: AppSettings
        ) -> [UUID: String] {
            var names: [UUID: String] = [:]
            if let localHostID = coordinator.workspaceRecovery?.hostID {
                names[localHostID] = "This Mac"
            }
            if let remoteStore = coordinator.remoteRoomStore {
                for host in settings.pairedHosts {
                    if let hostUUID = remoteStore.workspaceCatalogsByHost[host.id]?.scope.hostID {
                        names[hostUUID] = host.displayName
                    }
                }
            }
            return names
        }

        enum DraggedAgentResolution: Equatable {
            case resolved(AgentID)
            case ambiguousMultiPane
            case disallowedAccount
            case unresolved
        }

        /// Resolves the exact durable `AgentID` for a tab dropped into a unified Room.
        /// Honors an explicit `drag.agentID` from unified Room tab drags (verified against Host UUID)
        /// and refuses ambiguous multi-pane window drags that lack a pane-specific identity.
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

    /// Unified top-level `Rooms` section embedded inside the macOS `Rooms` sidebar `List`.
    @MainActor
    struct MacWorkspaceRoomsSection: View {
        let onOpenNotes: (WorkspaceRoom, Bool) -> Void
        let onSelectRoom: (UUID) -> Void

        @Environment(AppCoordinator.self) private var coordinator
        @Environment(AppSettings.self) private var settings
        @Environment(TmuxService.self) private var tmuxService
        @Environment(MirrorWindowManager.self) private var windowManager

        @State private var showingCreateSheet = false
        @State private var renamingRoom: WorkspaceRoom?
        @State private var renameDraft = ""
        @State private var descriptionEditingRoom: WorkspaceRoom?
        @State private var descriptionDraft = ""
        @State private var emojiEditingRoom: WorkspaceRoom?
        @State private var emojiDraft = ""
        @State private var deletingRoom: WorkspaceRoom?
        @State private var dropTargetedRoomID: UUID?
        @State private var isDropTargetedForNewRoom = false
        @State private var pendingDroppedTabForNewRoom: WorkbenchTabDrag?
        @State private var actionError: String?

        private var store: WorkspaceRoomStore {
            coordinator.workspaceRoomStore
        }

        private var isSelfHostedMode: Bool {
            if case .relayAccount = store.source {
                return false
            }
            return true
        }

        private var orderedRooms: [WorkspaceRoom] {
            MacWorkspaceRoomRouteResolver.orderedRooms(store.rooms)
        }

        var body: some View {
            Section {
                if let banner = store.offlineReadOnlyBannerText {
                    offlineBanner(banner)
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                if isSelfHostedMode, !settings.pairedHosts.isEmpty {
                    primaryHostPickerBar
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }

                if orderedRooms.isEmpty {
                    emptyCreatePrompt
                        .listRowInsets(EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else {
                    ForEach(Array(orderedRooms.enumerated()), id: \.element.id) { index, room in
                        let routes = MacWorkspaceRoomRouteResolver.routes(
                            for: room,
                            coordinator: coordinator,
                            tmuxService: tmuxService,
                            windowManager: windowManager,
                            settings: settings
                        )
                        let summary = WorkspaceRoomLiveSummary(routes: routes)
                        let isSelected = coordinator.activeWorkspaceMode == .room(room.id)
                        let isDropTargeted = dropTargetedRoomID == room.id

                        SidebarRoomNewNoteContainer(
                            roomName: room.name,
                            accessibilityID: "workspace-room-row-new-note-\(room.id.uuidString)",
                            onNewNote: { onOpenNotes(room, true) }
                        ) {
                            Button {
                                onSelectRoom(room.id)
                            } label: {
                                roomRow(room: room, summary: summary, isSelected: isSelected)
                            }
                            .buttonStyle(.plain)
                        }
                        .id(SidebarRoomCycling.workspaceRoomScrollID(id: room.id))
                        .padding(.vertical, 3)
                        .padding(.horizontal, 6)
                        .background(
                            RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                                .fill(
                                    isDropTargeted
                                        ? Color.accentColor.opacity(0.24)
                                        : (isSelected ? settings.theme.selectedSidebarRowBackgroundColor : Color.clear)
                                )
                        )
                        .background(
                            SidebarSelectionBackground(
                                room: .workspaceRoom(id: room.id),
                                roomID: room.id,
                                suppressNativeHighlight: !settings.highlightSelectedSidebarSession
                            )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                                .strokeBorder(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
                        )
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                        .listRowBackground(Color.clear)
                        .onDrop(of: [.ctrlxWorkbenchTab], isTargeted: Binding(
                            get: { dropTargetedRoomID == room.id },
                            set: { targeted in
                                if targeted {
                                    dropTargetedRoomID = room.id
                                } else if dropTargetedRoomID == room.id {
                                    dropTargetedRoomID = nil
                                }
                            }
                        )) { providers in
                            handleAgentTabDrop(providers: providers, into: room)
                        }
                        .contextMenu {
                            roomContextMenu(room: room, index: index, total: orderedRooms.count)
                        }
                        .accessibilityIdentifier("workspace-room-sidebar-row-\(room.id.uuidString)")
                    }

                    if store.canMutate {
                        HStack(spacing: 6) {
                            Symbols.plus.image
                                .font(.caption2)
                            Text(isDropTargetedForNewRoom ? "Drop to Create New Room" : "Drop Agent here for New Room")
                                .font(.caption2)
                        }
                        .foregroundStyle(isDropTargetedForNewRoom ? Color.accentColor : Color.secondary.opacity(0.75))
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                                .fill(isDropTargetedForNewRoom ? Color.accentColor.opacity(0.14) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                                .strokeBorder(
                                    isDropTargetedForNewRoom ? Color.accentColor : Color.secondary.opacity(0.25),
                                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                                )
                        )
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .onDrop(of: [.ctrlxWorkbenchTab], isTargeted: $isDropTargetedForNewRoom) { providers in
                            handleAgentTabDropForNewRoom(providers: providers)
                        }
                        .accessibilityIdentifier("rooms-new-room-drop-zone")
                    }
                }
            } header: {
                headerBar
            }
            .sheet(isPresented: $showingCreateSheet, onDismiss: {
                pendingDroppedTabForNewRoom = nil
            }) {
                MacRoomCreateSheet { name, description, emoji, color, isPinned in
                    try await createRoom(
                        name: name,
                        description: description,
                        emoji: emoji,
                        color: color,
                        isPinned: isPinned
                    )
                }
            }
            .alert("Rename Room", isPresented: Binding(
                get: { renamingRoom != nil },
                set: {
                    if !$0 {
                        renamingRoom = nil
                    }
                }
            )) {
                TextField("Room name", text: $renameDraft)
                Button("Rename") {
                    if let room = renamingRoom {
                        let name = renameDraft
                        renamingRoom = nil
                        Task { await updateRoom(room, name: name) }
                    }
                }
                Button("Cancel", role: .cancel) { renamingRoom = nil }
            }
            .alert("Edit Room Description", isPresented: Binding(
                get: { descriptionEditingRoom != nil },
                set: {
                    if !$0 {
                        descriptionEditingRoom = nil
                    }
                }
            )) {
                TextField("Description", text: $descriptionDraft)
                Button("Save") {
                    if let room = descriptionEditingRoom {
                        let trimmed = descriptionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        descriptionEditingRoom = nil
                        Task {
                            await updateRoom(
                                room,
                                description: trimmed.isEmpty ? nil : trimmed,
                                clearDescription: trimmed.isEmpty ? true : nil
                            )
                        }
                    }
                }
                Button("Cancel", role: .cancel) { descriptionEditingRoom = nil }
            }
            .alert("Set Room Emoji", isPresented: Binding(
                get: { emojiEditingRoom != nil },
                set: {
                    if !$0 {
                        emojiEditingRoom = nil
                    }
                }
            )) {
                TextField("Emoji", text: $emojiDraft)
                Button("Save") {
                    if let room = emojiEditingRoom {
                        let trimmed = emojiDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        emojiEditingRoom = nil
                        Task {
                            await updateRoom(
                                room,
                                emoji: trimmed.isEmpty ? nil : trimmed,
                                clearEmoji: trimmed.isEmpty ? true : nil
                            )
                        }
                    }
                }
                Button("Cancel", role: .cancel) { emojiEditingRoom = nil }
            }
            .confirmationDialog(
                "Delete Room “\(deletingRoom?.name ?? "")”?",
                isPresented: Binding(
                    get: { deletingRoom != nil },
                    set: {
                        if !$0 {
                            deletingRoom = nil
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                if let room = deletingRoom {
                    Button("Delete Room", role: .destructive) {
                        deletingRoom = nil
                        Task { await deleteRoom(room) }
                    }
                }
                Button("Cancel", role: .cancel) { deletingRoom = nil }
            } message: {
                Text("Deleting this Room removes the grouping only. All Agents remain running in their Host folders.")
            }
            .alert("Room Action Failed", isPresented: Binding(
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
                if store.rooms.isEmpty, !store.isLoading {
                    _ = await store.refresh()
                }
            }
        }

        private var headerBar: some View {
            HStack(spacing: 6) {
                Text("Rooms")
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
                .help("Refresh Rooms")
                .accessibilityIdentifier("rooms-sidebar-refresh")

                Button {
                    showingCreateSheet = true
                } label: {
                    Symbols.plus.image
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .disabled(!store.canMutate)
                .help(store.canMutate ? "New Room" : "Reconnect to create Rooms")
                .accessibilityIdentifier("rooms-sidebar-add")
            }
            .padding(.top, 2)
        }

        private func offlineBanner(_ text: String) -> some View {
            HStack(alignment: .top, spacing: 6) {
                Symbols.wifiSlash.image
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(text)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous))
            .accessibilityIdentifier("rooms-offline-readonly-banner")
        }

        private var primaryHostPickerBar: some View {
            HStack(spacing: 6) {
                Text("Room Storage")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button {
                        settings.primaryRoomHostPairID = nil
                        Task { await coordinator.refreshWorkspaceRoomSource() }
                    } label: {
                        if settings.primaryRoomHostPairID == nil {
                            Label("This Mac", symbol: .checkmark)
                        } else {
                            Text("This Mac")
                        }
                    }
                    ForEach(settings.pairedHosts) { host in
                        Button {
                            settings.primaryRoomHostPairID = host.id
                            Task { await coordinator.refreshWorkspaceRoomSource() }
                        } label: {
                            if settings.primaryRoomHostPairID == host.id {
                                Label(host.displayName, symbol: .checkmark)
                            } else {
                                Text(host.displayName)
                            }
                        }
                    }
                } label: {
                    let activeName: String = if
                        let pairID = settings.primaryRoomHostPairID,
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
                .accessibilityIdentifier("rooms-primary-host-picker")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }

        private var emptyCreatePrompt: some View {
            HStack(spacing: 8) {
                Symbols.rectangleStack.image
                    .font(.caption)
                    .foregroundStyle(isDropTargetedForNewRoom ? Color.accentColor : .secondary)
                Text(
                    isDropTargetedForNewRoom
                        ? "Release to create a Room with this Agent"
                        : "Create a Room or drop an Agent here"
                )
                .font(.caption2)
                .foregroundStyle(isDropTargetedForNewRoom ? Color.accentColor : .secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if store.canMutate {
                    Button("New") {
                        showingCreateSheet = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityIdentifier("rooms-empty-create")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                    .fill(isDropTargetedForNewRoom ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                    .strokeBorder(
                        isDropTargetedForNewRoom ? Color.accentColor : Color.secondary.opacity(0.20),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
            )
            .onDrop(of: [.ctrlxWorkbenchTab], isTargeted: $isDropTargetedForNewRoom) { providers in
                handleAgentTabDropForNewRoom(providers: providers)
            }
            .accessibilityIdentifier("rooms-empty-drop-target")
        }

        private func roomRow(
            room: WorkspaceRoom,
            summary: WorkspaceRoomLiveSummary,
            isSelected: Bool
        ) -> some View {
            let color = room.color.flatMap(RoomColor.init(rawValue:))
            return HStack(spacing: 8) {
                RoomColorBar(color: color)
                    .frame(height: 28)

                Group {
                    if let emoji = room.emoji, !emoji.isEmpty {
                        RoomEmojiBadge(emoji: emoji)
                            .font(.system(size: 15))
                    } else {
                        Symbols.rectangleStackFill.image
                            .font(.system(size: 14))
                            .foregroundStyle(color?.swiftUIColor ?? (isSelected ? Color.accentColor : Color.secondary))
                    }
                }
                .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(room.name)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .lineLimit(1)
                        if room.isPinned {
                            Symbols.pinFill.image
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                        if summary.attentionCount > 0 {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 6, height: 6)
                        }
                    }

                    if let description = room.description, !description.isEmpty {
                        Text(description)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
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
        private func roomContextMenu(room: WorkspaceRoom, index: Int, total: Int) -> some View {
            let disabled = !store.canMutate
            Button {
                onOpenNotes(room, true)
            } label: {
                Label("New Note", symbol: .noteTextBadgePlus)
            }
            Button {
                onOpenNotes(room, false)
            } label: {
                Label("Notes", symbol: .noteText)
            }
            Divider()
            Button {
                Task { await updateRoom(room, isPinned: !room.isPinned) }
            } label: {
                Label(room.isPinned ? "Unpin Room" : "Pin Room", symbol: room.isPinned ? .pinSlash : .pin)
            }
            .disabled(disabled)

            Button {
                renameDraft = room.name
                renamingRoom = room
            } label: {
                Label("Rename…", symbol: .pencil)
            }
            .disabled(disabled)

            Button {
                descriptionDraft = room.description ?? ""
                descriptionEditingRoom = room
            } label: {
                Label(room.description == nil ? "Add Description…" : "Edit Description…", symbol: .pencilLine)
            }
            .disabled(disabled)

            if room.description != nil {
                Button {
                    Task { await updateRoom(room, clearDescription: true) }
                } label: {
                    Label("Remove Description", symbol: .xmark)
                }
                .disabled(disabled)
            }

            EmojiContextMenuButtons(
                currentEmoji: room.emoji,
                isDisabled: disabled,
                onEdit: {
                    emojiDraft = room.emoji ?? ""
                    emojiEditingRoom = room
                },
                onRemove: {
                    Task { await updateRoom(room, clearEmoji: true) }
                }
            )

            ColorContextMenuButtons(
                currentColor: room.color.flatMap(RoomColor.init(rawValue:)),
                isDisabled: disabled,
                onSetColor: { nextColor in
                    Task {
                        await updateRoom(
                            room,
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
                        Task { await moveRoom(at: index, by: -1) }
                    } label: {
                        Label("Move Up", symbol: .arrowUp)
                    }
                    .disabled(disabled)
                }
                if index + 1 < total {
                    Button {
                        Task { await moveRoom(at: index, by: 1) }
                    } label: {
                        Label("Move Down", symbol: .arrowDown)
                    }
                    .disabled(disabled)
                }
            }

            Divider()
            Button(role: .destructive) {
                deletingRoom = room
            } label: {
                Label("Delete Room…", symbol: .trash)
            }
            .disabled(disabled)
        }

        private func createRoom(
            name: String,
            description: String?,
            emoji: String?,
            color: RoomColor?,
            isPinned: Bool
        ) async throws {
            let created = try await store.createRoom(
                name: name,
                description: description,
                emoji: emoji,
                color: color?.rawValue,
                isPinned: isPinned ? true : nil
            )
            if let dropped = pendingDroppedTabForNewRoom {
                pendingDroppedTabForNewRoom = nil
                await assignDraggedTab(dropped, into: created)
            } else {
                onSelectRoom(created.id)
            }
        }

        private func updateRoom(
            _ room: WorkspaceRoom,
            name: String? = nil,
            description: String? = nil,
            clearDescription: Bool? = nil,
            emoji: String? = nil,
            clearEmoji: Bool? = nil,
            color: String? = nil,
            clearColor: Bool? = nil,
            isPinned: Bool? = nil
        ) async {
            do {
                _ = try await store.updateRoom(
                    id: room.id,
                    name: name,
                    description: description,
                    clearDescription: clearDescription,
                    emoji: emoji,
                    clearEmoji: clearEmoji,
                    color: color,
                    clearColor: clearColor,
                    isPinned: isPinned,
                    expectedRevision: room.revision
                )
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func moveRoom(at index: Int, by delta: Int) async {
            var ids = orderedRooms.map(\.id)
            let target = index + delta
            guard ids.indices.contains(index), ids.indices.contains(target) else { return }
            let moved = ids.remove(at: index)
            ids.insert(moved, at: target)
            do {
                try await store.reorderRooms(ids)
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func deleteRoom(_ room: WorkspaceRoom) async {
            do {
                try await store.deleteRoom(id: room.id, expectedRevision: room.revision)
                if coordinator.activeWorkspaceMode == .room(room.id) {
                    coordinator.activeWorkspaceMode = .directorySession
                }
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func handleAgentTabDropForNewRoom(providers: [NSItemProvider]) -> Bool {
            guard store.canMutate, let provider = providers.first else { return false }
            provider.loadDataRepresentation(forTypeIdentifier: UTType.ctrlxWorkbenchTab.identifier) { data, _ in
                guard let data, let drag = try? JSONDecoder().decode(WorkbenchTabDrag.self, from: data) else {
                    return
                }
                Task { @MainActor in
                    guard store.allowsRoomHost(pairID: drag.hostID) else {
                        actionError = "This Agent belongs to a Host on another Relay account and cannot be added to this account's Rooms."
                        return
                    }
                    pendingDroppedTabForNewRoom = drag
                    showingCreateSheet = true
                }
            }
            return true
        }

        private func handleAgentTabDrop(providers: [NSItemProvider], into room: WorkspaceRoom) -> Bool {
            guard store.canMutate, let provider = providers.first else { return false }
            provider.loadDataRepresentation(forTypeIdentifier: UTType.ctrlxWorkbenchTab.identifier) { data, _ in
                guard let data, let drag = try? JSONDecoder().decode(WorkbenchTabDrag.self, from: data) else {
                    return
                }
                Task { @MainActor in
                    await assignDraggedTab(drag, into: room)
                }
            }
            return true
        }

        private func assignDraggedTab(_ drag: WorkbenchTabDrag, into room: WorkspaceRoom) async {
            guard case let .window(stableWindowID) = drag.tab else { return }
            let allowsHost = store.allowsRoomHost(pairID: drag.hostID)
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
            switch MacWorkspaceRoomRouteResolver.resolveDraggedAgent(
                drag,
                allowsHost: allowsHost,
                expectedHostUUID: expectedHostUUID,
                windowPaneIDs: windowPaneIDs
            ) {
            case let .resolved(agentID):
                do {
                    try await store.assignMember(hostID: agentID.hostID, paneID: agentID.paneID, to: room.id)
                    onSelectRoom(room.id)
                } catch {
                    actionError = error.localizedDescription
                }
            case .disallowedAccount:
                actionError = "This Agent belongs to a Host on another Relay account and cannot be added to this account's Rooms."
            case .ambiguousMultiPane:
                actionError = "This window has multiple panes. Use the Agent’s Move to Room menu to choose which pane to move."
            case .unresolved:
                actionError = "Could not identify the dropped Agent tab."
            }
        }
    }

    @MainActor
    private struct MacRoomCreateSheet: View {
        let onCreate: (String, String?, String?, RoomColor?, Bool) async throws -> Void
        @Environment(\.dismiss) private var dismiss

        @State private var name = ""
        @State private var descriptionText = ""
        @State private var emoji = ""
        @State private var color: RoomColor?
        @State private var isPinned = false
        @State private var saving = false
        @State private var error: String?

        var body: some View {
            NavigationStack {
                Form {
                    TextField("Room name", text: $name)
                        .accessibilityIdentifier("room-create-name")
                    TextField("Description (optional)", text: $descriptionText)
                        .accessibilityIdentifier("room-create-description")
                    TextField("Emoji (optional)", text: $emoji)
                        .accessibilityIdentifier("room-create-emoji")
                    Picker("Color", selection: $color) {
                        Text("None").tag(RoomColor?.none)
                        ForEach(RoomColor.allCases) { option in
                            Text(option.displayName).tag(Optional(option))
                        }
                    }
                    Toggle("Pin Room", isOn: $isPinned)
                    if let error {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .formStyle(.grouped)
                .navigationTitle("New Room")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                            .disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create") {
                            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            let trimmedDescription = descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
                            let trimmedEmoji = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
                            saving = true
                            error = nil
                            Task {
                                defer { saving = false }
                                do {
                                    try await onCreate(
                                        trimmedName,
                                        trimmedDescription.isEmpty ? nil : trimmedDescription,
                                        trimmedEmoji.isEmpty ? nil : trimmedEmoji,
                                        color,
                                        isPinned
                                    )
                                    dismiss()
                                } catch {
                                    self.error = error.localizedDescription
                                }
                            }
                        }
                        .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("room-create-submit")
                    }
                }
            }
            .frame(minWidth: 380, minHeight: 280)
        }
    }
#endif
