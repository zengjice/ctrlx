import CtrlxCommon
import CtrlxNetworking
import SwiftUI

/// The content view displayed in the menu bar dropdown
public struct MenuBarExtraView: View {
    @Environment(MirrorWindowManager.self) private var windowManager
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    public init() { }

    /// Local tmux sessions in the exact order the sidebar shows them: the
    /// same inputs (`tmuxService.sessions` + tracked pane states) through the
    /// shared `RoomSortData.sortedLocalRooms` entry point.
    ///
    /// Accepted transient: an agent whose hook beat the first tmux scan of
    /// its pane (empty `sessionName`) counts toward the badge but has no row
    /// here until the next scan (≤5s) — see `pendingSessionCount`'s doc for
    /// why excluding it from the count would be worse.
    private var localRooms: [LocalRoom] {
        RoomSortData.sortedLocalRooms(
            coordinator.tmuxService.sessions,
            mode: settings.sidebarSortMode,
            paneStates: windowManager.paneStates,
            lastActivity: { windowManager.lastActivity(for: $0) },
            sidebarFields: settings.sidebarFields,
            sidebarTerminalFields: settings.sidebarTerminalFields,
            preferredSessionNames: settings.localSessionOrder
        )
    }

    /// Remote sessions per host, through the shared
    /// `RoomSortData.sortedRemoteRooms` entry point
    /// (`RemoteHostSidebarSection` uses the same one). A host section appears
    /// when the host has ANY sessions, agent-owning or terminal-only.
    private var remoteRoomsByHost: [(host: PairedHost, sessions: [RemoteRoom])] {
        guard let roomStore = coordinator.remoteRoomStore else { return [] }
        return settings.pairedHosts.compactMap { host in
            let sessions = RoomSortData.sortedRemoteRooms(
                roomStore.rooms(for: host.id),
                mode: settings.sidebarSortMode,
                sidebarFields: settings.sidebarFields,
                sidebarTerminalFields: settings.sidebarTerminalFields,
                homeDirectory: roomStore.homeDirectoryByHost[host.id],
                preferredSessionNames: settings.remoteSessionOrder(for: host.id)
            )
            guard !sessions.isEmpty else { return nil }
            return (host: host, sessions: sessions)
        }
    }

    public var body: some View {
        let local = localRooms
        let remote = remoteRoomsByHost
        let hasAny = !local.isEmpty || !remote.isEmpty

        let localPresentedPanes = Array(windowManager.presentedPaneStates.values)
        Text("Needs attention")
        workflowAttentionRows(panes: localPresentedPanes, route: "local")
        ForEach(remote, id: \.host.id) { entry in
            workflowAttentionRows(panes: entry.sessions.flatMap { $0.windows.flatMap(\.panes) }, route: entry.host.id)
        }
        workflowCompletedRows(
            alerts: windowManager.unreadCompletedWorkflows,
            totalCount: windowManager.unreadCompletedWorkflows.count,
            panes: localPresentedPanes,
            route: "local",
            hostSuffix: nil
        )
        if let roomStore = coordinator.remoteRoomStore {
            let remotePanesByHost = Dictionary(grouping: roomStore.paneStates, by: \.key.pairId)
            ForEach(settings.pairedHosts) { host in
                let hostPanes = remotePanesByHost[host.id, default: []].map(\.value)
                workflowCompletedRows(
                    alerts: roomStore.unreadCompletedWorkflowsByHost[host.id] ?? [],
                    totalCount: roomStore.unreadCompletedWorkflowCountByHost[host.id],
                    panes: hostPanes,
                    route: host.id,
                    hostSuffix: host.displayName(showUsername: settings.hasDuplicateHostName(for: host))
                )
            }
        }
        ForEach(local) { session in
            localRoomRows(for: session, waitingOnly: true)
        }
        ForEach(remote, id: \.host.id) { entry in
            ForEach(entry.sessions) { session in
                remoteRoomRows(for: session, host: entry.host, waitingOnly: true)
            }
        }

        Divider()
        Text("Accounts")
        let summaries = coordinator.dashboardStore.quotaSummaries()
        if summaries.isEmpty {
            Text(coordinator.dashboardStore.isRefreshing ? "Reading account information…" : "Account information unavailable")
        }
        ForEach(summaries) { summary in
            Button {
                showDashboard()
            } label: {
                Label(
                    "\(summary.title) — \(summary.detail) · \(summary.hosts)",
                    symbol: summary.isLow ? .exclamationmarkTriangle : .chartLineUptrendXyaxis
                )
            }
        }
        Button("Dashboard…", action: showDashboard)
            .accessibilityIdentifier("menubar-dashboard")
        if settings.pairedHosts.isEmpty {
            Button("Orbie…") {
                coordinator.presentOrbiePanel(openWindow: openWindow, hostID: OrbiePanelController.localHostID)
            }
            .accessibilityIdentifier("menubar-orbie")
        } else {
            Menu("Orbie") {
                Button("This Mac") {
                    coordinator.presentOrbiePanel(openWindow: openWindow, hostID: OrbiePanelController.localHostID)
                }
                Divider()
                ForEach(settings.pairedHosts) { host in
                    let online = coordinator.viewerConnectionManager?.connection(for: host.id)?.isHostConnected == true
                    let name = host.displayName(showUsername: settings.hasDuplicateHostName(for: host))
                    Button(online ? name : "\(name) · Offline") {
                        coordinator.presentOrbiePanel(
                            openWindow: openWindow,
                            hostID: host.id,
                            expectedHostUUID: coordinator.remoteRoomStore?.workspaceCatalogsByHost[host.id]?.scope.hostID
                        )
                    }
                }
            }
            .accessibilityIdentifier("menubar-orbie")
        }
        Button("Workflows…") {
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "workflows")
            Self.bringAppToFront()
        }
        .accessibilityIdentifier("menubar-workflows")

