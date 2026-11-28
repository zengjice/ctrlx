#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    /// View displaying a list of active Claude sessions and terminals from all paired hosts.
    struct SessionListView: View {
        @Binding var navigationPath: NavigationPath
        let onOpenSettings: () -> Void
        let onOpenDashboard: () -> Void
        var onOpenAttention: () -> Void = { }
        var onOpenWorkflows: () -> Void = { }

        @Environment(SessionStore.self) private var sessionStore
        @Environment(IOSFileBrowserWorkspaceStore.self) private var fileWorkspaces
        @Environment(ViewerConnectionManager.self) private var connectionManager
        @Environment(IOSSettings.self) private var settings
        @Environment(DashboardStore.self) private var dashboardStore

        @State private var creatingSelection: ProjectPickerSelection?
        @State private var sessionCreation = NewSessionCreation()
        @State private var initialSessionFit: NewSessionSizing.InitialFit?
        @State private var createdSessionDestination: SessionNavigation?
        @State private var creationError: String?
        @State private var sessionActionError: String?
        @State private var selectedHostForNewSession: PairedHost?
        @State private var selectedOrbieHost: PairedHost?
        @State private var orbieSessionDestination: SessionNavigation?
        @State private var opensWorkflowsAfterOrbie = false
        @State private var closeConfirmation: TerminalCloseConfirmation<SessionNavigation>?
        @State private var closeError: String?
        @State private var isClosingSession = false
        @State private var attemptedNavigationRecovery = false

        var body: some View {
            let status = dashboardStatus
            Group {
                if sessionStore.hasSessions || !settings.pairedHosts.isEmpty {
                    sessionsList
                } else {
                    emptyStateView
                }
            }
            .navigationTitle("Sessions")
            .safeAreaInset(edge: .top, spacing: 0) { SharedItemsNotice() }
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: SessionNavigation.self) { destination in
                SessionWorkspaceDestination(
                    destination: destination, initialSessionFit: $initialSessionFit,
                    automaticallyFitOnEntry: destination != createdSessionDestination
                )
                .id(destination)
            }
            .onChange(of: fileWorkspaces.catalogs, initial: true) {
                guard
                    !attemptedNavigationRecovery, navigationPath.isEmpty,
                    let saved = fileWorkspaces.recovery.selectedSession,
                    let route = fileWorkspaces.catalogs[saved.pairID]?.resolve(saved) else { return }
                attemptedNavigationRecovery = true
                navigationPath.append(SessionNavigation(sessionName: route.sessionName, hostId: saved.pairID, reference: saved, restoresSelection: true))
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        sessionCreation.cancel()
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
                    EditButton()
                        .accessibilityIdentifier("remote-session-order-edit-button")
                }
            }
            .onChange(of: navigationPath.count) {
                attemptedNavigationRecovery = true
                sessionCreation.cancel()
                if navigationPath.isEmpty {
                    fileWorkspaces.selectSession(nil)
                    initialSessionFit = nil
                    createdSessionDestination = nil
                }
            }
            .onChange(of: createdSessionName) {
                navigateToCreatedSessionIfReady()
            }
            .onChange(of: creationInputState) {
                navigateToCreatedSessionIfReady()
            }
            .onChange(of: creationHostIsConnected) {
                if !creationHostIsConnected {
                    sessionCreation.cancel()
                }
            }
            .onDisappear {
                sessionCreation.cancel()
            }
            .alert("Session Creation Failed", isPresented: .init(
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
            .alert("Session Update Failed", isPresented: .init(
                get: { sessionActionError != nil },
                set: {
                    if !$0 {
                        sessionActionError = nil
                    }
                }
            )) {
                Button("OK") { sessionActionError = nil }
            } message: {
                if let sessionActionError {
                    Text(sessionActionError)
                }
            }
            .alert("Close Session?", isPresented: .init(
                get: { closeConfirmation != nil },
                set: {
                    if !$0 {
                        closeConfirmation = nil
                    }
                }
            )) {
                if let confirmation = closeConfirmation {
                    Button("Close Anyway", role: .destructive) {
                        confirmCloseSession(confirmation.target, inputBinding: confirmation.inputBinding, resourceSessionID: confirmation.resourceSessionID)
                    }
                }
                Button("Cancel", role: .cancel) { closeConfirmation = nil }
            } message: {
                if let confirmation = closeConfirmation {
                    Text("Session: \(confirmation.target.sessionName)\n\n\(confirmation.message)")
                }
            }
            .alert("Session Close Failed", isPresented: .init(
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
            .sheet(item: $selectedHostForNewSession, onDismiss: {
                // Our success dismissal retains the pane while its snapshot is
                // in flight. A user dismissal before the reply cancels routing.
                if sessionCreation.paneID == nil {
                    sessionCreation.cancel()
                }
            }) { host in
                ProjectPickerSheet(
                    host: host,
                    creatingSelection: creatingSelection,
                    creationError: creationError
                ) { request in
                    Task {
                        await createNewSession(on: host, request: request)
                    }
                }
            }
            .sheet(item: $selectedOrbieHost, onDismiss: {
                if let destination = orbieSessionDestination {
                    orbieSessionDestination = nil
                    navigationPath.append(destination)
                } else if opensWorkflowsAfterOrbie {
                    opensWorkflowsAfterOrbie = false
                    onOpenWorkflows()
                }
            }) { host in
                IOSOrbieChatView(host: host, openSession: { orbieSessionDestination = $0 }, openWorkflows: { opensWorkflowsAfterOrbie = true })
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
        }

        // MARK: - Sessions List (Grouped by Host)

        private var sessionsList: some View {
            List {
                Section {
                    Button(action: onOpenWorkflows) { Label("Workflows", symbol: .flowchart) }
                        .accessibilityIdentifier("workflows-open")
                }
                ForEach(settings.pairedHosts) { host in
                    HostSessionsSection(
                        host: host,
                        connection: connectionManager.connection(for: host.id),
                        sessions: sessionStore.sessions(for: host.id),
                        showUsername: settings.hasDuplicateHostName(for: host),
                        onNewSession: {
                            sessionCreation.cancel()
                            selectedHostForNewSession = host
                        },
                        onOpenOrbie: { selectedOrbieHost = host },
                        isClosingSession: isClosingSession,
                        onClose: { sessionName in
                            requestCloseSession(SessionNavigation(sessionName: sessionName, hostId: host.id))
                        },
                        onRename: { [inputState = connectionManager.connection(for: host.id)?.relayClient.workspaceInputState] sessionName, newName in
                            let binding = inputState?.sessionBinding(name: sessionName) ?? .unavailable
                            Task {
                                let result = await connectionManager.sendCommand(
                                    RenameTmuxSession(sessionName: sessionName, newName: newName),
                                    paneId: "",
                                    hostId: host.id,
                                    inputBinding: binding
                                )
                                switch result {
                                case .success:
                                    settings.replaceRemoteSessionName(sessionName, with: newName, for: host.id)
                                case let .failure(error):
                                    sessionActionError = error.localizedDescription
                                }
                            }
                        },
                        onSetDescription: { [inputState = connectionManager.connection(for: host.id)?.relayClient.workspaceInputState] sessionName, description in
                            let binding = inputState?.sessionBinding(name: sessionName) ?? .unavailable
                            Task {
                                let command = SetSessionDescription(sessionName: sessionName, description: description)
                                if case let .failure(error) = await connectionManager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                                    sessionActionError = error.localizedDescription
                                }
                            }
                        },
                        onSetColor: { [inputState = connectionManager.connection(for: host.id)?.relayClient.workspaceInputState] sessionName, color in
                            let binding = inputState?.sessionBinding(name: sessionName) ?? .unavailable
                            Task {
                                let command = SetSessionColor(sessionName: sessionName, color: color)
                                if case let .failure(error) = await connectionManager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                                    sessionActionError = error.localizedDescription
                                }
                            }
                        },
                        onSetEmoji: { [inputState = connectionManager.connection(for: host.id)?.relayClient.workspaceInputState] sessionName, emoji in
                            let binding = inputState?.sessionBinding(name: sessionName) ?? .unavailable
                            Task {
                                let command = SetSessionEmoji(sessionName: sessionName, emoji: emoji)
                                if case let .failure(error) = await connectionManager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                                    sessionActionError = error.localizedDescription
                                }
                            }
                        },
                        onSetState: { [inputState = connectionManager.connection(for: host.id)?.relayClient.workspaceInputState] sessionName, state in
                            let binding = inputState?.sessionBinding(name: sessionName) ?? .unavailable
                            Task {
                                let command = SetSessionState(sessionName: sessionName, state: state)
                                if case let .failure(error) = await connectionManager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                                    sessionActionError = error.localizedDescription
                                }
                            }
                        }
                    )
                }
            }
            .refreshable {
                await connectionManager.requestAllSessionStates()
            }
        }

        // MARK: - Close Session

        private func requestCloseSession(_ target: SessionNavigation) {
            guard !isClosingSession else { return }
            let binding = connectionManager.connection(for: target.hostId)?.relayClient.workspaceInputState.sessionBinding(name: target.sessionName) ?? .unavailable
            if let session = connectionManager.connection(for: target.hostId)?.relayClient.resourceSessions.first(where: { $0.name == target.sessionName }) {
                closeConfirmation = .init(target: target, runningProcesses: [], inputBinding: binding, closesSession: true, resourceSessionID: session.id)
                return
            }
            isClosingSession = true
            Task {
                defer { isClosingSession = false }
                let result = await connectionManager.sendCommand(
                    CheckRunningProcesses(target: .session(target.sessionName)),
                    paneId: "",
                    hostId: target.hostId,
                    inputBinding: binding
                )
                switch result {
                case let .success(response):
                    let processes = response.runningProcesses ?? []
                    if processes.isEmpty {
                        await performCloseSession(target, inputBinding: binding)
                    } else {
                        closeConfirmation = TerminalCloseConfirmation(target: target, runningProcesses: processes, inputBinding: binding)
                    }
                case let .failure(error):
                    closeError = error.localizedDescription
                }
            }
        }

        private func confirmCloseSession(_ target: SessionNavigation, inputBinding: ViewerWorkspaceInputBinding, resourceSessionID: UUID? = nil) {
            guard !isClosingSession else { return }
            isClosingSession = true
            closeConfirmation = nil
            Task {
                defer { isClosingSession = false }
                if let resourceSessionID, let client = connectionManager.connection(for: target.hostId)?.relayClient {
                    do { _ = try await ResourceTabClient.request(.init(sessionID: resourceSessionID, operation: .closeSession), client: client) }
                    catch { closeError = error.localizedDescription }
                } else {
                    await performCloseSession(target, inputBinding: inputBinding)
                }
            }
        }

        private func performCloseSession(_ target: SessionNavigation, inputBinding: ViewerWorkspaceInputBinding) async {
            let result = await connectionManager.sendCommand(
                KillTmuxSession(sessionName: target.sessionName),
                paneId: "",
                hostId: target.hostId,
                inputBinding: inputBinding
            )
            if case let .failure(error) = result {
                closeError = error.localizedDescription
            }
        }

        // MARK: - Empty State

        private var emptyStateView: some View {
            ContentUnavailableView {
                Label("No Hosts Paired", symbol: .laptopcomputer)
            } description: {
                Text("Pair a host to see sessions here")
            }
        }

        /// Shown when navigating to a session whose host is no longer connected
        private var hostDisconnectedView: some View {
            ContentUnavailableView {
                Label("Host Disconnected", symbol: .wifiSlash)
            } description: {
                Text("This host is no longer connected. Go back and reconnect to view this session.")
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
                paneStates: sessionStore.paneStates,
                dashboardHosts: dashboardStore.hosts,
                at: Date()
            )
        }

        // MARK: - New Session Creation

        private var createdSessionName: String? {
            guard let hostID = sessionCreation.hostID, let paneID = sessionCreation.paneID else { return nil }
            return sessionStore.paneState(for: paneID, hostId: hostID)?.sessionName
        }

        private var creationInputState: ViewerWorkspaceInputState {
            guard let hostID = sessionCreation.hostID else { return .init() }
            return connectionManager.connection(for: hostID)?.relayClient.workspaceInputState ?? .init()
        }

        private var creationHostIsConnected: Bool {
            guard let hostID = sessionCreation.hostID else { return false }
            return connectionManager.connection(for: hostID)?.isHostConnected == true
        }

        private func navigateToCreatedSessionIfReady() {
            guard navigationPath.isEmpty else {
                sessionCreation.cancel()
                return
            }
            guard
                let destination = sessionCreation.takeDestination(
                    paneStates: sessionStore.paneStates, isConnected: creationHostIsConnected,
                    inputState: creationInputState
                ) else { return }
            initialSessionFit = destination.initialFit
            let navigation = SessionNavigation(
                sessionName: destination.sessionName,
                hostId: destination.hostID,
                reference: sessionStore.workspaceCatalogsByHost[destination.hostID]?.reference(sessionName: destination.sessionName)
            )
            createdSessionDestination = navigation
            navigationPath.append(navigation)
        }

        private func createNewSession(on host: PairedHost, request: SessionLaunchRequest) async {
            guard creatingSelection == nil else { return }

            creationError = nil
            let project = request.project

            // Track which item was selected for the spinner
            creatingSelection = project.map { .project($0.id) } ?? .newTerminal

            // Use project name for session name if available, otherwise use default
            let sessionName = project?.name ?? settings.newSessionName
            let automaticFit = settings.newSessionAutoFit
            let revision = sessionCreation.begin(hostID: host.id, automaticFit: automaticFit)
            let grid = NewSessionSizing.creationGrid(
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
                providerID: request.providerID
            )

            // paneId is not used for session creation, pass empty string
            let result = await connectionManager.sendCommand(command, paneId: "", hostId: host.id, timeout: request.worktree == nil ? 15 : 180)
            creatingSelection = nil
            guard sessionCreation.revision == revision, selectedHostForNewSession?.id == host.id else { return }

            switch result {
            case let .success(response):
                guard let paneID = response.paneId else {
                    sessionCreation.cancel()
                    selectedHostForNewSession = nil
                    return
                }
                sessionCreation.receivePaneID(paneID, revision: revision, createdPaneScope: response.createdPaneScope)
                selectedHostForNewSession = nil
                // Consume cached state now, or let its arrival drive navigation.
                // Sending a refresh does not wait for the Host's snapshot.
                navigateToCreatedSessionIfReady()
                await connectionManager.requestSessionState(for: host.id)
            case let .failure(error):
                sessionCreation.cancel()
                // Include project name in error for context (sheet stays open)
                let projectContext = project?.name ?? "terminal"
                creationError = "Failed to create \(projectContext): \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Host Sessions Section

    /// A section displaying sessions and terminals from a single host, grouped by tmux session
    struct HostSessionsSection: View {
        let host: PairedHost
        let connection: ViewerConnection?
        let sessions: [TmuxSession]
        var showUsername = false
        let onNewSession: () -> Void
        var onOpenOrbie: () -> Void = { }
        var isClosingSession = false
        let onClose: (String) -> Void
        var onRename: (String, String) -> Void = { _, _ in }
        var onSetDescription: (String, String?) -> Void = { _, _ in }
        var onSetColor: (String, SessionColor?) -> Void = { _, _ in }
        var onSetEmoji: (String, String?) -> Void = { _, _ in }
        var onSetState: (String, CLISessionState?) -> Void = { _, _ in }

        @Environment(SessionStore.self) private var sessionStore
        @Environment(IOSSettings.self) private var settings

        private var hasContent: Bool {
            !sessions.isEmpty
        }

        /// iOS automatic order is activity-first, independent of the Host's
        /// saved sidebar mode. A device-local manual order takes precedence.
        private var sortedSessions: [TmuxSession] {
            SessionSortData.sortedRemoteSessions(
                sessions,
                sidebarFields: SidebarField.defaultFields,
                sidebarTerminalFields: SidebarField.defaultTerminalFields,
                homeDirectory: sessionStore.homeDirectoryByHost[host.id],
                preferredSessionNames: settings.remoteSessionOrder(for: host.id)
            )
        }

        var body: some View {
            Section {
                if connection?.hostSubscriptionInactive == true {
                    // Takes precedence over any cached session rows so a lapsed
                    // subscription can't be masked by stale content (mirrors
                    // RemoteHostSidebarSection.swift and the versionMismatch check below).
                    Label("Host's subscription expired", symbol: .exclamationmarkTriangle)
                        .foregroundStyle(.orange)
                } else if let mismatch = connection?.versionMismatch {
                    HostVersionMismatchRow(host: host, mismatch: mismatch) {
                        Task { await connection?.enableReconnectAndRetry() }
                    }
                    .accessibilityIdentifier("host-version-mismatch-row")
                } else if let restriction = connection?.relayClient.relayAccessRestriction {
                    Label(restriction.message, symbol: .exclamationmarkTriangle)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("relay-access-restriction")
                } else if hasContent {
                    WorktreeStatusButton(repositories: sessionStore.worktreeRepositoriesByHost[host.id] ?? [])
                    // Cross-session usage rollup for this host (issue #598).
                    // Renders as its own List rows (header + detail rows when
                    // expanded) and owns their insets/separators internally.
                    if let overview = sessionStore.usageOverview(for: host.id), !overview.isEmpty {
                        UsageOverviewView(overview: overview)
                    }

                    ForEach(sortedSessions) { session in
                        sessionRow(session)
                    }
                    .onMove(perform: moveSessions)
                } else {
                    // Empty state for this host
                    if connection?.isHostConnected == true {
                        Text("No active sessions")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Host offline")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                HostSectionHeader(
                    host: host,
                    connection: connection,
                    showUsername: showUsername,
                    onNewSession: onNewSession,
                    onOpenOrbie: onOpenOrbie,
                    hasManualSessionOrder: !settings.remoteSessionOrder(for: host.id).isEmpty,
                    onRestoreAutomaticOrder: {
                        settings.setRemoteSessionOrder([], for: host.id)
                    }
                )
            }
        }

        @ViewBuilder
        private func sessionRow(_ session: TmuxSession) -> some View {
            let activeWindow = session.activeWindow
            let activePaneInSession = activeWindow?.activePane ?? activeWindow?.panes.first
            let panes = session.windows.flatMap(\.panes)
            let claudePaneInSession = panes.representativeAgentPane
            let status = SessionStatusPresentation(
                agent: claudePaneInSession?.agentSession, cliState: session.cliSessionState, panes: panes
            )
            // Real terminal progress wins across the session; a working agent
            // supplies an indeterminate fallback when no pane reports progress.
            let sessionProgress = panes.effectiveProgress
            let workflows = panes.activeWorkflowStatuses

            NavigationLink(value: SessionNavigation(
                sessionName: session.sessionName,
                hostId: host.id,
                reference: sessionStore.workspaceCatalogsByHost[host.id]?.reference(sessionName: session.sessionName)
            )) {
                VStack(spacing: 0) {
                    if let claudePane = claudePaneInSession, let claudeSession = claudePane.agentSession, let status {
                        SessionRowView(
                            paneId: claudePane.paneId,
                            sessionName: session.sessionName,
                            session: claudeSession,
                            status: status,
                            isActive: sessionStore.isPaneActive(paneId: claudePane.paneId, hostId: host.id),
                            customDescription: session.customDescription,
                            customEmoji: session.customEmoji,
                            windowCount: session.windows.count,
                            telemetry: claudePane.telemetry,
                            permissionMode: claudePane.permissionMode
                        )
                    } else if let pane = activePaneInSession {
                        TerminalRowView(
                            pane: pane,
                            status: status,
                            customEmoji: session.customEmoji,
                            windowCount: session.windows.count
                        )
                    }
                    ForEach(workflows, id: \.runID) { workflow in
                        WorkflowPaneStatusLabel(status: workflow)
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
            .accessibilityValue(status?.label ?? "")
            .modifier(SessionWorktreeStatusModifier(
                repositories: sessionStore.worktreeRepositoriesByHost[host.id] ?? [],
                paths: Set(session.windows.flatMap(\.panes).compactMap(\.gitWorktreePath))
            ))
            .padding(.leading, 16)
            .padding(.bottom, 16)
            .overlay(alignment: .leading) {
                SessionColorBar(color: session.customColor)
                    .padding(.top, -8)
                    .padding(.bottom, 8)
            }
            .overlay(alignment: .bottom) {
                if let sessionProgress {
                    TerminalProgressBar(state: sessionProgress)
                        .padding(.leading, 16)
                }
            }
            .modifier(SessionSwipeActionsModifier(
                session: session,
                isDisabled: connection?.isHostConnected != true,
                isClosingSession: isClosingSession,
                onRename: onRename,
                onSetDescription: onSetDescription,
                onSetEmoji: onSetEmoji,
                onSetColor: onSetColor,
                onSetState: onSetState,
                onClose: onClose
            ))
            .listRowInsets(
                EdgeInsets(top: 15, leading: 0, bottom: 0, trailing: 16)
            )
        }

        private func moveSessions(fromOffsets source: IndexSet, toOffset destination: Int) {
            settings.setRemoteSessionOrder(
                RemoteSessionOrder.moving(
                    sortedSessions.map(\.sessionName),
                    fromOffsets: source,
                    toOffset: destination
                ),
                for: host.id
            )
        }
    }

    // MARK: - Host Section Header

    /// Header for a host's session section showing name and connection status
    struct HostSectionHeader: View {
        let host: PairedHost
        let connection: ViewerConnection?
        var showUsername = false
        let onNewSession: () -> Void
        var onOpenOrbie: () -> Void = { }
        let hasManualSessionOrder: Bool
        let onRestoreAutomaticOrder: () -> Void

        var body: some View {
            HStack {
                // Host name
                Text(host.displayName(showUsername: showUsername))
                    .lineLimit(1)

                Spacer()

                Button(action: onOpenOrbie) {
                    Symbols.sparkles.image
                        .font(.body)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Open Orbie on \(host.displayName)")
                .accessibilityIdentifier("host-orbie-\(host.id)")

                Button(action: onRestoreAutomaticOrder) {
                    Symbols.arrowUpArrowDown.image
                        .font(.caption)
                        .frame(width: 44, height: 44)
                }
                .disabled(!hasManualSessionOrder)
                .buttonStyle(.borderless)
                .accessibilityLabel("Restore Automatic Order")
                .accessibilityIdentifier("restore-automatic-session-order-\(host.id)")

                // New session button
                Button {
                    onNewSession()
                } label: {
                    Symbols.plus.image
                        .font(.caption)
                        .frame(width: 44, height: 44)
                }
                .disabled(connection?.isHostConnected != true)
                .buttonStyle(.borderless)
                .accessibilityLabel("New Session")

                // Connection status indicator
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
            }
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

    struct SessionRowView: View {
        let paneId: String
        let sessionName: String
        let session: AgentSession
        let status: SessionStatusPresentation
        let isActive: Bool
        var customDescription: String?
        var customEmoji: String?
        var windowCount = 1
        var telemetry: SessionTelemetry?
        var permissionMode: String?

        private var detail: String? {
            let description = customDescription.flatMap { $0.isEmpty ? nil : $0 }
            let projectName = session.displayName
            if let description, projectName != sessionName {
                return "\(description) · \(projectName)"
            }
            return description ?? (projectName == sessionName ? nil : projectName)
        }

        var body: some View {
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 8) {
                    SessionStatusIndicator(status: status)
                        .frame(width: 20, height: 20)

                    if let customEmoji {
                        SessionEmojiBadge(emoji: customEmoji)
                            .font(.system(size: 16))
                    }
                }
                .frame(width: 20)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(sessionName)
                            .font(.headline)
                        if windowCount > 1 {
                            Text("\(windowCount) windows")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.fill.tertiary, in: Capsule())
                        }
                    }

                    if let detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Text(status.label)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    // OTEL meter + model + permission-mode chip (issue #597).
                    SessionTelemetrySummary(telemetry: telemetry, permissionMode: permissionMode)
                }

                Spacer()
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Terminal Row View

    /// Row view for plain terminals (no Claude session)
    struct TerminalRowView: View {
        let pane: PaneState
        let status: SessionStatusPresentation?
        var customEmoji: String?
        var windowCount = 1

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
                            SessionStatusIndicator(status: status)
                        } else {
                            // Terminal icon instead of activity indicator
                            Symbols.terminal.image
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 20, height: 20)

                    if let customEmoji {
                        SessionEmojiBadge(emoji: customEmoji)
                            .font(.system(size: 16))
                    }
                }
                .frame(width: 20)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(pane.sessionName)
                            .font(.headline)
                        if windowCount > 1 {
                            Text("\(windowCount) windows")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.fill.tertiary, in: Capsule())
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
                            Text(command)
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

                Spacer()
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
        let onSelect: (SessionLaunchRequest) -> Void

        @Environment(\.dismiss) private var dismiss
        @Environment(SessionStore.self) private var sessionStore
        @Environment(ViewerConnectionManager.self) private var connectionManager
        @State private var searchText = ""
        @State private var showsDirectoryForm = false

        private var isCreating: Bool {
            creatingSelection != nil
        }

        /// Projects for this host, read from SessionStore to auto-update when state arrives
        private var projects: [AgentProject] {
            sessionStore.projects(for: host.id)
        }

        private var filteredProjects: [AgentProject] {
            guard !searchText.isEmpty else { return projects }
            return projects.filter { $0.name.fuzzyMatches(searchText) }
        }

        /// Short display name for a plugin, from the presentation cache (spec §7.3);
        /// falls back to the plugin id when no presentation has been pushed yet.
        private func presentationShortName(for pluginID: String) -> String {
            sessionStore.presentation(forPluginID: pluginID)?.shortName ?? pluginID
        }

        var body: some View {
            NavigationStack {
                let pickerContent = List {
                    Section {
                        if showsDirectoryForm {
                            DirectorySessionForm(
                                agents: sessionStore.launchAgents(for: host.id),
                                directorySource: .remote(
                                    hostID: host.id,
                                    connection: connectionManager.connection(for: host.id),
                                    supportsBrowsing: sessionStore.hostsSupportingDirectoryBrowsing.contains(host.id),
                                    supportsCreation: sessionStore.hostsSupportingDirectoryCreation.contains(host.id),
                                    supportsWorktrees: sessionStore.hostsSupportingSessionWorktrees.contains(host.id)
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
                                Label("Start in Directory…", symbol: .folderBadgePlus)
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
                                            Text("Start in home directory")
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
                                Text("Discovered from agent history on this Host. Select a directory to start a new session.")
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
                                Text("Recent Directories")
                            }
                        } else if !searchText.isEmpty {
                            Section {
                                Text("No matching directories")
                                    .foregroundStyle(.secondary)
                            }
                        } else if !sessionStore.hasReceivedState(for: host.id) {
                            Section("Recent Directories") {
                                HStack {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Loading recent directories…")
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
                            .searchable(text: $searchText, prompt: "Search directories")
                            .onSubmit(of: .search) {
                                if filteredProjects.count == 1 {
                                    onSelect(.project(filteredProjects[0]))
                                }
                            }
                    }
                }
                .navigationTitle("New Session on \(host.displayName)")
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

    #Preview("Session List") {
        SessionListPreview()
    }

    @MainActor
    private struct SessionListPreview: View {
        @State private var navigationPath = NavigationPath()
        @State private var sessionStore = SessionStore()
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
                        SessionListView(navigationPath: $navigationPath, onOpenSettings: { }, onOpenDashboard: { })
                            .environment(sessionStore)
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
                sessionStore.handleStateUpdate(SessionStateMessage(
                    pairId: host.id,
                    paneStates: panes,
                    homeDirectory: "/Users/preview"
                ))

                connectionManager = try? await ViewerConnectionManager()
            }
        }
    }
#endif
