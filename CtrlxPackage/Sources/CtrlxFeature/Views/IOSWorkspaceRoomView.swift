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

        static func resources(
            for room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            roomStore: RoomStore,
            fileWorkspaces: IOSFileBrowserWorkspaceStore,
            connectionManager: ViewerConnectionManager,
            settings: IOSSettings,
            workspaceRoomStore: WorkspaceRoomStore? = nil
        ) -> [WorkspaceRoomResourceEntry] {
            var candidates: [WorkspaceRoomTabAggregator.Candidate] = []
            for host in settings.pairedHosts where workspaceRoomStore?.allowsRemoteHost(pairID: host.id) != false {
                guard
                    let connection = connectionManager.connection(for: host.id),
                    connection.isHostConnected,
                    let hostUUID = roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID else {
                    continue
                }
                let client = connection.relayClient
                var sessionIDByName: [String: UUID] = [:]
                for resource in client.resourceRooms {
                    sessionIDByName[resource.name] = resource.id
                }
                var paneUUIDBySessionAndPane: [String: UUID] = [:]
                for pane in roomStore.panes(for: host.id) {
                    if let identity = pane.workspaceIdentity {
                        sessionIDByName[pane.sessionName] = sessionIDByName[pane.sessionName] ?? identity.sessionID
                        paneUUIDBySessionAndPane["\(pane.sessionName):\(pane.paneId)"] = identity.paneID
                    }
                }
                func paneUUID(sessionName: String, paneID: String?) -> UUID? {
                    guard let paneID, !paneID.isEmpty else { return nil }
                    return paneUUIDBySessionAndPane["\(sessionName):\(paneID)"]
                }

                for file in client.fileTabs {
                    guard let sessionID = file.resourceSessionID ?? sessionIDByName[file.sessionName] else { continue }
                    let localTitle = fileWorkspaces.workspace(hostID: host.id, sessionName: file.sessionName)?
                        .tabs.first(where: { $0.id == file.id })?.title
                    let fallback = URL(fileURLWithPath: file.initialDirectory).lastPathComponent
                    let title = localTitle ?? (fallback.isEmpty ? "Files" : fallback)
                    candidates.append(.init(
                        id: WorkspaceRoomResourceTabID(hostID: hostUUID, sessionID: sessionID, kind: .files, tabID: file.id),
                        pairID: host.id,
                        hostDisplayName: host.displayName,
                        sessionName: file.sessionName,
                        title: title,
                        sourcePaneID: file.sourcePaneID,
                        sourcePaneUUID: paneUUID(sessionName: file.sessionName, paneID: file.sourcePaneID),
                        sourceRoomID: file.sourceRoomID,
                        isPrivate: false
                    ))
                }
                for browser in client.browserTabs {
                    guard let sessionID = browser.resourceSessionID ?? sessionIDByName[browser.sessionName] else { continue }
                    candidates.append(.init(
                        id: WorkspaceRoomResourceTabID(hostID: hostUUID, sessionID: sessionID, kind: .browser, tabID: browser.id),
                        pairID: host.id,
                        hostDisplayName: host.displayName,
                        sessionName: browser.sessionName,
                        title: browser.title.isEmpty ? "Browser" : browser.title,
                        sourcePaneID: browser.sourcePaneID,
                        sourcePaneUUID: paneUUID(sessionName: browser.sessionName, paneID: browser.sourcePaneID),
                        sourceRoomID: browser.sourceRoomID,
                        isPrivate: false
                    ))
                }
                for simulator in client.simulatorTabs {
                    guard let sessionID = simulator.resourceSessionID ?? sessionIDByName[simulator.sessionName] else { continue }
                    candidates.append(.init(
                        id: WorkspaceRoomResourceTabID(hostID: hostUUID, sessionID: sessionID, kind: .simulator, tabID: simulator.id),
                        pairID: host.id,
                        hostDisplayName: host.displayName,
                        sessionName: simulator.sessionName,
                        title: simulator.title.isEmpty ? "Simulator" : simulator.title,
                        sourcePaneID: simulator.sourcePaneID,
                        sourcePaneUUID: paneUUID(sessionName: simulator.sessionName, paneID: simulator.sourcePaneID),
                        sourceRoomID: simulator.sourceRoomID,
                        isPrivate: false
                    ))
                }
            }
            return WorkspaceRoomTabAggregator.aggregate(room: room, routes: routes, candidates: candidates)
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
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.scenePhase) private var scenePhase

        @State private var selectedAgentID: AgentID?
        @State private var selectedTab: WorkspaceRoomTabID?
        @State private var lastSelectedGroupTabs: [RoomTabGroup: WorkspaceRoomTabID] = [:]
        @State private var showsRoomTabsSheet = false
        @State private var isResourceAnnotating = false
        @State private var resourceNavigationFeedback = 0
        @State private var initialExpandedSheetGroup: RoomTabGroup?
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
        @State private var tabSwitchFeedback = 0
        @State private var offlineEdgeBounceFeedback = 0
        @State private var offlineSwipePreview = FluidSwipePreview.idle
        @State private var offlineSwipeSession: IOSWorkspaceRoomTabNavigation.SwipeSession?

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
            self._selectedTab = State(initialValue: initialSelectedAgentID.map(WorkspaceRoomTabID.agent))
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

        private var isPresentingRoomOverlay: Bool {
            hostForNewAgent != nil
                || fallbackNotesPresentation != nil
                || pendingNotesHostChoice != nil
                || creatingRoomForAgent != nil
                || actionError != nil
                || showsRoomTabsSheet
                || showingOfflineRoomTabs
                || notesSheetPresenter?.isPresented == true
        }

        private func currentRoutes(for room: WorkspaceRoom) -> [WorkspaceRoomPaneRoute] {
            IOSWorkspaceRoomRouteResolver.routes(
                for: room,
                roomStore: roomStore,
                connectionManager: connectionManager,
                settings: settings,
                workspaceRoomStore: workspaceRoomStore
            )
        }

        private func resolvedActiveRoute(
            in routes: [WorkspaceRoomPaneRoute],
            panesByAgent: [AgentID: PaneState]? = nil
        ) -> WorkspaceRoomPaneRoute? {
            let panes = panesByAgent ?? panesByAgentID(for: routes)
            let fallbackSelectedID = IOSWorkspaceRoomSelectionPolicy.mostRecentlyVisitedAgentID(
                in: routes,
                panesByAgentID: panes,
                localVisit: settings.lastVisitedAgent
            )
            return routes.first(where: { $0.agentID == selectedAgentID })
                ?? routes.first(where: { $0.agentID == fallbackSelectedID })
                ?? routes.first(where: \.isOnline)
                ?? routes.first
        }

        private func resolveRoomTabSwipe(
            _ session: IOSWorkspaceRoomTabNavigation.SwipeSession
        ) -> IOSWorkspaceRoomTabNavigation.Resolution {
            guard !isPresentingRoomOverlay, let liveRoom = room else { return .cancelled }
            let liveRoutes = currentRoutes(for: liveRoom)
            let liveSource = resolvedActiveRoute(in: liveRoutes)?.agentID
            return IOSWorkspaceRoomTabNavigation.resolve(
                session: session,
                currentSourceAgentID: liveSource,
                currentRoutes: liveRoutes
            )
        }

        private func commitRoomTabSwipe(
            _ session: IOSWorkspaceRoomTabNavigation.SwipeSession
        ) -> IOSWorkspaceRoomTabNavigation.Resolution {
            let resolution = resolveRoomTabSwipe(session)
            if case let .switchTo(target) = resolution {
                selectMemberByUser(target.agentID, isOnline: target.isOnline)
                tabSwitchFeedback &+= 1
            }
            return resolution
        }

        private func makeRoomTabSwipeBridge(
            for route: WorkspaceRoomPaneRoute,
            routes: [WorkspaceRoomPaneRoute]
        ) -> WorkspaceRoomTabSwipeBridge {
            WorkspaceRoomTabSwipeBridge(
                frozenSourceAgentID: route.agentID,
                frozenRoutes: routes,
                resolveLive: { resolveRoomTabSwipe($0) },
                commitLive: { commitRoomTabSwipe($0) }
            )
        }

        var body: some View {
            if let room {
                let routes = currentRoutes(for: room)
                let resources = IOSWorkspaceRoomRouteResolver.resources(
                    for: room,
                    routes: routes,
                    roomStore: roomStore,
                    fileWorkspaces: fileWorkspaces,
                    connectionManager: connectionManager,
                    settings: settings,
                    workspaceRoomStore: workspaceRoomStore
                )
                let strip = WorkspaceRoomTabStrip(routes: routes, resources: resources, layout: room.tabLayout)
                let routesByID = Dictionary(uniqueKeysWithValues: routes.map { ($0.agentID, $0) })
                let resourcesByID = Dictionary(uniqueKeysWithValues: resources.map { ($0.id, $0) })
                let panesByAgent = panesByAgentID(for: routes)
                let fallbackSelectedID = IOSWorkspaceRoomSelectionPolicy.mostRecentlyVisitedAgentID(
                    in: routes,
                    panesByAgentID: panesByAgent,
                    localVisit: settings.lastVisitedAgent
                )
                let activeRoute = resolvedActiveRoute(in: routes, panesByAgent: panesByAgent)
                let activeTab: WorkspaceRoomTabID? = {
                    if let current = selectedTab, strip.catalog.contains(current) {
                        return current
                    }
                    if let activeRoute {
                        return .agent(activeRoute.agentID)
                    }
                    return strip.catalog.first
                }()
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

                    if !strip.entries.isEmpty {
                        tabStrip(
                            room: room,
                            strip: strip,
                            routesByID: routesByID,
                            resourcesByID: resourcesByID,
                            activeTab: activeTab
                        )
                        Divider()
                    }

                    activeContent(
                        room: room,
                        routes: routes,
                        panesByAgent: panesByAgent,
                        strip: strip,
                        routesByID: routesByID,
                        resourcesByID: resourcesByID,
                        activeTab: activeTab
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .onPreferenceChange(BrowserAnnotationEditingPreference.self) { isResourceAnnotating = $0 }
                .sensoryFeedback(.selection, trigger: resourceNavigationFeedback)
                .sensoryFeedback(.selection, trigger: tabSwitchFeedback)
                .sensoryFeedback(.impact(weight: .light), trigger: offlineEdgeBounceFeedback)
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
                            initialExpandedSheetGroup = nil
                            showsRoomTabsSheet = true
                        } label: {
                            Symbols.rectangleStack.image
                        }
                        .accessibilityLabel("Room Tabs")
                        .accessibilityIdentifier("ios-workspace-room-tabs-button")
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
                    offlineSwipeSession = nil
                    offlineSwipePreview = .idle
                    settings.recordRoomVisit(
                        hostID: WorkspaceRoomActivityAggregate.visitHostKey.storageKey,
                        sessionName: room.id.uuidString
                    )
                }
                .onChange(of: activeRoute?.agentID) { _, _ in
                    offlineSwipeSession = nil
                    offlineSwipePreview = .idle
                }
                .onChange(of: activeRoute?.isOnline) { _, _ in
                    offlineSwipeSession = nil
                    offlineSwipePreview = .idle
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
                    if selectedTab == nil || selectedTab?.agentID != nil {
                        selectedTab = reconciled.selectedAgentID.map(WorkspaceRoomTabID.agent) ?? strip.catalog.first
                    }
                }
                .onChange(of: strip.catalog, initial: true) { _, catalog in
                    let valid = Set(catalog)
                    lastSelectedGroupTabs = lastSelectedGroupTabs.filter { valid.contains($0.value) }
                    let routeIDs = routes.map(\.agentID)
                    if let current = selectedAgentID, !routeIDs.contains(current) {
                        selectedAgentID = fallbackSelectedID ?? routes.first(where: \.isOnline)?.agentID ?? routeIDs.first
                    } else if selectedAgentID == nil {
                        selectedAgentID = fallbackSelectedID ?? routes.first(where: \.isOnline)?.agentID ?? routeIDs.first
                    }
                    if let currentTab = selectedTab, !valid.contains(currentTab) {
                        selectedTab = selectedAgentID.map(WorkspaceRoomTabID.agent) ?? catalog.first
                    } else if selectedTab == nil {
                        selectedTab = selectedAgentID.map(WorkspaceRoomTabID.agent) ?? catalog.first
                    }
                }
                .onChange(of: RoomTabEntry.groupSelection(activeTab, in: strip.entries), initial: true) { _, selected in
                    if let selected {
                        lastSelectedGroupTabs[selected.group] = selected.tab
                    }
                }
                .sheet(isPresented: $showsRoomTabsSheet) {
                    IOSWorkspaceRoomTabsSheet(
                        room: room,
                        routes: routes,
                        resources: resources,
                        strip: strip,
                        routesByID: routesByID,
                        resourcesByID: resourcesByID,
                        selectedTab: activeTab,
                        lastSelectedGroupTabs: lastSelectedGroupTabs,
                        initialExpandedGroup: initialExpandedSheetGroup,
                        supportsTabLayout: workspaceRoomStore?.supportsRoomTabLayout == true,
                        onSelect: { tab in
                            selectRoomTab(tab, routesByID: routesByID)
                        },
                        onCloseResource: { entry in
                            Task { await closeResource(entry) }
                        },
                        onOpenResource: { kind, route in
                            Task { await openResource(kind, room: room, route: route) }
                        },
                        onEditLayout: { edit in
                            try await applyRoomTabLayoutEdit(edit, strip: strip, roomID: room.id)
                        }
                    )
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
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

        private func selectRoomTab(
            _ tab: WorkspaceRoomTabID,
            routesByID: [AgentID: WorkspaceRoomPaneRoute]? = nil
        ) {
            if case let .agent(agentID) = tab {
                if let routesByID {
                    selectMemberByUser(agentID, isOnline: routesByID[agentID]?.isOnline == true)
                } else {
                    selectAgentFromTabs(agentID)
                }
            } else {
                hasUserSelectedAgent = true
                selectedTab = tab
            }
        }

        private func tabStrip(
            room: WorkspaceRoom,
            strip: WorkspaceRoomTabStrip,
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry],
            activeTab: WorkspaceRoomTabID?
        ) -> some View {
            let activeEntryID = activeTab.flatMap { current in
                strip.entries.first(where: { $0.tabs.contains(current) })?.id
            }
            return ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(strip.entries) { entry in
                            switch entry {
                            case let .tab(tab):
                                if case let .agent(agentID) = tab, let route = routesByID[agentID] {
                                    let isSelected = activeTab == tab
                                    Button {
                                        selectRoomTab(tab, routesByID: routesByID)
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
                                    .id(entry.id)
                                    .accessibilityIdentifier("ios-workspace-room-tab-\(route.agentID.paneID.uuidString)")
                                }
                            case let .group(groupID, members):
                                if let first = members.first {
                                    let displayed = RoomTabEntry.titleMember(
                                        in: members,
                                        selected: activeTab,
                                        lastSelected: lastSelectedGroupTabs[groupID]
                                    ) ?? first
                                    let isSelected = activeTab.map(members.contains) ?? false
                                    let color: Color = switch groupID {
                                    case let .resource(kind): PaneTabGroupStyle.color(for: kind)
                                    case let .manual(uuid): PaneTabGroupStyle.color(for: uuid.uuidString)
                                    }
                                    let title: String = {
                                        switch displayed {
                                        case let .agent(id): return routesByID[id]?.title ?? "Agent"
                                        case let .resource(ref): return resourcesByID[ref]?.title ?? ref.kind.displayName
                                        }
                                    }()
                                    HStack(spacing: 0) {
                                        Button {
                                            selectRoomTab(displayed, routesByID: routesByID)
                                        } label: {
                                            HStack(spacing: 5) {
                                                if case let .resource(kind) = groupID {
                                                    PaneTabGroupStyle.symbol(for: kind).image
                                                        .font(.caption2)
                                                }
                                                Text(title)
                                                    .font(.caption.weight(isSelected ? .semibold : .medium))
                                                    .lineLimit(1)
                                                Text(members.count.formatted())
                                                    .font(.caption2)
                                                    .monospacedDigit()
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(.leading, 10)
                                            .padding(.trailing, 4)
                                            .padding(.vertical, 6)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityIdentifier("ios-workspace-room-group-select-\(groupID)")

                                        Button {
                                            initialExpandedSheetGroup = groupID
                                            showsRoomTabsSheet = true
                                        } label: {
                                            Symbols.chevronDown.image
                                                .font(.caption2)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 6)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("Show Tabs in \(title)")
                                        .accessibilityIdentifier("ios-workspace-room-group-expand-\(groupID)")
                                    }
                                    .foregroundStyle(color)
                                    .background(
                                        color.opacity(isSelected ? 0.18 : 0.08),
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(color.opacity(isSelected ? 1 : 0.5), lineWidth: isSelected ? 1.5 : 1)
                                    )
                                    .id(entry.id)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .onAppear {
                    if let targetID = activeEntryID {
                        proxy.scrollTo(targetID, anchor: .center)
                    }
                }
                .onChange(of: activeEntryID) { _, targetID in
                    guard let targetID else { return }
                    if reduceMotion {
                        proxy.scrollTo(targetID, anchor: .center)
                    } else {
                        withAnimation(.snappy(duration: 0.22)) {
                            proxy.scrollTo(targetID, anchor: .center)
                        }
                    }
                }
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
            strip: WorkspaceRoomTabStrip,
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry],
            activeTab: WorkspaceRoomTabID?
        ) -> some View {
            if case let .resource(ref) = activeTab, let entry = resourcesByID[ref] {
                resourceContent(
                    entry: entry,
                    room: room,
                    routes: routes,
                    strip: strip,
                    resourcesByID: resourcesByID
                )
                .id(entry.id)
            } else if case let .agent(agentID) = activeTab, let route = routesByID[agentID] {
                let swipeBridge = makeRoomTabSwipeBridge(for: route, routes: routes)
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
                        onOpenRoomTabs: {
                            initialExpandedSheetGroup = nil
                            showsRoomTabsSheet = true
                        },
                        onSelectUnifiedResource: { ref in
                            selectRoomTab(.resource(ref), routesByID: routesByID)
                        },
                        unifiedTabsOverride: UnifiedRoomTabsOverride(
                            roomID: room.id,
                            routes: routes,
                            activeAgentID: route.agentID,
                            panesByAgentID: panesByAgent,
                            onSelectAgent: { agentID in
                                selectAgentFromTabs(agentID)
                            }
                        ),
                        roomTabSwipe: swipeBridge
                    )
                    .id(route.viewIdentity)
                } else {
                    offlineRoutePlaceholder(room: room, route: route, routes: routes, swipeBridge: swipeBridge)
                        .id(route.viewIdentity)
                }
            } else {
                ContentUnavailableView {
                    Label("No Agents in \(room.name)", symbol: .sparkles)
                } description: {
                    Text("Tap + to start a new Agent on a paired Host, or move an existing Agent here from Tabs → Move to Room.")
                }
            }
        }

        @ViewBuilder
        private func resourceContent(
            entry: WorkspaceRoomResourceEntry,
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            strip: WorkspaceRoomTabStrip,
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry]
        ) -> some View {
            let liveAgentIDs = Set(routes.filter(\.isOnline).map(\.agentID))
            let previousTarget = strip.adjacentNavigation(
                from: entry.tabRef,
                direction: -1,
                liveAgentIDs: liveAgentIDs,
                resourcesByID: resourcesByID,
                wraps: false
            )
            let nextTarget = strip.adjacentNavigation(
                from: entry.tabRef,
                direction: 1,
                liveAgentIDs: liveAgentIDs,
                resourcesByID: resourcesByID,
                wraps: false
            )
            let sourceRoute = entry.sourceAgentID.flatMap { id in routes.first(where: { $0.agentID == id && $0.isOnline }) }
            let isInManualGroup = room.tabLayout?.reconciled(with: strip.sharedCatalog).groups[entry.tabRef] != nil
            let navigationEnabled = scenePhase == .active && !isResourceAnnotating && !showsRoomTabsSheet

            Group {
                if
                    let pairID = entry.pairID,
                    let connection = connectionManager.connection(for: pairID),
                    connection.isHostConnected {
                    let relayClient = connection.relayClient
                    let hostWindows = roomStore.windows(for: pairID).filter { $0.sessionName == entry.sessionName }
                    let annotationContext = BrowserAnnotationContext.remote(
                        targets: hostWindows.flatMap(\.panes).compactMap(AgentImageTarget.init(pane:)),
                        client: relayClient,
                        didSend: { target in
                            if let match = routes.first(where: { $0.pairID == pairID && $0.tmuxPaneID == target.paneID }) {
                                selectRoomTab(.agent(match.agentID))
                            }
                        }
                    )
                    let resourceTabActions: ResourceTabActions? = relayClient.hostSupportsIndependentResources
                        ? ResourceTabActions { try await ResourceTabClient.request($0, client: relayClient) }
                        : nil
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            PaneTabGroupStyle.symbol(for: entry.kind).image
                                .font(.caption)
                                .foregroundStyle(PaneTabGroupStyle.color(for: entry.kind))
                            Text(entry.title)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Text(entry.hostDisplayName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                            Spacer()
                            if let sourceAgentID = entry.sourceAgentID {
                                Button {
                                    selectRoomTab(.agent(sourceAgentID))
                                } label: {
                                    Label(entry.sourceAgentTitle ?? "Source", symbol: .arrowTurnLeftUp)
                                        .font(.caption2)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            if entry.kind != .simulator || relayClient.hostSupportsSimulatorClosing {
                                Button {
                                    Task { await closeResource(entry) }
                                } label: {
                                    Symbols.xmark.image
                                        .font(.caption2)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.bar)
                        Divider()

                        switch entry.kind {
                        case .files:
                            if let tab = fileWorkspaces.workspace(hostID: pairID, sessionName: entry.sessionName)?
                                .tabs.first(where: { $0.id == entry.tabID })
                                ?? relayClient.fileTabs.first(where: { $0.id == entry.tabID }).map(FileBrowserTab.init(hostTab:)) {
                                WorkspaceFileBrowserView(
                                    tab: tab,
                                    source: .remote(
                                        hostID: pairID,
                                        paneID: tab.sourcePaneID,
                                        resourceSessionID: tab.hostTab?.resourceSessionID,
                                        connection: connection
                                    )
                                )
                                .environment(\.browserAnnotationContext, annotationContext)
                                .environment(\.resourceTabActions, resourceTabActions)
                            } else {
                                ContentUnavailableView("Files Unavailable", symbol: .folder, description: "This Files tab is no longer open.")
                            }
                        case .browser:
                            if let tab = relayClient.browserTabs.first(where: { $0.id == entry.tabID }) {
                                RemoteBrowserView(
                                    tab: tab,
                                    client: relayClient,
                                    onOpenFile: { path in
                                        let initialTab = selectedTab
                                        Task {
                                            do {
                                                let parentDirectory = (path as NSString).deletingLastPathComponent
                                                let response = try await ResourceTabClient.request(
                                                    .init(sessionID: entry.id.sessionID, operation: .open(kind: .files, location: parentDirectory), sourceRoomID: roomID),
                                                    client: relayClient
                                                )
                                                if let file = response.file {
                                                    _ = fileWorkspaces.adopt(file, hostID: pairID, selectedFile: path)
                                                    if selectedTab == initialTab {
                                                        selectRoomTab(.resource(.init(
                                                            hostID: entry.id.hostID,
                                                            sessionID: file.resourceSessionID ?? entry.id.sessionID,
                                                            kind: .files,
                                                            tabID: file.id
                                                        )))
                                                    }
                                                }
                                            } catch {
                                                actionError = error.localizedDescription
                                            }
                                        }
                                    },
                                    onOpenBrowser: { opened in
                                        let sessionID = opened.resourceSessionID ?? entry.id.sessionID
                                        selectRoomTab(.resource(.init(hostID: entry.id.hostID, sessionID: sessionID, kind: .browser, tabID: opened.id)))
                                    }
                                )
                                .environment(\.browserAnnotationContext, annotationContext)
                                .environment(\.resourceTabActions, resourceTabActions)
                            } else {
                                ContentUnavailableView("Browser Unavailable", symbol: .globe, description: "This Browser tab is no longer open.")
                            }
                        case .simulator:
                            if let tab = relayClient.simulatorTabs.first(where: { $0.id == entry.tabID }) {
                                RemoteSimulatorView(tab: tab, client: relayClient)
                                    .environment(\.browserAnnotationContext, annotationContext)
                                    .environment(\.resourceTabActions, resourceTabActions)
                            } else {
                                ContentUnavailableView("Simulator Unavailable", symbol: .iphone, description: "This Simulator tab is no longer open.")
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("Host Offline", symbol: .wifiSlash, description: "\(entry.hostDisplayName) is currently offline.")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ResourceTabNavigationBar(
                    sourceName: sourceRoute?.title,
                    isAgentSource: sourceRoute != nil,
                    navigatesWithinGroup: !isInManualGroup,
                    canNavigatePrevious: previousTarget != nil,
                    canNavigateNext: nextTarget != nil,
                    isEnabled: navigationEnabled
                ) { action in
                    guard navigationEnabled, selectedTab == entry.tabRef else { return }
                    switch action {
                    case .source:
                        if let sourceRoute {
                            selectRoomTab(.agent(sourceRoute.agentID))
                        }
                    case .previous:
                        switch previousTarget {
                        case let .tab(next): selectRoomTab(next)
                        case let .sourceAgent(agentID): selectRoomTab(.agent(agentID))
                        case nil: break
                        }
                    case .next:
                        switch nextTarget {
                        case let .tab(next): selectRoomTab(next)
                        case let .sourceAgent(agentID): selectRoomTab(.agent(agentID))
                        case nil: break
                        }
                    case .tabs:
                        initialExpandedSheetGroup = nil
                        showsRoomTabsSheet = true
                    }
                    if selectedTab != entry.tabRef || showsRoomTabsSheet {
                        resourceNavigationFeedback += 1
                    }
                }
                .id(entry.id)
            }
        }

        private func openResource(_ kind: ResourceTabKind, room: WorkspaceRoom, route: WorkspaceRoomPaneRoute) async {
            guard
                let pairID = route.pairID,
                let sessionName = route.sessionName,
                let connection = connectionManager.connection(for: pairID),
                connection.isHostConnected else {
                actionError = "\(route.hostDisplayName) is currently offline."
                return
            }
            let client = connection.relayClient
            guard let sessionID = route.directorySessionID ?? client.resourceRooms.first(where: { $0.name == sessionName })?.id else {
                actionError = "Refresh \(route.hostDisplayName) before opening a tab."
                return
            }
            let initialTab = selectedTab
            do {
                let response = try await ResourceTabClient.request(
                    ResourceTabRequest(sessionID: sessionID, operation: .open(kind: kind, location: nil), sourceRoomID: room.id),
                    client: client
                )
                if let file = response.file {
                    _ = fileWorkspaces.adopt(file, hostID: pairID)
                }
                if let openedID = response.file?.id ?? response.browser?.id ?? response.simulator?.id {
                    let resolvedSessionID = response.file?.resourceSessionID
                        ?? response.browser?.resourceSessionID
                        ?? response.simulator?.resourceSessionID
                        ?? sessionID
                    if selectedTab == initialTab {
                        selectRoomTab(.resource(.init(hostID: route.hostID, sessionID: resolvedSessionID, kind: kind, tabID: openedID)))
                    }
                }
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func closeResource(_ entry: WorkspaceRoomResourceEntry) async {
            guard
                let pairID = entry.pairID,
                let connection = connectionManager.connection(for: pairID),
                connection.isHostConnected else {
                actionError = "\(entry.hostDisplayName) is currently offline."
                return
            }
            let client = connection.relayClient
            do {
                switch entry.kind {
                case .files:
                    try await HostFileTabClient.close(connection: connection, id: entry.tabID)
                case .browser:
                    if let tab = client.browserTabs.first(where: { $0.id == entry.tabID }) {
                        try await RemoteBrowserSession.close(tab: tab, client: client)
                    }
                case .simulator:
                    if let tab = client.simulatorTabs.first(where: { $0.id == entry.tabID }) {
                        try await RemoteSimulatorSession.close(tab: tab, client: client)
                    }
                }
                if selectedTab == entry.tabRef {
                    if let agentID = selectedAgentID {
                        selectAgentFromTabs(agentID)
                    } else {
                        selectedTab = nil
                    }
                }
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func applyRoomTabLayoutEdit(
            _ edit: WorkspaceRoomTabLayout.Edit,
            strip: WorkspaceRoomTabStrip,
            roomID: UUID
        ) async throws {
            guard let store = workspaceRoomStore else {
                throw WorkspaceRoomError(code: .unavailable, message: "Room sync is unavailable.")
            }
            _ = try await store.updateRoomTabLayout(roomID: roomID) { current, _ in
                try strip.applyingOrThrowing(edit, to: current)
            }
        }

        private func offlineRoutePlaceholder(
            room: WorkspaceRoom,
            route: WorkspaceRoomPaneRoute,
            routes: [WorkspaceRoomPaneRoute],
            swipeBridge: WorkspaceRoomTabSwipeBridge
        ) -> some View {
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay(alignment: .center) {
                FluidSwipePreviewPill(preview: offlineSwipePreview, reduceMotion: reduceMotion)
            }
            .gesture(WorkspaceRoomContentSwipe(
                isEnabled: routes.count > 1 && scenePhase == .active && !isPresentingRoomOverlay,
                onProgress: { [frozenBridge = swipeBridge] translationX, direction, velocityX in
                    updateOfflineSwipePreview(
                        translationX: translationX,
                        direction: direction,
                        velocityX: velocityX,
                        startBridge: frozenBridge
                    )
                },
                onSwitch: { [frozenBridge = swipeBridge] direction in
                    commitOfflineSwipe(direction: direction, startBridge: frozenBridge)
                }
            ))
        }

        private func updateOfflineSwipePreview(
            translationX: CGFloat,
            direction: TerminalWindowSwipePolicy.Direction?,
            velocityX: CGFloat,
            startBridge: WorkspaceRoomTabSwipeBridge
        ) {
            guard let direction else {
                offlineSwipeSession = nil
                if offlineSwipePreview != .idle {
                    let remaining = max(24, abs(offlineSwipePreview.offset))
                    CtrlxMotion.withMomentumAnimation(
                        gestureVelocity: -velocityX,
                        remainingDistance: remaining,
                        reduceMotion: reduceMotion
                    ) {
                        offlineSwipePreview = .idle
                    }
                }
                return
            }
            if offlineSwipeSession == nil || offlineSwipeSession?.direction != direction {
                offlineSwipeSession = startBridge.beginSession(direction: direction)
            }
            guard abs(translationX) > 6 else {
                if offlineSwipePreview != .idle {
                    let remaining = max(24, abs(offlineSwipePreview.offset))
                    CtrlxMotion.withMomentumAnimation(
                        gestureVelocity: -velocityX,
                        remainingDistance: remaining,
                        reduceMotion: reduceMotion
                    ) {
                        offlineSwipePreview = .idle
                    }
                }
                return
            }
            guard let session = offlineSwipeSession else {
                if offlineSwipePreview != .idle {
                    offlineSwipePreview = .idle
                }
                return
            }
            let step = direction == .next ? 1 : -1
            let hasTarget: Bool
            let targetTitle: String
            switch startBridge.resolveLive(session) {
            case let .switchTo(target):
                hasTarget = true
                targetTitle = target.title
            case .boundary:
                hasTarget = false
                targetTitle = step > 0 ? "Last Tab" : "First Tab"
            case .cancelled,
                 .fallbackToFolderResources:
                if offlineSwipePreview != .idle {
                    offlineSwipePreview = .idle
                }
                return
            }
            if !hasTarget, !offlineSwipePreview.isRubberBanding {
                offlineEdgeBounceFeedback &+= 1
            }
            let shifted = FluidPhysics.previewOffset(
                translation: translationX,
                hasTargetInDirection: hasTarget,
                dimension: 240,
                maxFreeShift: 48
            )
            offlineSwipePreview = FluidSwipePreview(
                offset: shifted,
                direction: step,
                targetTitle: targetTitle,
                isRubberBanding: !hasTarget,
                isReadyToCommit: hasTarget && abs(translationX) >= TerminalWindowSwipePolicy.commitDistance
            )
        }

        private func commitOfflineSwipe(
            direction: TerminalWindowSwipePolicy.Direction,
            startBridge: WorkspaceRoomTabSwipeBridge
        ) {
            let locked = offlineSwipeSession?.direction == direction ? offlineSwipeSession : nil
            guard let session = locked ?? startBridge.beginSession(direction: direction) else { return }
            _ = startBridge.commitLive(session)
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
            selectedTab = .agent(agentID)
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

    struct IOSWorkspaceRoomTabsSheet: View {
        let room: WorkspaceRoom
        let routes: [WorkspaceRoomPaneRoute]
        let resources: [WorkspaceRoomResourceEntry]
        let strip: WorkspaceRoomTabStrip
        let routesByID: [AgentID: WorkspaceRoomPaneRoute]
        let resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry]
        let selectedTab: WorkspaceRoomTabID?
        let lastSelectedGroupTabs: [RoomTabGroup: WorkspaceRoomTabID]
        let initialExpandedGroup: RoomTabGroup?
        let supportsTabLayout: Bool
        let onSelect: (WorkspaceRoomTabID) -> Void
        let onCloseResource: (WorkspaceRoomResourceEntry) -> Void
        let onOpenResource: (ResourceTabKind, WorkspaceRoomPaneRoute) -> Void
        let onEditLayout: (WorkspaceRoomTabLayout.Edit) async throws -> Void

        @Environment(\.dismiss) private var dismiss
        @State private var expandedGroup: RoomTabGroup?
        @State private var layoutError: String?

        init(
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            resources: [WorkspaceRoomResourceEntry],
            strip: WorkspaceRoomTabStrip,
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry],
            selectedTab: WorkspaceRoomTabID?,
            lastSelectedGroupTabs: [RoomTabGroup: WorkspaceRoomTabID],
            initialExpandedGroup: RoomTabGroup?,
            supportsTabLayout: Bool,
            onSelect: @escaping (WorkspaceRoomTabID) -> Void,
            onCloseResource: @escaping (WorkspaceRoomResourceEntry) -> Void,
            onOpenResource: @escaping (ResourceTabKind, WorkspaceRoomPaneRoute) -> Void,
            onEditLayout: @escaping (WorkspaceRoomTabLayout.Edit) async throws -> Void
        ) {
            self.room = room
            self.routes = routes
            self.resources = resources
            self.strip = strip
            self.routesByID = routesByID
            self.resourcesByID = resourcesByID
            self.selectedTab = selectedTab
            self.lastSelectedGroupTabs = lastSelectedGroupTabs
            self.initialExpandedGroup = initialExpandedGroup
            self.supportsTabLayout = supportsTabLayout
            self.onSelect = onSelect
            self.onCloseResource = onCloseResource
            self.onOpenResource = onOpenResource
            self.onEditLayout = onEditLayout
            self._expandedGroup = State(initialValue: initialExpandedGroup)
        }

        private var onlineTargetRoute: WorkspaceRoomPaneRoute? {
            if case let .agent(agentID) = selectedTab, let active = routesByID[agentID], active.isOnline, active.sessionName != nil {
                return active
            }
            return routes.first(where: { $0.isOnline && $0.sessionName != nil })
        }

        var body: some View {
            NavigationStack {
                List {
                    Section("Room Tabs") {
                        ForEach(Array(strip.entries.enumerated()), id: \.element.id) { index, entry in
                            switch entry {
                            case let .tab(tab):
                                memberRow(tab, entryIndex: index, group: nil, members: nil)
                            case let .group(groupID, members):
                                if let first = members.first {
                                    let displayed = RoomTabEntry.titleMember(
                                        in: members,
                                        selected: selectedTab,
                                        lastSelected: lastSelectedGroupTabs[groupID]
                                    ) ?? first
                                    let mergeTargets = strip.mergeTargets(
                                        for: entry,
                                        selected: selectedTab,
                                        lastSelected: lastSelectedGroupTabs[groupID]
                                    )
                                    let manualID: UUID? = if case let .manual(uuid) = groupID { uuid } else { nil }
                                    IOSTabGroupHeader(
                                        isExpanded: Binding(
                                            get: { expandedGroup == groupID },
                                            set: { expandedGroup = $0 ? groupID : nil }
                                        ),
                                        canUngroup: supportsTabLayout,
                                        onSelect: {
                                            onSelect(displayed)
                                            dismiss()
                                        },
                                        onUngroup: groupID.isAutomatic ? nil : {
                                            applyEdit(.ungroup(first))
                                        }
                                    ) {
                                        groupHeaderLabel(groupID: groupID, displayed: displayed, count: members.count)
                                    }
                                    .onDrag {
                                        IOSWorkspaceRoomTabDrag.provider(
                                            roomID: room.id,
                                            tab: displayed,
                                            group: members,
                                            manualGroupID: manualID,
                                            resourceKind: groupID.resourceKind
                                        )
                                    }
                                    .modifier(IOSWorkspaceRoomTabDropTarget(
                                        drop: IOSWorkspaceRoomTabDrop(
                                            roomID: room.id,
                                            strip: strip,
                                            supportsTabLayout: supportsTabLayout,
                                            destination: .groupHeader(
                                                group: groupID,
                                                members: members,
                                                mergeTargets: mergeTargets
                                            )
                                        ),
                                        apply: { applyEdit($0) },
                                        onFailure: { layoutError = $0.message }
                                    ))
                                    .contextMenu {
                                        groupReorderMenu(groupID: groupID, members: members, entryIndex: index)
                                    }

                                    if expandedGroup == groupID {
                                        ForEach(members, id: \.self) { member in
                                            memberRow(member, entryIndex: index, group: groupID, members: members)
                                                .padding(.leading, 12)
                                        }
                                    }
                                }
                            }
                        }

                        if !strip.entries.isEmpty {
                            Color.clear
                                .frame(height: 24)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                .modifier(IOSWorkspaceRoomTabDropTarget(
                                    drop: IOSWorkspaceRoomTabDrop(
                                        roomID: room.id,
                                        strip: strip,
                                        supportsTabLayout: supportsTabLayout,
                                        destination: .end
                                    ),
                                    apply: { applyEdit($0) },
                                    onFailure: { layoutError = $0.message }
                                ))
                                .accessibilityHidden(true)
                        }
                    }

                    if let target = onlineTargetRoute {
                        Section("Open in \(room.name) (\(target.hostDisplayName))") {
                            Button {
                                onOpenResource(.files, target)
                                dismiss()
                            } label: {
                                Label("New Files", symbol: .folder)
                            }
                            Button {
                                onOpenResource(.browser, target)
                                dismiss()
                            } label: {
                                Label("New Browser", symbol: .globe)
                            }
                            Button {
                                onOpenResource(.simulator, target)
                                dismiss()
                            } label: {
                                Label("New iOS Simulator", symbol: .iphone)
                            }
                        }
                    }
                }
                .navigationTitle("Room Tabs")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
                .alert("Could Not Update Room Tabs", isPresented: Binding(
                    get: { layoutError != nil },
                    set: {
                        if !$0 {
                            layoutError = nil
                        }
                    }
                )) {
                    Button("OK") { layoutError = nil }
                } message: {
                    Text(layoutError ?? "")
                }
            }
        }

        private func groupHeaderLabel(groupID: RoomTabGroup, displayed: WorkspaceRoomTabID, count: Int) -> some View {
            let color: Color = switch groupID {
            case let .resource(kind): PaneTabGroupStyle.color(for: kind)
            case let .manual(uuid): PaneTabGroupStyle.color(for: uuid.uuidString)
            }
            return HStack(spacing: 8) {
                if case let .resource(kind) = groupID {
                    PaneTabGroupStyle.symbol(for: kind).image
                        .font(.subheadline)
                }
                Text(tabTitle(displayed))
                    .lineLimit(1)
                Spacer()
                Text(count.formatted())
                    .monospacedDigit()
            }
            .foregroundStyle(color)
        }

        @ViewBuilder
        private func memberRow(
            _ tab: WorkspaceRoomTabID,
            entryIndex: Int,
            group: RoomTabGroup?,
            members: [WorkspaceRoomTabID]?
        ) -> some View {
            let isSelected = selectedTab == tab
            HStack(spacing: 8) {
                Button {
                    onSelect(tab)
                    dismiss()
                } label: {
                    HStack(spacing: 8) {
                        switch tab {
                        case let .agent(agentID):
                            if let route = routesByID[agentID] {
                                Symbols.sparkles.image
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(route.title).lineLimit(1)
                                    Text(route.hostDisplayName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        case let .resource(ref):
                            if let entry = resourcesByID[ref] {
                                PaneTabGroupStyle.symbol(for: entry.kind).image
                                    .foregroundStyle(PaneTabGroupStyle.color(for: entry.kind))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title).lineLimit(1)
                                    HStack(spacing: 4) {
                                        Text(entry.hostDisplayName)
                                        if let source = entry.sourceAgentTitle, !source.isEmpty {
                                            Text("· \(source)")
                                        }
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                }
                            }
                        }
                        Spacer()
                        if isSelected {
                            Symbols.checkmark.image
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if case let .resource(ref) = tab, let entry = resourcesByID[ref] {
                    Button {
                        onCloseResource(entry)
                    } label: {
                        Symbols.xmark.image
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .onDrag {
                IOSWorkspaceRoomTabDrag.provider(roomID: room.id, tab: tab)
            }
            .modifier(IOSWorkspaceRoomTabDropTarget(
                drop: IOSWorkspaceRoomTabDrop(
                    roomID: room.id,
                    strip: strip,
                    supportsTabLayout: supportsTabLayout,
                    destination: .row(tab, group: group, members: members)
                ),
                apply: { applyEdit($0) },
                onFailure: { layoutError = $0.message }
            ))
            .contextMenu {
                memberLayoutMenu(tab: tab, entryIndex: entryIndex, group: group, members: members)
            }
        }

        @ViewBuilder
        private func groupReorderMenu(groupID: RoomTabGroup, members: [WorkspaceRoomTabID], entryIndex: Int) -> some View {
            let manualID: UUID? = if case let .manual(uuid) = groupID { uuid } else { nil }
            let kind: ResourceTabKind? = groupID.resourceKind
            if entryIndex > 0, let prevTarget = strip.entries[entryIndex - 1].tabs.first {
                Button {
                    applyEdit(.moveGroup(members, before: prevTarget, groupID: manualID, resourceKind: kind))
                } label: {
                    Label("Move Group Earlier", symbol: .arrowUp)
                }
            }
            if entryIndex + 1 < strip.entries.count {
                let nextTarget = entryIndex + 2 < strip.entries.count ? strip.entries[entryIndex + 2].tabs.first : nil
                Button {
                    applyEdit(.moveGroup(members, before: nextTarget, groupID: manualID, resourceKind: kind))
                } label: {
                    Label("Move Group Later", symbol: .arrowDown)
                }
            }
            if !groupID.isAutomatic, let first = members.first {
                Divider()
                Button("Ungroup Tabs") {
                    applyEdit(.ungroup(first))
                }
            }
        }

        @ViewBuilder
        private func memberLayoutMenu(
            tab: WorkspaceRoomTabID,
            entryIndex: Int,
            group: RoomTabGroup?,
            members: [WorkspaceRoomTabID]?
        ) -> some View {
            let mergeableEntries = strip.entries.filter { !$0.tabs.contains(tab) }
            if !mergeableEntries.isEmpty {
                Menu("Group With…") {
                    ForEach(mergeableEntries) { targetEntry in
                        let targets: [WorkspaceRoomTabID] = switch targetEntry {
                        case let .tab(other): [other]
                        case let .group(targetGroup, _):
                            strip.mergeTargets(
                                for: targetEntry,
                                selected: selectedTab,
                                lastSelected: lastSelectedGroupTabs[targetGroup]
                            )
                        }
                        if let first = targets.first {
                            Button(tabTitle(first)) {
                                applyEdit(.group(tab, with: targets))
                            }
                        }
                    }
                }
            }
            if let group, !group.isAutomatic {
                Button("Remove from Group") {
                    applyEdit(.moveToEnd(tab, after: nil, groupMembership: .leave))
                }
            }
            if let members, let idx = members.firstIndex(of: tab) {
                let membership: WorkspaceRoomTabLayout.GroupMembership = (group?.isAutomatic == true) ? .leave : .keep
                if idx > 0 {
                    Button {
                        applyEdit(.move(tab, before: members[idx - 1], groupMembership: membership))
                    } label: {
                        Label("Move Up", symbol: .arrowUp)
                    }
                }
                if idx + 1 < members.count {
                    Button {
                        applyEdit(.moveToEnd(tab, after: members[idx + 1], groupMembership: membership))
                    } label: {
                        Label("Move Down", symbol: .arrowDown)
                    }
                }
            } else if group == nil {
                if entryIndex > 0, let prev = strip.entries[entryIndex - 1].tabs.first {
                    Button {
                        applyEdit(.move(tab, before: prev, groupMembership: .leave))
                    } label: {
                        Label("Move Earlier", symbol: .arrowUp)
                    }
                }
                if entryIndex + 1 < strip.entries.count, let nextEntryTarget = strip.entries[entryIndex + 1].tabs.first {
                    Button {
                        if let edit = IOSWorkspaceRoomTabDrop.crossGroupMoveAfterEdit(
                            moving: tab,
                            afterEntryContaining: nextEntryTarget,
                            in: strip
                        ) {
                            applyEdit(edit)
                        }
                    } label: {
                        Label("Move Later", symbol: .arrowDown)
                    }
                }
            }
        }

        private func tabTitle(_ tab: WorkspaceRoomTabID) -> String {
            switch tab {
            case let .agent(id): routesByID[id]?.title ?? "Agent"
            case let .resource(ref): resourcesByID[ref]?.title ?? ref.kind.displayName
            }
        }

        private func applyEdit(_ edit: WorkspaceRoomTabLayout.Edit) {
            Task {
                do {
                    try await onEditLayout(edit)
                } catch {
                    layoutError = error.localizedDescription
                }
            }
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