        Divider()
        Menu("All Rooms") {
            if !hasAny {
                Text("No active rooms")
            }
            ForEach(local) { session in
                localRoomRows(for: session)
            }
            ForEach(remote, id: \.host.id) { entry in
                Divider()
                Text(entry.host.displayName(showUsername: settings.hasDuplicateHostName(for: entry.host)))
                ForEach(entry.sessions) { session in
                    remoteRoomRows(for: session, host: entry.host)
                }
            }
        }
        .labelStyle(.titleAndIcon)

        if let overview = coordinator.usageOverview, !overview.isEmpty {
            Text("Today — \(usageTodayLine(overview))")
        }
        Divider()

        Button {
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "panes")
            Self.bringAppToFront()
        } label: {
            Label("Show Rooms", symbol: .terminal)
        }
        .macKeyboardShortcut(.showRooms, settings: settings.keyboardShortcuts)

        Button {
            NSApp.setActivationPolicy(.regular)
            openSettings()
            Self.bringAppToFront()
        } label: {
            Label("Settings...", symbol: .gearshape)
        }
        .keyboardShortcut(",", modifiers: .command)

        Divider()

        Button("Quit CtrlX") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: .command)
    }

    private func showDashboard() {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "dashboard")
        Self.bringAppToFront()
    }

    // MARK: - Helpers

    /// Pre-rendered accent-tinted attention icon for use in NSMenuItem rows.
    /// `Color.accentColor` resolves to the system accent inside an NSMenu
    /// context, so we load the asset-catalog color via `Bundle.main`.
    @MainActor
    static let attentionIconImage: NSImage? = {
        let renderer = ImageRenderer(
            content:
            Symbols.handsAndSparklesFill.image
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color("AccentColor", bundle: .main))
        )
        renderer.scale = 2
        let image = renderer.nsImage
        image?.isTemplate = false
        return image
    }()

    /// Activates the app and forces all visible windows to the front.
    /// SwiftUI's openWindow/openSettings defer window creation, so we
    /// schedule a delayed force-front to catch windows after they appear.
    public static func bringAppToFront() {
        NSApp.activate()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            NSApp.activate()
            for window in NSApp.windows where window.isVisible && window.level == .normal {
                window.orderFrontRegardless()
            }
        }
    }

    // MARK: - Session Rows

    @ViewBuilder
    private func workflowAttentionRows(panes: [PaneState], route: String) -> some View {
        let rows = panes.pendingAttentionPanes.filter(\.showsWorkflowAttention).compactMap(\.workflow)
        ForEach(rows, id: \.runID) { workflow in
            Button {
                coordinator.workflowNavigation.open(.init(hostID: workflow.hostID, runID: workflow.runID, eventID: workflow.runID), route: route)
                NSApp.setActivationPolicy(.regular)
                openWindow(id: "workflows")
                Self.bringAppToFront()
            } label: {
                Label("\(workflow.name) · Needs attention", symbol: .exclamationmarkTriangle)
            }
        }
    }

    @ViewBuilder
    private func workflowCompletedRows(
        alerts: [AgentWorkflowCompletedAlert],
        totalCount: Int?,
        panes: [PaneState],
        route: String,
        hostSuffix: String?
    ) -> some View {
        let representedRunIDs = Set(panes.pendingAttentionPanes.filter(\.showsWorkflowAttention).compactMap { $0.workflow?.runID })
        let (eligible, excludedCount) = alerts.partitionedCompletedWorkflowAlerts(excludingRunIDs: representedRunIDs)
        let rows = Array(eligible.prefix(AgentWorkflowCompletedAlert.maximumSnapshotItems))
        let effectiveTotal = max(eligible.count, max(0, (totalCount ?? eligible.count) - excludedCount))
        let overflow = max(0, effectiveTotal - rows.count)
        ForEach(rows) { alert in
            let name = alert.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let titleBase = name.isEmpty ? "Workflow · Completed" : "\(name) · Completed"
            let title = hostSuffix.map { "\(titleBase) · \($0)" } ?? titleBase
            Button {
                coordinator.workflowNavigation.open(alert.target, route: route)
                NSApp.setActivationPolicy(.regular)
                openWindow(id: "workflows")
                Self.bringAppToFront()
            } label: {
                Label(title, symbol: .checkmarkCircleFill)
            }
        }
        if overflow > 0 {
            let noun = overflow == 1 ? "workflow" : "workflows"
            let titleBase = rows.isEmpty
                ? "\(overflow) completed \(noun)"
                : "+\(overflow) more completed \(noun)"
            let title = hostSuffix.map { "\(titleBase) · \($0)" } ?? titleBase
            Button {
                coordinator.workflowNavigation.openHost(route: route)
                NSApp.setActivationPolicy(.regular)
                openWindow(id: "workflows")
                Self.bringAppToFront()
            } label: {
                Label(title, symbol: .flowchart)
            }
        }
    }

    /// One row per Agent (or awaiting workflow pane), or one terminal-only row for the session.
    @ViewBuilder
    private func localRoomRows(for session: LocalRoom, waitingOnly: Bool = false) -> some View {
        let states = windowManager.presentedPaneStates
        let panes = session.windows.flatMap(\.panes).compactMap { states[$0.paneId] }
        let hasAgents = panes.contains { $0.agentSession != nil }
        let eligible = waitingOnly ? panes.filter { !$0.showsWorkflowAttention } : panes
        let visible = eligible.filter { pane in
            let workflowDirect = pane.isAwaitingWorkflowStepReply || pane.isWorkflowStepStalled
            if let agent = pane.agentSession {
                return !waitingOnly || workflowDirect || localDisplayedState(for: agent) == .waiting
            }
            return workflowDirect
        }
        let visiblePaneIDs = Set(visible.map(\.paneId))
        ForEach(visible, id: \.paneId) { pane in
            localRoomButton(for: pane)
        }
        if
            !hasAgents, let terminal = eligible.terminalOnlyRooms().first,
            !visiblePaneIDs.contains(terminal.representativePaneId),
            !waitingOnly || terminal.displayedState == .waiting {
            localTerminalRoomButton(for: terminal)
        }
    }

    /// Rows for one remote tmux session — same shape as `localRoomRows`,
    /// built from the pane states the host pushed.
    @ViewBuilder
    private func remoteRoomRows(for session: RemoteRoom, host: PairedHost, waitingOnly: Bool = false) -> some View {
        let panes = session.windows.flatMap(\.panes)
        let hasAgents = panes.contains { $0.agentSession != nil }
        let eligible = waitingOnly ? panes.filter { !$0.showsWorkflowAttention } : panes
        let visible = eligible.filter { pane in
            let workflowDirect = pane.isAwaitingWorkflowStepReply || pane.isWorkflowStepStalled
            if let agent = pane.agentSession {
                return !waitingOnly || workflowDirect || remoteDisplayedState(for: agent, host: host) == .waiting
            }
            return workflowDirect
        }
        let visiblePaneIDs = Set(visible.map(\.paneId))
        ForEach(visible, id: \.paneId) { pane in
            remoteRoomButton(for: pane, host: host)
        }
        if
            !hasAgents, let terminal = eligible.terminalOnlyRooms().first,
            !visiblePaneIDs.contains(terminal.representativePaneId),
            !waitingOnly || terminal.displayedState == .waiting {
            remoteTerminalRoomButton(for: terminal, host: host)
        }
    }

    // MARK: - Session Buttons

    private func localRoomButton(for pane: PaneState) -> some View {
        Button {
            if
                let agentID = coordinator.agentID(forPane: pane.paneId),
                agentID.resolve(in: coordinator.orbieChatTargets, identity: { $0.agentID }).value != nil {
                coordinator.configureOrbiePanel(openWindow: openWindow)
                coordinator.openAgentNotification(agentID, pairID: nil)
                return
            }
            coordinator.pendingMenuBarSelection = .local(paneId: pane.paneId)
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "panes")
            Self.bringAppToFront()
        } label: {
            // An agent row always owns an agent session, so displayedState is
            // non-nil; fall back to idle (moon) defensively rather than the
            // terminal glyph.
            let displayedState: CLIRoomState = if pane.isAwaitingWorkflowStepReply || pane.isWorkflowStepStalled {
                .waiting
            } else if let session = pane.agentSession {
                localDisplayedState(for: session) ?? .idle
            } else {
                pane.displayedState ?? .idle
            }
            rowLabel(
                title: localRowTitle(for: pane),
                displayedState: displayedState,
                isQuestion: AgentAttention(pane: pane) == .question
            )
        }
    }

    private func remoteRoomButton(for pane: PaneState, host: PairedHost) -> some View {
        Button {
            if
                let catalog = coordinator.remoteRoomStore?.workspaceCatalogsByHost[host.id],
                let livePane = coordinator.remoteRoomStore?.paneState(for: pane.paneId, hostId: host.id),
                let paneID = livePane.workspaceIdentity?.paneID {
                let agentID = AgentID(hostID: catalog.scope.hostID, paneID: paneID)
                if catalog.orbieConversation(agentID: agentID, pairID: host.id) != nil {
                    coordinator.configureOrbiePanel(openWindow: openWindow)
                    coordinator.openAgentNotification(agentID, pairID: host.id)
                    return
                }
            }
            coordinator.pendingMenuBarSelection = .remote(
                hostId: host.id,
                hostName: host.displayName,
                paneId: pane.paneId
            )
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "panes")
            Self.bringAppToFront()
        } label: {
            let displayedState: CLIRoomState = if pane.isAwaitingWorkflowStepReply || pane.isWorkflowStepStalled {
                .waiting
            } else if let session = pane.agentSession {
                remoteDisplayedState(for: session, host: host) ?? .idle
            } else {
                pane.displayedState ?? .idle
            }
            rowLabel(
                title: "\(remoteRowTitle(for: pane, host: host)) · \(host.displayName(showUsername: settings.hasDuplicateHostName(for: host)))",
                displayedState: displayedState,
                isQuestion: AgentAttention(pane: pane) == .question
            )
        }
    }

    private func localRowTitle(for pane: PaneState) -> String {
        if let agent = pane.agentSession {
            return localTitle(for: agent)
        }
        return Self.workflowPaneRowTitle(for: pane)
    }

    private func remoteRowTitle(for pane: PaneState, host: PairedHost) -> String {
        if let agent = pane.agentSession {
            return remoteTitle(for: agent, host: host)
        }
        return Self.workflowPaneRowTitle(for: pane)
    }

    private static func workflowPaneRowTitle(for pane: PaneState) -> String {
        let detail = [pane.customDescription, pane.windowName, pane.workflow?.name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        if pane.sessionName.isEmpty {
            return detail ?? pane.paneId
        }
        if let detail, detail != pane.sessionName {
            return "\(pane.sessionName) — \(detail)"
        }
        return pane.sessionName
    }

    private func localTerminalRoomButton(for session: TerminalOnlyRoom) -> some View {
        Button {
            coordinator.pendingMenuBarSelection = .local(paneId: session.representativePaneId)
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "panes")
            Self.bringAppToFront()
        } label: {
            rowLabel(
                title: session.displayTitle(homeDirectory: nil),
                displayedState: session.displayedState
            )
        }
    }

    private func remoteTerminalRoomButton(for session: TerminalOnlyRoom, host: PairedHost) -> some View {
        Button {
            coordinator.pendingMenuBarSelection = .remote(
                hostId: host.id,
                hostName: host.displayName,
                paneId: session.representativePaneId
            )
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "panes")
            Self.bringAppToFront()
        } label: {
            // `~` must mean the HOST's home for remote paths, so abbreviate
            // against the home directory the host pushed with its snapshot.
            rowLabel(
                title: session.displayTitle(
                    homeDirectory: coordinator.remoteRoomStore?.homeDirectoryByHost[host.id]
                ) + " · " + host.displayName(showUsername: settings.hasDuplicateHostName(for: host)),
                displayedState: session.displayedState
            )
        }
    }

    /// Row title for a local agent session. The pane-state formatter keeps the
    /// tmux session name first and appends description/project context.
    private func localTitle(for session: AgentSession) -> String {
        windowManager.paneStates[session.paneId]?.agentRowTitle ?? session.displayName
    }

    /// Row title for a remote agent session, using the same identity-first
    /// formatter against the pane state pushed by the host.
    private func remoteTitle(for session: AgentSession, host: PairedHost) -> String {
        coordinator.remoteRoomStore?.paneState(for: session.paneId, hostId: host.id)?.agentRowTitle
            ?? session.displayName
    }

    /// Displayed state for a local session, honoring any manual "Set State"
    /// override on its pane (issue #702) so the menu row matches the sidebar's
    /// indicator. Falls back to the agent's own state if the pane isn't tracked.
    private func localDisplayedState(for session: AgentSession) -> CLIRoomState? {
        windowManager.paneStates[session.paneId]?.displayedState
            ?? CLIRoomState.displayed(override: nil, agentState: session.state)
    }

    /// Displayed state for a remote session, honoring the override the host
    /// pushed into the pane state (issue #702).
    private func remoteDisplayedState(for session: AgentSession, host: PairedHost) -> CLIRoomState? {
        coordinator.remoteRoomStore?.paneState(for: session.paneId, hostId: host.id)?.displayedState
            ?? CLIRoomState.displayed(override: nil, agentState: session.state)
    }

    /// Shared menu-row label. Menu items can't render ProgressView, so every
    /// state maps to an SF Symbol. The state honors the manual "Set State"
    /// override (issue #702) so rows match the sidebar's indicator; `nil` is
    /// the plain terminal glyph for an unpinned terminal-only session.
    @ViewBuilder
    private func rowLabel(title: String, displayedState: CLIRoomState?, isQuestion: Bool = false) -> some View {
        switch displayedState {
        case .waiting:
            Label {
                Text(title)
            } icon: {
                // NSMenuItem renders SF Symbols as template images, stripping
                // foregroundStyle. Pre-render through ImageRenderer with
                // isTemplate=false so the accent color survives.
                if isQuestion {
                    Symbols.questionmarkCircle.image
                } else if let image = Self.attentionIconImage {
                    Image(nsImage: image)
                } else {
                    Symbols.handsAndSparklesFill.image
                }
            }
        case .working:
            Label(title, symbol: .figureRun)
        case .idle:
            Label(title, symbol: .moonFill)
        case nil:
            Label(title, symbol: .terminal)
        }
    }
}

