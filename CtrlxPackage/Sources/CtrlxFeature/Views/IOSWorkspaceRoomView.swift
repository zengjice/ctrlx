#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    @MainActor
    enum IOSWorkspaceRoomRouteResolver {
        static func orderedRooms(_ rooms: [WorkspaceRoom]) -> [WorkspaceRoom] {
            let pinned = rooms.filter(\.isPinned)
            let unpinned = rooms.filter { !$0.isPinned }
            return pinned + unpinned
        }

        static func routes(
            for room: WorkspaceRoom,
            roomStore: RoomStore,
            connectionManager: ViewerConnectionManager,
            settings: IOSSettings,
            workspaceRoomStore: WorkspaceRoomStore? = nil
        ) -> [WorkspaceRoomPaneRoute] {
            var pairByHostID: [UUID: PairedHost] = [:]
            for host in settings.pairedHosts where workspaceRoomStore?.allowsRemoteHost(pairID: host.id) != false {
                if let hostUUID = roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID {
                    pairByHostID[hostUUID] = host
                }
            }

            return room.members.map { member in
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
                    subtitle: "Host unavailable on this device",
                    isOnline: false
                )
            }
        }

        static func availableNotesHosts(
            roomStore: RoomStore,
            connectionManager: ViewerConnectionManager,
            settings: IOSSettings,
            workspaceRoomStore: WorkspaceRoomStore?,
            fixedNotesHostID: UUID? = nil
        ) -> [WorkspaceRoomNotesHostOption] {
            var options: [WorkspaceRoomNotesHostOption] = []
            for host in settings.pairedHosts where workspaceRoomStore?.allowsRemoteHost(pairID: host.id) != false {
                guard
                    let connection = connectionManager.connection(for: host.id),
                    connection.isHostConnected,
                    connection.relayClient.hostSupportsRoomNotes,
                    connection.relayClient.hostSupportsWorkspaceRooms,
                    let hostUUID = roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID,
                    workspaceRoomStore?.allowsNotesStorageHost(hostID: hostUUID, pairID: host.id, fixedNotesHostID: fixedNotesHostID) == true else {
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

        static func knownHostNamesByID(
            roomStore: RoomStore,
            settings: IOSSettings
        ) -> [UUID: String] {
            var names: [UUID: String] = [:]
            for host in settings.pairedHosts {
                if let hostUUID = roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID {
                    names[hostUUID] = host.displayName
                }
            }
            return names
        }

        private static func nonEmpty(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
    }

    /// Unified mixed-Host Room workspace on iOS.
    ///
    /// Aggregates Agent tabs from multiple paired Hosts into one horizontal tab strip,
    /// mounts each selected tab with pane-level isolation (`scopedPaneID`), and routes
    /// unified Room Notes via `WorkspaceRoomNotesPolicy`.
    struct IOSWorkspaceRoomView: View {
        let roomID: UUID
        let initialExplicitAgentID: AgentID?
        let onNavigateToWorkspaceRoom: ((WorkspaceRoomNavigation) -> Void)?
        let onOpenFallbackRoom: ((RoomNavigation) -> Void)?

        @Environment(RoomStore.self) private var roomStore
        @Environment(IOSFileBrowserWorkspaceStore.self) private var fileWorkspaces
        @Environment(ViewerConnectionManager.self) private var connectionManager
        @Environment(IOSSettings.self) private var settings
        @Environment(WorkspaceRoomStore.self) private var workspaceRoomStore: WorkspaceRoomStore?
        @Environment(\.roomNotesSheetPresenter) private var notesSheetPresenter

        @State private var selectedAgentID: AgentID?
        @State private var hasUserSelectedAgent = false
        @State private var hasResolvedOnlineSelection = false
        @State private var recordedOnlineAgentID: AgentID?
        @State private var showingOfflineRoomTabs = false
        @State private var pendingOfflineRoomAgentSelection: AgentID?
        @State private var initialSessionFit: NewRoomSizing.InitialFit?
        @State private var hostForNewAgent: PairedHost?
        @State private var creatingSelection: ProjectPickerSelection?
        @State private var creationError: String?
        @State private var actionError: String?
        @State private var retryingBindID: UUID?
        @State private var creatingRoomForAgent: (
            agentID: AgentID,
            expectedSource: WorkspaceRoomStore.ExpectedMemberSource
        )?
        @State private var newRoomName = ""
        @State private var pendingNotesHostChoice: (room: WorkspaceRoom, options: [WorkspaceRoomNotesHostOption], newNote: Bool)?
        @State private var fallbackNotesPresentation: RoomNotesSheetPresenter.Presentation?

        private struct RouteAvailability: Equatable {
            let agentID: AgentID
            let isOnline: Bool
        }

        init(
            roomID: UUID,
            initialSelectedAgentID: AgentID? = nil,
            onNavigateToWorkspaceRoom: ((WorkspaceRoomNavigation) -> Void)? = nil,
            onOpenFallbackRoom: ((RoomNavigation) -> Void)? = nil
        ) {
            self.roomID = roomID
            self.initialExplicitAgentID = initialSelectedAgentID
            self._selectedAgentID = State(initialValue: initialSelectedAgentID)
            self.onNavigateToWorkspaceRoom = onNavigateToWorkspaceRoom
            self.onOpenFallbackRoom = onOpenFallbackRoom
        }

        private var room: WorkspaceRoom? {
            workspaceRoomStore?.room(id: roomID)
        }

        private var connectedHosts: [PairedHost] {
            settings.pairedHosts.filter {
                workspaceRoomStore?.allowsRemoteHost(pairID: $0.id) != false
                    && connectionManager.connection(for: $0.id)?.isHostConnected == true
            }
        }

        private var pendingBindsForRoom: [PendingRoomAgentBind] {
            workspaceRoomStore?.pendingBinds.filter { $0.roomID == roomID } ?? []
        }

        var body: some View {
            if let room {
                let routes = IOSWorkspaceRoomRouteResolver.routes(
                    for: room,
                    roomStore: roomStore,
                    connectionManager: connectionManager,
                    settings: settings,
                    workspaceRoomStore: workspaceRoomStore
                )
                let panesByAgent = panesByAgentID(for: routes)
                let fallbackSelectedID = IOSWorkspaceRoomSelectionPolicy.mostRecentlyVisitedAgentID(
                    in: routes,
                    panesByAgentID: panesByAgent,
                    localVisit: settings.lastVisitedAgent
                )
                let activeRoute = routes.first(where: { $0.agentID == selectedAgentID })
                    ?? routes.first(where: { $0.agentID == fallbackSelectedID })
                    ?? routes.first(where: \.isOnline)
                    ?? routes.first
                let routeAvailability = routes.map { RouteAvailability(agentID: $0.agentID, isOnline: $0.isOnline) }

                VStack(spacing: 0) {
                    if let banner = workspaceRoomStore?.offlineReadOnlyBannerText {
                        HStack(spacing: 6) {
                            Symbols.wifiSlash.image
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(banner)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.10))
                    }

                    if !pendingBindsForRoom.isEmpty {
                        pendingBindsBanner
                    }

                    if !routes.isEmpty {
                        tabStrip(routes: routes, activeRoute: activeRoute)
                        Divider()
                    }

                    activeContent(room: room, routes: routes, panesByAgent: panesByAgent, activeRoute: activeRoute)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .navigationTitle(room.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if activeRoute?.isOnline != true, !routes.isEmpty {
                        ToolbarItem(placement: .principal) {
                            Button {
                                pendingOfflineRoomAgentSelection = nil
                                showingOfflineRoomTabs = true
                            } label: {
                                HStack(spacing: 4) {
                                    Text(activeRoute?.title ?? room.name)
                                        .fontWeight(.semibold)
                                        .lineLimit(1)
                                    Symbols.chevronDown.image
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(minHeight: 44)
                            }
                            .accessibilityLabel("Tabs: \(activeRoute?.title ?? room.name)")
                            .accessibilityIdentifier("offline-room-tabs-picker")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            openNotes(for: room, newNote: false)
                        } label: {
                            Symbols.noteText.image
                        }
                        .accessibilityLabel("Room Notes")
                        .accessibilityIdentifier("ios-workspace-room-notes")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        newAgentMenu
                    }
                    if let activeRoute {
                        ToolbarItem(placement: .topBarTrailing) {
                            activeRouteActionsMenu(route: activeRoute, in: room)
                        }
                    }
                }
                .onAppear {
                    settings.recordRoomVisit(
                        hostID: WorkspaceRoomActivityAggregate.visitHostKey.storageKey,
                        sessionName: room.id.uuidString
                    )
                }
                .onDisappear {
                    settings.recordRoomVisit(
                        hostID: WorkspaceRoomActivityAggregate.visitHostKey.storageKey,
                        sessionName: room.id.uuidString
                    )
                }
                .onChange(of: routeAvailability, initial: true) { _, _ in
                    let reconciled = IOSWorkspaceRoomSelectionPolicy.reconcile(
                        initialExplicitAgentID: initialExplicitAgentID,
                        currentSelectedAgentID: selectedAgentID,
                        hasUserSelectedAgent: hasUserSelectedAgent,
                        hasResolvedOnlineSelection: hasResolvedOnlineSelection,
                        recordedOnlineAgentID: recordedOnlineAgentID,
                        routes: routes,
                        panesByAgentID: panesByAgent,
                        localVisit: settings.lastVisitedAgent
                    )
                    if selectedAgentID != reconciled.selectedAgentID {
                        selectedAgentID = reconciled.selectedAgentID
                    }
                    if hasResolvedOnlineSelection != reconciled.hasResolvedOnlineSelection {
                        hasResolvedOnlineSelection = reconciled.hasResolvedOnlineSelection
                    }
                    if recordedOnlineAgentID != reconciled.recordedOnlineAgentID {
                        recordedOnlineAgentID = reconciled.recordedOnlineAgentID
                    }
                    if reconciled.shouldRecordLocalVisit, let resolvedID = reconciled.selectedAgentID {
                        settings.recordAgentVisit(resolvedID)
                    }
                }
                .sheet(isPresented: $showingOfflineRoomTabs, onDismiss: {
                    if let target = pendingOfflineRoomAgentSelection {
                        pendingOfflineRoomAgentSelection = nil
                        selectAgentFromTabs(target)
                    }
                }) {
                    let items = UnifiedRoomTabsBuilder.items(
                        routes: routes,
                        activeAgentID: activeRoute?.agentID,
                        activeWindow: nil,
                        isTerminalVisible: false,
                        panesByAgentID: panesByAgent
                    )
                    UnifiedRoomOfflineTabsSheet(items: items) { agentID in
                        pendingOfflineRoomAgentSelection = agentID
                    }
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(item: $hostForNewAgent) { host in
                    ProjectPickerSheet(
                        host: host,
                        creatingSelection: creatingSelection,
                        creationError: creationError
                    ) { request in
                        Task { await createAgent(on: host, request: request, roomID: room.id) }
                    }
                }
                .sheet(item: $fallbackNotesPresentation) { presentation in
                    RoomNotesView(
                        access: presentation.access,
                        title: presentation.title,
                        newNote: presentation.newNote,
                        autoEnterNewWhenEmpty: presentation.autoEnterNewWhenEmpty,
                        terminalSender: presentation.terminalSender,
                        close: { fallbackNotesPresentation = nil }
                    )
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .presentationContentInteraction(.scrolls)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .confirmationDialog(
                    "Choose Notes Storage Host for “\(pendingNotesHostChoice?.room.name ?? "")”",
                    isPresented: Binding(
                        get: { pendingNotesHostChoice != nil },
                        set: {
                            if !$0 {
                                pendingNotesHostChoice = nil
                            }
                        }
                    ),
                    titleVisibility: .visible
                ) {
                    if let choice = pendingNotesHostChoice {
                        ForEach(choice.options) { option in
                            Button(option.displayName) {
                                let targetRoom = choice.room
                                let newNote = choice.newNote
                                pendingNotesHostChoice = nil
                                presentDeferredNotes(room: targetRoom, preferredOption: option, newNote: newNote)
                            }
                        }
                    }
                    Button("Cancel", role: .cancel) { pendingNotesHostChoice = nil }
                } message: {
                    Text("Notes for this Room will be stored permanently on the chosen Mac. You can access them whenever that Mac is online.")
                }
                .alert("Move to New Room", isPresented: Binding(
                    get: { creatingRoomForAgent != nil },
                    set: {
                        if !$0 {
                            creatingRoomForAgent = nil
                        }
                    }
                )) {
                    TextField("Room name", text: $newRoomName)
                    Button("Create & Move") {
                        let trimmed = newRoomName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let target = creatingRoomForAgent, !trimmed.isEmpty {
                            creatingRoomForAgent = nil
                            newRoomName = ""
                            Task {
                                await createAndMoveMember(
                                    target.agentID,
                                    expectedSource: target.expectedSource,
                                    newRoomName: trimmed
                                )
                            }
                        }
                    }
                    .disabled(newRoomName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel", role: .cancel) {
                        creatingRoomForAgent = nil
                        newRoomName = ""
                    }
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
            } else {
                ContentUnavailableView(
                    "Room Not Found",
                    symbol: .rectangleStack,
                    description: "This Room was deleted or belongs to another account."
                )
            }
        }

        private func tabStrip(routes: [WorkspaceRoomPaneRoute], activeRoute: WorkspaceRoomPaneRoute?) -> some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(routes) { route in
                        let isSelected = activeRoute?.agentID == route.agentID
                        Button {
                            selectMemberByUser(route.agentID, isOnline: route.isOnline)
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(statusDotColor(for: route))
                                    .frame(width: 7, height: 7)
                                Text(route.title)
                                    .font(.caption.weight(isSelected ? .semibold : .medium))
                                    .lineLimit(1)
                                Text(route.hostDisplayName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.10),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("ios-workspace-room-tab-\(route.agentID.paneID.uuidString)")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }

        private var newAgentMenu: some View {
            Menu {
                if connectedHosts.isEmpty {
                    Text("No paired Hosts online")
                } else {
                    ForEach(connectedHosts) { host in
                        Button {
                            creationError = nil
                            hostForNewAgent = host
                        } label: {
                            Label("New Agent on \(host.displayName)…", symbol: .laptopcomputer)
                        }
                    }
                }
            } label: {
                Symbols.plus.image
            }
            .disabled(workspaceRoomStore?.canMutate != true || connectedHosts.isEmpty)
            .accessibilityIdentifier("ios-workspace-room-new-agent")
        }

        private func activeRouteActionsMenu(route: WorkspaceRoomPaneRoute, in room: WorkspaceRoom) -> some View {
            let canMutate = workspaceRoomStore?.canMutate == true
            let capturedSource = WorkspaceRoomStore.ExpectedMemberSource(roomID: room.id, revision: room.revision)
            let otherRooms = IOSWorkspaceRoomRouteResolver.orderedRooms(workspaceRoomStore?.rooms ?? []).filter { $0.id != room.id }
            return Menu {
                Button {
                    openNotes(for: room, newNote: true)
                } label: {
                    Label("New Note", symbol: .noteTextBadgePlus)
                }

                Divider()

                Menu {
                    ForEach(otherRooms) { target in
                        Button(target.name) {
                            Task { await moveMember(route.agentID, expectedSource: capturedSource, to: target.id) }
                        }
                    }
                    if !otherRooms.isEmpty {
                        Divider()
                    }
                    Button {
                        newRoomName = ""
                        creatingRoomForAgent = (agentID: route.agentID, expectedSource: capturedSource)
                    } label: {
                        Label("New Room…", symbol: .plus)
                    }
                } label: {
                    Label("Move to Room…", symbol: .arrowRight)
                }
                .disabled(!canMutate)

                Button(role: .destructive) {
                    Task { await moveMember(route.agentID, expectedSource: capturedSource, to: nil) }
                } label: {
                    Label("Remove from Room", symbol: .xmark)
                }
                .disabled(!canMutate)

                Divider()
                Button {
                    Task { _ = await workspaceRoomStore?.refresh() }
                } label: {
                    Label("Refresh Room", symbol: .arrowClockwise)
                }
            } label: {
                Symbols.ellipsisCircle.image
            }
            .accessibilityIdentifier("ios-workspace-room-actions-menu")
        }

        private var pendingBindsBanner: some View {
            VStack(spacing: 4) {
                ForEach(pendingBindsForRoom) { pending in
                    HStack(spacing: 8) {
                        Symbols.exclamationmarkTriangle.image
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text("Created “\(pending.agentDisplayName)” on its Host, but adding to Room failed.")
                            .font(.caption2)
                            .lineLimit(2)
                        Spacer()
                        Button("Retry") {
                            retryingBindID = pending.id
                            Task {
                                defer { retryingBindID = nil }
                                do {
                                    try await workspaceRoomStore?.retryPendingBind(id: pending.id)
                                } catch {
                                    actionError = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(retryingBindID == pending.id || workspaceRoomStore?.canMutate != true)
                        Button {
                            workspaceRoomStore?.dismissPendingBind(id: pending.id)
                        } label: {
                            Symbols.xmark.image
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.12))
                }
            }
        }

        @ViewBuilder
        private func activeContent(
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            panesByAgent: [AgentID: PaneState],
            activeRoute: WorkspaceRoomPaneRoute?
        ) -> some View {
            if let route = activeRoute {
                if
                    route.isOnline,
                    let pairID = route.pairID,
                    let sessionName = route.sessionName,
                    let tmuxPaneID = route.tmuxPaneID {
                    let ref = fileWorkspaces.catalogs[pairID]?.reference(sessionName: sessionName)
                    let nav = RoomNavigation(
                        sessionName: sessionName,
                        hostId: pairID,
                        reference: ref,
                        paneSelection: .init(paneID: tmuxPaneID)
                    )
                    RoomWorkspaceDestination(
                        destination: nav,
                        initialSessionFit: $initialSessionFit,
                        automaticallyFitOnEntry: true,
                        onMoved: { target in
                            handleReturnedAgentNavigation(target)
                        },
                        onAgentForked: { receipt in
                            Task {
                                await bindCreatedPaneReceipt(
                                    receipt,
                                    pairID: pairID,
                                    hostDisplayName: route.hostDisplayName,
                                    roomID: room.id,
                                    actionLabel: "Forked Agent"
                                )
                            }
                        },
                        onWindowCreated: { receipt in
                            Task {
                                await bindCreatedPaneReceipt(
                                    receipt,
                                    pairID: pairID,
                                    hostDisplayName: route.hostDisplayName,
                                    roomID: room.id,
                                    actionLabel: "New Agent"
                                )
                            }
                        },
                        scopedPaneID: tmuxPaneID,
                        scopedWorkspaceRoomID: room.id,
                        scopedAgentID: route.agentID,
                        unifiedNotesOverride: unifiedNotesOverride(for: room),
                        unifiedTabsOverride: UnifiedRoomTabsOverride(
                            roomID: room.id,
                            routes: routes,
                            activeAgentID: route.agentID,
                            panesByAgentID: panesByAgent,
                            onSelectAgent: { agentID in
                                selectAgentFromTabs(agentID)
                            }
                        )
                    )
                    .id(route.viewIdentity)
                } else {
                    ContentUnavailableView {
                        Label(route.title, symbol: .wifiSlash)
                    } description: {
                        Text(route.subtitle ?? "\(route.hostDisplayName) is currently offline.")
                    } actions: {
                        if workspaceRoomStore?.canMutate == true {
                            let capturedSource = WorkspaceRoomStore.ExpectedMemberSource(roomID: room.id, revision: room.revision)
                            Button("Remove from Room", role: .destructive) {
                                Task { await moveMember(route.agentID, expectedSource: capturedSource, to: nil) }
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("No Agents in \(room.name)", symbol: .sparkles)
                } description: {
                    Text("Tap + to start a new Agent on a paired Host, or move an existing Agent here from Tabs → Move to Room.")
                }
            }
        }

        private func unifiedNotesOverride(for room: WorkspaceRoom) -> UnifiedRoomNotesOverride {
            let availableHosts = IOSWorkspaceRoomRouteResolver.availableNotesHosts(
                roomStore: roomStore,
                connectionManager: connectionManager,
                settings: settings,
                workspaceRoomStore: workspaceRoomStore,
                fixedNotesHostID: room.notesHostID
            )
            let knownNames = IOSWorkspaceRoomRouteResolver.knownHostNamesByID(
                roomStore: roomStore,
                settings: settings
            )
            let badge: RoomNotesBadge? = if
                let fixedHostID = room.notesHostID,
                let option = availableHosts.first(where: { $0.hostID == fixedHostID }),
                let pairID = option.pairID,
                let connection = connectionManager.connection(for: pairID),
                connection.isHostConnected {
                connection.relayClient.cachedRoomNotesBadge(roomID: room.id)
            } else {
                nil
            }
            let readResolution = WorkspaceRoomNotesPolicy.resolve(
                room: room,
                availableHosts: availableHosts,
                knownHostNamesByID: knownNames,
                canMutate: workspaceRoomStore?.canMutate == true,
                forWrite: false
            )
            let isEnabled = switch readResolution {
            case .ready,
                 .unclaimedEmpty,
                 .autoClaim,
                 .needsHostSelection:
                true
            case .unavailable:
                false
            }
            return UnifiedRoomNotesOverride(
                badge: badge,
                isEnabled: isEnabled,
                openNotes: { newNote in openNotes(for: room, newNote: newNote) }
            )
        }

        private func makeDeferredNotesAccess(
            roomID: UUID,
            preferredOption: WorkspaceRoomNotesHostOption? = nil
        ) -> RoomNotesAccess {
            var pendingPreferred = preferredOption
            return RoomNotesAccess.deferredWorkspaceRoom(
                currentFixedAccess: {
                    guard
                        let latest = workspaceRoomStore?.room(id: roomID),
                        let fixedHostID = latest.notesHostID else {
                        return nil
                    }
                    let available = IOSWorkspaceRoomRouteResolver.availableNotesHosts(
                        roomStore: roomStore,
                        connectionManager: connectionManager,
                        settings: settings,
                        workspaceRoomStore: workspaceRoomStore,
                        fixedNotesHostID: fixedHostID
                    )
                    guard let match = available.first(where: { $0.hostID == fixedHostID }), let pairID = match.pairID else {
                        return nil
                    }
                    return connectionManager.liveRoomNotesAccess(
                        hostID: pairID,
                        roomID: roomID,
                        workspaceSourceKey: workspaceRoomStore?.notesReconcileSourceKey
                    )
                },
                resolveForFirstWrite: {
                    guard let store = workspaceRoomStore, let latest = store.room(id: roomID) else {
                        throw RoomNotesWire.Failure("This Room is no longer available.")
                    }
                    let available = IOSWorkspaceRoomRouteResolver.availableNotesHosts(
                        roomStore: roomStore,
                        connectionManager: connectionManager,
                        settings: settings,
                        workspaceRoomStore: store,
                        fixedNotesHostID: latest.notesHostID
                    )
                    let knownNames = IOSWorkspaceRoomRouteResolver.knownHostNamesByID(
                        roomStore: roomStore,
                        settings: settings
                    )
                    switch WorkspaceRoomNotesPolicy.resolve(
                        room: latest,
                        availableHosts: available,
                        knownHostNamesByID: knownNames,
                        canMutate: store.canMutate,
                        forWrite: true
                    ) {
                    case let .ready(match):
                        guard let pairID = match.pairID else {
                            throw RoomNotesWire.Failure("Notes storage Host is unavailable on this device.")
                        }
                        return connectionManager.liveRoomNotesAccess(
                            hostID: pairID,
                            roomID: roomID,
                            workspaceSourceKey: store.notesReconcileSourceKey
                        )
                    case let .autoClaim(option):
                        let updated = try await store.claimNotesHostIfUnset(roomID: roomID, hostID: option.hostID)
                        let refreshedAvailable = IOSWorkspaceRoomRouteResolver.availableNotesHosts(
                            roomStore: roomStore,
                            connectionManager: connectionManager,
                            settings: settings,
                            workspaceRoomStore: store,
                            fixedNotesHostID: updated.notesHostID
                        )
                        let resolved = refreshedAvailable.first(where: { $0.hostID == updated.notesHostID }) ?? option
                        guard let pairID = resolved.pairID else {
                            throw RoomNotesWire.Failure("Notes storage Host is unavailable on this device.")
                        }
                        return connectionManager.liveRoomNotesAccess(
                            hostID: pairID,
                            roomID: updated.id,
                            workspaceSourceKey: store.notesReconcileSourceKey
                        )
                    case let .needsHostSelection(options):
                        let chosen: WorkspaceRoomNotesHostOption?
                        if let preferred = pendingPreferred, options.contains(where: { $0.hostID == preferred.hostID }) {
                            chosen = preferred
                            pendingPreferred = nil
                        } else if let presenter = notesSheetPresenter {
                            chosen = await presenter.chooseHost(roomName: latest.name, options: options)
                        } else {
                            chosen = nil
                        }
                        guard let chosen else {
                            throw CancellationError()
                        }
                        let updated = try await store.claimNotesHostIfUnset(roomID: roomID, hostID: chosen.hostID)
                        let refreshedAvailable = IOSWorkspaceRoomRouteResolver.availableNotesHosts(
                            roomStore: roomStore,
                            connectionManager: connectionManager,
                            settings: settings,
                            workspaceRoomStore: store,
                            fixedNotesHostID: updated.notesHostID
                        )
                        let resolved = refreshedAvailable.first(where: { $0.hostID == updated.notesHostID }) ?? chosen
                        guard let pairID = resolved.pairID else {
                            throw RoomNotesWire.Failure("Notes storage Host is unavailable on this device.")
                        }
                        return connectionManager.liveRoomNotesAccess(
                            hostID: pairID,
                            roomID: updated.id,
                            workspaceSourceKey: store.notesReconcileSourceKey
                        )
                    case let .unavailable(message):
                        throw RoomNotesWire.Failure(message)
                    case .unclaimedEmpty:
                        throw RoomNotesWire.Failure("Unable to determine Notes storage Host for “\(latest.name)”.")
                    }
                }
            )
        }

        private func panesByAgentID(for routes: [WorkspaceRoomPaneRoute]) -> [AgentID: PaneState] {
            var result: [AgentID: PaneState] = [:]
            for route in routes {
                guard route.isOnline, let pairID = route.pairID, let paneID = route.tmuxPaneID else { continue }
                if let pane = roomStore.paneState(for: paneID, hostId: pairID) {
                    result[route.agentID] = pane
                }
            }
            return result
        }

        private func selectMemberByUser(_ agentID: AgentID, isOnline: Bool) {
            hasUserSelectedAgent = true
            selectedAgentID = agentID
            if isOnline {
                hasResolvedOnlineSelection = true
                recordedOnlineAgentID = agentID
                settings.recordAgentVisit(agentID)
            } else {
                recordedOnlineAgentID = nil
            }
        }

        private func selectAgentFromTabs(_ agentID: AgentID) {
            guard let latestRoom = room, latestRoom.members.contains(where: { $0.agentID == agentID }) else {
                return
            }
            let latestRoutes = IOSWorkspaceRoomRouteResolver.routes(
                for: latestRoom,
                roomStore: roomStore,
                connectionManager: connectionManager,
                settings: settings,
                workspaceRoomStore: workspaceRoomStore
            )
            let isOnline = latestRoutes.first(where: { $0.agentID == agentID })?.isOnline == true
            selectMemberByUser(agentID, isOnline: isOnline)
        }

        private func handleReturnedAgentNavigation(_ target: RoomNavigation) {
            switch IOSWorkspaceRoomReturnDestination.resolve(
                currentRoomID: roomID,
                target: target,
                catalog: roomStore.workspaceCatalogsByHost[target.hostId],
                panes: roomStore.panes(for: target.hostId),
                rooms: workspaceRoomStore?.rooms ?? [],
                allowsWorkspaceRoom: workspaceRoomStore?.allowsRemoteHost(pairID: target.hostId) != false
            ) {
            case let .selectMemberInCurrentRoom(agentID):
                selectMemberByUser(agentID, isOnline: true)
            case let .openWorkspaceRoom(roomNav):
                onNavigateToWorkspaceRoom?(roomNav)
            case let .openFallbackFolder(folderNav):
                onOpenFallbackRoom?(folderNav)
            case let .unavailable(message):
                actionError = message
            }
        }

        private func openNotes(for room: WorkspaceRoom, newNote: Bool) {
            let availableHosts = IOSWorkspaceRoomRouteResolver.availableNotesHosts(
                roomStore: roomStore,
                connectionManager: connectionManager,
                settings: settings,
                workspaceRoomStore: workspaceRoomStore,
                fixedNotesHostID: room.notesHostID
            )
            let knownNames = IOSWorkspaceRoomRouteResolver.knownHostNamesByID(
                roomStore: roomStore,
                settings: settings
            )
            switch WorkspaceRoomNotesPolicy.resolve(
                room: room,
                availableHosts: availableHosts,
                knownHostNamesByID: knownNames,
                canMutate: workspaceRoomStore?.canMutate == true,
                forWrite: newNote
            ) {
            case let .ready(option):
                presentNotes(room: room, option: option, newNote: newNote)
            case .unclaimedEmpty:
                presentDeferredNotes(room: room, preferredOption: nil, newNote: false)
            case let .autoClaim(option):
                presentDeferredNotes(room: room, preferredOption: option, newNote: true)
            case let .needsHostSelection(options):
                pendingNotesHostChoice = (room: room, options: options, newNote: newNote)
            case let .unavailable(message):
                actionError = message
            }
        }

        private func presentDeferredNotes(
            room: WorkspaceRoom,
            preferredOption: WorkspaceRoomNotesHostOption?,
            newNote: Bool
        ) {
            let presentation = RoomNotesSheetPresenter.Presentation(
                access: makeDeferredNotesAccess(roomID: room.id, preferredOption: preferredOption),
                title: room.name,
                newNote: newNote,
                autoEnterNewWhenEmpty: newNote,
                terminalSender: nil
            )
            if let notesSheetPresenter {
                notesSheetPresenter.present(presentation)
            } else {
                fallbackNotesPresentation = presentation
            }
        }

        private func presentNotes(
            room: WorkspaceRoom,
            option: WorkspaceRoomNotesHostOption,
            newNote: Bool
        ) {
            guard let pairID = option.pairID else { return }
            let presentation = RoomNotesSheetPresenter.Presentation(
                access: connectionManager.liveRoomNotesAccess(
                    hostID: pairID,
                    roomID: room.id,
                    workspaceSourceKey: workspaceRoomStore?.notesReconcileSourceKey
                ),
                title: room.name,
                newNote: newNote,
                autoEnterNewWhenEmpty: newNote,
                terminalSender: nil
            )
            if let notesSheetPresenter {
                notesSheetPresenter.present(presentation)
            } else {
                fallbackNotesPresentation = presentation
            }
        }

        private func createAgent(on host: PairedHost, request: RoomLaunchRequest, roomID: UUID) async {
            guard creatingSelection == nil else { return }
            creationError = nil
            let agentProject = request.project
            creatingSelection = agentProject.map { .project($0.id) } ?? .newTerminal
            defer { creatingSelection = nil }

            let sessionName = agentProject?.name ?? settings.newRoomName
            let grid = NewRoomSizing.creationGrid(
                automaticFit: settings.newSessionAutoFit,
                width: settings.newSessionWidth,
                height: settings.newSessionHeight
            )
            let command = CreateTmuxSession(
                sessionName: sessionName,
                width: grid.columns,
                height: grid.rows,
                workingDirectory: agentProject?.path,
                configDir: agentProject?.configDir,
                pluginID: agentProject?.pluginID ?? AgentLaunchDefaults.pluginID,
                requireAgentLaunch: request.requiresAgentLaunch,
                worktree: request.worktree,
                providerID: request.providerID,
                reuseDirectorySession: true
            )
            let result = await connectionManager.sendCommand(
                command,
                paneId: "",
                hostId: host.id,
                timeout: request.worktree == nil ? 15 : 180
            )
            switch result {
            case let .success(response):
                hostForNewAgent = nil
                await connectionManager.requestSessionState(for: host.id)
                guard let paneIDString = response.paneId else { return }
                let expectedScope = response.createdPaneScope
                let pollResult = await RemoteRoomBindPoller.poll(
                    isConnected: { connectionManager.connection(for: host.id)?.isHostConnected == true },
                    lookup: {
                        guard
                            let paneState = roomStore.paneState(for: paneIDString, hostId: host.id),
                            connectionManager.connection(for: host.id)?.relayClient.workspaceInputState.createdSessionBinding(
                                pane: paneState,
                                scope: expectedScope
                            ) != nil,
                            let paneUUID = paneState.workspaceIdentity?.paneID,
                            let hostUUID = roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID ?? expectedScope?.hostID else {
                            return nil
                        }
                        let displayName = paneState.windowName.isEmpty ? paneState.sessionName : paneState.windowName
                        return (hostID: hostUUID, paneID: paneUUID, displayName: displayName)
                    },
                    requestRefresh: { await connectionManager.requestSessionState(for: host.id) }
                )
                switch pollResult {
                case let .ready(hostUUID, paneUUID, displayName):
                    await bindCreatedAgent(
                        hostID: hostUUID,
                        paneID: paneUUID,
                        displayName: displayName,
                        roomID: roomID
                    )
                case .disconnected:
                    actionError = "Agent created on \(host.displayName), but connection was interrupted before its pane identity was received. Reconnect and move it into this Room."
                case .timedOut:
                    actionError = "Agent created on \(host.displayName), but its pane identity was not received in time. You can move it into this Room."
                case .cancelled:
                    break
                }
            case let .failure(error):
                creationError = "Failed to create Agent on \(host.displayName): \(error.localizedDescription)"
            }
        }

        private func bindCreatedAgent(hostID: UUID, paneID: UUID, displayName: String, roomID: UUID) async {
            guard let workspaceRoomStore else { return }
            let roomName = workspaceRoomStore.room(id: roomID)?.name ?? "Room"
            do {
                try await workspaceRoomStore.assignMember(
                    hostID: hostID,
                    paneID: paneID,
                    to: roomID,
                    enforceCurrentSource: false
                )
                let createdAgentID = AgentID(hostID: hostID, paneID: paneID)
                selectMemberByUser(createdAgentID, isOnline: true)
            } catch {
                workspaceRoomStore.recordPendingBind(
                    roomID: roomID,
                    roomName: roomName,
                    hostID: hostID,
                    paneID: paneID,
                    agentDisplayName: displayName,
                    error: error
                )
            }
        }

        private func bindCreatedPaneReceipt(
            _ receipt: CreatedWorkspacePaneReceipt,
            pairID: String,
            hostDisplayName: String,
            roomID: UUID,
            actionLabel: String
        ) async {
            let fallbackServerID = receipt.createdPaneScope?.serverID
                ?? receipt.expectedSourceSession?.serverID
                ?? roomStore.workspaceCatalogsByHost[pairID]?.scope.serverID
            let pollResult = await RemoteRoomBindPoller.poll(
                isConnected: { connectionManager.connection(for: pairID)?.isHostConnected == true },
                lookup: {
                    guard
                        let paneState = roomStore.paneState(for: receipt.paneID, hostId: pairID),
                        let identity = paneState.workspaceIdentity,
                        let hostUUID = roomStore.workspaceCatalogsByHost[pairID]?.scope.hostID else {
                        return nil
                    }
                    if let scope = receipt.createdPaneScope {
                        guard hostUUID == scope.hostID else { return nil }
                        if let expectedServer = scope.serverID, identity.serverID != expectedServer {
                            return nil
                        }
                    } else if let fallbackServerID, identity.serverID != fallbackServerID {
                        return nil
                    }
                    guard paneState.sessionName == receipt.sessionName else {
                        return nil
                    }
                    if let expectedSession = receipt.expectedSourceSession {
                        guard identity.isSameSession(as: expectedSession) else {
                            return nil
                        }
                    }
                    if let excludedPaneID = receipt.excludedSourcePaneID, identity.paneID == excludedPaneID {
                        return nil
                    }
                    let displayName = paneState.windowName.isEmpty ? paneState.sessionName : paneState.windowName
                    return (hostID: hostUUID, paneID: identity.paneID, displayName: displayName)
                },
                requestRefresh: { await connectionManager.requestSessionState(for: pairID) }
            )
            switch pollResult {
            case let .ready(hostUUID, paneUUID, displayName):
                await bindCreatedAgent(
                    hostID: hostUUID,
                    paneID: paneUUID,
                    displayName: displayName,
                    roomID: roomID
                )
            case .disconnected:
                actionError = "\(actionLabel) created on \(hostDisplayName), but connection was interrupted before its pane identity was received. Reconnect and move it into this Room."
            case .timedOut:
                actionError = "\(actionLabel) created on \(hostDisplayName), but its pane identity was not received in time. Move it into this Room."
            case .cancelled:
                break
            }
        }

        private func createAndMoveMember(
            _ agentID: AgentID,
            expectedSource: WorkspaceRoomStore.ExpectedMemberSource,
            newRoomName name: String
        ) async {
            guard let workspaceRoomStore else { return }
            do {
                _ = try await workspaceRoomStore.createRoomAndAssignMember(
                    name: name,
                    hostID: agentID.hostID,
                    paneID: agentID.paneID,
                    expectedSource: expectedSource
                )
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func moveMember(
            _ agentID: AgentID,
            expectedSource: WorkspaceRoomStore.ExpectedMemberSource,
            to targetRoomID: UUID?
        ) async {
            guard let workspaceRoomStore else { return }
            do {
                try await workspaceRoomStore.assignMember(
                    hostID: agentID.hostID,
                    paneID: agentID.paneID,
                    to: targetRoomID,
                    expectedSource: expectedSource
                )
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func statusDotColor(for route: WorkspaceRoomPaneRoute) -> Color {
            if !route.isOnline {
                return .secondary.opacity(0.45)
            }
            if route.needsAttention || route.hasPendingQuestions {
                return .orange
            }
            if route.isWorking {
                return .blue
            }
            return .green
        }
    }

    struct IOSWorkspaceRoomCreateSheet: View {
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
                    Section("Room") {
                        TextField("Room name", text: $name)
                        TextField("Description (optional)", text: $descriptionText)
                        TextField("Emoji (optional)", text: $emoji)
                        Picker("Color", selection: $color) {
                            Text("None").tag(RoomColor?.none)
                            ForEach(RoomColor.allCases) { option in
                                Text(option.displayName).tag(Optional(option))
                            }
                        }
                        Toggle("Pin Room", isOn: $isPinned)
                    }
                    if let error {
                        Section {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .navigationTitle("New Room")
                .navigationBarTitleDisplayMode(.inline)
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
                    }
                }
            }
        }
    }
#endif
