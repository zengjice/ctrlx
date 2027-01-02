#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import UIKit
    import UserNotifications

    /// Main entry point for the Ctrlx iOS app.
    ///
    /// Manages the app's primary state:
    /// - Shows pairing view if no hosts are paired
    /// - Shows main session view once at least one host is paired
    /// - Handles WebSocket connections for all paired hosts
    public struct ContentView: View {
        @State private var settings = IOSSettings()
        @State private var connectionManager: ViewerConnectionManager?
        @State private var roomStore = RoomStore()
        @State private var workspaceRoomStore = WorkspaceRoomStore(cacheDirectory: WorkspaceRoomStore.defaultCacheDirectory)
        @State private var dashboardStore = DashboardStore()
        @State private var fileWorkspaces = IOSFileBrowserWorkspaceStore()
        @State private var agentModelSwitches = AgentModelSwitches()
        @State private var roomNotesSheetPresenter = RoomNotesSheetPresenter()
        @State private var initializationError: String?
        @State private var foregroundBadgeHosts: Set<String> = []
        @State private var shareInbox = IOSShareInbox.shared

        @Environment(\.scenePhase) private var scenePhase
        @State private var pushService = PushNotificationService.shared

        public init() { }

        @ViewBuilder private var rootContent: some View {
            if let error = initializationError {
                ContentUnavailableView(
                    "Initialization Failed",
                    symbol: .exclamationmarkTriangle,
                    description: error
                )
            } else if let connectionManager {
                if settings.isPaired {
                    MainView()
                        .environment(connectionManager)
                        .environment(\.agentModelSwitches, agentModelSwitches)
                        .safeAreaInset(edge: .top, spacing: 0) {
                            DashboardQuotaRecoveryBanner(store: dashboardStore)
                        }
                } else if let e2ee = connectionManager.pairingService {
                    NavigationStack {
                        PairingView { pairedHost in
                            handlePairingComplete(pairedHost)
                        }
                        .e2eeService(e2ee)
                    }
                } else {
                    // Key pair not available - shouldn't happen
                    ContentUnavailableView(
                        "Encryption Error",
                        symbol: .lockTriangleBadgeExclamationmark,
                        description: "Unable to initialize encryption. Please restart the app."
                    )
                }
            } else {
                ProgressView("Initializing...")
            }
        }

        public var body: some View {
            rootContent
                .environment(settings)
                .environment(roomStore)
                .environment(workspaceRoomStore)
                .environment(dashboardStore)
                .environment(fileWorkspaces)
                .environment(\.roomNotesSheetPresenter, roomNotesSheetPresenter)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
                .sheet(item: $roomNotesSheetPresenter.presentation) { presentation in
                    RoomNotesView(
                        access: presentation.access,
                        title: presentation.title,
                        newNote: presentation.newNote,
                        autoEnterNewWhenEmpty: presentation.autoEnterNewWhenEmpty,
                        terminalSender: presentation.terminalSender,
                        close: { roomNotesSheetPresenter.dismiss() }
                    )
                    .confirmationDialog(
                        "Choose Notes Storage Host for “\(roomNotesSheetPresenter.pendingHostChoice?.roomName ?? "")”",
                        isPresented: Binding(
                            get: { roomNotesSheetPresenter.pendingHostChoice != nil },
                            set: {
                                if !$0, let choice = roomNotesSheetPresenter.pendingHostChoice {
                                    choice.resolve(nil)
                                }
                            }
                        ),
                        titleVisibility: .visible
                    ) {
                        if let choice = roomNotesSheetPresenter.pendingHostChoice {
                            ForEach(choice.options) { option in
                                Button(option.displayName) {
                                    choice.resolve(option)
                                }
                            }
                        }
                        Button("Cancel", role: .cancel) {
                            roomNotesSheetPresenter.pendingHostChoice?.resolve(nil)
                        }
                    } message: {
                        Text("Notes for this Room will be stored permanently on the chosen Mac on first save. You can access them whenever that Mac is online.")
                    }
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .presentationContentInteraction(.scrolls)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .fileBrowserCacheMaintenance()
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    // An iPad scene can stay active while another app shares.
                    while !Task.isCancelled {
                        await shareInbox.refresh()
                        do {
                            try await Task.sleep(for: .seconds(3))
                        } catch {
                            return
                        }
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !settings.isPaired {
                        SharedItemsNotice()
                    }
                }
                .environment(shareInbox)
                .task {
                    #if DEBUG
                        await VoiceCorrectionBenchmarkRunner.shared.runIfRequested(
                            selectedModelID: settings.voiceCorrection.modelID
                        )
                    #endif
                    await fileWorkspaces.prepareRecovery()
                    fileWorkspaces.retainHosts(Set(settings.pairedHosts.map(\.id)))
                    await initializeConnectionManager()
                    setupConnectionManagerHandlers()
                    if settings.isPaired {
                        await requestPushNotificationPermissions()
                    }
                    await autoConnectIfNeeded()
                }
                .task(id: pushService.tokenString) {
                    guard let token = pushService.tokenString, let connectionManager else { return }
                    await connectionManager.sendPushTokenToAll(token)
                }
                .task(id: dashboardMonitorHosts) {
                    guard scenePhase == .active else { return }
                    await dashboardStore.monitor {
                        settings.pairedHosts.map {
                            .remote($0, manager: connectionManager, usage: roomStore.usageOverview(for: $0.id))
                        }
                    }
                }
                .task(id: workspaceRoomSourceRefreshKey) {
                    guard scenePhase == .active, settings.isPaired else { return }
                    await refreshWorkspaceRoomStoreSource()
                }
                .onChange(of: connectionManager?.managedHostIDs ?? []) {
                    fileWorkspaces.retainHosts(Set(settings.pairedHosts.map(\.id)))
                }
                .onChange(of: settings.pairedHosts.map(\.id)) { _, hostIDs in
                    fileWorkspaces.retainHosts(Set(hostIDs))
                }
                .onChange(of: scenePhase) { _, newPhase in
                    handleScenePhaseChange(newPhase)
                }
                .onChange(of: foregroundBadgeCount, initial: true) { _, count in
                    if let count {
                        pushService.applyBadge(count)
                    }
                }
                .alert("Workspace Recovery", isPresented: .init(
                    get: { fileWorkspaces.recoveryError != nil },
                    set: {
                        if !$0 {
                            fileWorkspaces.dismissRecoveryError()
                        }
                    }
                )) {
                    Button("OK") { fileWorkspaces.dismissRecoveryError() }
                } message: {
                    Text(fileWorkspaces.recoveryError ?? "")
                }
        }

        private var foregroundBadgeCount: Int? {
            guard scenePhase == .active else { return nil }
            let pairedHostIDs = Set(settings.pairedHosts.map(\.id))
            return IOSDashboardStatus.badgeCount(
                pairedHostIDs: pairedHostIDs, refreshedHostIDs: foregroundBadgeHosts, store: roomStore
            )
        }

        /// Only foreground/readiness changes restart polling; ordinary session
        /// updates must not restart the timer or repeatedly query the Host.
        private var dashboardMonitorHosts: [String: Bool]? {
            guard scenePhase == .active else { return nil }
            return Dictionary(uniqueKeysWithValues: settings.pairedHosts.map { host in
                let connection = connectionManager?.connection(for: host.id)
                return (host.id, connection?.isHostConnected == true && connection?.relayClient.hostSupportsDashboard == true)
            })
        }

        private var workspaceRoomSourceRefreshKey: String {
            let hostParts = settings.pairedHosts.map { host in
                let conn = connectionManager?.connection(for: host.id)
                let hostID = roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID.uuidString ?? ""
                return "\(host.id):\(conn?.isHostConnected == true ? 1 : 0):\(conn?.relayClient.hostSupportsWorkspaceRooms == true ? 1 : 0):\(hostID)"
            }.joined(separator: ",")
            return "\(scenePhase == .active ? 1 : 0)|\(settings.externalServerURL)|\(settings.primaryRoomHostPairID ?? "")|\(hostParts)"
        }

        private func refreshWorkspaceRoomStoreSource() async {
            await Self.refreshWorkspaceRoomStoreSource(
                settings: settings,
                connectionManager: connectionManager,
                roomStore: roomStore,
                workspaceRoomStore: workspaceRoomStore
            )
        }

        private static func refreshWorkspaceRoomStoreSource(
            settings: IOSSettings,
            connectionManager: ViewerConnectionManager?,
            roomStore: RoomStore,
            workspaceRoomStore: WorkspaceRoomStore
        ) async {
            @Dependency(RelayAccessClient.self) var accessClient
            let probes = settings.pairedHosts.map {
                WorkspaceRoomSourceResolver.CredentialProbe(pairID: $0.id, role: "viewer")
            }
            let candidates = settings.pairedHosts.map { host in
                let connection = connectionManager?.connection(for: host.id)
                return WorkspaceRoomSourceResolver.RemoteHostCandidate(
                    pairID: host.id,
                    hostID: roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID,
                    hostName: host.displayName,
                    isConnected: connection?.isHostConnected == true,
                    supportsWorkspaceRooms: connection?.relayClient.hostSupportsWorkspaceRooms == true
                )
            }
            _ = await workspaceRoomStore.resolveAndConfigure(
                serverURL: settings.externalServerURL,
                credentialProbes: probes,
                preferredPrimaryPairID: settings.primaryRoomHostPairID,
                remoteHosts: candidates,
                localHostID: nil,
                accessClient: accessClient
            )
        }

        private func handleScenePhaseChange(_ phase: ScenePhase) {
            if phase == .background {
                fileWorkspaces.cancelUploads()
            }
            if phase != .active {
                foregroundBadgeHosts.removeAll()
                Task { await fileWorkspaces.flushRecovery() }
            } else {
                Task {
                    await connectionManager?.reconnectAllImmediately()
                    await connectionManager?.requestAllSessionStates()
                }
            }
        }

        // MARK: - Setup

        private func setupConnectionManagerHandlers() {
            guard let connectionManager else { return }

            // Let notification action taps (permission Yes/Always/No, question
            // answers — issue #710) reuse the app's live sockets instead of
            // spinning up their own connection.
            NotificationActionService.shared.connectionManager = connectionManager

            // High-frequency per-session state updates drive the sidebar badges.
            // The `AgentState` carries the open response form (no separate channel).
            connectionManager.onAgentSessionStatus = { [roomStore] status in
                roomStore.handleAgentStatus(status)
            }

            // The complete enabled-plugin presentation set (icons/names/colors).
            connectionManager.onPluginPresentations = { [roomStore] presentations in
                Task { @MainActor in
                    roomStore.handlePluginPresentations(presentations)
                }
            }

            #if DEBUG
                // The action E2E harness captures context without displaying a
                // notification. Production iOS alerts arrive only through APNs.
                connectionManager.onAgentNotification = { notification in
                    guard let action = notification.action else { return }
                    NotificationActionService.shared.noteIncomingAgentNotification(
                        title: notification.title,
                        subtitle: notification.subtitle,
                        pairId: notification.pairId,
                        paneId: notification.sessionId,
                        action: action
                    )
                }
            #endif

            connectionManager.onSessionState = { [weak connectionManager, roomStore, fileWorkspaces, workspaceRoomStore, settings] state in
                guard let client = connectionManager?.connection(for: state.pairId)?.relayClient else { return }
                fileWorkspaces.update(state, client: client)
                roomStore.handleStateUpdate(state)
                let hostName = settings.getPairing(id: state.pairId)?.displayName ?? state.pairId
                workspaceRoomStore.handleRemoteHostSessionState(
                    pairID: state.pairId,
                    hostID: state.workspaceIdentity?.hostID,
                    hostName: hostName,
                    supportsWorkspaceRooms: state.supportsWorkspaceRooms == true,
                    revision: state.workspaceRoomsRevision
                )
                if state.supportsWorkspaceRooms == true, !workspaceRoomStore.pendingRemoteNoteUnpins(forPairID: state.pairId).isEmpty {
                    Task { [weak connectionManager, workspaceRoomStore] in
                        await workspaceRoomStore.drainPendingRemoteNoteUnpins(forPairID: state.pairId) { entry in
                            guard
                                let relayClient = connectionManager?.connection(for: entry.pairID)?.relayClient,
                                relayClient.isHostConnected,
                                relayClient.hostSupportsWorkspaceRooms else {
                                return false
                            }
                            let command = ManageRoomNotes(
                                roomID: entry.roomID,
                                operation: .unpinPromotionSource(sourceKey: entry.sourceKey, pinID: entry.pinID),
                                workspaceSourceKey: entry.sourceKey
                            )
                            guard let response = try? await relayClient.sendCommand(command, paneId: "", timeout: 10).get() else {
                                return false
                            }
                            return response.success
                        }
                    }
                }
                if workspaceRoomStore.needsRemoteScopeProbe(pairID: state.pairId) {
                    Task { [weak connectionManager, roomStore, workspaceRoomStore, settings] in
                        await Self.refreshWorkspaceRoomStoreSource(
                            settings: settings,
                            connectionManager: connectionManager,
                            roomStore: roomStore,
                            workspaceRoomStore: workspaceRoomStore
                        )
                    }
                }
                if UIApplication.shared.applicationState == .active {
                    foregroundBadgeHosts.insert(state.pairId)
                }
            }

            connectionManager.onRoomsChanged = { [workspaceRoomStore] pairID, revision in
                workspaceRoomStore.handleRevisionHint(revision, fromPairID: pairID)
            }

            connectionManager.onPartnerKeyReceived = { [settings] hostId, publicKey, keyId in
                if let host = settings.getPairing(id: hostId) {
                    let updatedHost = PairedHost(
                        id: host.id,
                        hostName: host.hostName,
                        username: host.username,
                        partnerPublicKey: publicKey,
                        partnerPublicKeyId: keyId,
                        pairedAt: host.pairedAt,
                        customName: host.customName
                    )
                    settings.updatePairing(updatedHost)
                }
            }

            connectionManager.onHostDisconnected = { [roomStore, fileWorkspaces, workspaceRoomStore] hostId in
                fileWorkspaces.suspendHost(hostId)
                roomStore.clearRooms(for: hostId)
                workspaceRoomStore.handleRemoteHostDisconnected(pairID: hostId)
            }

            connectionManager.onTransportInterrupted = { [roomStore, fileWorkspaces, workspaceRoomStore] hostId in
                fileWorkspaces.suspendHost(hostId)
                roomStore.clearRooms(for: hostId)
                workspaceRoomStore.handleRemoteHostDisconnected(pairID: hostId)
            }

            connectionManager.onUnpaired = {
                [settings, roomStore, fileWorkspaces, workspaceRoomStore] hostId in
                fileWorkspaces.removeHost(hostId)
                roomStore.clearRooms(for: hostId)
                workspaceRoomStore.handleRemoteHostDisconnected(pairID: hostId)
                workspaceRoomStore.clearPendingRemoteNoteUnpins(forPairID: hostId)
                if settings.primaryRoomHostPairID == hostId {
                    settings.primaryRoomHostPairID = nil
                }
                settings.removePairing(id: hostId)
            }
        }

        private func autoConnectIfNeeded() async {
            guard
                settings.isPaired,
                settings.autoReconnect,
                let connectionManager,
                let serverURL = URL(string: settings.externalServerURL)
            else {
                return
            }

            await connectionManager.connectAll(
                pairedHosts: settings.pairedHosts,
                serverURL: serverURL,
                deviceId: settings.deviceId,
                deviceName: settings.deviceName
            )
        }

        // MARK: - Connection Manager Initialization

        private func initializeConnectionManager() async {
            guard connectionManager == nil else { return }

            do {
                let manager = try await ViewerConnectionManager()
                manager.configureQuickPhraseSync(store: settings.quickPhrases)
                workspaceRoomStore.configureTransports(
                    localHost: nil,
                    remoteHostProvider: { [weak manager] pairID in
                        guard let manager else { return nil }
                        return WorkspaceRoomHostTransport.remote(pairID: pairID, manager: manager)
                    }
                )
                workspaceRoomStore.configureSourceResolver { [weak manager, weak workspaceRoomStore, weak settings, weak roomStore] in
                    guard let workspaceRoomStore, let settings, let roomStore else { return }
                    await Self.refreshWorkspaceRoomStoreSource(
                        settings: settings,
                        connectionManager: manager,
                        roomStore: roomStore,
                        workspaceRoomStore: workspaceRoomStore
                    )
                }
                connectionManager = manager
                if let token = pushService.tokenString {
                    await manager.sendPushTokenToAll(token)
                }
            } catch {
                initializationError = "Failed to initialize encryption: \(error.localizedDescription)"
            }
        }

        // MARK: - Pairing

        private func handlePairingComplete(_ pairedHost: PairedHost) {
            // Add the new pairing to settings
            settings.addPairing(pairedHost)

            // Connect to the new host
            Task {
                guard let connectionManager, let serverURL = URL(string: settings.externalServerURL) else { return }

                await connectionManager.connect(
                    to: pairedHost,
                    serverURL: serverURL,
                    deviceId: settings.deviceId,
                    deviceName: settings.deviceName
                )

                // Request push notification permissions after successful pairing
                await requestPushNotificationPermissions()
            }
        }

        /// Request push notification permissions and register token with server
        private func requestPushNotificationPermissions() async {
            do {
                try await pushService.requestAuthorization()
            } catch {
                // Permission denied or error - not critical, app still works without push
                print("Push notification authorization failed: \(error)")
            }
        }
    }

    // MARK: - Main View

    /// The main interface after pairing.
    ///
    /// Shows a session list with a Settings button in the toolbar that
    /// presents the SettingsView as a sheet.
    struct MainView: View {
        @Environment(IOSSettings.self) private var settings
        @Environment(ViewerConnectionManager.self) private var connectionManager
        @Environment(RoomStore.self) private var roomStore
        @Environment(WorkspaceRoomStore.self) private var workspaceRoomStore: WorkspaceRoomStore?
        @Environment(\.agentModelSwitches) private var agentModelSwitches

        @State private var roomsNavigationPath = NavigationPath()
        @State private var selectedTab: IOSRootTab = .rooms
        @State private var notificationNavigationIssue: String?
        @State private var showingSettings = false
        @State private var showingDashboard = false
        @State private var dashboardDestination: RoomNavigation?
        @State private var showingAttention = false
        @State private var completedAttentionClear = CompletedAttentionClearController()
        @State private var pendingWorkflowHostRoute: String?
        @State private var workflowNavigation: AgentWorkflowNavigation
        @State private var agentSheetWorkflowNavigation: AgentWorkflowNavigation
        private enum DeferredAgentSheetExternalAction: Equatable {
            case workflow(AgentWorkflowNavigation.PendingNavigationRequest)
            case dashboard
            case deepLink(PushNotificationService.DeepLinkInfo)
        }

        @State private var queuedAgentSheetExternalAction: DeferredAgentSheetExternalAction?
        @State private var pendingAgentSheetExternalAction: DeferredAgentSheetExternalAction?
        @State private var workflowDestination: RoomNavigation?
        @State private var pendingWorkflowTabRoute: String?
        @State private var orbieChat: OrbieChatNavigation?
        @State private var pendingOrbieChat: OrbieChatNavigation?
        private enum PendingOrbieWorkflowLaunch {
            case preferredHost
            case destination([AgentWorkflowNavigation.Destination])
        }

        @State private var notificationSheetIsDismissing = false
        @State private var orbieSessionDestination: RoomNavigation?
        @State private var pendingOrbieWorkflowLaunch: PendingOrbieWorkflowLaunch?
        @State private var roomNavigationEpoch = IOSRoomNavigationEpoch()

        @State private var pushService = PushNotificationService.shared

        init() {
            let sharedUnconfirmedStarts = AgentWorkflowUnconfirmedStartStore()
            self._workflowNavigation = State(initialValue: AgentWorkflowNavigation(
                unconfirmedStartStore: sharedUnconfirmedStarts
            ))
            self._agentSheetWorkflowNavigation = State(initialValue: AgentWorkflowNavigation(
                handoffsExternalNotificationsToParent: true,
                unconfirmedStartStore: sharedUnconfirmedStarts
            ))
        }

        private var workflowSummary: WorkflowEntrySummary {
            let statuses = settings.pairedHosts.flatMap { host in
                roomStore.rooms(for: host.id).flatMap(\.windows).flatMap(\.panes).compactMap(\.workflow)
            }
            return WorkflowEntrySummary(statuses: statuses)
        }

        private var hasPendingExternalNavigation: Bool {
            pushService.pendingDeepLink != nil
                || pushService.pendingWorkflow != nil
                || pushService.pendingSchedule != nil
                || pushService.pendingDashboard
        }

        var body: some View {
            IOSRootTabShell(
                selectedTab: $selectedTab,
                roomsNavigationPath: $roomsNavigationPath,
                workflowNavigation: workflowNavigation,
                workflowBadgeCount: workflowSummary.badgeCount,
                hasPendingExternalNavigation: hasPendingExternalNavigation,
                onOpenSettings: {
                    pushService.pendingWorkflow = nil
                    pushService.pendingSchedule = nil
                    _ = pushService.consumePendingDeepLink()
                    showingSettings = true
                },
                onOpenDashboard: {
                    pushService.pendingWorkflow = nil
                    pushService.pendingSchedule = nil
                    _ = pushService.consumePendingDeepLink()
                    showingDashboard = true
                },
                onOpenAttention: openAttention,
                onOpenWorkflows: {
                    pushService.pendingWorkflow = nil
                    pushService.pendingSchedule = nil
                    _ = pushService.consumePendingDeepLink()
                    openWorkflowsDirectly()
                },
                onOpenWorkflowSession: { openWorkspaceDestination($0) },
                onOpenOrbie: { host in
                    pushService.pendingWorkflow = nil
                    pushService.pendingSchedule = nil
                    _ = pushService.consumePendingDeepLink()
                    orbieChat = .init(pairID: host.id)
                }
            )
            .onChange(of: selectedTab) { _, newTab in
                roomNavigationEpoch.advance()
                if newTab == .workflows {
                    IOSWorkflowTabRouting.syncHostForDirectTabEntry(
                        navigation: workflowNavigation,
                        hosts: pairedWorkflowHosts
                    )
                }
            }
            .sheet(item: $orbieChat, onDismiss: {
                if let destination = orbieSessionDestination {
                    orbieSessionDestination = nil
                    openWorkspaceDestination(destination)
                } else if let launch = pendingOrbieWorkflowLaunch {
                    pendingOrbieWorkflowLaunch = nil
                    switch launch {
                    case .preferredHost:
                        openWorkflowsDirectly()
                    case let .destination(path):
                        workflowNavigation.open(path: path, source: .userSelection)
                        selectedTab = .workflows
                    }
                }
                if pushService.pendingDashboard {
                    openDashboardNotification()
                }
                openWorkflowNotification()
                openScheduleNotification()
                completeNotificationSheetDismissal()
            }) { destination in
                orbieChatSheet(for: destination)
            }
            .alert("Cannot Open Tab", isPresented: .init(get: { notificationNavigationIssue != nil }, set: {
                if !$0 {
                    notificationNavigationIssue = nil
                }
            })) {
                Button("OK", role: .cancel) { notificationNavigationIssue = nil }
            } message: {
                Text(notificationNavigationIssue ?? "")
            }
            .safeAreaInset(edge: .top) {
                if pushService.pendingDeepLink?.agentID != nil {
                    HStack {
                        ProgressView()
                        Text("Opening tab…")
                        Spacer()
                        Button("Cancel") { _ = pushService.consumePendingDeepLink() }
                    }
                    .padding()
                    .background(.regularMaterial)
                }
            }
            .sheet(isPresented: $showingSettings, onDismiss: {
                if pushService.pendingDashboard {
                    openDashboardNotification()
                }
                openWorkflowNotification()
                openScheduleNotification()
                completeNotificationSheetDismissal()
            }) {
                NavigationStack {
                    SettingsView(onDone: { showingSettings = false })
                }
                // Sheets present in a separate window context, so the
                // root view's `.preferredColorScheme` doesn't always
                // re-propagate after the sheet is on screen. Re-apply
                // here so toggling the picker updates the sheet's chrome.
                .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .sheet(isPresented: $showingDashboard, onDismiss: {
                if let destination = dashboardDestination {
                    dashboardDestination = nil
                    roomsNavigationPath = NavigationPath()
                    roomsNavigationPath.append(destination)
                    selectedTab = .rooms
                }
                openWorkflowNotification()
                openScheduleNotification()
                completeNotificationSheetDismissal()
            }) {
                IOSDashboardView { host, session in
                    dashboardDestination = RoomNavigation(sessionName: session, hostId: host)
                }
                .presentationDetents([.large])
                .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .sheet(isPresented: $showingAttention, onDismiss: {
                if pushService.pendingDashboard {
                    openDashboardNotification()
                }
                openWorkflowNotification()
                openScheduleNotification()
                openPendingWorkflowHost()
                completeNotificationSheetDismissal()
            }) {
                IOSPendingAttentionView(
                    open: openAttentionItem,
                    isClearingCompleted: completedAttentionClear.isClearing,
                    clearCompletedError: completedAttentionClear.errorMessage,
                    onMarkCompletedRead: markCompletedAttentionRead,
                    onDismissClearError: completedAttentionClear.dismissError
                )
                .presentationDetents([.medium, .large])
                .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .sheet(isPresented: $agentSheetWorkflowNavigation.isPresented, onDismiss: {
                agentSheetWorkflowNavigation.transferUnconfirmedStartDrafts(to: workflowNavigation)
                queuedAgentSheetExternalAction = nil
                if let action = pendingAgentSheetExternalAction {
                    pendingAgentSheetExternalAction = nil
                    switch action {
                    case let .workflow(handoff):
                        selectedTab = IOSWorkflowTabRouting.completeAgentSheetExternalHandoff(
                            handoff,
                            agentSheetNavigation: agentSheetWorkflowNavigation,
                            mainNavigation: workflowNavigation
                        )
                    case .dashboard:
                        showingDashboard = true
                    case let .deepLink(deepLink):
                        pushService.pendingDeepLink = deepLink
                    }
                } else if let destination = workflowDestination {
                    workflowDestination = nil
                    openWorkspaceDestination(destination)
                } else if let route = pendingWorkflowTabRoute {
                    pendingWorkflowTabRoute = nil
                    selectedTab = IOSWorkflowTabRouting.completeAgentSheetAllWorkflows(
                        route: route,
                        mainNavigation: workflowNavigation
                    )
                }
                if pushService.pendingDashboard {
                    openDashboardNotification()
                }
                openWorkflowNotification()
                openScheduleNotification()
                completeNotificationSheetDismissal()
            }) {
                IOSWorkflowsView(
                    openSession: { workflowDestination = $0 },
                    navigation: agentSheetWorkflowNavigation,
                    isEmbeddedTab: false,
                    openAllWorkflows: { route in
                        pendingWorkflowTabRoute = route
                        agentSheetWorkflowNavigation.isPresented = false
                    }
                )
                .presentationDetents([.large])
                .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .onChange(of: agentSheetWorkflowNavigation.readyExternalNotificationHandoff) { _, _ in
                guard let handoff = agentSheetWorkflowNavigation.consumeReadyExternalNotificationHandoff() else { return }
                agentSheetWorkflowNavigation.transferUnconfirmedStartDrafts(to: workflowNavigation)
                switch IOSWorkflowTabRouting.resolveAgentSheetExternalHandoff(
                    handoff,
                    queuedExternalAction: &queuedAgentSheetExternalAction
                ) {
                case let .externalAction(queued):
                    pendingAgentSheetExternalAction = queued
                    agentSheetWorkflowNavigation.isPresented = false
                case let .workflow(workflowHandoff):
                    pendingAgentSheetExternalAction = .workflow(workflowHandoff)
                    agentSheetWorkflowNavigation.isPresented = false
                case .ignoreUnmatchedExternalTag:
                    break
                }
            }
            .onChange(of: agentSheetWorkflowNavigation.queuedExternalNavigation == nil) { _, isCleared in
                if isCleared, agentSheetWorkflowNavigation.readyExternalNotificationHandoff == nil {
                    queuedAgentSheetExternalAction = nil
                }
            }
            .task(id: pushService.pendingWorkflow) { openWorkflowNotification() }
            .task(id: pushService.pendingSchedule) { openScheduleNotification() }
            .onChange(of: pushService.pendingDashboard) { _, pending in
                if pending {
                    openDashboardNotification()
                }
            }
            .task {
                if pushService.pendingDashboard {
                    openDashboardNotification()
                }
                await connectIfNeeded()
            }
            .onChange(of: roomsNavigationPath) {
                roomNavigationEpoch.advance()
                _ = pushService.consumePendingDeepLink()
            }
            .task(id: pushService.pendingDeepLink) {
                guard let deepLink = pushService.pendingDeepLink else { return }
                await handleDeepLink(deepLink)
                if !Task.isCancelled, pushService.pendingDeepLink == deepLink {
                    _ = pushService.consumePendingDeepLink()
                }
            }
            .environment(\.agentWorkflowNavigation, workflowNavigation)
            .environment(\.iosRoomNavigationEpoch, roomNavigationEpoch)
            .environment(\.openWorkflowsWindow) {
                selectedTab = .workflows
            }
            .environment(\.openAgentWorkflowsSheet) { route, pane in
                IOSWorkflowTabRouting.openAgentSheet(
                    sheetNavigation: agentSheetWorkflowNavigation,
                    pane: pane,
                    route: route
                )
            }
        }

        @ViewBuilder
        private func orbieChatSheet(for destination: OrbieChatNavigation) -> some View {
            if let host = settings.pairedHosts.first(where: { $0.id == destination.pairID }) {
                IOSOrbieChatView(
                    host: host,
                    initialConversation: destination.conversationID,
                    expectedHostID: destination.hostID,
                    openSession: { orbieSessionDestination = $0 },
                    openWorkflows: { path in
                        pendingOrbieWorkflowLaunch = path.map { .destination($0) } ?? .preferredHost
                    }
                )
                .id(destination.id)
                .environment(\.agentModelSwitches, agentModelSwitches)
                .environment(\.agentChatQuickPhrases, settings.quickPhrases)
                .environment(\.agentChatVoiceCorrection, settings.voiceCorrection)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
        }

        private var pairedWorkflowHosts: [(route: String, isConnected: Bool)] {
            settings.pairedHosts.map { host in
                (route: host.id, isConnected: connectionManager.connection(for: host.id)?.isHostConnected == true)
            }
        }

        private func openWorkflowsDirectly() {
            selectedTab = IOSWorkflowTabRouting.openWorkflowsDirectly(
                navigation: workflowNavigation,
                hosts: pairedWorkflowHosts
            )
        }

        private func openWorkflowNotification() {
            guard let pending = pushService.pendingWorkflow else { return }
            pushService.pendingSchedule = nil
            let pairedHostIDs = Set(settings.pairedHosts.map(\.id))
            guard pairedHostIDs.contains(pending.pairID) else {
                pushService.pendingWorkflow = nil
                notificationNavigationIssue = "This notification's Host is no longer paired."
                return
            }
            pendingWorkflowHostRoute = nil
            pendingOrbieChat = nil
            orbieSessionDestination = nil
            pendingOrbieWorkflowLaunch = nil
            _ = pushService.consumePendingDeepLink()
            workflowDestination = nil
            pendingWorkflowTabRoute = nil
            dashboardDestination = nil
            if orbieChat != nil {
                notificationSheetIsDismissing = true
                orbieChat = nil
                return
            }
            if showingSettings {
                notificationSheetIsDismissing = true
                showingSettings = false
                return
            }
            if showingDashboard {
                notificationSheetIsDismissing = true
                showingDashboard = false
                return
            }
            if showingAttention {
                notificationSheetIsDismissing = true
                showingAttention = false
                return
            }
            let outcome = IOSWorkflowTabRouting.routeWorkflowNotification(
                target: pending.target,
                pairID: pending.pairID,
                pairedHostIDs: pairedHostIDs,
                mainNavigation: workflowNavigation,
                agentSheetNavigation: agentSheetWorkflowNavigation
            )
            if outcome.replacesQueuedExternalAction {
                queuedAgentSheetExternalAction = nil
            }
            if outcome.consumePending {
                pushService.pendingWorkflow = nil
            }
            if outcome.dismissAgentSheet {
                notificationSheetIsDismissing = true
                agentSheetWorkflowNavigation.isPresented = false
                return
            }
            if let issue = outcome.issue {
                notificationNavigationIssue = issue
                return
            }
            if let tab = outcome.tab {
                selectedTab = tab
            }
        }

        private func openScheduleNotification() {
            guard let pending = pushService.pendingSchedule else { return }
            pushService.pendingWorkflow = nil
            let pairedHostIDs = Set(settings.pairedHosts.map(\.id))
            guard pairedHostIDs.contains(pending.pairID) else {
                pushService.pendingSchedule = nil
                notificationNavigationIssue = "This notification's Host is no longer paired."
                return
            }
            pendingWorkflowHostRoute = nil
            pendingOrbieChat = nil
            orbieSessionDestination = nil
            pendingOrbieWorkflowLaunch = nil
            _ = pushService.consumePendingDeepLink()
            workflowDestination = nil
            pendingWorkflowTabRoute = nil
            dashboardDestination = nil
            if orbieChat != nil {
                notificationSheetIsDismissing = true
                orbieChat = nil
                return
            }
            if showingSettings {
                notificationSheetIsDismissing = true
                showingSettings = false
                return
            }
            if showingDashboard {
                notificationSheetIsDismissing = true
                showingDashboard = false
                return
            }
            if showingAttention {
                notificationSheetIsDismissing = true
                showingAttention = false
                return
            }
            let outcome = IOSWorkflowTabRouting.routeScheduleNotification(
                target: pending.target,
                pairID: pending.pairID,
                pairedHostIDs: pairedHostIDs,
                mainNavigation: workflowNavigation,
                agentSheetNavigation: agentSheetWorkflowNavigation
            )
            if outcome.replacesQueuedExternalAction {
                queuedAgentSheetExternalAction = nil
            }
            if outcome.consumePending {
                pushService.pendingSchedule = nil
            }
            if outcome.dismissAgentSheet {
                notificationSheetIsDismissing = true
                agentSheetWorkflowNavigation.isPresented = false
                return
            }
            if let issue = outcome.issue {
                notificationNavigationIssue = issue
                return
            }
            if let tab = outcome.tab {
                selectedTab = tab
            }
        }

        private func openDashboardNotification() {
            pushService.pendingSchedule = nil
            pendingWorkflowHostRoute = nil
            pendingOrbieChat = nil
            orbieSessionDestination = nil
            pendingOrbieWorkflowLaunch = nil
            _ = pushService.consumePendingDeepLink()
            if orbieChat != nil {
                notificationSheetIsDismissing = true
                orbieChat = nil
                return
            }
            if showingAttention {
                notificationSheetIsDismissing = true
                showingAttention = false
                return
            }
            switch IOSWorkflowTabRouting.routeNonWorkflowInterruption(
                tag: "dashboard",
                agentSheetNavigation: agentSheetWorkflowNavigation
            ) {
            case .queuedInBlockingAgentSheet:
                pushService.pendingDashboard = false
                queuedAgentSheetExternalAction = .dashboard
                return
            case .dismissCleanAgentSheet:
                notificationSheetIsDismissing = true
                agentSheetWorkflowNavigation.isPresented = false
                return
            case .proceedImmediately:
                break
            }
            if showingSettings {
                notificationSheetIsDismissing = true
                showingSettings = false
                return
            }
            pushService.pendingDashboard = false
            showingDashboard = true
        }

        private func openAttention() {
            pushService.pendingWorkflow = nil
            pushService.pendingSchedule = nil
            pendingWorkflowHostRoute = nil
            _ = pushService.consumePendingDeepLink()
            let items = IOSPendingAttention.items(
                hosts: settings.pairedHosts,
                paneStates: roomStore.paneStates,
                catalogs: roomStore.workspaceCatalogsByHost,
                completedWorkflows: roomStore.unreadCompletedWorkflowsByHost,
                completedWorkflowCounts: roomStore.unreadCompletedWorkflowCountByHost
            )
            let connectedHostIDs = Set(connectionManager.activeConnections.filter(\.isHostConnected).map(\.id))
            if let item = IOSPendingAttention.directTarget(in: items, connectedHostIDs: connectedHostIDs) {
                openAttentionItem(item)
            } else {
                showingAttention = true
            }
        }

        private func markCompletedAttentionRead() {
            let pairedHosts = settings.pairedHosts
            let manager = connectionManager
            let store = roomStore
            let plan = CompletedAttentionClearPlan.remote(
                hosts: pairedHosts,
                paneStates: store.paneStates,
                catalogs: store.workspaceCatalogsByHost,
                completedWorkflows: store.unreadCompletedWorkflowsByHost,
                completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost,
                completedWorkflowWatermarks: store.unreadCompletedWorkflowWatermarkByHost
            )
            completedAttentionClear.clear(plan: plan) { target in
                guard let host = pairedHosts.first(where: { $0.id == target.pairID }) else {
                    return []
                }
                let client = CompletedAttentionRemoteHostClient.live(
                    host: host,
                    manager: manager,
                    roomStore: store
                )
                return await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
            }
        }

        private func openAttentionItem(_ item: IOSPendingAttention) {
            if let target = item.workflow {
                pushService.pendingWorkflow = .init(target: target, pairID: item.id.pairId)
                return
            }
            if item.opensWorkflowHost {
                pendingWorkflowHostRoute = item.id.pairId
                if showingAttention {
                    showingAttention = false
                } else {
                    openPendingWorkflowHost()
                }
                return
            }
            guard let agentID = item.agentID else { return }
            pushService.pendingDeepLink = .init(paneId: item.id.paneId, agentID: agentID, hostId: item.id.pairId)
        }

        private func openPendingWorkflowHost() {
            guard let route = pendingWorkflowHostRoute else { return }
            pendingWorkflowHostRoute = nil
            let result = IOSWorkflowTabRouting.openWorkflowHost(
                route: route,
                pairedHostIDs: Set(settings.pairedHosts.map(\.id)),
                navigation: workflowNavigation
            )
            if let issue = result.issue {
                notificationNavigationIssue = issue
                return
            }
            if let tab = result.tab {
                selectedTab = tab
            }
        }

        /// Open the exact Host pane once its session metadata is available.
        private func handleDeepLink(_ deepLink: PushNotificationService.DeepLinkInfo) async {
            if
                IOSWorkflowTabRouting.routeNonWorkflowInterruption(
                    tag: "deep-link",
                    agentSheetNavigation: agentSheetWorkflowNavigation
                ) == .queuedInBlockingAgentSheet {
                let deferred = pushService.consumePendingDeepLink() ?? deepLink
                queuedAgentSheetExternalAction = .deepLink(deferred)
                return
            }
            pendingOrbieChat = nil
            pendingWorkflowHostRoute = nil
            notificationSheetIsDismissing = notificationSheetIsDismissing || hasPresentedNotificationSheet
            orbieSessionDestination = nil
            pendingOrbieWorkflowLaunch = nil
            orbieChat = nil
            dashboardDestination = nil
            workflowDestination = nil
            pendingWorkflowTabRoute = nil
            showingSettings = false
            showingDashboard = false
            showingAttention = false
            agentSheetWorkflowNavigation.isPresented = false
            notificationNavigationIssue = nil

            let result: Result<NotificationNavigation.ResolvedTarget, NotificationNavigation.Issue>
            do {
                result = try await NotificationNavigation.resolveTarget(
                    agentID: deepLink.agentID,
                    hostID: deepLink.hostId,
                    orbiter: deepLink.orbiter,
                    snapshot: {
                        .init(
                            isConnected: connectionManager.connection(for: deepLink.hostId)?.isHostConnected == true,
                            id: roomStore.sessionSnapshotIDsByHost[deepLink.hostId],
                            catalog: roomStore.workspaceCatalogsByHost[deepLink.hostId]
                        )
                    },
                    requestSnapshot: {
                        await connectionManager.connection(for: deepLink.hostId)?.requestSessionState() ?? false
                    },
                    roomOwnership: {
                        guard let store = workspaceRoomStore else {
                            return .init(rooms: [], allowsWorkspaceRoom: false, isAuthoritative: true, isRefreshing: false)
                        }
                        return .init(
                            rooms: store.rooms,
                            allowsWorkspaceRoom: store.allowsRemoteHost(pairID: deepLink.hostId),
                            isAuthoritative: !store.needsAuthoritativeRoomOwnershipCheck(forPairID: deepLink.hostId),
                            isRefreshing: store.isOwnershipRefreshInFlight
                        )
                    },
                    refreshRoomOwnership: {
                        _ = await workspaceRoomStore?.refresh()
                    }
                )
            } catch is CancellationError {
                return
            } catch {
                Logger(label: "com.jicezeng.ctrlx.notificationnavigation").error("Notification navigation interrupted: \(error)")
                return
            }
            guard !Task.isCancelled, pushService.pendingDeepLink == deepLink else { return }
            _ = pushService.consumePendingDeepLink()
            switch result {
            case let .success(.orbieChat(hostID, conversationID, hostUUID)):
                roomsNavigationPath = NavigationPath()
                let chat = OrbieChatNavigation(pairID: hostID, conversationID: conversationID, hostID: hostUUID)
                if notificationSheetIsDismissing {
                    pendingOrbieChat = chat
                } else {
                    orbieChat = chat
                }
            case let .success(.workspaceRoom(roomDestination)):
                roomsNavigationPath = NavigationPath([roomDestination])
                selectedTab = .rooms
            case let .success(.folder(folderDestination)):
                roomsNavigationPath = NavigationPath([folderDestination])
                selectedTab = .rooms
            case let .failure(issue):
                Logger(label: "com.jicezeng.ctrlx.notificationnavigation").warning("Notification navigation failed", metadata: [
                    "reason": "\(issue.rawValue)", "pairId": "\(deepLink.hostId)",
                    "hasAgentID": "\(deepLink.agentID != nil)",
                    "hasCatalog": "\(roomStore.workspaceCatalogsByHost[deepLink.hostId] != nil)",
                    "agentHostID": "\(deepLink.agentID?.hostID.uuidString ?? "none")",
                    "agentPaneID": "\(deepLink.agentID?.paneID.uuidString ?? "none")",
                    "catalogHostID": "\(roomStore.workspaceCatalogsByHost[deepLink.hostId]?.scope.hostID.uuidString ?? "none")",
                ])
                roomsNavigationPath = NavigationPath()
                notificationNavigationIssue = issue.message
            }
        }

        private func openWorkspaceDestination(_ destination: RoomNavigation, targetAgentID: AgentID? = nil) {
            switch IOSWorkspaceNavigationDestination.resolve(
                destination,
                targetAgentID: targetAgentID,
                catalog: roomStore.workspaceCatalogsByHost[destination.hostId],
                rooms: workspaceRoomStore?.rooms ?? [],
                allowsWorkspaceRoom: workspaceRoomStore?.allowsRemoteHost(pairID: destination.hostId) != false
            ) {
            case let .workspaceRoom(roomDestination):
                roomsNavigationPath = NavigationPath([roomDestination])
                selectedTab = .rooms
            case let .folder(folderDestination):
                roomsNavigationPath = NavigationPath([folderDestination])
                selectedTab = .rooms
            case let .unavailable(message):
                notificationNavigationIssue = message
            }
        }

        private var hasPresentedNotificationSheet: Bool {
            orbieChat != nil || showingSettings || showingDashboard || showingAttention || agentSheetWorkflowNavigation.isPresented
        }

        private func completeNotificationSheetDismissal() {
            notificationSheetIsDismissing = false
            if let pendingOrbieChat {
                self.pendingOrbieChat = nil
                orbieChat = pendingOrbieChat
            }
        }

        private func connectIfNeeded() async {
            // Connect all paired hosts if not already connected
            guard
                !connectionManager.isConnecting,
                let serverURL = URL(string: settings.externalServerURL)
            else { return }

            await connectionManager.connectAll(
                pairedHosts: settings.pairedHosts,
                serverURL: serverURL,
                deviceId: settings.deviceId,
                deviceName: settings.deviceName
            )
        }
    }

    #Preview {
        ContentView()
    }
#endif