// MARK: - Menu Bar Label

/// The label shown in the menu bar itself (sparkles icon with optional badge)
/// Uses ImageRenderer to bypass SwiftUI's limitation where menu bar icons
/// don't respect color modifiers directly.
public struct MenuBarLabel: View {
    private struct BadgeCacheKey: Hashable {
        let pendingCount: Int
        let lowQuotaCount: Int
    }

    @MainActor private static var badgeImageCache: [BadgeCacheKey: NSImage] = [:]
    @MainActor private static var symbolImageCache: [Symbols: NSImage] = [:]

    let pendingCount: Int
    let lowQuotaCount: Int
    @Environment(\.openWindow) private var openWindow

    public init(pendingCount: Int, lowQuotaCount: Int = 0) {
        self.pendingCount = pendingCount
        self.lowQuotaCount = lowQuotaCount
    }

    public static func accessibilityText(pendingCount: Int, lowQuotaCount: Int) -> String {
        "CtrlX · \(pendingCount) need attention · \(lowQuotaCount) accounts low on quota"
    }

    /// Cached badge pill image for `(pendingCount, lowQuotaCount)` when `pendingCount > 0`.
    /// Reusing the same `NSImage` avoids redundant `ImageRenderer` allocations and
    /// identity-change redraws on `NSStatusBarButton`.
    @MainActor
    public static func badgeImage(pendingCount: Int, lowQuotaCount: Int) -> NSImage? {
        guard pendingCount > 0 else { return nil }
        let key = BadgeCacheKey(pendingCount: pendingCount, lowQuotaCount: lowQuotaCount)
        if let cached = badgeImageCache[key] {
            return cached
        }
        let renderer = ImageRenderer(content: badgeIconView(pendingCount: pendingCount, lowQuotaCount: lowQuotaCount))
        renderer.scale = 2 // Retina
        guard let image = renderer.nsImage else { return nil }
        image.isTemplate = false
        if badgeImageCache.count >= 32 {
            badgeImageCache.removeAll(keepingCapacity: true)
        }
        badgeImageCache[key] = image
        return image
    }

