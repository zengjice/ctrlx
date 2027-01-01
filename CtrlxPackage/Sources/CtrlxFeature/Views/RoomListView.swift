#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    /// View displaying a list of active Claude sessions and terminals from all paired hosts.
    struct RoomListView: View {
        @Binding var navigationPath: NavigationPath
        var hasPendingExternalNavigation = false
        let onOpenSettings: () -> Void
        let onOpenDashboard: () -> Void
        var onOpenAttention: () -> Void = { }
        var onOpenWorkflows: () -> Void = { }
        var onOpenOrbie: (PairedHost) -> Void = { _ in }

        @Environment(RoomStore.self) private var roomStore
        @Environment(IOSFileBrowserWorkspaceStore.self) private var fileWorkspaces
        @Environment(ViewerConnectionManager.self) private var connectionManager
        @Environment(IOSSettings.self) private var settings
        @Environment(DashboardStore.self) private var dashboardStore
        @Environment(WorkspaceRoomStore.self) private var workspaceRoomStore: WorkspaceRoomStore?
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.hidesRootTabBar) private var hidesRootTabBar
        @Environment(\.roomNotesSheetPresenter) private var notesSheetPresenter

        @State private var creatingSelection: ProjectPickerSelection?
        @State private var roomCreation = NewRoomCreation()
        @State private var initialSessionFit: NewRoomSizing.InitialFit?
        @State private var createdRoomDestination: RoomNavigation?
        @State private var creationError: String?
        @State private var roomActionError: String?
        @State private var selectedHostForNewRoom: PairedHost?
        private struct PendingRoomArchiveCloseRecovery: Identifiable {
            let id = UUID()
            let message: String
            let target: RoomNavigation
            let inputBinding: ViewerWorkspaceInputBinding
            let resourceSessionID: UUID?
            let confirmedPaneIDs: [String]
            let sourceToken: WorkspaceRoomSourceToken?
        }

        @State private var closeConfirmation: TerminalCloseConfirmation<RoomNavigation>?
        @State private var closeError: String?
        @State private var pendingArchiveCloseRecovery: PendingRoomArchiveCloseRecovery?
        @State private var fallbackNotesPresentation: RoomNotesSheetPresenter.Presentation?
        @State private var isClosingRoom = false
        @State private var attemptedNavigationRecovery = false
        @State private var searchText = ""
        @State private var editMode: EditMode = .inactive
        @State private var clockNow = Date()
        @State private var pinFeedbackTrigger = 0
        @State private var showingCreateWorkspaceRoomSheet = false
        @State private var renamingWorkspaceRoom: WorkspaceRoom?
        @State private var workspaceRoomRenameDraft = ""
        @State private var descriptionEditingWorkspaceRoom: WorkspaceRoom?
        @State private var workspaceRoomDescriptionDraft = ""
        @State private var emojiEditingWorkspaceRoom: WorkspaceRoom?
        @State private var workspaceRoomEmojiDraft = ""
        @State private var deletingWorkspaceRoom: WorkspaceRoom?
        @State private var pendingWorkspaceRoomNotesHostChoice: (room: WorkspaceRoom, options: [WorkspaceRoomNotesHostOption], newNote: Bool)?

        private var orderedWorkspaceRooms: [WorkspaceRoom] {
            IOSWorkspaceRoomRouteResolver.orderedRooms(workspaceRoomStore?.rooms ?? [])
        }

        private var isWorkspaceRoomsSelfHostedMode: Bool {
            guard let source = workspaceRoomStore?.source else { return false }
            if case .relayAccount = source {
                return false
            }
            return true
        }

        private var claimedWorkspaceAgentIDs: Set<AgentID> {
            workspaceRoomStore?.claimedAgentIDs ?? []
        }

        private func unassignedRemoteRooms(for hostID: String) -> [RemoteRoom] {
            let hostUUID = roomStore.workspaceCatalogsByHost[hostID]?.scope.hostID
            let claimed = workspaceRoomStore?.claimedAgentIDs(forRemotePairID: hostID) ?? []
            let promoted = workspaceRoomStore?.promotedRoomIDs(forRemotePairID: hostID) ?? []
            return roomStore.rooms(for: hostID).compactMap {
                $0.excludingClaimedPanes(
                    hostID: hostUUID,
                    claimedAgentIDs: claimed,
                    promotedRoomIDs: promoted
                )
            }
        }

        private func filteredWorkspaceRooms(query: String) -> [WorkspaceRoom] {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return orderedWorkspaceRooms }
            return orderedWorkspaceRooms.filter { room in
                if room.name.localizedCaseInsensitiveContains(trimmed) {
                    return true
                }
                if let description = room.description, description.localizedCaseInsensitiveContains(trimmed) {
                    return true
                }
                let routes = IOSWorkspaceRoomRouteResolver.routes(
                    for: room,
                    roomStore: roomStore,
                    connectionManager: connectionManager,
                    settings: settings,
                    workspaceRoomStore: workspaceRoomStore
                )
                return routes.contains {
                    $0.title.localizedCaseInsensitiveContains(trimmed)
                        || $0.hostDisplayName.localizedCaseInsensitiveContains(trimmed)
                }
            }
        }

        private var isMultiHost: Bool {
            settings.pairedHosts.count > 1
        }

        private var connectedHosts: [PairedHost] {
            settings.pairedHosts.filter { connectionManager.connection(for: $0.id)?.isHostConnected == true }
        }

        private enum IOSCrossHostRoomPayload {
            case workspaceRoom(WorkspaceRoom)
            case remote(host: PairedHost, room: RemoteRoom)
        }

        private var crossHostLayout: CrossHostRoomsLayout<IOSCrossHostRoomPayload> {
            var inputs: [CrossHostRoomInput<IOSCrossHostRoomPayload>] = []

            for (index, room) in (workspaceRoomStore?.rooms ?? []).enumerated() {
                let routes = IOSWorkspaceRoomRouteResolver.routes(
                    for: room,
                    roomStore: roomStore,
                    connectionManager: connectionManager,
                    settings: settings,
                    workspaceRoomStore: workspaceRoomStore
                )
                let memberPanes: [PaneState] = routes.compactMap { route in
                    guard route.isOnline, let pairID = route.pairID, let paneID = route.tmuxPaneID else { return nil }
                    return roomStore.paneState(for: paneID, hostId: pairID)
                }
                let aggregate = WorkspaceRoomActivityAggregate.aggregate(
                    room: room,
                    routes: routes,
                    panes: memberPanes
                )
                inputs.append(CrossHostRoomInput(
                    key: WorkspaceRoomActivityAggregate.crossHostKey(for: room.id),
                    hostDisplayName: aggregate.hostDisplayName,
                    hostOrderIndex: -1,
                    roomOrderIndex: index,
                    isHostOnline: aggregate.isHostOnline,
                    isOrbie: false,
                    isPinned: room.isPinned,
                    displayedState: aggregate.displayedState,
                    hasPendingQuestions: aggregate.hasPendingQuestions,
                    hasProgress: aggregate.hasProgress,
                    hasActiveWorkflow: aggregate.hasActiveWorkflow,
                    hasWorkflowAttention: aggregate.hasWorkflowAttention,
                    lastAgentActivityAt: aggregate.lastAgentActivityAt,
                    lastUserInteractionAt: aggregate.lastUserInteractionAt,
                    localLastVisitedAt: settings.lastVisitedRoom(
                        hostID: WorkspaceRoomActivityAggregate.visitHostKey.storageKey,
                        sessionName: room.id.uuidString
                    ),
                    searchableTexts: aggregate.searchableTexts,
                    payload: .workspaceRoom(room)
                ))
            }

            for (index, host) in settings.pairedHosts.enumerated() {
                let connection = connectionManager.connection(for: host.id)
                let isOnline = connection?.isHostConnected == true
                let hostName = host.displayName(showUsername: settings.hasDuplicateHostName(for: host))
                let remoteRoomOrder = RemoteRoomOrder.rankByName(settings.remoteSessionOrder(for: host.id))
                for room in unassignedRemoteRooms(for: host.id) {
                    let panes = room.windows.flatMap(\.panes)
                    let workflows = panes.activeWorkflowStatuses
                    let searchable = [
                        room.sessionName,
                        hostName,
                        host.hostName,
                        room.customDescription,
                        room.agentSession?.displayName,
                    ].compactMap { $0 }.filter { !$0.isEmpty }
                    inputs.append(CrossHostRoomInput(
                        key: CrossHostRoomKey(host: .remote(hostID: host.id), sessionName: room.sessionName),
                        hostDisplayName: hostName,
                        hostOrderIndex: index,
                        roomOrderIndex: remoteRoomOrder[room.sessionName],
                        isHostOnline: isOnline,
                        isOrbie: room.isOrbie,
                        isPinned: room.isPinned,
                        displayedState: room.displayedState,
                        hasPendingQuestions: room.agentSession?.hasPendingQuestions == true,
                        hasProgress: panes.effectiveProgress != nil,
                        hasActiveWorkflow: !workflows.isEmpty,
                        hasWorkflowAttention: workflows.contains(where: \.needsAttention),
                        lastAgentActivityAt: panes.compactMap(\.lastAgentActivityAt).max(),
                        lastUserInteractionAt: room.lastUserInteractionAt,
                        localLastVisitedAt: settings.lastVisitedRoom(hostID: host.id, sessionName: room.sessionName),
                        searchableTexts: searchable,
                        payload: .remote(host: host, room: room)
                    ))
                }
            }
            return CrossHostRoomGrouping.layout(
                inputs,
                now: effectiveClockNow,
                recentWindow: settings.recentRoomsRetention.window
            )
        }

        private var isSearching: Bool {
            !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        private var effectiveClockNow: Date {
            isSearching ? max(clockNow, Date()) : clockNow
        }

        private func hasHostAlert(_ host: PairedHost) -> Bool {
            guard let connection = connectionManager.connection(for: host.id) else { return false }
            return connection.hostSubscriptionInactive
                || connection.versionMismatch != nil
                || connection.relayClient.relayAccessRestriction != nil
        }

        var body: some View {
            let status = dashboardStatus
            let layout = crossHostLayout
            Group {
                if roomStore.hasRooms || !settings.pairedHosts.isEmpty || !orderedWorkspaceRooms.isEmpty {
                    sessionsList(layout: layout)
                } else {
                    emptyStateView
                }
            }
            .navigationTitle("Rooms")
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "Search rooms, folders, or hosts"
            )
            .safeAreaInset(edge: .top, spacing: 0) { SharedItemsNotice() }
            .navigationBarTitleDisplayMode(.inline)
            .background {
                IOSRootTabBarVisibilityBridge(shouldHideTabBar: hidesRootTabBar ?? !navigationPath.isEmpty)
            }
            .navigationDestination(for: WorkspaceRoomNavigation.self) { destination in
                IOSWorkspaceRoomView(
                    roomID: destination.roomID,
                    initialSelectedAgentID: destination.initialSelectedAgentID,
                    onNavigateToWorkspaceRoom: { target in
                        initialSessionFit = nil
                        navigationPath = NavigationPath([target])
                    },
                    onOpenFallbackRoom: { target in
                        initialSessionFit = nil
                        navigationPath = NavigationPath([target])
                    }
                )
                .id(destination)
                .toolbarVisibility(.hidden, for: .tabBar)
            }
            .navigationDestination(for: RoomNavigation.self) { destination in
                RoomWorkspaceDestination(
                    destination: destination, initialSessionFit: $initialSessionFit,
                    automaticallyFitOnEntry: destination != createdRoomDestination,
                    onMoved: { target in
                        initialSessionFit = nil
                        switch IOSWorkspaceNavigationDestination.resolve(
                            target,
                            catalog: roomStore.workspaceCatalogsByHost[target.hostId],
                            rooms: workspaceRoomStore?.rooms ?? [],
                            allowsWorkspaceRoom: workspaceRoomStore?.allowsRemoteHost(pairID: target.hostId) != false
                        ) {
                        case let .workspaceRoom(roomDestination):
                            navigationPath = NavigationPath([roomDestination])
                        case let .folder(folderDestination):
                            navigationPath = NavigationPath([folderDestination])
                        case let .unavailable(message):
                            roomActionError = message
                        }
                    }
                )
                .id(destination)
                .toolbarVisibility(.hidden, for: .tabBar)
            }
            .onChange(of: hasPendingExternalNavigation, initial: true) { _, pending in
                if pending {
                    attemptedNavigationRecovery = true
                }
            }
            .onChange(of: fileWorkspaces.catalogs, initial: true) {
                if hasPendingExternalNavigation {
                    attemptedNavigationRecovery = true
                    return
                }
                guard
                    IOSNavigationRecoveryPolicy.shouldRestoreSavedSession(
                        attemptedRecovery: attemptedNavigationRecovery,
                        navigationDepth: navigationPath.count,
                        hasPendingExternalNavigation: hasPendingExternalNavigation
                    ),
                    let saved = fileWorkspaces.recovery.selectedSession,
                    let route = fileWorkspaces.catalogs[saved.pairID]?.resolve(saved) else { return }
                attemptedNavigationRecovery = true
                navigationPath.append(RoomNavigation(sessionName: route.sessionName, hostId: saved.pairID, reference: saved, restoresSelection: true))
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        roomCreation.cancel()
                        onOpenSettings()
                    } label: {
                        Symbols.gearshape.image
                    }
                    .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    IOSDashboardStatusButton(status: status, openDashboard: onOpenDashboard)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    IOSAttentionButton(status: status, openAttention: onOpenAttention)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    newRoomToolbarButton
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if editMode == .active {
                        Button("Done") {
                            editMode = .inactive
                        }
                        .accessibilityIdentifier("remote-session-order-edit-button")
                    } else {
                        moreOptionsMenu
                    }
                }
            }
            .task(id: (settings.roomGroupingMode == .activityFirst && layout.hasTopRooms) || isSearching) {
                guard (settings.roomGroupingMode == .activityFirst && layout.hasTopRooms) || isSearching else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                    guard !Task.isCancelled else { break }
                    clockNow = Date()
                }
            }
            .onChange(of: isSearching) { _, active in
                if active {
                    clockNow = Date()
                }
            }
            .onChange(of: settings.roomGroupingMode) { _, mode in
                if mode == .activityFirst {
                    clockNow = Date()
                }
            }
            .onChange(of: settings.recentRoomsRetention) {
                clockNow = Date()
            }
            .onChange(of: navigationPath.count) {
                attemptedNavigationRecovery = true
                roomCreation.cancel()
                if navigationPath.isEmpty {
                    clockNow = Date()
                    fileWorkspaces.selectSession(nil)
                    initialSessionFit = nil
                    createdRoomDestination = nil
                }
            }
            .onChange(of: createdSessionName) {
                navigateToCreatedRoomIfReady()
            }
            .onChange(of: creationInputState) {
                navigateToCreatedRoomIfReady()
            }
            .onChange(of: creationHostIsConnected) {
                if !creationHostIsConnected {
                    roomCreation.cancel()
                }
            }
            .onDisappear {
                roomCreation.cancel()
            }
            .sensoryFeedback(.selection, trigger: pinFeedbackTrigger)
            .alert("Folder Launch Failed", isPresented: .init(
                get: { creationError != nil },
                set: {
                    if !$0 {
                        creationError = nil
                    }
                }
            )) {
                Button("OK") {
                    creationError = nil
                }
            } message: {
                if let error = creationError {
                    Text(error)
                }
            }
            .alert("Update Failed", isPresented: .init(
                get: { roomActionError != nil },
                set: {
                    if !$0 {
                        roomActionError = nil
                    }
                }
            )) {
                Button("OK") { roomActionError = nil }
            } message: {
                if let roomActionError {
                    Text(roomActionError)
                }
            }
            .alert("Close Folder?", isPresented: .init(
                get: { closeConfirmation != nil },
                set: {
                    if !$0 {
                        closeConfirmation = nil
                    }
                }
            )) {
                if let confirmation = closeConfirmation {
                    Button("Close Anyway", role: .destructive) {
                        confirmCloseRoom(
                            confirmation.target,
                            inputBinding: confirmation.inputBinding,
                            resourceSessionID: confirmation.resourceSessionID,
                            confirmedPaneIDs: Array(confirmation.confirmedPaneIDs).sorted(),
                            expectedSourceToken: confirmation.sourceToken
                        )
                    }
                }
                Button("Cancel", role: .cancel) { closeConfirmation = nil }
            } message: {
                if let confirmation = closeConfirmation {
                    Text("Folder: \(confirmation.target.sessionName)\n\n\(confirmation.message)")
                }
            }
            .alert("Folder Close Failed", isPresented: .init(
                get: { closeError != nil },
                set: {
                    if !$0 {
                        closeError = nil
                    }
                }
            )) {
                Button("OK") { closeError = nil }
            } message: {
                if let closeError {
                    Text(closeError)
                }
            }
            .alert(
                "Could Not Archive Folder",
                isPresented: Binding(
                    get: { pendingArchiveCloseRecovery != nil },
                    set: {
                        if !$0 {
                            pendingArchiveCloseRecovery = nil
                        }
                    }
                ),
                presenting: pendingArchiveCloseRecovery
            ) { failure in
                Button("Close without Archiving", role: .destructive) {
                    pendingArchiveCloseRecovery = nil
                    confirmCloseRoom(
                        failure.target,
                        inputBinding: failure.inputBinding,
                        resourceSessionID: failure.resourceSessionID,
                        confirmedPaneIDs: failure.confirmedPaneIDs,
                        skipArchive: true,
                        expectedSourceToken: failure.sourceToken
                    )
                }
                Button("Keep Open", role: .cancel) {
                    pendingArchiveCloseRecovery = nil
                }
            } message: { failure in
                Text("\(failure.message)\n\nYou can keep the folder open or close it without saving to the archive.")
            }
            .sheet(item: $selectedHostForNewRoom, onDismiss: {
                // Our success dismissal retains the pane while its snapshot is
                // in flight. A user dismissal before the reply cancels routing.
                if roomCreation.paneID == nil {
                    roomCreation.cancel()
                }
            }) { host in
                ProjectPickerSheet(
                    host: host,
                    creatingSelection: creatingSelection,
                    creationError: creationError
                ) { request in
                    Task {
                        await createNewRoom(on: host, request: request)
                    }
                }
                .preferredColorScheme(settings.appearanceMode.colorScheme)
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
            .sheet(isPresented: $showingCreateWorkspaceRoomSheet) {
                IOSWorkspaceRoomCreateSheet { name, description, emoji, color, isPinned in
                    guard let workspaceRoomStore else { return }
                    let created = try await workspaceRoomStore.createRoom(
                        name: name,
                        description: description,
                        emoji: emoji,
                        color: color?.rawValue,
                        isPinned: isPinned ? true : nil
                    )
                    navigationPath.append(WorkspaceRoomNavigation(roomID: created.id))
                }
                .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .alert("Rename Room", isPresented: Binding(
                get: { renamingWorkspaceRoom != nil },
                set: {
                    if !$0 {
                        renamingWorkspaceRoom = nil
                    }
                }
            )) {
                TextField("Room name", text: $workspaceRoomRenameDraft)
                Button("Rename") {
                    if let room = renamingWorkspaceRoom {
                        let nextName = workspaceRoomRenameDraft
                        renamingWorkspaceRoom = nil
                        Task { await updateWorkspaceRoom(room, name: nextName) }
                    }
                }
                Button("Cancel", role: .cancel) { renamingWorkspaceRoom = nil }
            }
            .alert("Edit Room Description", isPresented: Binding(
                get: { descriptionEditingWorkspaceRoom != nil },
                set: {
                    if !$0 {
                        descriptionEditingWorkspaceRoom = nil
                    }
                }
            )) {
                TextField("Description", text: $workspaceRoomDescriptionDraft)
                Button("Save") {
                    if let room = descriptionEditingWorkspaceRoom {
                        let trimmed = workspaceRoomDescriptionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        descriptionEditingWorkspaceRoom = nil
                        Task {
                            await updateWorkspaceRoom(
                                room,
                                description: trimmed.isEmpty ? nil : trimmed,
                                clearDescription: trimmed.isEmpty ? true : nil
                            )
                        }
                    }
                }
                Button("Cancel", role: .cancel) { descriptionEditingWorkspaceRoom = nil }
            }
            .alert("Set Room Emoji", isPresented: Binding(
                get: { emojiEditingWorkspaceRoom != nil },
                set: {
                    if !$0 {
                        emojiEditingWorkspaceRoom = nil
                    }
                }
            )) {
                TextField("Emoji", text: $workspaceRoomEmojiDraft)
                Button("Save") {
                    if let room = emojiEditingWorkspaceRoom {
                        let trimmed = workspaceRoomEmojiDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        emojiEditingWorkspaceRoom = nil
                        Task {
                            await updateWorkspaceRoom(
                                room,
                                emoji: trimmed.isEmpty ? nil : trimmed,
                                clearEmoji: trimmed.isEmpty ? true : nil
                            )
                        }
                    }
                }
                Button("Cancel", role: .cancel) { emojiEditingWorkspaceRoom = nil }
            }
            .confirmationDialog(
                "Delete Room “\(deletingWorkspaceRoom?.name ?? "")”?",
                isPresented: Binding(
                    get: { deletingWorkspaceRoom != nil },
                    set: {
                        if !$0 {
                            deletingWorkspaceRoom = nil
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                if let room = deletingWorkspaceRoom {
                    Button("Delete Room", role: .destructive) {
                        deletingWorkspaceRoom = nil
                        Task { await deleteWorkspaceRoom(room) }
                    }
                }
                Button("Cancel", role: .cancel) { deletingWorkspaceRoom = nil }
            } message: {
                Text("Deleting this Room removes the grouping only. All Agents remain running in their Host folders.")
            }
            .confirmationDialog(
                "Choose Notes Storage Host for “\(pendingWorkspaceRoomNotesHostChoice?.room.name ?? "")”",
                isPresented: Binding(
                    get: { pendingWorkspaceRoomNotesHostChoice != nil },
                    set: {
                        if !$0 {
                            pendingWorkspaceRoomNotesHostChoice = nil
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                if let choice = pendingWorkspaceRoomNotesHostChoice {
                    ForEach(choice.options) { option in
                        Button(option.displayName) {
                            let targetRoom = choice.room
                            let newNote = choice.newNote
                            pendingWorkspaceRoomNotesHostChoice = nil
                            presentDeferredWorkspaceRoomNotes(room: targetRoom, preferredOption: option, newNote: newNote)
                        }
                    }
                }
                Button("Cancel", role: .cancel) { pendingWorkspaceRoomNotesHostChoice = nil }
            } message: {
                Text("Notes for this Room will be stored permanently on the chosen Mac. You can access them whenever that Mac is online.")
            }
        }

        // MARK: - Toolbar Controls

        @ViewBuilder private var newRoomToolbarButton: some View {
            let online = connectedHosts
            let canCreateUnifiedRoom = workspaceRoomStore?.canMutate == true
            if canCreateUnifiedRoom || !online.isEmpty {
                Menu {
                    if canCreateUnifiedRoom {
                        Button {
                            showingCreateWorkspaceRoomSheet = true
                        } label: {
                            Label("New Room…", symbol: .rectangleStackBadgePlus)
                        }
                        if !online.isEmpty {
                            Divider()
                        }
                    }
                    ForEach(online) { host in
                        Button {
                            roomCreation.cancel()
                            selectedHostForNewRoom = host
                        } label: {
                            Label(
                                "Start in Folder on \(host.displayName(showUsername: settings.hasDuplicateHostName(for: host)))…",
                                symbol: .folderBadgePlus
                            )
                        }
                    }
                } label: {
                    Symbols.plus.image
                }
                .accessibilityLabel("New Room")
                .accessibilityIdentifier("rooms-new-room-button")
            } else {
                Button { } label: {
                    Symbols.plus.image
                }
                .disabled(true)
                .accessibilityLabel("New Room")
                .accessibilityIdentifier("rooms-new-room-button")
            }
        }

        private var moreOptionsMenu: some View {
            Menu {
                Section("Layout") {
                    Button {
                        CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                            settings.roomGroupingMode = .activityFirst
                        }
                    } label: {
                        if settings.roomGroupingMode == .activityFirst {
                            Label("Activity First", symbol: .checkmark)
                        } else {
                            Text("Activity First")
                        }
                    }
                    Button {
                        CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                            settings.roomGroupingMode = .byHost
                        }
                    } label: {
                        if settings.roomGroupingMode == .byHost {
                            Label("Grouped by Host", symbol: .checkmark)
                        } else {
                            Text("Grouped by Host")
                        }
                    }
                }
                if isMultiHost || settings.roomGroupingMode == .byHost {
                    Section("Hosts") {
                        Button("Expand All Hosts") {
                            CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                                settings.expandAllHosts(isMultiHost: isMultiHost)
                            }
                        }
                        Button("Collapse All Hosts") {
                            CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                                settings.collapseAllHosts(isMultiHost: isMultiHost)
                            }
                        }
                    }
                }
                if isWorkspaceRoomsSelfHostedMode, settings.pairedHosts.count > 1 {
                    Section("Room Storage") {
                        Menu {
                            ForEach(settings.pairedHosts) { host in
                                Button {
                                    settings.primaryRoomHostPairID = host.id
                                } label: {
                                    if settings.primaryRoomHostPairID == host.id {
                                        Label(host.displayName, symbol: .checkmark)
                                    } else {
                                        Text(host.displayName)
                                    }
                                }
                            }
                        } label: {
                            Label("Primary Room Host", symbol: .laptopcomputer)
                        }
                    }
                }
                Section {
                    Button {
                        Task { _ = await workspaceRoomStore?.refresh() }
                    } label: {
                        Label("Refresh Rooms", symbol: .arrowClockwise)
                    }
                    Button {
                        editMode = .active
                    } label: {
                        Label("Edit Room Order", symbol: .arrowUpArrowDown)
                    }
                    .accessibilityIdentifier("remote-session-order-edit-button")

                    Button(action: onOpenWorkflows) {
                        Label("Workflows", symbol: .flowchart)
                    }
                }
            } label: {
                Symbols.ellipsisCircle.image
            }
            .accessibilityLabel("More Options")
            .accessibilityIdentifier("rooms-more-menu")
        }

        // MARK: - Sessions List

        @ViewBuilder
        private func crossHostPayloadRow(
            _ entry: CrossHostRoomEntry<IOSCrossHostRoomPayload>,
            clockNow: Date
        ) -> some View {
            switch entry.payload {
            case let .workspaceRoom(room):
                workspaceRoomRowLink(
                    room,
                    activityTimeLabel: RoomActivityRelativeTime.label(
                        for: entry.effectiveRecencyTimestamp,
                        relativeTo: clockNow
                    )
                )
            case let .remote(host, room):
                crossHostRoomRow(
                    room,
                    on: host,
                    hostBadge: isMultiHost ? entry.hostDisplayName : nil,
                    activityTimeLabel: RoomActivityRelativeTime.label(
                        for: entry.effectiveRecencyTimestamp,
                        relativeTo: clockNow
                    )
                )
            }
        }

        private func sessionsList(layout: CrossHostRoomsLayout<IOSCrossHostRoomPayload>) -> some View {
            let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let alerts = settings.pairedHosts.filter(hasHostAlert)
            let isActivityFirst = settings.roomGroupingMode == .activityFirst

            return List {
                if let banner = workspaceRoomStore?.offlineReadOnlyBannerText {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            Symbols.wifiSlash.image
                                .foregroundStyle(.orange)
                            Text(banner)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("ios-rooms-offline-banner")
                    }
                }

                if !trimmedQuery.isEmpty {
                    let matches = CrossHostRoomGrouping.search(layout.allEntries, query: trimmedQuery)
                    if matches.isEmpty {
                        Section {
                            ContentUnavailableView.search(text: trimmedQuery)
                        }
                        .listRowBackground(Color.clear)
                    } else {
                        Section("Results · \(matches.count)") {
                            ForEach(matches) { entry in
                                crossHostPayloadRow(entry, clockNow: effectiveClockNow)
                            }
                        }
                    }
                } else {
                    if !alerts.isEmpty {
                        Section {
                            ForEach(alerts) { host in
                                hostAlertRow(for: host, showHostName: isMultiHost)
                            }
                        }
                    }

                    if isActivityFirst {
                        if !layout.pinnedRooms.isEmpty {
                            Section("Pinned · \(layout.pinnedRooms.count)") {
                                ForEach(layout.pinnedRooms) { entry in
                                    crossHostPayloadRow(entry, clockNow: clockNow)
                                }
                            }
                        }

                        if !layout.activeRooms.isEmpty {
                            Section("Active · \(layout.activeRooms.count)") {
                                ForEach(layout.activeRooms) { entry in
                                    crossHostPayloadRow(entry, clockNow: clockNow)
                                }
                            }
                        }

                        if !layout.recentRooms.isEmpty {
                            Section {
                                if !settings.isRecentRoomsSectionCollapsed {
                                    ForEach(layout.recentRooms) { entry in
                                        crossHostPayloadRow(entry, clockNow: clockNow)
                                    }
                                }
                            } header: {
                                Button {
                                    CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                                        settings.isRecentRoomsSectionCollapsed.toggle()
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Text("Recent · \(layout.recentRooms.count)")
                                        Spacer()
                                        (settings.isRecentRoomsSectionCollapsed ? Symbols.chevronRight.image : Symbols.chevronDown.image)
                                            .font(.caption.weight(.semibold))
                                    }
                                    .frame(minHeight: 36)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.ctrlxPressable(pressedScale: 0.99))
                                .accessibilityIdentifier("recent-rooms-toggle")
                            }
                        } else if isMultiHost, !layout.hasTopRooms, !connectedHosts.isEmpty {
                            Section {
                                Label("All rooms are quiet", symbol: .moonFill)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if !orderedWorkspaceRooms.isEmpty {
                        Section("Rooms") {
                            ForEach(orderedWorkspaceRooms) { room in
                                workspaceRoomRowLink(room)
                            }
                            .onMove(perform: moveWorkspaceRooms)
                        }
                    }

                    ForEach(Array(settings.pairedHosts.enumerated()), id: \.element.id) { index, host in
                        HostRoomsSection(
                            host: host,
                            connection: connectionManager.connection(for: host.id),
                            sessions: unassignedRemoteRooms(for: host.id),
                            summary: layout.summary(for: .remote(hostID: host.id)),
                            showUsername: settings.hasDuplicateHostName(for: host),
                            sectionTitle: isMultiHost && isActivityFirst && index == 0 ? "Hosts" : nil,
                            isExpanded: settings.isHostExpanded(host.id, isMultiHost: isMultiHost),
                            suppressAlerts: true,
                            onToggleExpanded: {
                                CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                                    settings.toggleHostExpanded(host.id, isMultiHost: isMultiHost)
                                }
                            },
                            onNewRoom: {
                                roomCreation.cancel()
                                selectedHostForNewRoom = host
                            },
                            onOpenOrbie: { onOpenOrbie(host) },
                            isClosingRoom: isClosingRoom,
                            onClose: { sessionName in
                                requestCloseRoom(RoomNavigation(sessionName: sessionName, hostId: host.id))
                            },
                            onRename: { sessionName, newName in
                                sendRename(sessionName, to: newName, on: host)
                            },
                            onSetDescription: { sessionName, description in
                                sendDescription(description, for: sessionName, on: host)
                            },
                            onSetColor: { sessionName, color in
                                sendColor(color, for: sessionName, on: host)
                            },
                            onSetEmoji: { sessionName, emoji in
                                sendEmoji(emoji, for: sessionName, on: host)
                            },
                            onSetState: { sessionName, state in
                                sendState(state, for: sessionName, on: host)
                            },
                            onSetPinned: { target, pinned in
                                sendPinned(pinned, target: target, on: host)
                            },
                            onShowNotes: { session in
                                openRoomNotesList(for: session, on: host)
                            },
                            onNewNote: { session in
                                openNewRoomNote(for: session, on: host)
                            },
                            onPromoteToRoom: workspaceRoomStore?.canMutate == true
                                && workspaceRoomStore?.allowsRemoteHost(pairID: host.id) == true
                                ? { session in promoteRemoteSessionToWorkspaceRoom(session, on: host) }
                                : nil
                        )
                    }
                }
            }
            .listSectionSpacing(.compact)
            .environment(\.editMode, $editMode)
            .refreshable {
                _ = await workspaceRoomStore?.refresh()
                guard let serverURL = URL(string: settings.externalServerURL) else { return }
                await connectionManager.refresh(
                    pairedHosts: settings.pairedHosts, serverURL: serverURL,
                    deviceId: settings.deviceId, deviceName: settings.deviceName
                )
            }
        }

        private func workspaceRoomRowLink(_ room: WorkspaceRoom, activityTimeLabel: String? = nil) -> some View {
            let routes = IOSWorkspaceRoomRouteResolver.routes(
                for: room,
                roomStore: roomStore,
                connectionManager: connectionManager,
                settings: settings,
                workspaceRoomStore: workspaceRoomStore
            )
            let summary = WorkspaceRoomLiveSummary(routes: routes)
            let color = room.color.flatMap(RoomColor.init(rawValue:))
            return NavigationLink(value: WorkspaceRoomNavigation(roomID: room.id)) {
                HStack(spacing: 10) {
                    RoomColorBar(color: color)
                        .frame(height: 36)

                    Group {
                        if let emoji = room.emoji, !emoji.isEmpty {
                            RoomEmojiBadge(emoji: emoji)
                                .font(.title3)
                        } else {
                            Symbols.rectangleStackFill.image
                                .font(.title3)
                                .foregroundStyle(color?.swiftUIColor ?? Color.accentColor)
                        }
                    }
                    .frame(width: 28)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(room.name)
                                .font(.headline)
                                .lineLimit(1)
                            if room.isPinned {
                                Symbols.pinFill.image
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                            if summary.attentionCount > 0 {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 8, height: 8)
                            }
                            if let activityTimeLabel {
                                Spacer(minLength: 4)
                                Text(activityTimeLabel)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }

                        if let description = room.description, !description.isEmpty {
                            Text(description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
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
            .contextMenu {
                workspaceRoomContextMenu(room)
            }
            .accessibilityIdentifier("ios-workspace-room-row-\(room.id.uuidString)")
        }

        @ViewBuilder
        private func workspaceRoomContextMenu(_ room: WorkspaceRoom) -> some View {
            let disabled = workspaceRoomStore?.canMutate != true
            Button {
                openWorkspaceRoomNotes(room, newNote: true)
            } label: {
                Label("New Note", symbol: .noteTextBadgePlus)
            }
            Button {
                openWorkspaceRoomNotes(room, newNote: false)
            } label: {
                Label("Notes", symbol: .noteText)
            }
            Divider()
            Button {
                Task { await updateWorkspaceRoom(room, isPinned: !room.isPinned) }
            } label: {
                Label(room.isPinned ? "Unpin Room" : "Pin Room", symbol: room.isPinned ? .pinSlash : .pin)
            }
            .disabled(disabled)
            Button {
                workspaceRoomRenameDraft = room.name
                renamingWorkspaceRoom = room
            } label: {
                Label("Rename…", symbol: .pencil)
            }
            .disabled(disabled)
            Button {
                workspaceRoomDescriptionDraft = room.description ?? ""
                descriptionEditingWorkspaceRoom = room
            } label: {
                Label(room.description == nil ? "Add Description…" : "Edit Description…", symbol: .pencilLine)
            }
            .disabled(disabled)
            if room.description != nil {
                Button {
                    Task { await updateWorkspaceRoom(room, clearDescription: true) }
                } label: {
                    Label("Remove Description", symbol: .xmark)
                }
                .disabled(disabled)
            }
            EmojiContextMenuButtons(
                currentEmoji: room.emoji,
                isDisabled: disabled,
                onEdit: {
                    workspaceRoomEmojiDraft = room.emoji ?? ""
                    emojiEditingWorkspaceRoom = room
                },
                onRemove: {
                    Task { await updateWorkspaceRoom(room, clearEmoji: true) }
                }
            )
            ColorContextMenuButtons(
                currentColor: room.color.flatMap(RoomColor.init(rawValue:)),
                isDisabled: disabled,
                onSetColor: { nextColor in
                    Task {
                        await updateWorkspaceRoom(
                            room,
                            color: nextColor?.rawValue,
                            clearColor: nextColor == nil ? true : nil
                        )
                    }
                }
            )
            Divider()
            Button(role: .destructive) {
                deletingWorkspaceRoom = room
            } label: {
                Label("Delete Room…", symbol: .trash)
            }
            .disabled(disabled)
        }

        private func makeDeferredWorkspaceRoomNotesAccess(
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

        private func openWorkspaceRoomNotes(_ room: WorkspaceRoom, newNote: Bool) {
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
                presentWorkspaceRoomNotes(room: room, option: option, newNote: newNote)
            case .unclaimedEmpty:
                presentDeferredWorkspaceRoomNotes(room: room, preferredOption: nil, newNote: false)
            case let .autoClaim(option):
                presentDeferredWorkspaceRoomNotes(room: room, preferredOption: option, newNote: true)
            case let .needsHostSelection(options):
                pendingWorkspaceRoomNotesHostChoice = (room: room, options: options, newNote: newNote)
            case let .unavailable(message):
                roomActionError = message
            }
        }

        private func presentDeferredWorkspaceRoomNotes(
            room: WorkspaceRoom,
            preferredOption: WorkspaceRoomNotesHostOption?,
            newNote: Bool
        ) {
            let presentation = RoomNotesSheetPresenter.Presentation(
                access: makeDeferredWorkspaceRoomNotesAccess(roomID: room.id, preferredOption: preferredOption),
                title: room.name,
                newNote: newNote,
                autoEnterNewWhenEmpty: newNote,
                terminalSender: nil
            )
            presentRoomNotes(presentation)
        }

        private func presentWorkspaceRoomNotes(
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
            presentRoomNotes(presentation)
        }

        private func promoteRemoteSessionToWorkspaceRoom(_ session: RemoteRoom, on host: PairedHost) {
            guard
                let workspaceRoomStore,
                let remoteHostID = roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID,
                let sessionID = session.resourceRoom?.id ?? session.windows.lazy.flatMap(\.panes).compactMap({ $0.workspaceIdentity?.sessionID }).first
            else { return }
            let paneIDs = session.windows.flatMap(\.panes).compactMap { $0.workspaceIdentity?.paneID }
            Task {
                let sourceToken = workspaceRoomStore.captureSourceToken()
                var pinnedSourceKey: String?
                var attemptPinID: UUID?
                var didCreatePin = false
                do {
                    // Always pre-protect Notes on the target Host before committing promotion in
                    // both hosted Relay mode and self-hosted Primary Host mode (including when
                    // promoting a session on the Primary Host itself) (#11).
                    let requiresRemotePin = switch workspaceRoomStore.source {
                    case .relayAccount,
                         .primaryRemoteHost:
                        true
                    case .localHost,
                         .unconfigured:
                        false
                    }
                    if requiresRemotePin {
                        guard
                            let sourceKey = sourceToken.sourceKey,
                            !sourceKey.isEmpty,
                            let client = connectionManager.connection(for: host.id)?.relayClient,
                            client.isHostConnected else {
                            throw WorkspaceRoomError(
                                code: .unavailable,
                                message: "\(host.displayName) disconnected before its Notes could be protected. Reconnect and try promoting again."
                            )
                        }
                        guard client.hostSupportsWorkspaceRooms else {
                            throw WorkspaceRoomError(
                                code: .unavailable,
                                message: "Update \(host.displayName) to protect Notes when promoting a Room."
                            )
                        }
                        let pinID = UUID()
                        let pin = ManageRoomNotes(
                            roomID: sessionID,
                            operation: .pinPromotionSource(sourceKey: sourceKey, pinID: pinID),
                            workspaceSourceKey: sourceKey
                        )
                        let pendingRollback = PendingRemoteNoteUnpin(
                            pairID: host.id,
                            roomID: sessionID,
                            sourceKey: sourceKey,
                            pinID: pinID
                        )
                        let response: CommandResponseMessage
                        do {
                            response = try await client.sendCommand(pin, paneId: "", timeout: 15).get()
                        } catch {
                            // Host may have persisted `pinID` before disconnecting/timing out while
                            // promotion has NOT been sent yet. Queue idempotent per-`pinID` rollback (#11).
                            workspaceRoomStore.enqueuePendingRemoteNoteUnpin(pendingRollback)
                            throw error
                        }
                        guard response.success, case let .promotionPin(created) = response.roomNotes else {
                            workspaceRoomStore.enqueuePendingRemoteNoteUnpin(pendingRollback)
                            throw WorkspaceRoomError(
                                code: .unavailable,
                                message: response.error ?? "\(host.displayName) could not confirm Notes protection before promotion."
                            )
                        }
                        pinnedSourceKey = sourceKey
                        attemptPinID = pinID
                        didCreatePin = created
                    }
                    let promoted = try await workspaceRoomStore.promoteUnassignedSession(
                        sessionID: sessionID,
                        hostID: remoteHostID,
                        name: session.sessionName,
                        description: session.customDescription,
                        emoji: session.customEmoji,
                        color: session.customColor?.rawValue,
                        isPinned: session.isPinned,
                        sessionPaneIDs: paneIDs,
                        expectedSourceGeneration: sourceToken.generation
                    )
                    navigationPath.append(WorkspaceRoomNavigation(roomID: promoted.id))
                } catch {
                    if
                        didCreatePin,
                        let sourceKey = pinnedSourceKey,
                        WorkspaceRoomStore.isDefinitiveNonCommitPromotionError(error) {
                        let entry = PendingRemoteNoteUnpin(
                            pairID: host.id,
                            roomID: sessionID,
                            sourceKey: sourceKey,
                            pinID: attemptPinID
                        )
                        let delivered: Bool = if
                            let client = connectionManager.connection(for: host.id)?.relayClient,
                            client.isHostConnected,
                            client.hostSupportsWorkspaceRooms {
                            (try? await client.sendCommand(
                                ManageRoomNotes(
                                    roomID: sessionID,
                                    operation: .unpinPromotionSource(sourceKey: sourceKey, pinID: attemptPinID),
                                    workspaceSourceKey: sourceKey
                                ),
                                paneId: "",
                                timeout: 10
                            ).get().success) == true
                        } else {
                            false
                        }
                        if !delivered {
                            workspaceRoomStore.enqueuePendingRemoteNoteUnpin(entry)
                        }
                    }
                    roomActionError = error.localizedDescription
                }
            }
        }

        private func updateWorkspaceRoom(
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
            guard let workspaceRoomStore else { return }
            do {
                _ = try await workspaceRoomStore.updateRoom(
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
                roomActionError = error.localizedDescription
            }
        }

        private func deleteWorkspaceRoom(_ room: WorkspaceRoom) async {
            guard let workspaceRoomStore else { return }
            do {
                try await workspaceRoomStore.deleteRoom(id: room.id, expectedRevision: room.revision)
            } catch {
                roomActionError = error.localizedDescription
            }
        }

        private func moveWorkspaceRooms(from source: IndexSet, to destination: Int) {
            guard let workspaceRoomStore, workspaceRoomStore.canMutate, searchText.isEmpty else { return }
            var ids = orderedWorkspaceRooms.map(\.id)
            ids.move(fromOffsets: source, toOffset: destination)
            Task {
                do {
                    try await workspaceRoomStore.reorderRooms(ids)
                } catch {
                    roomActionError = error.localizedDescription
                }
            }
        }

        @ViewBuilder
        private func hostAlertRow(for host: PairedHost, showHostName: Bool) -> some View {
            let connection = connectionManager.connection(for: host.id)
            let hostTitle = host.displayName(showUsername: settings.hasDuplicateHostName(for: host))
            if connection?.hostSubscriptionInactive == true {
                Label(
                    showHostName ? "\(hostTitle): Subscription expired" : "Host's subscription expired",
                    symbol: .exclamationmarkTriangle
                )
                .foregroundStyle(.orange)
            } else if let mismatch = connection?.versionMismatch {
                HostVersionMismatchRow(host: host, mismatch: mismatch) {
                    Task { await connection?.enableReconnectAndRetry() }
                }
                .accessibilityIdentifier("host-version-mismatch-row")
            } else if let restriction = connection?.relayClient.relayAccessRestriction {
                Label(
                    showHostName ? "\(hostTitle): \(restriction.message)" : restriction.message,
                    symbol: .exclamationmarkTriangle
                )
                .foregroundStyle(.orange)
                .accessibilityIdentifier("relay-access-restriction")
            }
        }

        private func crossHostRoomRow(
            _ session: RemoteRoom,
            on host: PairedHost,
            hostBadge: String?,
            activityTimeLabel: String?
        ) -> some View {
            IOSRoomRowCell(
                host: host,
                connection: connectionManager.connection(for: host.id),
                session: session,
                hostBadge: hostBadge,
                activityTimeLabel: activityTimeLabel,
                isClosingRoom: isClosingRoom,
                onRename: { sessionName, newName in
                    sendRename(sessionName, to: newName, on: host)
                },
                onSetDescription: { sessionName, description in
                    sendDescription(description, for: sessionName, on: host)
                },
                onSetEmoji: { sessionName, emoji in
                    sendEmoji(emoji, for: sessionName, on: host)
                },
                onSetColor: { sessionName, color in
                    sendColor(color, for: sessionName, on: host)
                },
                onSetState: { sessionName, state in
                    sendState(state, for: sessionName, on: host)
                },
                onSetPinned: { target, pinned in
                    sendPinned(pinned, target: target, on: host)
                },
                onShowNotes: noteTarget(for: session, on: host, newNote: false).map { target in
                    { presentRoomNotes(target) }
                },
                onNewNote: noteTarget(for: session, on: host, newNote: true).map { target in
                    { presentRoomNotes(target) }
                },
                onPromoteToRoom: workspaceRoomStore?.canMutate == true
                    && workspaceRoomStore?.allowsRemoteHost(pairID: host.id) == true
                    ? { promoteRemoteSessionToWorkspaceRoom(session, on: host) }
                    : nil,
                onClose: { sessionName in
                    requestCloseRoom(RoomNavigation(sessionName: sessionName, hostId: host.id))
                }
            )
        }

        // MARK: - Room Notes

        private func noteTarget(
            for session: RemoteRoom,
            on host: PairedHost,
            newNote: Bool
        ) -> RoomNotesSheetPresenter.Presentation? {
            guard
                let connection = connectionManager.connection(for: host.id),
                connection.isHostConnected,
                connection.relayClient.hostSupportsRoomNotes,
                let roomID = session.resourceRoom?.id ?? session.windows.lazy.flatMap(\.panes).compactMap({ $0.workspaceIdentity?.sessionID }).first
            else { return nil }
            return RoomNotesSheetPresenter.Presentation(
                access: connectionManager.liveRoomNotesAccess(hostID: host.id, roomID: roomID),
                title: session.sessionName,
                newNote: newNote,
                autoEnterNewWhenEmpty: newNote,
                terminalSender: nil
            )
        }

        private func presentRoomNotes(_ presentation: RoomNotesSheetPresenter.Presentation) {
            if let notesSheetPresenter {
                notesSheetPresenter.present(presentation)
            } else {
                fallbackNotesPresentation = presentation
            }
        }

        private func openRoomNotesList(for session: RemoteRoom, on host: PairedHost) {
            guard let target = noteTarget(for: session, on: host, newNote: false) else { return }
            presentRoomNotes(target)
        }

        private func openNewRoomNote(for session: RemoteRoom, on host: PairedHost) {
            guard let target = noteTarget(for: session, on: host, newNote: true) else { return }
            presentRoomNotes(target)
        }

        // MARK: - Room Mutation Commands

        private func sendRename(_ sessionName: String, to newName: String, on host: PairedHost) {
            let binding = connectionManager.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
            Task {
                let result = await connectionManager.sendCommand(
                    RenameTmuxSession(sessionName: sessionName, newName: newName),
                    paneId: "",
                    hostId: host.id,
                    inputBinding: binding
                )
                switch result {
                case .success:
                    settings.replaceRemoteRoomName(sessionName, with: newName, for: host.id)
                case let .failure(error):
                    roomActionError = error.localizedDescription
                }
            }
        }

        private func sendDescription(_ description: String?, for sessionName: String, on host: PairedHost) {
            let binding = connectionManager.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
            Task {
                let command = SetSessionDescription(sessionName: sessionName, description: description)
                if case let .failure(error) = await connectionManager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                    roomActionError = error.localizedDescription
                }
            }
        }

        private func sendColor(_ color: RoomColor?, for sessionName: String, on host: PairedHost) {
            let binding = connectionManager.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
            Task {
                let command = SetSessionColor(sessionName: sessionName, color: color)
                if case let .failure(error) = await connectionManager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                    roomActionError = error.localizedDescription
                }
            }
        }

        private func sendEmoji(_ emoji: String?, for sessionName: String, on host: PairedHost) {
            let binding = connectionManager.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
            Task {
                let command = SetSessionEmoji(sessionName: sessionName, emoji: emoji)
                if case let .failure(error) = await connectionManager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                    roomActionError = error.localizedDescription
                }
            }
        }

        private func sendState(_ state: CLIRoomState?, for sessionName: String, on host: PairedHost) {
            let binding = connectionManager.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
            Task {
                let command = SetSessionState(sessionName: sessionName, state: state)
                if case let .failure(error) = await connectionManager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                    roomActionError = error.localizedDescription
                }
            }
        }

        private func sendPinned(_ pinned: Bool, target: RemoteRoomPinTarget, on host: PairedHost) {
            guard roomStore.hostsSupportingSessionPinning.contains(host.id) else { return }
            Task {
                let result = await connectionManager.sendCommand(
                    target.command(pinned: pinned),
                    paneId: "",
                    hostId: host.id,
                    inputBinding: target.inputBinding
                )
                switch result {
                case let .success(response):
                    if response.success {
                        pinFeedbackTrigger &+= 1
                    } else if let error = response.error {
                        roomActionError = error
                    }
                case let .failure(error):
                    roomActionError = error.localizedDescription
                }
            }
        }

        // MARK: - Close Session

        private func sessionHasClaimedPanes(hostID: String, sessionID: UUID? = nil, sessionName: String) -> Bool {
            WorkspaceRoomCloseGuard.sessionHasClaimedPanes(
                windows: roomStore.windows(for: hostID),
                hostUUID: roomStore.workspaceCatalogsByHost[hostID]?.scope.hostID,
                sessionID: sessionID,
                sessionName: sessionName,
                claimedAgentIDs: claimedWorkspaceAgentIDs
            )
        }

        private func requestCloseRoom(_ target: RoomNavigation) {
            guard !isClosingRoom else { return }
            let sourceToken = workspaceRoomStore?.captureSourceToken()
            let binding = connectionManager.connection(for: target.hostId)?.relayClient.workspaceInputState.sessionBinding(name: target.sessionName) ?? .unavailable
            let resolvedResource = connectionManager.connection(for: target.hostId)?.relayClient.resourceRooms.first(where: { $0.name == target.sessionName })
            let resolvedSessionID = resolvedResource?.id ?? binding.workspaceIdentity?.sessionID
            if sessionHasClaimedPanes(hostID: target.hostId, sessionID: resolvedSessionID, sessionName: target.sessionName) {
                closeError = "This folder still contains Agents belonging to a Room. Open it and close individual unassigned tabs instead."
                return
            }
            let confirmedPaneIDs: [String] = {
                let panes = roomStore.panes(for: target.hostId)
                let matched: [PaneState] = if let resolvedSessionID {
                    panes.filter { $0.workspaceIdentity?.sessionID == resolvedSessionID }
                } else {
                    panes.filter { $0.sessionName == target.sessionName }
                }
                return Array(Set(matched.map(\.paneId))).sorted()
            }()
            if let session = resolvedResource {
                closeConfirmation = .init(
                    target: target,
                    runningProcesses: [],
                    inputBinding: binding,
                    closesSession: true,
                    resourceSessionID: session.id,
                    confirmedPaneIDs: Set(confirmedPaneIDs),
                    sourceToken: sourceToken
                )
                return
            }
            isClosingRoom = true
            Task {
                defer { isClosingRoom = false }
                let result = await connectionManager.sendCommand(
                    CheckRunningProcesses(target: .session(target.sessionName)),
                    paneId: "",
                    hostId: target.hostId,
                    inputBinding: binding
                )
                if let sourceToken, workspaceRoomStore?.captureSourceToken() != sourceToken {
                    closeError = "Active Room storage changed while closing. Verify Room membership and try again."
                    return
                }
                guard !sessionHasClaimedPanes(hostID: target.hostId, sessionID: binding.workspaceIdentity?.sessionID, sessionName: target.sessionName) else {
                    closeError = "This folder now contains Agents belonging to a Room. Close individual unassigned tabs instead."
                    return
                }
                switch result {
                case let .success(response):
                    let processes = response.runningProcesses ?? []
                    if processes.isEmpty {
                        await performCloseRoom(
                            target,
                            inputBinding: binding,
                            confirmedPaneIDs: confirmedPaneIDs,
                            expectedSourceToken: sourceToken
                        )
                    } else {
                        closeConfirmation = TerminalCloseConfirmation(
                            target: target,
                            runningProcesses: processes,
                            inputBinding: binding,
                            confirmedPaneIDs: Set(confirmedPaneIDs),
                            sourceToken: sourceToken
                        )
                    }
                case let .failure(error):
                    closeError = error.localizedDescription
                }
            }
        }

        private func confirmCloseRoom(
            _ target: RoomNavigation,
            inputBinding: ViewerWorkspaceInputBinding,
            resourceSessionID: UUID? = nil,
            confirmedPaneIDs: [String] = [],
            skipArchive: Bool = false,
            expectedSourceToken: WorkspaceRoomSourceToken? = nil
        ) {
            guard !isClosingRoom else { return }
            if let expectedSourceToken, workspaceRoomStore?.captureSourceToken() != expectedSourceToken {
                closeConfirmation = nil
                closeError = "Active Room storage changed while closing. Verify Room membership and try again."
                return
            }
            let resolvedSessionID = resourceSessionID ?? inputBinding.workspaceIdentity?.sessionID
            if sessionHasClaimedPanes(hostID: target.hostId, sessionID: resolvedSessionID, sessionName: target.sessionName) {
                closeConfirmation = nil
                closeError = "This folder contains Agents belonging to a Room and cannot be closed as a whole."
                return
            }
            let frozenSourceToken = expectedSourceToken ?? workspaceRoomStore?.captureSourceToken()
            isClosingRoom = true
            closeConfirmation = nil
            Task {
                defer { isClosingRoom = false }
                let callerSourceKey = frozenSourceToken?.sourceKey ?? workspaceRoomStore?.notesReconcileSourceKey
                if let resourceSessionID, let client = connectionManager.connection(for: target.hostId)?.relayClient {
                    let supportsArchive = client.hostSupportsArchivedAgents
                    do {
                        _ = try await ResourceTabClient.request(
                            .init(
                                sessionID: resourceSessionID,
                                operation: .closeSession,
                                skipArchive: (supportsArchive && skipArchive) ? true : nil,
                                expectedPaneIDs: confirmedPaneIDs,
                                workspaceSourceKey: callerSourceKey
                            ),
                            client: client
                        )
                    } catch {
                        if !skipArchive, supportsArchive, Self.isArchivePersistenceError(error) {
                            pendingArchiveCloseRecovery = PendingRoomArchiveCloseRecovery(
                                message: error.localizedDescription,
                                target: target,
                                inputBinding: inputBinding,
                                resourceSessionID: resourceSessionID,
                                confirmedPaneIDs: confirmedPaneIDs,
                                sourceToken: frozenSourceToken
                            )
                        } else {
                            closeError = error.localizedDescription
                        }
                    }
                } else {
                    await performCloseRoom(
                        target,
                        inputBinding: inputBinding,
                        confirmedPaneIDs: confirmedPaneIDs,
                        skipArchive: skipArchive,
                        expectedSourceToken: frozenSourceToken
                    )
                }
            }
        }

        private func performCloseRoom(
            _ target: RoomNavigation,
            inputBinding: ViewerWorkspaceInputBinding,
            confirmedPaneIDs: [String],
            skipArchive: Bool = false,
            expectedSourceToken: WorkspaceRoomSourceToken? = nil
        ) async {
            if let expectedSourceToken, workspaceRoomStore?.captureSourceToken() != expectedSourceToken {
                closeError = "Active Room storage changed while closing. Verify Room membership and try again."
                return
            }
            if sessionHasClaimedPanes(hostID: target.hostId, sessionID: inputBinding.workspaceIdentity?.sessionID, sessionName: target.sessionName) {
                closeError = "This folder contains Agents belonging to a Room and cannot be closed as a whole."
                return
            }
            let frozenSourceToken = expectedSourceToken ?? workspaceRoomStore?.captureSourceToken()
            let supportsArchive = connectionManager.connection(for: target.hostId)?.relayClient.hostSupportsArchivedAgents == true
            let result = await connectionManager.sendCommand(
                KillTmuxSession(
                    sessionName: target.sessionName,
                    skipArchive: (supportsArchive && skipArchive) ? true : nil,
                    expectedPaneIDs: confirmedPaneIDs.isEmpty ? nil : confirmedPaneIDs,
                    workspaceSourceKey: frozenSourceToken?.sourceKey ?? workspaceRoomStore?.notesReconcileSourceKey
                ),
                paneId: "",
                hostId: target.hostId,
                inputBinding: inputBinding
            )
            if case let .failure(error) = result {
                if !skipArchive, supportsArchive, Self.isArchivePersistenceError(error) {
                    pendingArchiveCloseRecovery = PendingRoomArchiveCloseRecovery(
                        message: error.localizedDescription,
                        target: target,
                        inputBinding: inputBinding,
                        resourceSessionID: nil,
                        confirmedPaneIDs: confirmedPaneIDs,
                        sourceToken: frozenSourceToken
                    )
                } else {
                    closeError = error.localizedDescription
                }
            }
        }

        private static func isArchivePersistenceError(_ error: Error) -> Bool {
            ArchivedAgentsWire.isSkippableArchiveCloseError(message: error.localizedDescription)
        }

        // MARK: - Empty State

        private var emptyStateView: some View {
            ContentUnavailableView {
                Label("No Hosts Paired", symbol: .laptopcomputer)
            } description: {
                Text("Pair a host to see rooms here")
            }
        }

        /// Shown when navigating to a session whose host is no longer connected
        private var hostDisconnectedView: some View {
            ContentUnavailableView {
                Label("Host Disconnected", symbol: .wifiSlash)
            } description: {
                Text("This host is no longer connected. Go back and reconnect to view this room.")
            }
        }

        // MARK: - Dashboard Status

        private var dashboardStatus: IOSDashboardStatus {
            let pairedHostIDs = Set(settings.pairedHosts.map(\.id))
            let connections = connectionManager.activeConnections.filter { pairedHostIDs.contains($0.id) }
            return IOSDashboardStatus(
                pairedHostIDs: pairedHostIDs,
                connectedHostIDs: Set(connections.filter(\.isHostConnected).map(\.id)),
                isConnecting: connections.contains { $0.state == .connecting },
                paneStates: roomStore.paneStates,
                completedWorkflows: roomStore.unreadCompletedWorkflowsByHost,
                completedWorkflowCounts: roomStore.unreadCompletedWorkflowCountByHost,
                dashboardHosts: dashboardStore.hosts,
                at: Date()
            )
        }

        // MARK: - New Session Creation

        private var createdSessionName: String? {
            guard let hostID = roomCreation.hostID, let paneID = roomCreation.paneID else { return nil }
            return roomStore.paneState(for: paneID, hostId: hostID)?.sessionName
        }

        private var creationInputState: ViewerWorkspaceInputState {
            guard let hostID = roomCreation.hostID else { return .init() }
            return connectionManager.connection(for: hostID)?.relayClient.workspaceInputState ?? .init()
        }

        private var creationHostIsConnected: Bool {
            guard let hostID = roomCreation.hostID else { return false }
            return connectionManager.connection(for: hostID)?.isHostConnected == true
        }

        private func navigateToCreatedRoomIfReady() {
            guard navigationPath.isEmpty else {
                roomCreation.cancel()
                return
            }
            guard
                let destination = roomCreation.takeDestination(
                    paneStates: roomStore.paneStates, isConnected: creationHostIsConnected,
                    inputState: creationInputState
                ) else { return }
            initialSessionFit = destination.initialFit
            let navigation = RoomNavigation(
                sessionName: destination.sessionName,
                hostId: destination.hostID,
                reference: roomStore.workspaceCatalogsByHost[destination.hostID]?.reference(sessionName: destination.sessionName),
                paneSelection: .init(paneID: destination.paneID)
            )
            createdRoomDestination = navigation
            navigationPath.append(navigation)
        }

        private func createNewRoom(on host: PairedHost, request: RoomLaunchRequest) async {
            guard creatingSelection == nil else { return }

            creationError = nil
            let project = request.project

            // Track which item was selected for the spinner
            creatingSelection = project.map { .project($0.id) } ?? .newTerminal

            // Use project name for session name if available, otherwise use default
            let sessionName = project?.name ?? settings.newRoomName
            let automaticFit = settings.newSessionAutoFit
            let revision = roomCreation.begin(hostID: host.id, automaticFit: automaticFit)
            let grid = NewRoomSizing.creationGrid(
                automaticFit: automaticFit, width: settings.newSessionWidth, height: settings.newSessionHeight
            )

            let command = CreateTmuxSession(
                sessionName: sessionName,
                width: grid.columns,
                height: grid.rows,
                workingDirectory: project?.path,
                configDir: project?.configDir,
                pluginID: project?.pluginID ?? AgentLaunchDefaults.pluginID,
                requireAgentLaunch: request.requiresAgentLaunch,
                worktree: request.worktree,
                providerID: request.providerID,
                reuseDirectorySession: true
            )

            // paneId is not used for session creation, pass empty string
            let result = await connectionManager.sendCommand(command, paneId: "", hostId: host.id, timeout: request.worktree == nil ? 15 : 180)
            creatingSelection = nil
            guard roomCreation.revision == revision, selectedHostForNewRoom?.id == host.id else { return }

            switch result {
            case let .success(response):
                guard let paneID = response.paneId else {
                    roomCreation.cancel()
                    selectedHostForNewRoom = nil
                    return
                }
                roomCreation.receivePaneID(paneID, revision: revision, createdPaneScope: response.createdPaneScope)
                selectedHostForNewRoom = nil
                // Consume cached state now, or let its arrival drive navigation.
                // Sending a refresh does not wait for the Host's snapshot.
                navigateToCreatedRoomIfReady()
                await connectionManager.requestSessionState(for: host.id)
            case let .failure(error):
                roomCreation.cancel()
                // Include project name in error for context (sheet stays open)
                let projectContext = project?.name ?? "terminal"
                creationError = "Failed to create \(projectContext): \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Shared Room Row Cell

    private struct IOSRoomRowCell: View {
        let host: PairedHost
        let connection: ViewerConnection?
        let session: RemoteRoom
        var hostBadge: String?
        var activityTimeLabel: String?
        var isClosingRoom = false
        let onRename: (String, String) -> Void
        let onSetDescription: (String, String?) -> Void
        let onSetEmoji: (String, String?) -> Void
        let onSetColor: (String, RoomColor?) -> Void
        let onSetState: (String, CLIRoomState?) -> Void
        let onSetPinned: (RemoteRoomPinTarget, Bool) -> Void
        var onShowNotes: (() -> Void)?
        var onNewNote: (() -> Void)?
        var onPromoteToRoom: (() -> Void)?
        let onClose: (String) -> Void

        @Environment(RoomStore.self) private var roomStore

        private var roomID: UUID? {
            session.resourceRoom?.id ?? session.windows.lazy.flatMap(\.panes).compactMap { $0.workspaceIdentity?.sessionID }.first
        }

        private var notesBadge: RoomNotesBadge? {
            guard
                let connection,
                connection.isHostConnected,
                connection.relayClient.hostSupportsRoomNotes,
                let roomID else { return nil }
            return connection.relayClient.cachedRoomNotesBadge(roomID: roomID)
        }

        var body: some View {
            let activeWindow = session.activeWindow
            let activePaneInSession = activeWindow?.activePane ?? activeWindow?.panes.first
            let panes = session.windows.flatMap(\.panes)
            let claudePaneInSession = panes.representativeAgentPane
            let status = RoomStatusPresentation(
                agent: claudePaneInSession?.agentSession, cliState: session.cliSessionState, panes: panes
            )
            // Real terminal progress wins across the session; a working agent
            // supplies an indeterminate fallback when no pane reports progress.
            let sessionProgress = panes.effectiveProgress
            let workflows = RoomWorkflowPresentation.displayedStatuses(for: panes, roomName: session.sessionName)

            HStack(spacing: 4) {
                NavigationLink(value: RoomNavigation(
                    sessionName: session.sessionName,
                    hostId: host.id,
                    reference: roomStore.workspaceCatalogsByHost[host.id]?.reference(sessionName: session.sessionName)
                )) {
                    VStack(spacing: 0) {
                        if let claudePane = claudePaneInSession, let claudeSession = claudePane.agentSession, let status {
                            RoomRowView(
                                paneId: claudePane.paneId,
                                sessionName: session.sessionName,
                                session: claudeSession,
                                status: status,
                                isActive: roomStore.isPaneActive(paneId: claudePane.paneId, hostId: host.id),
                                customDescription: session.customDescription,
                                customEmoji: session.customEmoji,
                                windowCount: session.windows.count,
                                telemetry: claudePane.telemetry,
                                permissionMode: claudePane.permissionMode,
                                hostBadge: hostBadge,
                                isPinned: session.isPinned,
                                activityTimeLabel: activityTimeLabel
                            )
                        } else if let pane = activePaneInSession {
                            TerminalRowView(
                                pane: pane,
                                status: status,
                                customEmoji: session.customEmoji,
                                windowCount: session.windows.count,
                                hostBadge: hostBadge,
                                isPinned: session.isPinned,
                                activityTimeLabel: activityTimeLabel
                            )
                        } else {
                            ResourceOnlyRoomRowView(
                                sessionName: session.sessionName,
                                hostBadge: hostBadge,
                                isPinned: session.isPinned,
                                activityTimeLabel: activityTimeLabel
                            )
                        }
                        ForEach(workflows, id: \.runID) { workflow in
                            WorkflowPaneStatusLabel(status: workflow, roomName: session.sessionName)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 32)
                                .padding(.top, 4)
                        }
                    }
                    // The visual progress bar is rendered as an .overlay outside
                    // the NavigationLink (below) so the cell stays compact, but
                    // overlays sit outside the row's combined Button AX element.
                    // Mirror the bar's label/value into the button via an
                    // invisible label so e2e queries (and VoiceOver) can find it.
                    .overlay {
                        if let sessionProgress {
                            Text("Terminal progress \(sessionProgress.accessibilityValueString)")
                                .accessibilityLabel("Terminal progress")
                                .accessibilityValue(sessionProgress.accessibilityValueString)
                                .font(.system(size: 1))
                                .opacity(0)
                        }
                    }
                }
                .accessibilityIdentifier("room-row-\(host.id)-\(session.sessionName)")
                .accessibilityValue(status?.label ?? "")

                VStack(spacing: 2) {
                    IOSRoomRowNotesListButton(
                        sessionName: session.sessionName,
                        hostID: host.id,
                        badge: notesBadge,
                        enabled: onShowNotes != nil,
                        action: { onShowNotes?() }
                    )

                    Button {
                        onNewNote?()
                    } label: {
                        Symbols.noteTextBadgePlus.image
                            .font(.body)
                            .foregroundStyle(onNewNote != nil ? Color.accentColor : Color.secondary.opacity(0.4))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(onNewNote == nil)
                    .accessibilityLabel("New Note for \(session.sessionName)")
                    .accessibilityIdentifier("room-row-new-note-\(host.id)-\(session.sessionName)")
                }
            }
            .modifier(RoomWorktreeStatusModifier(
                repositories: roomStore.worktreeRepositoriesByHost[host.id] ?? [],
                paths: Set(session.windows.flatMap(\.panes).compactMap(\.gitWorktreePath))
            ))
            .padding(.leading, 16)
            .padding(.bottom, 16)
            .overlay(alignment: .leading) {
                RoomColorBar(color: session.customColor)
                    .padding(.top, -8)
                    .padding(.bottom, 8)
            }
            .overlay(alignment: .bottom) {
                if let sessionProgress {
                    TerminalProgressBar(state: sessionProgress)
                        .padding(.leading, 16)
                }
            }
            .modifier(RoomSwipeActionsModifier(
                session: session,
                inputState: connection?.relayClient.workspaceInputState,
                isDisabled: connection?.isHostConnected != true,
                isClosingRoom: isClosingRoom,
                supportsPinning: roomStore.hostsSupportingSessionPinning.contains(host.id),
                onRename: onRename,
                onSetDescription: onSetDescription,
                onSetEmoji: onSetEmoji,
                onSetColor: onSetColor,
                onSetState: onSetState,
                onSetPinned: onSetPinned,
                onPromoteToRoom: onPromoteToRoom,
                onClose: onClose
            ))
            .listRowInsets(
                EdgeInsets(top: 15, leading: 0, bottom: 0, trailing: 8)
            )
        }
    }

    // MARK: - Host Sessions Section

    private struct IOSRoomRowNotesListButton: View {
        let sessionName: String
        let hostID: String
        let badge: RoomNotesBadge?
        let enabled: Bool
        let action: () -> Void
        @Environment(\.calendar) private var calendar
        @Environment(\.timeZone) private var timeZone

        private var localCalendar: Calendar {
            var resolved = calendar
            resolved.timeZone = timeZone
            return resolved
        }

        var body: some View {
            if let badge, badge.earliestReminderDate != nil {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    button(badge: badge.resolved(at: context.date, calendar: localCalendar))
                }
            } else {
                button(badge: badge)
            }
        }

        private func button(badge: RoomNotesBadge?) -> some View {
            Button(action: action) {
                RoomNotesBadgeIcon(badge: enabled ? badge : nil)
                    .font(.body)
                    .foregroundStyle(enabled ? Color.accentColor : Color.secondary.opacity(0.4))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!enabled)
            .accessibilityLabel("Show Notes for \(sessionName)")
            .accessibilityValue(enabled ? (badge?.accessibilitySummary ?? "") : "")
            .accessibilityIdentifier("room-row-notes-\(hostID)-\(sessionName)")
        }
    }

    /// A collapsible section displaying sessions and terminals from a single host
    struct HostRoomsSection: View {
        let host: PairedHost
        let connection: ViewerConnection?
        let sessions: [RemoteRoom]
        var summary: CrossHostHostSummary = .init(host: .local)
        var showUsername = false
        var sectionTitle: String?
        var isExpanded = true
        var suppressAlerts = false
        var onToggleExpanded: () -> Void = { }
        let onNewRoom: () -> Void
        var onOpenOrbie: () -> Void = { }
        var isClosingRoom = false
        let onClose: (String) -> Void
        var onRename: (String, String) -> Void = { _, _ in }
        var onSetDescription: (String, String?) -> Void = { _, _ in }
        var onSetColor: (String, RoomColor?) -> Void = { _, _ in }
        var onSetEmoji: (String, String?) -> Void = { _, _ in }
        var onSetState: (String, CLIRoomState?) -> Void = { _, _ in }
        var onSetPinned: (RemoteRoomPinTarget, Bool) -> Void = { _, _ in }
        var onShowNotes: ((RemoteRoom) -> Void)?
        var onNewNote: ((RemoteRoom) -> Void)?
        var onPromoteToRoom: ((RemoteRoom) -> Void)?

        @Environment(RoomStore.self) private var roomStore
        @Environment(IOSSettings.self) private var settings

        private var hasContent: Bool {
            !sessions.isEmpty
        }

        private var hasAlert: Bool {
            connection?.hostSubscriptionInactive == true
                || connection?.versionMismatch != nil
                || connection?.relayClient.relayAccessRestriction != nil
        }

        /// iOS automatic order is activity-first, independent of the Host's
        /// saved sidebar mode. A device-local manual order takes precedence.
        private var sortedSessions: [RemoteRoom] {
            RoomSortData.sortedRemoteRooms(
                sessions,
                sidebarFields: SidebarField.defaultFields,
                sidebarTerminalFields: SidebarField.defaultTerminalFields,
                homeDirectory: roomStore.homeDirectoryByHost[host.id],
                preferredSessionNames: settings.remoteSessionOrder(for: host.id)
            )
        }

        var body: some View {
            Section {
                HostDisclosureRow(
                    host: host,
                    connection: connection,
                    summary: summary,
                    showUsername: showUsername,
                    isExpanded: isExpanded,
                    onToggleExpanded: onToggleExpanded,
                    onNewRoom: onNewRoom,
                    onOpenOrbie: onOpenOrbie,
                    hasManualRoomOrder: !settings.remoteSessionOrder(for: host.id).isEmpty,
                    onRestoreAutomaticOrder: {
                        settings.setRemoteSessionOrder([], for: host.id)
                    }
                )
                .moveDisabled(true)

                if isExpanded {
                    if !suppressAlerts, connection?.hostSubscriptionInactive == true {
                        Label("Host's subscription expired", symbol: .exclamationmarkTriangle)
                            .foregroundStyle(.orange)
                    } else if !suppressAlerts, let mismatch = connection?.versionMismatch {
                        HostVersionMismatchRow(host: host, mismatch: mismatch) {
                            Task { await connection?.enableReconnectAndRetry() }
                        }
                        .accessibilityIdentifier("host-version-mismatch-row")
                    } else if !suppressAlerts, let restriction = connection?.relayClient.relayAccessRestriction {
                        Label(restriction.message, symbol: .exclamationmarkTriangle)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("relay-access-restriction")
                    } else if hasAlert {
                        EmptyView()
                    } else if hasContent {
                        WorktreeStatusButton(repositories: roomStore.worktreeRepositoriesByHost[host.id] ?? [])
                            .moveDisabled(true)
                        if let overview = roomStore.usageOverview(for: host.id), !overview.isEmpty {
                            UsageOverviewView(overview: overview)
                                .moveDisabled(true)
                        }

                        ForEach(sortedSessions) { session in
                            let hasRoomNotesTarget = connection?.isHostConnected == true
                                && connection?.relayClient.hostSupportsRoomNotes == true
                                && (session.resourceRoom?.id ?? session.windows.lazy.flatMap(\.panes).compactMap { $0.workspaceIdentity?.sessionID }.first) != nil
                            let canShowNotes = onShowNotes != nil && hasRoomNotesTarget
                            let canCreateNote = onNewNote != nil && hasRoomNotesTarget
                            IOSRoomRowCell(
                                host: host,
                                connection: connection,
                                session: session,
                                isClosingRoom: isClosingRoom,
                                onRename: onRename,
                                onSetDescription: onSetDescription,
                                onSetEmoji: onSetEmoji,
                                onSetColor: onSetColor,
                                onSetState: onSetState,
                                onSetPinned: onSetPinned,
                                onShowNotes: canShowNotes ? { onShowNotes?(session) } : nil,
                                onNewNote: canCreateNote ? { onNewNote?(session) } : nil,
                                onPromoteToRoom: !session.isOrbie ? onPromoteToRoom.map { action in { action(session) } } : nil,
                                onClose: onClose
                            )
                            .moveDisabled(session.isOrbie)
                        }
                        .onMove(perform: moveSessions)
                    } else if connection?.isHostConnected == true {
                        Text("No active folders")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Host offline")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                if let sectionTitle {
                    Text(sectionTitle)
                }
            }
        }

        private func moveSessions(fromOffsets source: IndexSet, toOffset destination: Int) {
            settings.setRemoteSessionOrder(
                RemoteRoomOrder.moving(
                    sortedSessions.map(\.sessionName),
                    fromOffsets: source,
                    toOffset: destination
                ),
                for: host.id
            )
        }
    }

    // MARK: - Host Disclosure Row

    /// Compact collapsible row for a paired Host showing status, active/total summary, Orbie, and New Room.
    struct HostDisclosureRow: View {
        let host: PairedHost
        let connection: ViewerConnection?
        let summary: CrossHostHostSummary
        var showUsername = false
        let isExpanded: Bool
        let onToggleExpanded: () -> Void
        let onNewRoom: () -> Void
        var onOpenOrbie: () -> Void = { }
        let hasManualRoomOrder: Bool
        let onRestoreAutomaticOrder: () -> Void

        var body: some View {
            HStack(spacing: 8) {
                Button(action: onToggleExpanded) {
                    HStack(spacing: 8) {
                        (isExpanded ? Symbols.chevronDown.image : Symbols.chevronRight.image)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)

                        Circle()
                            .fill(statusColor)
                            .frame(width: 8, height: 8)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(host.displayName(showUsername: showUsername))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Text(summaryLabel)
                                .font(.caption)
                                .foregroundStyle(summaryColor)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("host-toggle-\(host.id)")

                if hasManualRoomOrder {
                    Button(action: onRestoreAutomaticOrder) {
                        Symbols.arrowUpArrowDown.image
                            .font(.caption)
                    }
                    .buttonStyle(.ctrlxToolbarIcon)
                    .accessibilityLabel("Restore Automatic Order")
                    .accessibilityIdentifier("restore-automatic-session-order-\(host.id)")
                }

                Button(action: onOpenOrbie) {
                    Symbols.sparkles.image
                        .font(.body)
                }
                .buttonStyle(.ctrlxToolbarIcon)
                .accessibilityLabel("Open Orbie on \(host.displayName)")
                .accessibilityIdentifier("host-orbie-\(host.id)")

                Button(action: onNewRoom) {
                    Symbols.plus.image
                        .font(.subheadline.weight(.semibold))
                }
                .disabled(connection?.isHostConnected != true)
                .buttonStyle(.ctrlxToolbarIcon)
                .accessibilityLabel("Start in Folder")
            }
            .padding(.vertical, 2)
        }

        private var summaryLabel: String {
            if connection?.hostSubscriptionInactive == true {
                return "Subscription expired"
            }
            if connection?.versionMismatch != nil {
                return "Update required"
            }
            if connection?.relayClient.relayAccessRestriction != nil {
                return "Access restricted"
            }
            return summary.summaryText(
                isOnline: connection?.isHostConnected == true,
                isConnecting: connection?.state == .connecting
            )
        }

        private var summaryColor: Color {
            if
                connection?.hostSubscriptionInactive == true
                || connection?.versionMismatch != nil
                || connection?.relayClient.relayAccessRestriction != nil {
                return .orange
            }
            if connection?.isHostConnected != true {
                return .secondary
            }
            if summary.attentionCount > 0 {
                return .orange
            }
            if summary.workingCount > 0 {
                return .accentColor
            }
            return .secondary
        }

        private var statusColor: Color {
            guard let connection else { return .gray }

            if connection.hostSubscriptionInactive {
                return .orange
            }
            if connection.versionMismatch != nil {
                return .orange
            }
            if connection.isHostConnected {
                return .green
            } else if connection.isRelayConnected {
                return .yellow
            } else {
                return .red
            }
        }
    }

    // MARK: - Host Version Mismatch Row

    /// Callout row rendered inside a host's session section when the host's
    /// peerHello handshake failed version compatibility. Lives on the Sessions
    /// tab — the first surface users see — so a "Host offline" caption is never
    /// the only explanation for an unreachable host.
    private struct HostVersionMismatchRow: View {
        let host: PairedHost
        let mismatch: VersionCompatibility.VersionMismatch
        let onRetry: () -> Void

        @State private var showingRetryDialog = false

        var body: some View {
            Button {
                showingRetryDialog = true
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Symbols.arrowUpCircleFill.image
                        .font(.title2)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .confirmationDialog(
                dialogTitle,
                isPresented: $showingRetryDialog,
                titleVisibility: .visible
            ) {
                Button("Retry") {
                    onRetry()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text(dialogMessage)
            }
        }

        private var title: String {
            switch mismatch {
            case .weAreTooOld:
                "Update this app"
            case .partnerTooOld:
                "\(host.displayName) needs updating"
            }
        }

        private var detail: String {
            switch mismatch {
            case let .weAreTooOld(required):
                "\(host.displayName) requires version \(required) or later."
            case let .partnerTooOld(partnerVersion):
                partnerVersion.isEmpty
                    ? "The host is running an older version and cannot connect."
                    : "The host is running version \(partnerVersion) and cannot connect."
            }
        }

        private var dialogTitle: String {
            switch mismatch {
            case .weAreTooOld:
                "Retry connection?"
            case .partnerTooOld:
                "Retry connection to \(host.displayName)?"
            }
        }

        private var dialogMessage: String {
            switch mismatch {
            case .weAreTooOld:
                "Try again after updating this app to a compatible version."
            case .partnerTooOld:
                "If \(host.displayName) was updated to a compatible version, the connection will succeed."
            }
        }
    }

    // MARK: - Session Row View

    struct RoomRowView: View {
        let paneId: String
        let sessionName: String
        let session: AgentSession
        let status: RoomStatusPresentation
        let isActive: Bool
        var customDescription: String?
        var customEmoji: String?
        var windowCount = 1
        var telemetry: SessionTelemetry?
        var permissionMode: String?
        var hostBadge: String?
        var isPinned = false
        var activityTimeLabel: String?

        private var detail: String? {
            let description = customDescription.flatMap { $0.isEmpty ? nil : $0 }
            let projectName = session.displayName
            if let description, projectName != sessionName {
                return "\(description) · \(projectName)"
            }
            return description ?? (projectName == sessionName ? nil : projectName)
        }

        private var statusText: String {
            if let activityTimeLabel {
                return "\(status.label) · \(activityTimeLabel)"
            }
            return status.label
        }

        var body: some View {
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 8) {
                    RoomStatusIndicator(status: status)
                        .frame(width: 20, height: 20)

                    if let customEmoji {
                        RoomEmojiBadge(emoji: customEmoji)
                            .font(.system(size: 16))
                    }
                }
                .frame(width: 20)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(sessionName)
                            .font(.headline)
                            .lineLimit(1)
                        if isPinned {
                            Symbols.pinFill.image
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .accessibilityLabel("Pinned")
                        }
                        if windowCount > 1 {
                            Text("\(windowCount) windows")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.fill.tertiary, in: Capsule())
                        }
                        Spacer(minLength: 4)
                        if let hostBadge {
                            Text(hostBadge)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.fill.tertiary, in: Capsule())
                                .lineLimit(1)
                        }
                    }

                    if let detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Text(statusText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    // OTEL meter + model + permission-mode chip (issue #597).
                    SessionTelemetrySummary(telemetry: telemetry, permissionMode: permissionMode)
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Terminal Row View

    /// Row view for plain terminals (no Claude session)
    struct TerminalRowView: View {
        let pane: PaneState
        let status: RoomStatusPresentation?
        var customEmoji: String?
        var windowCount = 1
        var hostBadge: String?
        var isPinned = false
        var activityTimeLabel: String?

        /// Display name derived from current path or pane ID
        private var displayName: String {
            if let path = pane.currentPath, !path.isEmpty {
                return URL(fileURLWithPath: path).lastPathComponent
            }
            return pane.paneId
        }

        /// Subtitle showing session:window.pane info
        private var subtitle: String {
            pane.target.isEmpty ? pane.paneId : pane.target
        }

        private var detail: String? {
            let description = pane.customDescription.flatMap { $0.isEmpty ? nil : $0 }
            if let description, displayName != pane.sessionName {
                return "\(description) · \(displayName)"
            }
            return description ?? (displayName == pane.sessionName ? nil : displayName)
        }

        var body: some View {
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 8) {
                    Group {
                        if let status {
                            RoomStatusIndicator(status: status)
                        } else {
                            // Terminal icon instead of activity indicator
                            Symbols.terminal.image
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 20, height: 20)

                    if let customEmoji {
                        RoomEmojiBadge(emoji: customEmoji)
                            .font(.system(size: 16))
                    }
                }
                .frame(width: 20)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(pane.sessionName)
                            .font(.headline)
                            .lineLimit(1)
                        if isPinned {
                            Symbols.pinFill.image
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .accessibilityLabel("Pinned")
                        }
                        if windowCount > 1 {
                            Text("\(windowCount) windows")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.fill.tertiary, in: Capsule())
                        }
                        Spacer(minLength: 4)
                        if let hostBadge {
                            Text(hostBadge)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.fill.tertiary, in: Capsule())
                                .lineLimit(1)
                        }
                    }

                    if let detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    // Command and path info
                    HStack {
                        if let command = pane.command, !command.isEmpty {
                            Text(activityTimeLabel.map { "\(command) · \($0)" } ?? command)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if let activityTimeLabel {
                            Text(activityTimeLabel)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer()

                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }

                    // Dimensions
                    Text("\(pane.width)×\(pane.height)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private struct ResourceOnlyRoomRowView: View {
        let sessionName: String
        var hostBadge: String?
        var isPinned = false
        var activityTimeLabel: String?

        var body: some View {
            HStack(alignment: .top, spacing: 12) {
                Symbols.folder.image
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(sessionName)
                            .font(.headline)
                            .lineLimit(1)
                        if isPinned {
                            Symbols.pinFill.image
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .accessibilityLabel("Pinned")
                        }
                        Spacer(minLength: 4)
                        if let hostBadge {
                            Text(hostBadge)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.fill.tertiary, in: Capsule())
                                .lineLimit(1)
                        }
                    }
                    if let activityTimeLabel {
                        Text(activityTimeLabel)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Project Picker Sheet

    /// Identifier for the selected item in the project picker
    enum ProjectPickerSelection: Equatable {
        case newTerminal
        case project(String) // project path as ID
    }

    /// Sheet for launching a session from project history or a Host directory.
    struct ProjectPickerSheet: View {
        let host: PairedHost
        /// The currently selected item (shows spinner), nil if nothing selected yet
        let creatingSelection: ProjectPickerSelection?
        let creationError: String?
        let onSelect: (RoomLaunchRequest) -> Void

        @Environment(\.dismiss) private var dismiss
        @Environment(RoomStore.self) private var roomStore
        @Environment(ViewerConnectionManager.self) private var connectionManager
        @State private var searchText = ""
        @State private var showsDirectoryForm = false

        private var isCreating: Bool {
            creatingSelection != nil
        }

        /// Projects for this host, read from RoomStore to auto-update when state arrives
        private var projects: [AgentProject] {
            roomStore.projects(for: host.id)
        }

        private var filteredProjects: [AgentProject] {
            guard !searchText.isEmpty else { return projects }
            return projects.filter { $0.name.fuzzyMatches(searchText) }
        }

        /// Short display name for a plugin, from the presentation cache (spec §7.3);
        /// falls back to the plugin id when no presentation has been pushed yet.
        private func presentationShortName(for pluginID: String) -> String {
            roomStore.presentation(forPluginID: pluginID)?.shortName ?? pluginID
        }

        var body: some View {
            NavigationStack {
                let pickerContent = List {
                    Section {
                        if showsDirectoryForm {
                            DirectoryRoomForm(
                                agents: roomStore.launchAgents(for: host.id),
                                directorySource: .remote(
                                    hostID: host.id,
                                    connection: connectionManager.connection(for: host.id),
                                    supportsBrowsing: roomStore.hostsSupportingDirectoryBrowsing.contains(host.id),
                                    supportsCreation: roomStore.hostsSupportingDirectoryCreation.contains(host.id),
                                    supportsWorktrees: roomStore.hostsSupportingSessionWorktrees.contains(host.id)
                                ),
                                isCreating: isCreating,
                                onStart: onSelect,
                                onCancel: { showsDirectoryForm = false }
                            )
                            .id(host.id)
                        } else {
                            Button {
                                showsDirectoryForm = true
                            } label: {
                                Label("Start in Folder…", symbol: .folderBadgePlus)
                            }
                            .disabled(isCreating)
                            .accessibilityIdentifier("new-session-custom-directory")
                        }
                        if let creationError {
                            Text(creationError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }

                    if !showsDirectoryForm {
                        // Default option (no specific project)
                        if searchText.isEmpty {
                            Section {
                                Button {
                                    onSelect(.terminal)
                                } label: {
                                    HStack {
                                        Symbols.terminal.image
                                            .foregroundStyle(.secondary)
                                            .frame(width: 24)

                                        VStack(alignment: .leading) {
                                            Text("New Terminal")
                                                .foregroundStyle(.primary)
                                            Text("Start in home folder")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }

                                        Spacer()

                                        if creatingSelection == .newTerminal {
                                            ProgressView()
                                                .controlSize(.small)
                                        }
                                    }
                                }
                                .disabled(isCreating)
                            }
                        }

                        // Project list
                        if !filteredProjects.isEmpty {
                            Section {
                                Text("Discovered from agent history on this Host. Select a folder to start here.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                ForEach(filteredProjects) { project in
                                    Button {
                                        onSelect(.project(project))
                                    } label: {
                                        HStack {
                                            Symbols.folder.image
                                                .foregroundStyle(.blue)
                                                .frame(width: 24)

                                            VStack(alignment: .leading) {
                                                HStack(spacing: 6) {
                                                    Text(project.name)
                                                        .foregroundStyle(.primary)
                                                        .lineLimit(1)

                                                    // Every project row carries an agent badge (issue #691):
                                                    // the presentation short_name, plugin id as fallback. No
                                                    // per-agent gate — Claude Code projects get a badge too.
                                                    Text(presentationShortName(for: project.pluginID))
                                                        .font(.caption2.weight(.semibold))
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(
                                                            Capsule().fill(Color.accentColor.opacity(0.18))
                                                        )
                                                        .foregroundStyle(Color.accentColor)
                                                }
                                                Text(project.path)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                                if let lastUsed = project.lastUsed {
                                                    Text("Last used \(lastUsed, format: .relative(presentation: .named))")
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }

                                            Spacer()

                                            if creatingSelection == .project(project.id) {
                                                ProgressView()
                                                    .controlSize(.small)
                                            }
                                        }
                                    }
                                    .disabled(isCreating)
                                }
                            } header: {
                                Text("Recent Folders")
                            }
                        } else if !searchText.isEmpty {
                            Section {
                                Text("No matching folders")
                                    .foregroundStyle(.secondary)
                            }
                        } else if !roomStore.hasReceivedState(for: host.id) {
                            Section("Recent Folders") {
                                HStack {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Loading recent folders…")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                // Directory browsing owns its path field. Do not retain the
                // project search controller (or its bottom toolbar) in that mode.
                Group {
                    if showsDirectoryForm {
                        pickerContent
                    } else {
                        pickerContent
                            .searchable(text: $searchText, prompt: "Search folders")
                            .onSubmit(of: .search) {
                                if filteredProjects.count == 1 {
                                    onSelect(.project(filteredProjects[0]))
                                }
                            }
                    }
                }
                .navigationTitle("Start in Folder on \(host.displayName)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            dismiss()
                        }
                        .disabled(isCreating)
                    }
                }
            }
            .presentationDetents([.large])
        }
    }

    // MARK: - Preview

    #Preview("Room List") {
        RoomListPreview()
    }

    @MainActor
    private struct RoomListPreview: View {
        @State private var navigationPath = NavigationPath()
        @State private var roomStore = RoomStore()
        @State private var fileWorkspaces = IOSFileBrowserWorkspaceStore()
        @State private var settings = IOSSettings()
        @State private var connectionManager: ViewerConnectionManager?

        private let host = PairedHost(
            id: "preview-host",
            hostName: "Preview Mac",
            username: "preview",
            partnerPublicKey: "",
            partnerPublicKeyId: ""
        )

        var body: some View {
            Group {
                if let connectionManager {
                    NavigationStack(path: $navigationPath) {
                        RoomListView(navigationPath: $navigationPath, onOpenSettings: { }, onOpenDashboard: { })
                            .environment(roomStore)
                            .environment(fileWorkspaces)
                            .environment(connectionManager)
                            .environment(settings)
                            .environment(DashboardStore())
                    }
                } else {
                    ProgressView()
                }
            }
            .task {
                settings.addPairing(host)

                let panes: [String: PaneState] = [
                    "%1": PaneState(
                        paneId: "%1",
                        target: "alpha:0.0",
                        sessionName: "alpha",
                        currentPath: "/Users/preview/AlphaProject",
                        isActive: true,
                        isWindowActive: true,
                        customColor: .blue,
                        agentSession: AgentSession(
                            paneId: "%1",
                            detectedProjectPath: "/Users/preview/AlphaProject"
                        )
                    ),
                    "%2": PaneState(
                        paneId: "%2",
                        target: "bravo:0.0",
                        sessionName: "bravo",
                        currentPath: "/Users/preview/BravoProject",
                        isActive: true,
                        isWindowActive: true,
                        customColor: .red,
                        agentSession: AgentSession(
                            paneId: "%2",
                            detectedProjectPath: "/Users/preview/BravoProject"
                        ),
                        progress: .normal(50)
                    ),
                    "%3": PaneState(
                        paneId: "%3",
                        target: "scratch:0.0",
                        sessionName: "scratch",
                        command: "zsh",
                        currentPath: "/Users/preview",
                        isActive: true,
                        isWindowActive: true
                    ),
                ]
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: host.id,
                    paneStates: panes,
                    homeDirectory: "/Users/preview"
                ))

                connectionManager = try? await ViewerConnectionManager()
            }
        }
    }
#endif
