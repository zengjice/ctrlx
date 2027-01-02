#if os(macOS)
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import CtrlxServerCore
    import CtrlxServerRuntime
    import Dependencies
    import Observation
    import SwiftUI

    /// Native AppKit `NSStatusItem` controller for the menu bar icon and lazy dropdown menu.
    ///
    /// Replaces SwiftUI's `MenuBarExtra` to avoid the multi-display replicant feedback loop
    /// (`_redrawReplicantSnapshot:` -> `setAppearance:` -> `MenuBarExtraController` KVO ->
    /// `setImage:` -> `_windowNeedsReplicantUpdate:`) and to avoid evaluating the menu body
    /// while the dropdown is closed.
    @MainActor
    final public class MacStatusBarController: NSObject, NSMenuDelegate {
        struct StatusSummary: Equatable {
            let pendingCount: Int
            let lowQuotaCount: Int
        }

        final private class MenuItemTarget: NSObject {
            let action: @MainActor () -> Void

            init(action: @escaping @MainActor () -> Void) {
                self.action = action
            }

            @objc
            @MainActor
            func invoke(_: Any?) {
                action()
            }
        }

        private let coordinator: AppCoordinator
        private let ipaFiles: IPAFileIntegration
        private let statusItemFactory: @MainActor () -> NSStatusItem
        private let menu = NSMenu()
        private var statusItem: NSStatusItem?
        private var menuTargets: [MenuItemTarget] = []

        private var openWindowAction: OpenWindowAction?
        private var openSettingsAction: OpenSettingsAction?
        private var didScheduleWindowActionBinding = false
        private var appliedSummary: StatusSummary?
        private var appliedDockBadgeCount: Int?
        private(set) var statusApplyCount = 0
        private var isStarted = false
        private var servicesStarted = false
        private var startupTasks: [Task<Void, Never>] = []
        private var notificationObservers: [NSObjectProtocol] = []
        private var workspaceNotificationObservers: [NSObjectProtocol] = []

        @Dependency(DockIconService.self) private var dockIconService

        public init(
            coordinator: AppCoordinator,
            ipaFiles: IPAFileIntegration,
            statusItemFactory: @escaping @MainActor () -> NSStatusItem = {
                NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            }
        ) {
            self.coordinator = coordinator
            self.ipaFiles = ipaFiles
            self.statusItemFactory = statusItemFactory
            super.init()
            menu.autoenablesItems = false
            menu.delegate = self
        }

        /// Captures SwiftUI's scene-level `openWindow` / `openSettings` actions from `App.body`
        /// without mutating observable coordinator state synchronously during body evaluation.
        public func configureWindowActions(openWindow: OpenWindowAction, openSettings: OpenSettingsAction) {
            openWindowAction = openWindow
            openSettingsAction = openSettings
            guard !didScheduleWindowActionBinding else { return }
            didScheduleWindowActionBinding = true
            Task { @MainActor [weak self] in
                self?.applyWindowActionsToCoordinator()
            }
        }

        /// Installs the `NSStatusItem`, starts scalar status observation, and runs
        /// launch-time services even when no workspace window is shown on launch.
        public func start(deferServicesUntilTmuxInstalled: Bool, runBackgroundStartup: Bool = true) {
            guard !isStarted else { return }
            isStarted = true

            let item = statusItemFactory()
            item.menu = menu
            statusItem = item

            applyWindowActionsToCoordinator()
            observeStatus()
            observeIPAFileRequests()
            installNotificationObservers()

            guard runBackgroundStartup else { return }
            coordinator.settings.applyAppearance()
            startupTasks.append(Task { @MainActor [weak self] in
                guard let self else { return }
                await coordinator.cliInstaller.setupAutomatically()
            })
            if !deferServicesUntilTmuxInstalled {
                startServicesIfNeeded()
            }
        }

        public func startServicesIfNeeded() {
            guard isStarted, !servicesStarted else { return }
            servicesStarted = true
            startupTasks.append(Task { @MainActor [weak self] in
                guard let self else { return }
                await coordinator.setupAllServices()
                guard !Task.isCancelled else { return }
                await coordinator.dashboardStore.monitor(endpoints: coordinator.dashboardEndpoints)
            })
        }

        public func stop() {
            guard isStarted else { return }
            isStarted = false
            for task in startupTasks {
                task.cancel()
            }
            startupTasks.removeAll()
            for observer in notificationObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            notificationObservers.removeAll()
            for observer in workspaceNotificationObservers {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
            }
            workspaceNotificationObservers.removeAll()
            menuTargets.removeAll()
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
            }
        }

        /// Exposed for unit tests to inspect the installed status item and rebuild the menu.
        var installedStatusItem: NSStatusItem? {
            statusItem
        }

        var installedMenu: NSMenu {
            menu
        }

        // MARK: - Observation

        private func currentStatusSummary() -> StatusSummary {
            StatusSummary(
                pendingCount: coordinator.windowManager.pendingSessionCount
                    + (coordinator.remoteRoomStore?.pendingSessionCount ?? 0),
                lowQuotaCount: coordinator.dashboardStore.lowQuotaCount
            )
        }

        private func observeStatus() {
            guard isStarted else { return }
            let summary = withObservationTracking {
                currentStatusSummary()
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.observeStatus()
                }
            }
            applyStatus(summary)
        }

        private func applyStatus(_ summary: StatusSummary) {
            if appliedDockBadgeCount != summary.pendingCount {
                appliedDockBadgeCount = summary.pendingCount
                dockIconService.setBadgeCount(summary.pendingCount)
            }
            guard appliedSummary != summary else { return }
            appliedSummary = summary
            statusApplyCount += 1
            guard let button = statusItem?.button else { return }
            let label = MenuBarLabel.accessibilityText(
                pendingCount: summary.pendingCount,
                lowQuotaCount: summary.lowQuotaCount
            )
            button.image = MenuBarLabel.statusImage(
                pendingCount: summary.pendingCount,
                lowQuotaCount: summary.lowQuotaCount
            )
            button.setAccessibilityLabel(label)
        }

        private func observeIPAFileRequests() {
            guard isStarted else { return }
            let files = withObservationTracking {
                ipaFiles.pendingFiles
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.observeIPAFileRequests()
                }
            }
            if !files.isEmpty {
                flushPendingIPAFiles()
            }
        }

        private func flushPendingIPAFiles() {
            guard let openWindowAction, !ipaFiles.pendingFiles.isEmpty else { return }
            NSApp.setActivationPolicy(.regular)
            for file in ipaFiles.takeFiles() {
                openWindowAction(id: IPAInstallerScene.fileWindowID, value: file)
            }
            NSApp.activate()
        }

        private func applyWindowActionsToCoordinator() {
            guard let openWindowAction, let openSettingsAction else { return }
            coordinator.configureOrbiePanel(openWindow: openWindowAction)
            coordinator.openSettingsAction = { openSettingsAction() }
            coordinator.openWorkflowsAction = {
                openWindowAction(id: "panes")
            }
            flushPendingIPAFiles()
        }

        private func installNotificationObservers() {
            let center = NotificationCenter.default
            notificationObservers.append(center.addObserver(
                forName: DashboardNotificationClient.openNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.showDashboard()
                }
            })
            notificationObservers.append(center.addObserver(
                forName: .openPanesWindow,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.openWindowAction?(id: "panes")
                }
            })
            notificationObservers.append(center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.coordinator.dashboardStore.syncLowQuotaCount()
                }
            })
            workspaceNotificationObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.coordinator.dashboardStore.syncLowQuotaCount()
                }
            })
        }

        // MARK: - NSMenuDelegate

        public func menuNeedsUpdate(_ menu: NSMenu) {
            let summaries = coordinator.dashboardStore.syncLowQuotaCount()
            applyStatus(currentStatusSummary())

            menu.removeAllItems()
            menuTargets.removeAll(keepingCapacity: true)

            let local = localRooms()
            let remote = remoteRoomsByHost()
            let hasAny = !local.isEmpty || !remote.isEmpty
            let presentedLocal = coordinator.windowManager.presentedPaneStates

            menu.addItem(makeHeaderItem("Needs attention"))
            let localPresentedPanes = Array(presentedLocal.values)
            addWorkflowAttentionItems(to: menu, panes: localPresentedPanes, route: "local")
            for entry in remote {
                addWorkflowAttentionItems(
                    to: menu,
                    panes: entry.sessions.flatMap { $0.windows.flatMap(\.panes) },
                    route: entry.host.id
                )
            }
            addWorkflowCompletedItems(
                to: menu,
                alerts: coordinator.windowManager.unreadCompletedWorkflows,
                totalCount: coordinator.windowManager.unreadCompletedWorkflows.count,
                panes: localPresentedPanes,
                route: "local",
                hostSuffix: nil
            )
            if let roomStore = coordinator.remoteRoomStore {
                let settings = coordinator.settings
                let remotePanesByHost = Dictionary(grouping: roomStore.paneStates, by: \.key.pairId)
                for host in settings.pairedHosts {
                    let hostPanes = remotePanesByHost[host.id, default: []].map(\.value)
                    addWorkflowCompletedItems(
                        to: menu,
                        alerts: roomStore.unreadCompletedWorkflowsByHost[host.id] ?? [],
                        totalCount: roomStore.unreadCompletedWorkflowCountByHost[host.id],
                        panes: hostPanes,
                        route: host.id,
                        hostSuffix: host.displayName(showUsername: settings.hasDuplicateHostName(for: host))
                    )
                }
            }
            for session in local {
                addLocalRoomItems(to: menu, session: session, presentedStates: presentedLocal, waitingOnly: true)
            }
            for entry in remote {
                for session in entry.sessions {
                    addRemoteRoomItems(to: menu, session: session, host: entry.host, waitingOnly: true)
                }
            }

            menu.addItem(.separator())
            menu.addItem(makeHeaderItem("Accounts"))
            if summaries.isEmpty {
                menu.addItem(makeHeaderItem(
                    coordinator.dashboardStore.isRefreshing
                        ? "Reading account information…"
                        : "Account information unavailable"
                ))
            } else {
                for summary in summaries {
                    menu.addItem(makeActionItem(
                        title: "\(summary.title) — \(summary.detail) · \(summary.hosts)",
                        symbol: summary.isLow ? .exclamationmarkTriangle : .chartLineUptrendXyaxis
                    ) { [weak self] in
                        self?.showDashboard()
                    })
                }
            }

            menu.addItem(makeActionItem(
                title: "Dashboard…",
                accessibilityIdentifier: "menubar-dashboard"
            ) { [weak self] in
                self?.showDashboard()
            })
            if coordinator.settings.pairedHosts.isEmpty {
                menu.addItem(makeActionItem(
                    title: "Orbie…",
                    accessibilityIdentifier: "menubar-orbie"
                ) { [weak self] in
                    guard let self, let openWindowAction else { return }
                    coordinator.presentOrbiePanel(openWindow: openWindowAction, hostID: OrbiePanelController.localHostID)
                })
            } else {
                let orbieItem = NSMenuItem(title: "Orbie", action: nil, keyEquivalent: "")
                orbieItem.identifier = NSUserInterfaceItemIdentifier("menubar-orbie")
                orbieItem.setAccessibilityIdentifier("menubar-orbie")
                let orbieMenu = NSMenu(title: "Orbie")
                orbieMenu.autoenablesItems = false
                orbieMenu.addItem(makeActionItem(title: "This Mac") { [weak self] in
                    guard let self, let openWindowAction else { return }
                    coordinator.presentOrbiePanel(openWindow: openWindowAction, hostID: OrbiePanelController.localHostID)
                })
                orbieMenu.addItem(.separator())
                for host in coordinator.settings.pairedHosts {
                    let online = coordinator.viewerConnectionManager?.connection(for: host.id)?.isHostConnected == true
                    let name = host.displayName(showUsername: coordinator.settings.hasDuplicateHostName(for: host))
                    orbieMenu.addItem(makeActionItem(title: online ? name : "\(name) · Offline") { [weak self] in
                        guard let self, let openWindowAction else { return }
                        coordinator.presentOrbiePanel(
                            openWindow: openWindowAction,
                            hostID: host.id,
                            expectedHostUUID: coordinator.remoteRoomStore?.workspaceCatalogsByHost[host.id]?.scope.hostID
                        )
                    })
                }
                orbieItem.submenu = orbieMenu
                menu.addItem(orbieItem)
            }
            menu.addItem(makeActionItem(
                title: "Workflows…",
                accessibilityIdentifier: "menubar-workflows"
            ) { [weak self] in
                self?.showWorkflows()
            })

            menu.addItem(.separator())
            let allRoomsItem = NSMenuItem(title: "All Folders", action: nil, keyEquivalent: "")
            let allRoomsMenu = NSMenu(title: "All Folders")
            allRoomsMenu.autoenablesItems = false
            if !hasAny {
                allRoomsMenu.addItem(makeHeaderItem("No active folders"))
            } else {
                for session in local {
                    addLocalRoomItems(to: allRoomsMenu, session: session, presentedStates: presentedLocal, waitingOnly: false)
                }
                for entry in remote {
                    allRoomsMenu.addItem(.separator())
                    allRoomsMenu.addItem(makeHeaderItem(
                        entry.host.displayName(showUsername: coordinator.settings.hasDuplicateHostName(for: entry.host))
                    ))
                    for session in entry.sessions {
                        addRemoteRoomItems(to: allRoomsMenu, session: session, host: entry.host, waitingOnly: false)
                    }
                }
            }
            allRoomsItem.submenu = allRoomsMenu
            menu.addItem(allRoomsItem)

            if let overview = coordinator.usageOverview, !overview.isEmpty {
                menu.addItem(makeHeaderItem("Today — \(usageTodayLine(overview))"))
            }

            menu.addItem(.separator())
            let showRoomsBinding = coordinator.settings.keyboardShortcuts.isRecording
                ? nil
                : coordinator.settings.keyboardShortcuts.binding(for: .showRooms)
            menu.addItem(makeActionItem(
                title: "Show Rooms",
                symbol: .terminal,
                keyEquivalent: showRoomsBinding?.key ?? "",
                modifierMask: showRoomsBinding?.flags ?? []
            ) { [weak self] in
                self?.showRooms()
            })
            menu.addItem(makeActionItem(
                title: "Settings...",
                symbol: .gearshape,
                keyEquivalent: ",",
                modifierMask: .command
            ) { [weak self] in
                self?.showSettings()
            })

            menu.addItem(.separator())
            menu.addItem(makeActionItem(
                title: "Quit CtrlX",
                keyEquivalent: "q",
                modifierMask: .command
            ) {
                NSApplication.shared.terminate(nil)
            })
        }

        // MARK: - Menu Construction Helpers

        private func localRooms() -> [LocalRoom] {
            let windowManager = coordinator.windowManager
            let settings = coordinator.settings
            return RoomSortData.sortedLocalRooms(
                coordinator.tmuxService.sessions,
                mode: settings.sidebarSortMode,
                paneStates: windowManager.paneStates,
                lastActivity: { windowManager.lastActivity(for: $0) },
                sidebarFields: settings.sidebarFields,
                sidebarTerminalFields: settings.sidebarTerminalFields,
                preferredSessionNames: settings.localSessionOrder
            )
        }

        private func remoteRoomsByHost() -> [(host: PairedHost, sessions: [RemoteRoom])] {
            guard let roomStore = coordinator.remoteRoomStore else { return [] }
            let settings = coordinator.settings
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

        private func addWorkflowAttentionItems(to menu: NSMenu, panes: [PaneState], route: String) {
            let rows = panes.pendingAttentionPanes.filter(\.showsWorkflowAttention).compactMap(\.workflow)
            for workflow in rows {
                menu.addItem(makeActionItem(
                    title: "\(workflow.name) · Needs attention",
                    symbol: .exclamationmarkTriangle
                ) { [weak self] in
                    guard let self else { return }
                    coordinator.openMainWorkflows(
                        path: [.host(route), .run(route: route, hostID: workflow.hostID, id: workflow.runID)],
                        source: .externalNotification
                    )
                })
            }
        }

        private func addWorkflowCompletedItems(
            to menu: NSMenu,
            alerts: [AgentWorkflowCompletedAlert],
            totalCount: Int?,
            panes: [PaneState],
            route: String,
            hostSuffix: String?
        ) {
            let representedRunIDs = Set(panes.pendingAttentionPanes.filter(\.showsWorkflowAttention).compactMap { $0.workflow?.runID })
            let (eligible, excludedCount) = alerts.partitionedCompletedWorkflowAlerts(excludingRunIDs: representedRunIDs)
            let visible = Array(eligible.prefix(AgentWorkflowCompletedAlert.maximumSnapshotItems))
            for alert in visible {
                let name = alert.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let titleBase = name.isEmpty ? "Workflow · Completed" : "\(name) · Completed"
                let title = hostSuffix.map { "\(titleBase) · \($0)" } ?? titleBase
                menu.addItem(makeActionItem(
                    title: title,
                    symbol: .checkmarkCircleFill
                ) { [weak self] in
                    guard let self else { return }
                    coordinator.openMainWorkflows(
                        path: [.host(route), .run(route: route, hostID: alert.target.hostID, id: alert.target.runID)],
                        source: .externalNotification
                    )
                })
            }
            let effectiveTotal = max(eligible.count, max(0, (totalCount ?? eligible.count) - excludedCount))
            let overflow = max(0, effectiveTotal - visible.count)
            if overflow > 0 {
                let noun = overflow == 1 ? "workflow" : "workflows"
                let titleBase = visible.isEmpty
                    ? "\(overflow) completed \(noun)"
                    : "+\(overflow) more completed \(noun)"
                let title = hostSuffix.map { "\(titleBase) · \($0)" } ?? titleBase
                menu.addItem(makeActionItem(
                    title: title,
                    symbol: .flowchart
                ) { [weak self] in
                    guard let self else { return }
                    coordinator.openMainWorkflows(route: route, source: .userSelection)
                })
            }
        }

        private func addLocalRoomItems(
            to menu: NSMenu,
            session: LocalRoom,
            presentedStates: [String: PaneState],
            waitingOnly: Bool
        ) {
            let panes = session.windows.flatMap(\.panes).compactMap { presentedStates[$0.paneId] }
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
            for pane in visible {
                let displayedState: CLIRoomState = if pane.isAwaitingWorkflowStepReply || pane.isWorkflowStepStalled {
                    .waiting
                } else if let agent = pane.agentSession {
                    localDisplayedState(for: agent) ?? .idle
                } else {
                    pane.displayedState ?? .idle
                }
                menu.addItem(makeRowItem(
                    title: localRowTitle(for: pane),
                    displayedState: displayedState,
                    isQuestion: AgentAttention(pane: pane) == .question
                ) { [weak self] in
                    self?.selectLocalPane(pane.paneId)
                })
            }
            if
                !hasAgents, let terminal = eligible.terminalOnlyRooms().first,
                !visiblePaneIDs.contains(terminal.representativePaneId),
                !waitingOnly || terminal.displayedState == .waiting {
                menu.addItem(makeRowItem(
                    title: terminal.displayTitle(homeDirectory: nil),
                    displayedState: terminal.displayedState,
                    isQuestion: false
                ) { [weak self] in
                    self?.selectLocalPane(terminal.representativePaneId)
                })
            }
        }

        private func addRemoteRoomItems(
            to menu: NSMenu,
            session: RemoteRoom,
            host: PairedHost,
            waitingOnly: Bool
        ) {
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
            let hostSuffix = host.displayName(showUsername: coordinator.settings.hasDuplicateHostName(for: host))
            for pane in visible {
                let displayedState: CLIRoomState = if pane.isAwaitingWorkflowStepReply || pane.isWorkflowStepStalled {
                    .waiting
                } else if let agent = pane.agentSession {
                    remoteDisplayedState(for: agent, host: host) ?? .idle
                } else {
                    pane.displayedState ?? .idle
                }
                menu.addItem(makeRowItem(
                    title: "\(remoteRowTitle(for: pane, host: host)) · \(hostSuffix)",
                    displayedState: displayedState,
                    isQuestion: AgentAttention(pane: pane) == .question
                ) { [weak self] in
                    self?.selectRemotePane(pane.paneId, host: host)
                })
            }
            if
                !hasAgents, let terminal = eligible.terminalOnlyRooms().first,
                !visiblePaneIDs.contains(terminal.representativePaneId),
                !waitingOnly || terminal.displayedState == .waiting {
                let homeDirectory = coordinator.remoteRoomStore?.homeDirectoryByHost[host.id]
                menu.addItem(makeRowItem(
                    title: "\(terminal.displayTitle(homeDirectory: homeDirectory)) · \(hostSuffix)",
                    displayedState: terminal.displayedState,
                    isQuestion: false
                ) { [weak self] in
                    self?.selectRemotePane(terminal.representativePaneId, host: host)
                })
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

        private func localTitle(for session: AgentSession) -> String {
            coordinator.windowManager.paneStates[session.paneId]?.agentRowTitle ?? session.displayName
        }

        private func remoteTitle(for session: AgentSession, host: PairedHost) -> String {
            coordinator.remoteRoomStore?.paneState(for: session.paneId, hostId: host.id)?.agentRowTitle
                ?? session.displayName
        }

        private func localDisplayedState(for session: AgentSession) -> CLIRoomState? {
            coordinator.windowManager.paneStates[session.paneId]?.displayedState
                ?? CLIRoomState.displayed(override: nil, agentState: session.state)
        }

        private func remoteDisplayedState(for session: AgentSession, host: PairedHost) -> CLIRoomState? {
            coordinator.remoteRoomStore?.paneState(for: session.paneId, hostId: host.id)?.displayedState
                ?? CLIRoomState.displayed(override: nil, agentState: session.state)
        }

        private func makeHeaderItem(_ title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }

        private func makeRowItem(
            title: String,
            displayedState: CLIRoomState?,
            isQuestion: Bool,
            action: @escaping @MainActor () -> Void
        ) -> NSMenuItem {
            let image: NSImage? = switch displayedState {
            case .waiting:
                if isQuestion {
                    Self.menuSymbolImage(.questionmarkCircle)
                } else {
                    MenuBarExtraView.attentionIconImage ?? Self.menuSymbolImage(.handsAndSparklesFill)
                }
            case .working:
                Self.menuSymbolImage(.figureRun)
            case .idle:
                Self.menuSymbolImage(.moonFill)
            case nil:
                Self.menuSymbolImage(.terminal)
            }
            return makeActionItem(title: title, image: image, action: action)
        }

        private func makeActionItem(
            title: String,
            symbol: Symbols? = nil,
            image: NSImage? = nil,
            keyEquivalent: String = "",
            modifierMask: NSEvent.ModifierFlags = [],
            accessibilityIdentifier: String? = nil,
            action: @escaping @MainActor () -> Void
        ) -> NSMenuItem {
            let target = MenuItemTarget(action: action)
            menuTargets.append(target)
            let item = NSMenuItem(title: title, action: #selector(MenuItemTarget.invoke(_:)), keyEquivalent: keyEquivalent)
            item.target = target
            item.isEnabled = true
            if !keyEquivalent.isEmpty {
                item.keyEquivalentModifierMask = modifierMask
            }
            if let image {
                item.image = image
            } else if let symbol {
                item.image = Self.menuSymbolImage(symbol)
            }
            if let accessibilityIdentifier {
                item.identifier = NSUserInterfaceItemIdentifier(accessibilityIdentifier)
                item.setAccessibilityIdentifier(accessibilityIdentifier)
            }
            return item
        }

        private static func menuSymbolImage(_ symbol: Symbols) -> NSImage? {
            let image = NSImage(systemSymbolName: symbol.rawValue, accessibilityDescription: nil)
            image?.isTemplate = true
            return image
        }

        // MARK: - Window Actions

        private func selectLocalPane(_ paneID: String) {
            if
                let openWindowAction,
                let agentID = coordinator.agentID(forPane: paneID),
                agentID.resolve(in: coordinator.orbieChatTargets, identity: { $0.agentID }).value != nil {
                coordinator.configureOrbiePanel(openWindow: openWindowAction)
                coordinator.openAgentNotification(agentID, pairID: nil)
                return
            }
            coordinator.pendingMenuBarSelection = .local(paneId: paneID)
            showRooms()
        }

        private func selectRemotePane(_ paneID: String, host: PairedHost) {
            if
                let openWindowAction,
                let catalog = coordinator.remoteRoomStore?.workspaceCatalogsByHost[host.id],
                let pane = coordinator.remoteRoomStore?.paneState(for: paneID, hostId: host.id),
                let workspacePaneID = pane.workspaceIdentity?.paneID {
                let agentID = AgentID(hostID: catalog.scope.hostID, paneID: workspacePaneID)
                if catalog.orbieConversation(agentID: agentID, pairID: host.id) != nil {
                    coordinator.configureOrbiePanel(openWindow: openWindowAction)
                    coordinator.openAgentNotification(agentID, pairID: host.id)
                    return
                }
            }
            coordinator.pendingMenuBarSelection = .remote(
                hostId: host.id,
                hostName: host.displayName,
                paneId: paneID
            )
            showRooms()
        }

        private func showRooms() {
            NSApp.setActivationPolicy(.regular)
            openWindowAction?(id: "panes")
            MenuBarExtraView.bringAppToFront()
        }

        private func showDashboard() {
            NSApp.setActivationPolicy(.regular)
            openWindowAction?(id: "dashboard")
            MenuBarExtraView.bringAppToFront()
        }

        private func showWorkflows() {
            coordinator.openMainWorkflows(source: .userSelection)
        }

        private func showSettings() {
            NSApp.setActivationPolicy(.regular)
            openSettingsAction?()
            MenuBarExtraView.bringAppToFront()
        }
    }
#endif