    /// Cached status bar image for native `NSStatusItem` buttons: colored badge pill when
    /// `pendingCount > 0`, otherwise a template SF Symbol that adapts across displays
    /// without re-invoking `setImage:`.
    @MainActor
    public static func statusImage(pendingCount: Int, lowQuotaCount: Int) -> NSImage? {
        if pendingCount > 0, let badge = badgeImage(pendingCount: pendingCount, lowQuotaCount: lowQuotaCount) {
            return badge
        }
        let symbol: Symbols = lowQuotaCount > 0 ? .exclamationmarkTriangle : .sparkles
        return templateSymbolImage(symbol)
    }

    @MainActor
    private static func templateSymbolImage(_ symbol: Symbols) -> NSImage? {
        if let cached = symbolImageCache[symbol] {
            return cached
        }
        guard let image = NSImage(systemSymbolName: symbol.rawValue, accessibilityDescription: nil) else {
            return nil
        }
        image.isTemplate = true
        symbolImageCache[symbol] = image
        return image
    }

    @MainActor
    private static func badgeIconView(pendingCount: Int, lowQuotaCount: Int) -> some View {
        HStack(spacing: 4) {
            Symbols.handsAndSparklesFill.image
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)

            Text("\(pendingCount)")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
            if lowQuotaCount > 0 {
                Symbols.exclamationmarkTriangle.image.foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule()
                .fill(Color("AccentColor", bundle: .main))
        )
    }

    public var body: some View {
        Group {
            if pendingCount > 0, let image = Self.badgeImage(pendingCount: pendingCount, lowQuotaCount: lowQuotaCount) {
                Image(nsImage: image)
            } else if lowQuotaCount > 0 {
                Symbols.exclamationmarkTriangle.image
            } else {
                Symbols.sparkles.image
            }
        }
        .accessibilityLabel(Self.accessibilityText(pendingCount: pendingCount, lowQuotaCount: lowQuotaCount))
        .onReceive(NotificationCenter.default.publisher(for: DashboardNotificationClient.openNotification)) { _ in
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "dashboard")
            MenuBarExtraView.bringAppToFront()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openPanesWindow)) { _ in
            openWindow(id: "panes")
        }
    }
}
