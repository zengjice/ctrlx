import AppKit
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxServerCore
import CtrlxServerRuntime
import CtrlxServerWorkflows
import Dependencies
import GitWorkbench
import SwiftUI

/// The main application view showing available tmux windows in a sidebar layout
public struct MainView: View {
    @Environment(TmuxService.self) private var tmuxService
    @Environment(MirrorWindowManager.self) private var windowManager
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(PairingManager.self) private var pairingManager
    @Environment(MarkdownOpenSuggestionStore.self) private var markdownOpenSuggestionStore
    @Environment(\.e2eeService) private var e2eeService: E2EEService?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let detachedWorkspace: DetachedTerminalWorkspace?
    @State private var rejectedTabDropID: UUID?
    @State private var macSwipePreview = FluidSwipePreview.idle
    @State private var agentNotesPanel = AgentNotesPanelController()
    @State private var archivedAgentsPanel = ArchivedAgentsPanelController()
    @State private var workflowDetailPanel = WorkflowDetailPanelController()
    @State private var pendingArchivedLaunchFocusTask: Task<Void, Never>?
    @State private var pendingArchiveNoteTarget: PendingArchiveNoteTarget?
    @State private var pendingArchiveCloseFailure: PendingArchiveCloseFailure?
    @State private var pendingSwitcherArchivedPreview: RoomSwitcherArchivedResult?
    @State private var roomWorkbenchRegistry = MacWorkspaceRoomWorkbenchRegistry()
    @State private var roomAgentCreationTarget: WorkspaceRoomAgentCreationTarget?
    private struct PendingMacNotesHostChoice {
        let roomName: String
        let options: [WorkspaceRoomNotesHostOption]
        let finish: @MainActor (WorkspaceRoomNotesHostOption?) -> Void
    }

    @State private var pendingNotesHostChoice: PendingMacNotesHostChoice?

    public init() {
        self.detachedWorkspace = nil
    }

    init(detachedWorkspace: DetachedTerminalWorkspace) {
        self.detachedWorkspace = detachedWorkspace
    }

    private var mainTabStore: WorkbenchTabStore {
        coordinator.detachedWindows.mainTabs
    }

    private var tabStore: WorkbenchTabStore {
        detachedWorkspace?.tabs ?? mainTabStore
    }

    private func ownsTerminal(hostID: String?, windowID: String) -> Bool {
        coordinator.detachedWindows.owner(hostID: hostID, windowID: windowID) == detachedWorkspace?.id
    }

    private func terminalSession(_ target: DetachedTerminalTarget) -> String? {
        if let host = target.hostID {
            return coordinator.remoteRoomStore?.windows(for: host).first { $0.stableId == target.windowID }?.sessionName
        }
        return tmuxService.windows.first { $0.stableId == target.windowID }?.sessionName
    }

    @discardableResult
    private func adoptCreatedWindow(
        hostID: String?,
        windowID: String,
        select: Bool = true,
        onlyIfUnowned: Bool = false
    ) -> Bool {
        guard
            let detachedWorkspace, coordinator.detachedWindows.workspaces[detachedWorkspace.id] != nil,
            let target = DetachedTerminalTarget(hostID: hostID, windowID: windowID) else { return false }
        return coordinator.detachedWindows.merge(
            target,
            into: detachedWorkspace.id,
            select: select,
            allowStealingFromOtherWorkspace: !onlyIfUnowned,
            session: terminalSession
        )
    }

    private func selectDetachedWorkspace() {
        guard let workspace = detachedWorkspace else { return }
        defer {
            if let windowID = workspace.selection.windowId {
                requestAutomaticTabFit(windowID: windowID)
            } else {
                automaticTabFit.cancel()
            }
        }
        let target = workspace.members.first { $0.windowID == workspace.selection.windowId }
            ?? workspace.members.first ?? workspace.anchor
        guard let session = workspace.resolvedSession(using: terminalSession) else { return }
        workspace.sessionName = session
        let tabs = tabStore.tabs(hostID: workspace.hostID, session: session)
        if let host = workspace.hostID {
            selectedWindow = nil
            selectedRemoteRoom = RemoteRoomSelection(
                hostId: host,
                hostName: settings.pairedHosts.first { $0.id == host }?.displayName ?? host,
                sessionName: session
            )
            selectedRemoteWindowId = coordinator.remoteRoomStore?.windows(for: host).first { $0.stableId == target?.windowID }?.id
        } else {
            selectedRemoteRoom = nil
            selectedLocalRoomName = session
            selectedWindow = tmuxService.windows.first { $0.stableId == target?.windowID }
        }
        if tabs.rightSide.contains(workspace.selection) {
            tabs.selectedRight = workspace.selection
            repairWorkspaceSelection()
            return
        }
        tabs.selectedBrowserTabId = nil
        tabs.selectedFileTabId = nil
        switch workspace.selection {
        case let .window(id): _ = tabs.selectLeftTerminalWindow(id)
        case let .file(id): tabs.selectedFileTabId = id
        case let .browser(id): tabs.selectedBrowserTabId = id
        default: break
        }
        repairWorkspaceSelection()
    }

    private func recordWorkspacePresentation() {
        guard coordinator.workspaceRecoveryReady, tabStore.restoredSelection == nil else { return }
        if let remote = selectedRemoteRoom {
            if coordinator.remoteRoomStore?.hasReceivedState(for: remote.hostId) == true {
                tabStore.recoverySelection = .init(hostID: remote.hostId, sessionName: remote.sessionName, windowID: selectedRemoteWindow?.stableId)
            }
        } else if let name = currentLocalRoom()?.sessionName {
            tabStore.recoverySelection = .init(hostID: nil, sessionName: name, windowID: selectedWindow?.stableId)
        }
        for (name, browser) in fileBrowserStates {
            tabStore.recoveryFileTrees[name] = SavedFileTree(sidebarWidth: browser.sidebarWidth)
        }
        for (name, git) in gitWorkbenchStores {
            tabStore.recordGitState(git.snapshot, for: name)
        }
    }

    private func recordUserTabSelection(onRight: Bool? = nil) {
        tabStore.pendingPaneSelection = nil
        guard
            coordinator.workspaceRecoveryReady, coordinator.workspaceRecovery?.phase != .restoring,
            let session = selectedRemoteRoom?.sessionName ?? currentLocalRoom()?.sessionName else { return }
        tabStore.userDidSelectTab(hostID: selectedRemoteRoom?.hostId, session: session, onRight: onRight)
    }

    private func applyRecoveredWorkspacePresentation() {
        guard
            coordinator.workspaceRecoveryReady,
            let selection = tabStore.restoredSelection else { return }
        if let hostID = selection.hostID {
            selectedWindow = nil
            selectedRemoteRoom = .init(hostId: hostID, hostName: settings.pairedHosts.first { $0.id == hostID }?.displayName ?? hostID, sessionName: selection.sessionName)
            selectedRemoteWindowId = remoteRoomWindows(hostId: hostID, sessionName: selection.sessionName).first { $0.stableId == selection.windowID }?.id
            tabStore.recoverySelection = selection
            tabStore.restoredSelection = nil
            return
        }
        guard
            tmuxService.sessions.contains(where: { $0.sessionName == selection.sessionName }) else { return }
        selectedRemoteRoom = nil
        selectedLocalRoomName = selection.sessionName
        selectedWindow = tmuxService.windows.first { $0.sessionName == selection.sessionName && $0.stableId == selection.windowID }
        for (name, saved) in tabStore.recoveryFileTrees {
            if fileBrowserStates[name] == nil {
                fileBrowserStates[name] = FileBrowserState()
            }
            fileBrowserStates[name]?.sidebarWidth = saved.sidebarWidth
        }
        for (name, path) in tabStore.recoveryGitPaths {
            ensureGitStore(sessionName: name, directoryPath: path)
        }
        tabStore.recoverySelection = selection
        tabStore.restoredSelection = nil
        repairWorkspaceSelection()
    }

    private func repairWorkspaceSelection() {
        if let remote = selectedRemoteRoom {
            reconcileRemoteRightPaneSelection(
                hostId: remote.hostId,
                sessionName: remote.sessionName,
                sessionWindows: selectedRemoteRoomWindows
            )
            selectedRemoteWindowId = selectedRemoteWindow?.id
        } else if let session = currentLocalRoom() {
            reconcileRightPaneSelection(sessionName: session.sessionName)
        }
    }

    private func repairTransferredResource(hostID: String?, sessionName: String, wasSelectedRight: Bool) {
        if let hostID {
            reconcileRemoteRightPaneSelection(
                hostId: hostID, sessionName: sessionName,
                sessionWindows: remoteRoomWindows(hostId: hostID, sessionName: sessionName),
                userInitiated: true, recordRightSelection: wasSelectedRight
            )
        } else {
            reconcileRightPaneSelection(sessionName: sessionName, syncCollapse: true, recordRightSelection: wasSelectedRight)
        }
    }

    private func repairLocalLeftSelection(sessionName: String, followsActive: Bool = false) {
        selectedLocalRoomName = sessionName
        detachedWorkspace?.sessionName = sessionName
        let windows = visibleLocalRoomWindows(sessionName: sessionName)
        let tabs = roomFileTabsStates[sessionName]
        let id = WorkspaceTerminalSelection.leftWindowID(
            current: selectedWindow?.stableId, orderedIDs: windows.map(\.stableId),
            activeID: windows.first(where: \.isWindowActive)?.stableId,
            rightSide: tabs?.rightSideWindowIds ?? [], followsActive: followsActive && detachedWorkspace == nil,
            owns: { ownsTerminal(hostID: nil, windowID: $0) }
        )
        selectedWindow = windows.first { $0.stableId == id }
        tabs?.repairLeftContent(hasTerminal: selectedWindow != nil)
    }

    private func tabContext(hostID: String?, session: String) -> WorkbenchTabContext {
        let destination = detachedWorkspace?.id
        let workspaces = coordinator.detachedWindows
        var context = WorkbenchTabContext(workspaceID: destination, hostID: hostID, sessionName: session, onRejected: {
            rejectedTabDropID = UUID()
        }, canTransfer: { drag in
            workspaces.canTransfer(drag, to: destination, session: terminalSession)
        }) { drag, placement, right in
            let tabs = tabStore.tabs(hostID: hostID, session: session)
            let shared = sharedTabLayout(hostID: hostID, session: session, incoming: drag)
            let finish: @MainActor (Bool) -> Bool = { local in
                guard workspaces.transfer(drag, to: destination, session: terminalSession) else { return false }
                tabStore.userDidSelectTab(hostID: hostID, session: session, onRight: right)
                if local, case let .group(targets) = placement {
                    _ = tabs.mergeTab(drag.tab, into: targets, visible: tabs.tabOrder)
                }
                tabs.recordTabDrop(drag.tab, at: placement)
                if let hostID, destination == nil, let id = drag.tab.windowId {
                    let windows = remoteRoomWindows(hostId: hostID, sessionName: session)
                    tabs.placeRemoteTerminal(id, onRight: right, sessionWindowIDs: windows.map(\.stableId))
                    if !right {
                        selectTerminalWindow(stableId: id)
                    }
                    reconcileRemoteRightPaneSelection(hostId: hostID, sessionName: session, sessionWindows: windows, userInitiated: true)
                } else if hostID == nil, detachedWorkspace == nil, let id = drag.tab.windowId {
                    placeLocalTerminal(id, onRight: right, activate: !right, sessionName: session, tabs: tabs)
                } else if right {
                    tabs.rightSide.insert(drag.tab)
                    tabs.selectedRight = drag.tab
                } else {
                    switch drag.tab {
                    case let .window(id): selectTerminalWindow(stableId: id)
                    case let .file(id):
                        tabs.selectedFileTabId = id
                        tabs.selectedBrowserTabId = nil
                    case let .browser(id):
                        tabs.selectedBrowserTabId = id
                        tabs.selectedFileTabId = nil
                    default: break
                    }
                }
                if hostID == nil, destination == nil, case .file = drag.tab {
                    rememberFolderForOpenFile(drag.tab, sessionName: session, tabs: tabs, layoutChanged: true)
                }
                coordinator.agentBrowser.register(agentBrowserWorkspace)
                return true
            }
            let order = tabs.tabOrder.filter { tab in
                tab.windowId.map { ownsTerminal(hostID: hostID, windowID: $0) } ?? true
            }
            if shared?.drop(drag.tab, at: placement, order: order, onSuccess: { _ = finish(false) }) == true {
                return true
            }
            return finish(true)
        }
        let ids: [String]
        if let hostID {
            ids = remoteRoomWindows(hostId: hostID, sessionName: session).map(\.stableId)
        } else {
            ids = tmuxService.windows.filter { $0.sessionName == session }.map(\.stableId)
        }
        let anchor = ids.compactMap { DetachedTerminalTarget(hostID: hostID, windowID: $0) }.first
        if anchor != nil || hasIndependentResources(hostID: hostID, sessionName: session) {
            if detachedWorkspace != nil {
                context.returnToMain = { drag in
                    guard
                        drag.workspaceID == detachedWorkspace?.id,
                        coordinator.detachedWindows.returnToMain(drag, anchor: anchor, session: terminalSession) else { return }
                    openWindow(id: "panes")
                    coordinator.detachedWindows.focusNativeWindow(workspaceID: nil)
                }
            }
            context.detach = { drag, point in
                guard
                    drag.workspaceID == detachedWorkspace?.id,
                    let workspace = coordinator.detachedWindows.detach(drag, anchor: anchor, position: point, session: terminalSession) else { return }
                openWindow(id: "detached-terminal", value: workspace.id)
            }
        }
        context.roomMoveOptions = roomMoveOptions(for:)
        context.sharedTabLayout = sharedTabLayout(hostID: hostID, session: session)
        context.sourcePaneGroup = { drag in
            coordinator.detachedWindows.store(for: drag.workspaceID)?.existing(hostID: hostID, session: session)?
                .groupID(for: drag.tab)?.autoGroupKey
        }
        context.sourcePaneID = { drag in
            coordinator.detachedWindows.store(for: drag.workspaceID)?.existing(hostID: hostID, session: session)?
                .resourceKind(for: drag.tab)?.autoGroupKey
        }
        context.incomingSharedTabID = workspaces.sharedResourceTabID(for:)
        return context
    }

    private func sharedTabLayout(
        hostID: String?, session: String, incoming: WorkbenchTabDrag? = nil,
        localSnapshot: (layouts: [UUID: RoomTabLayout], windows: [LocalTmuxWindow])? = nil
    ) -> SharedWorkbenchTabLayout? {
        let tabs: RoomFileTabsState?
        let layouts: [UUID: RoomTabLayout]
        let windows: [(String, WorkspacePaneIdentity)]
        let resources: [ResourceRoom]
        let sourcePanes: [RoomTabID: String]
        let paneOrder = ResourceTabKind.canonicalGroupKeys
        if let hostID {
            guard let store = coordinator.remoteRoomStore, let shared = store.roomTabLayoutsByHost[hostID] else { return nil }
            layouts = shared
            resources = store.resourceRoomsByHost[hostID] ?? []
            let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient
            sourcePanes = Dictionary(
                (client?.fileTabs ?? []).map { (RoomTabID.file($0.id), ResourceTabKind.files.autoGroupKey) }
                    + (client?.browserTabs ?? []).map { (RoomTabID.browser($0.id), ResourceTabKind.browser.autoGroupKey) }
                    + (client?.simulatorTabs ?? []).map { (RoomTabID.browser($0.id), ResourceTabKind.simulator.autoGroupKey) },
                uniquingKeysWith: { first, _ in first }
            )
            let sessionWindows = remoteRoomWindows(hostId: hostID, sessionName: session)
            windows = sessionWindows.compactMap { window in
                window.panes.first?.workspaceIdentity.map { (window.stableId, $0) }
            }
            tabs = remoteRoomTabsStates[remoteTabsKey(hostId: hostID, sessionName: session)]
        } else {
            layouts = localSnapshot?.layouts ?? coordinator.sharedSessionTabLayouts
            resources = coordinator.resourceRooms.sessions
            sourcePanes = Dictionary(
                coordinator.hostFileTabs.tabs.map { (RoomTabID.file($0.id), ResourceTabKind.files.autoGroupKey) }
                    + coordinator.agentBrowser.sharedBrowserTabs.map { (RoomTabID.browser($0.id), ResourceTabKind.browser.autoGroupKey) }
                    + coordinator.agentSimulator.sharedSimulatorTabs.map { (RoomTabID.browser($0.id), ResourceTabKind.simulator.autoGroupKey) },
                uniquingKeysWith: { first, _ in first }
            )
            let sessionWindows = localSnapshot?.windows ?? self.windows(forSession: session)
            windows = sessionWindows.compactMap { window in
                window.panes.first?.workspaceIdentity.map { (window.stableId, $0) }
            }
            tabs = roomFileTabsStates[session]
        }
        guard let sessionID = resources.first(where: { $0.name == session })?.id ?? windows.first?.1.sessionID else { return nil }
        var ids: [TabDragPayload: RoomTabID] = [:]
        for (route, identity) in windows where identity.sessionID == sessionID {
            ids[.window(route)] = .window(identity.windowID)
        }
        for (id, file) in tabs?.directoryTabs ?? [:] where file.hostTab != nil {
            ids[.file(id)] = .file(id)
        }
        for tab in tabs?.openBrowserTabs ?? [] where tab.isTransient && !tab.isViewerLocal {
            ids[.browser(tab.id)] = .browser(tab.id)
        }
        if let incoming, let id = coordinator.detachedWindows.sharedResourceTabID(for: incoming) {
            ids[incoming.tab] = id
        }
        let fallbackLayout = RoomTabLayout(
            supportsGroupReordering: hostID == nil ? true : nil,
            supportsResourceKindGroups: hostID == nil ? true : nil
        )
        return SharedWorkbenchTabLayout(snapshot: .init(ids: ids, layout: layouts[sessionID] ?? fallbackLayout, sourcePanes: sourcePanes, paneOrder: paneOrder)) { edit, initialOrder, visibleWindows, affected, onSuccess in
            let localGroups = tabs?.manualTabGroups.filter { affected.contains($0.key) } ?? [:]
            Task {
                do {
                    let request = EditRoomTabLayout(sessionID: sessionID, edit: edit, initialOrder: initialOrder, visibleWindows: visibleWindows, initialOrderRevision: initialOrder.map { _ in layouts[sessionID]?.revision ?? 0 })
                    if let hostID {
                        guard let connection = coordinator.viewerConnectionManager?.connection(for: hostID) else {
                            throw FileBrowserError.message("The Host is disconnected.")
                        }
                        let response = try await connection.sendCommand(request, paneId: "").get()
                        guard response.success else { throw FileBrowserError.message(response.error ?? "Could not update the tab layout.") }
                    } else {
                        try await coordinator.editRoomTabLayout(request)
                    }
                    for (tab, id) in localGroups where tabs?.manualTabGroups[tab] == id {
                        tabs?.manualTabGroups.removeValue(forKey: tab)
                    }
                    if let tabs, !localGroups.isEmpty {
                        tabs.reconcileLocalTabGroups(visible: tabs.tabOrder)
                    }
                    onSuccess()
                } catch { attachError = error.localizedDescription }
            }
        }
    }

    private func claimBrowser(_ id: UUID, hostID: String?, session: String, windowID: String?) {
        let owner = coordinator.detachedWindows.browserOwner(hostID: hostID, session: session, id: id, windowID: windowID)
        guard owner != detachedWorkspace?.id else { return }
        let drag = WorkbenchTabDrag(workspaceID: owner, hostID: hostID, sessionName: session, tab: .browser(id))
        coordinator.detachedWindows.transfer(drag, to: detachedWorkspace?.id, session: terminalSession)
        coordinator.agentBrowser.register(agentBrowserWorkspace)
    }

    private func hasDetachedTabs(hostID: String?, session: String) -> Bool {
        coordinator.detachedWindows.workspaces.values.contains { workspace in
            workspace.hostID == hostID && (
                workspace.tabs.existing(hostID: hostID, session: session) != nil
                    || workspace.members.contains { terminalSession($0) == session }
            )
        }
    }

    /// Selection state: either a local window or a remote session (hostId + sessionName)
    @State private var selectedWindow: LocalTmuxWindow?
    @State private var selectedLocalRoomName: String?
    @State private var terminalQuickActions = TerminalQuickActionRouter()
    @State private var remoteTerminalViews = RemoteTerminalViewCache()
    @State private var chatPresentation = AgentChatPresentation()
    @State private var agentBrowserWorkspace = AgentBrowserWorkspace()
    @State private var simulatorWorkspace = SimulatorWorkspace()
    @State private var selectedRemoteRoom: RemoteRoomSelection?
    @State private var selectedRemoteWindowId: String?
    @State private var localSessionRenameRequest: String?
    @State private var attachError: String?
    @State private var approvingHookPanes: Set<String> = []
    @State private var hookTrustMessage: String?
    @State private var pendingFileLink: TerminalFileLinkRequest?
    @State private var pendingRoomFileLink: WorkspaceRoomPendingFileLink?
    @State private var artifactPreviewWindow: TerminalArtifactPreviewWindowController?
    @State private var browserOpenTask: Task<Void, Never>?
    @State private var filesOpenTask: Task<Void, Never>?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var sidebarVisibilityState = MainSidebarVisibilityState()
    @State private var projects: [AgentProject] = []
    @State private var isLoadingProjects = false
    @State private var creatingSelection: NewRoomCreatingState?
    @State private var isCreatingAgentTab = false
    @State private var isCreatingTerminal = false
    @State private var showingNewTabMenu = false
    @State private var showingRoomSwitcher = false
    @State private var movingAgentTab = false
    @State private var pendingRoomMove: (options: AgentTabMoveOptions, pairID: String?)?
    @State private var moveRoomName = ""
    @State private var pendingNewWorkspaceRoomMember: (hostID: UUID, paneID: UUID)?
    @State private var newWorkspaceRoomMemberName = ""
    @State private var pendingAgentFork: AgentForkConfiguration?
    @State private var quickForkProgress: QuickForkProgressState?
    @State private var quickForkTracking: QuickForkTracking?
    @State private var quickForkUserNavigationRevision = 0

    private var isQuickForkPending: Bool {
        quickForkProgress?.isForking == true
    }

    private func noteQuickForkUserNavigation() {
        guard quickForkTracking?.isInFlight == true else { return }
        quickForkUserNavigationRevision &+= 1
        quickForkTracking?.markUserInterrupted()
    }

    private var quickForkObservedSnapshot: QuickForkInteractionSnapshot? {
        guard quickForkTracking?.isInFlight == true else { return nil }
        return currentQuickForkInteractionSnapshot()
    }

    @State private var pendingTerminalRename: (@MainActor (String) -> Void)?
    @State private var terminalRenameName = ""
    @State private var renameSyncNotice: AgentSessionRenameNotice?
    @State private var retryingRenameSync = false
    @State private var restartingAgents: Set<PaneKey> = []
    @State private var pendingTerminalAgent: NewAgentTabConfiguration?
    @State private var pendingTerminalPhotos: TerminalPhotoDestination?
    @State private var terminalPhotosAreSubmitting = false
    @State private var showingNewLocalRoom = false
    @State private var sidebarClockNow = Date()
    @State private var sidebarCycleSession: SidebarRoomCycling.CycleSession?
    @State private var detailPaneSize: CGSize = .zero
    @State private var automaticTabFit = TerminalTabFit()
    @State private var closeConfirmation: CloseConfirmation?
    @State private var logoutConfirmation: AgentLogoutConfirmation?

    @State private var showingDisconnectConfirmation = false

    /// The local session whose info sheet is open, keyed by its agent pane id.
    /// The sheet reads live state from `windowManager.paneStates[id]`, so the
    /// recap / token counts keep updating while it's open.
    @State private var roomInfoSheet: RoomInfoSheetTarget?

    /// Tracks active session pane IDs for detecting section changes
    @State private var trackedActiveSessionPaneIds: Set<String> = []
    /// ID to scroll to in the sidebar when a window moves between sections
    @State private var scrollToWindowId: String?

    /// Global frames let the remote Host drag handle resolve a destination
    /// without relying on data-drop support from `List` section headers.
    @State private var remoteHostHeaderFrames = SidebarFrameCache()
    @State private var remoteHostDragSourceID: String?
    @State private var remoteHostDropTargetID: String?

    /// Debounces shared terminal-layout publication while the divider moves.
    @State private var sharedLayoutSyncTask: Task<Void, Never>?

    /// Window IDs that have the file browser tab active (persists across tab/session switches)
    @State private var fileBrowserActiveWindowIds: Set<String> = []
    /// Cached file browser state per session name (tree, selection, sidebar width).
    /// Keyed by session, not window, so the explorer's selection/expansion/scroll
    /// state survives switching between windows in the same session — `loadTree`
    /// already invalidates and rebuilds the tree when `directoryPath` changes,
    /// and stale selections are cleared in that path.
    @State private var fileBrowserStates: [String: FileBrowserState] = [:]
    /// Cached open-file-tab strip per session (keyed by `sessionName`).
    private var roomFileTabsStates: [String: RoomFileTabsState] {
        get { tabStore.local }
        nonmutating set { tabStore.local = newValue }
    }

    /// Client-private file/browser tabs per remote session. A typed key keeps
    /// identical session names on different Hosts isolated.
    private var remoteRoomTabsStates: [RemoteRoomTabsKey: RoomFileTabsState] {
        get { tabStore.remote }
        nonmutating set { tabStore.remote = newValue }
    }

    /// Cached GitWorkbench store per session name, paired with the repository
    /// path it was built for so a working-directory change rebuilds it.
    /// Retaining the store keeps the git UI state (selected workspace view,
    /// file, diff) across tab/session switches, like `fileBrowserStates`.
    @State private var gitWorkbenchStores: [String: GitStoreEntry] = [:]

    /// Vends the GitWorkbench provider (live `git` CLI, or a stable mock under
    /// `--e2e-test`). Read here to build per-session stores on demand.
    @Dependency(GitWorkbenchProviderClient.self) private var gitProviderClient

    /// UserDefaults-backed preferences (in-memory under E2E). Passed into each
    /// session's GitWorkbench config so the package can persist the diff style and
    /// column widths through the host (it never touches `UserDefaults` itself).
    @Dependency(PreferencesService.self) private var preferences

    /// In-flight terminal-link confirmation, shown when
    /// `settings.browserLinkBehavior == .ask` and the user clicks a web URL.
    @State private var pendingBrowserURLPrompt: PendingBrowserURLPrompt?

    /// Per-folder workbench persistence (see
    /// `docs/folder-layout-persistence-plan.md`). Restores open file/browser
    /// tabs + split layout when a session is first viewed.
    @Dependency(LayoutStore.self) private var layoutStore
    /// Layout pruning must finish before either the private workbench or the
    /// Host-owned terminal layout reads from disk. This also gives a cold-start
    /// Viewer a precise intermediate state: no per-session layout means
    /// "initializing", never "unsplit".
    @State private var isLayoutStoreReady = false
    /// Sessions whose workbench has already been seeded from persisted layout
    /// this app run, so seeding happens at most once per session (and re-fires
    /// for a recycled session name only after cleanup clears it).
    private var seededFolders: [String: String] {
        get { mainTabStore.seededFolders }
        nonmutating set { mainTabStore.seededFolders = newValue }
    }

    /// Sessions currently waiting on the layout store. Auto-save must not run
    /// until that read completes, or an early shared terminal snapshot can
    /// overwrite the private file/browser layout we are about to restore.
    @State private var seedingSessions: Set<String> = []
    /// Last observed live layout, used to detect changes even when the active folder changes.
    @State private var lastObservedLayouts: [String: (
        folder: String, liveLayout: SavedFolderLayout, tabFolders: [TabDragPayload: Set<String>]
    )] = [:]

    /// Capture the edit before another folder changes the live selection or split.
    private var pendingFolderLayouts: [String: [String: PendingFolderLayout]] {
        get { mainTabStore.pendingFolderLayouts }
        nonmutating set { mainTabStore.pendingFolderLayouts = newValue }
    }

    /// In-flight save per session, chained so rapid writes for the same session
    /// reach the store in order (avoids a stale older snapshot landing last).
    @State private var pendingLayoutSaves: [String: Task<Void, Never>] = [:]

    /// Remote counterparts of the three bookkeeping dictionaries above, keyed by
    /// `(hostId, sessionName)` so a viewer persists each remote session's
    /// private browser-tab layout the same way local sessions persist theirs
    /// (issue #608 — Scope A, viewer-local). Kept parallel to (not merged with)
    /// the local dictionaries so a remote session name can't collide with a
    /// local one, and so the host-keyed lifecycle (cleared on unpair) stays
    /// independent of the local session-name lifecycle.
    @State private var seededRemoteSessions: Set<RemoteRoomTabsKey> = []
    /// Remote sessions currently awaiting their persisted browser layout. This
    /// prevents the auto-save loop from treating a terminal-only intermediate
    /// state as the completed Viewer workbench.
    @State private var seedingRemoteSessions: [RemoteRoomTabsKey: UUID] = [:]
    @State private var lastPersistedRemoteLayouts: [RemoteRoomTabsKey: SavedFolderLayout] = [:]
    @State private var pendingRemoteLayoutSaves: [RemoteRoomTabsKey: Task<Void, Never>] = [:]
    @State private var workflowAgentOpenError: String?
    @State private var openingWorkflowAgent = false

    enum CloseTabRoute: Equatable {
        case closeWorkflowPanel
        case closeNotesPanel
        case closeArchivedPanel
        case dismissRoomPicker
        case closeKeyWindowSheet
        case forwardToKeyWindow
        case closeMainWindowTab
        case ignore
    }

    private struct WorkflowDetailSyncSnapshot: Equatable {
        let availableRoutes: [String]
        let hostRoute: String?
        let detail: AgentWorkflowNavigation.Destination?
        let requestToken: Int
    }

    static func allowsRoomWorkspaceActions(
        hasDetachedWorkspace _: Bool,
        mainSidebarTab _: AppCoordinator.MainSidebarTab
    ) -> Bool {
        // Left sidebar tabs only switch the sidebar column; the right-hand
        // Room workbench always remains visible and interactive.
        true
    }

    static func nextWorkflowsSidebarState(
        columnVisibility: NavigationSplitViewVisibility,
        currentTab: AppCoordinator.MainSidebarTab
    ) -> (columnVisibility: NavigationSplitViewVisibility, tab: AppCoordinator.MainSidebarTab) {
        if columnVisibility == .detailOnly {
            return (.all, .workflows)
        }
        return (columnVisibility, currentTab == .workflows ? .rooms : .workflows)
    }

    static func resolveCloseTabRoute(
        keyWindow: NSWindow?,
        mainWindow: NSWindow?,
        workflowPanel: NSWindow?,
        notesPanel: NSWindow?,
        archivedPanel: NSWindow?,
        isPresentingRoomPicker: Bool
    ) -> CloseTabRoute {
        if let keyWindow, let workflowPanel, keyWindow === workflowPanel {
            return workflowPanel.attachedSheet == nil ? .closeWorkflowPanel : .ignore
        }
        if WorkflowDetailPanelController.windowBelongsToPanel(keyWindow, panel: workflowPanel) {
            return .closeKeyWindowSheet
        }
        if let keyWindow, let notesPanel, keyWindow === notesPanel {
            return notesPanel.attachedSheet == nil ? .closeNotesPanel : .ignore
        }
        if WorkflowDetailPanelController.windowBelongsToPanel(keyWindow, panel: notesPanel) {
            return .closeKeyWindowSheet
        }
        if let keyWindow, let archivedPanel, keyWindow === archivedPanel {
            return archivedPanel.attachedSheet == nil ? .closeArchivedPanel : .ignore
        }
        if WorkflowDetailPanelController.windowBelongsToPanel(keyWindow, panel: archivedPanel) {
            return .closeKeyWindowSheet
        }
        if let keyWindow, let mainWindow, keyWindow !== mainWindow {
            if isPresentingRoomPicker, keyWindow.sheetParent === mainWindow {
                return .dismissRoomPicker
            }
            if keyWindow.sheetParent === mainWindow {
                return .closeKeyWindowSheet
            }
            return .forwardToKeyWindow
        }
        if mainWindow?.attachedSheet != nil {
            return isPresentingRoomPicker ? .dismissRoomPicker : .ignore
        }
        if isPresentingRoomPicker {
            return .dismissRoomPicker
        }
        return .closeMainWindowTab
    }

    private var isRoomWorkspaceVisible: Bool {
        // Environment key `.isRoomWorkspaceVisible` MUST stay `true` in Project mode too,
        // because `AgentChatPane`, `TerminalContainerView`, `RemoteTerminalContainerView`,
        // and `VisiblePaneAttentionModifier` use it to enable hit-testing & attention clearing (#10).
        true
    }

    private var activeWorkspaceRoomID: UUID? {
        guard detachedWorkspace == nil, case let .room(id) = coordinator.activeWorkspaceMode else {
            return nil
        }
        return id
    }

    private var isDirectorySessionDetailActive: Bool {
        activeWorkspaceRoomID == nil
    }

    private var workflowDetailSyncSnapshot: WorkflowDetailSyncSnapshot {
        let available = workflowEndpoints()
        let availableRoutes = Set(available.map(\.id))
        let selectedRoute = AgentWorkflowRouteResolution.resolvedHostRoute(
            in: available,
            navigation: coordinator.workflowNavigation
        )
        let detail = AgentWorkflowRouteResolution.resolvedSplitDetail(
            for: selectedRoute,
            availableRoutes: availableRoutes,
            navigation: coordinator.workflowNavigation
        )
        return WorkflowDetailSyncSnapshot(
            availableRoutes: available.map(\.id),
            hostRoute: selectedRoute,
            detail: detail,
            requestToken: coordinator.workflowNavigation.detailPresentationRequestToken
        )
    }

    private func syncWorkflowDetailPanel(_ snapshot: WorkflowDetailSyncSnapshot) {
        guard detachedWorkspace == nil else { return }
        let available = workflowEndpoints()
        let availableRoutes = Set(available.map(\.id))
        coordinator.reconcileRemovedWorkflowHosts(
            availableRoutes: availableRoutes,
            fallbackRoute: snapshot.hostRoute
        )
        let currentHostRoute = AgentWorkflowRouteResolution.resolvedHostRoute(
            in: available,
            navigation: coordinator.workflowNavigation
        )
        let resolvedDetail = AgentWorkflowRouteResolution.resolvedSplitDetail(
            for: currentHostRoute,
            availableRoutes: availableRoutes,
            navigation: coordinator.workflowNavigation
        )
        workflowDetailPanel.sync(
            detail: resolvedDetail,
            hostRoute: currentHostRoute,
            requestToken: coordinator.workflowNavigation.detailPresentationRequestToken,
            navigation: coordinator.workflowNavigation
        ) {
            AnyView(
                AgentWorkflowDetailPaneView(
                    endpoints: workflowEndpoints,
                    openAgent: openWorkflowAgent,
                    createAgent: createWorkflowAgent,
                    navigation: coordinator.workflowNavigation
                )
                .environment(coordinator.workspaceRoomStore)
                .environment(\.agentChatVoiceCorrection, settings.voiceCorrection)
            )
        }
    }

    private func ensureWorkflowsHostRoute() {
        if coordinator.workflowNavigation.path.isEmpty {
            coordinator.workflowNavigation.openHost(
                route: selectedRemoteRoom?.hostId ?? "local",
                source: .userSelection
            )
        }
    }

    private func toggleOrRevealWorkflowsSidebar() {
        let next = Self.nextWorkflowsSidebarState(
            columnVisibility: columnVisibility,
            currentTab: coordinator.mainSidebarTab
        )
        columnVisibility = next.columnVisibility
        sidebarVisibilityState.isVisible = next.columnVisibility != .detailOnly
        if next.tab == .workflows {
            ensureWorkflowsHostRoute()
        }
        coordinator.mainSidebarTab = next.tab
    }

    @ViewBuilder private var workspaceContent: some View {
        if detachedWorkspace != nil {
            detailPaneWithOverlays
                .environment(\.isRoomWorkspaceVisible, true)
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { detailPaneSize = $0 }
        } else {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                MainSidebarColumn(
                    coordinator: coordinator,
                    visibilityState: sidebarVisibilityState,
                    workflowSummary: { globalWorkflowSummary },
                    ensureWorkflowsRoute: {
                        if coordinator.workflowNavigation.path.isEmpty {
                            coordinator.workflowNavigation.openHost(
                                route: selectedRemoteRoom?.hostId ?? "local",
                                source: .userSelection
                            )
                        }
                    },
                    rooms: { sidebarContent },
                    workflows: {
                        AgentWorkflowSidebarListView(
                            endpoints: workflowEndpoints,
                            openAgent: openWorkflowAgent,
                            createAgent: createWorkflowAgent,
                            navigation: coordinator.workflowNavigation,
                            isActive: { [coordinator, sidebarVisibilityState] in
                                sidebarVisibilityState.isVisible && coordinator.mainSidebarTab == .workflows
                            }
                        )
                    }
                )
                .background(
                    reduceTransparency
                        ? settings.theme.sidebarBackgroundColor
                        : settings.theme.sidebarBackgroundColor.opacity(0.45)
                )
            } detail: {
                detailPaneWithOverlays
                    .environment(\.isRoomWorkspaceVisible, true)
                    .background(settings.theme.workspaceBackgroundColor)
                    .onGeometryChange(for: CGSize.self) { proxy in
                        proxy.size
                    } action: { newSize in
                        if detailPaneSize != newSize {
                            detailPaneSize = newSize
                        }
                    }
            }
            .navigationSplitViewStyle(.balanced)
            .onChange(of: columnVisibility, initial: true) { _, newValue in
                let visible = newValue != .detailOnly
                if sidebarVisibilityState.isVisible != visible {
                    sidebarVisibilityState.isVisible = visible
                }
            }
            .onChange(of: coordinator.revealMainSidebarRequest) { _, _ in
                if columnVisibility == .detailOnly {
                    columnVisibility = .all
                }
            }
            .modifier(ObservedChangeModifier(value: { workflowDetailSyncSnapshot }, initial: true) { _, snapshot in
                syncWorkflowDetailPanel(snapshot)
            })
            .alert("Could not open Agent", isPresented: Binding(
                get: { workflowAgentOpenError != nil },
                set: {
                    if !$0 {
                        workflowAgentOpenError = nil
                    }
                }
            )) {
                Button("OK") { workflowAgentOpenError = nil }
            } message: { Text(workflowAgentOpenError ?? "") }
        }
    }

    private func workflowEndpoints() -> [AgentWorkflowEndpoint] {
        [coordinator.localWorkflowEndpoint()] + settings.pairedHosts.map {
            .remote($0, manager: coordinator.viewerConnectionManager)
        }
    }

    private func createWorkflowAgent(route: String, hostID: UUID) async throws -> AgentWorkflowAgentCreation {
        if route == "local" {
            return try await coordinator.workflowAgentCreation(hostID: hostID)
        }
        guard let store = coordinator.remoteRoomStore else { throw AgentWorkflowError("The Host is unavailable.") }
        return try .remote(
            hostID: hostID,
            pairID: route,
            connection: coordinator.viewerConnectionManager?.connection(for: route),
            store: store
        )
    }

    private func openWorkflowAgent(host: String, instance: AgentWorkflowInstance) {
        guard !openingWorkflowAgent, let endpoint = workflowEndpoints().first(where: { $0.id == host }) else { return }
        openingWorkflowAgent = true
        Task {
            defer { openingWorkflowAgent = false }
            do {
                let targetRoute: String
                if instance.hostID == coordinator.workspaceRecovery?.hostID {
                    targetRoute = "local"
                } else if
                    let matchedRemote = settings.pairedHosts.first(where: {
                        coordinator.remoteRoomStore?.workspaceCatalogsByHost[$0.id]?.scope.hostID == instance.hostID
                    }) {
                    targetRoute = matchedRemote.id
                } else if host != "local" {
                    throw AgentWorkflowError("This Agent runs on another Host that is not paired with this Mac. Pair directly with that Host to open its terminal, or view its outputs in this workflow run.")
                } else {
                    targetRoute = host
                }

                let current: AgentWorkflowInstance = if targetRoute == host {
                    try await endpoint.currentInstance(instance)
                } else if let targetEndpoint = workflowEndpoints().first(where: { $0.id == targetRoute }), targetEndpoint.isReady {
                    (try? await targetEndpoint.currentInstance(instance)) ?? instance
                } else {
                    instance
                }

                let pane: PaneState? = if targetRoute == "local" {
                    windowManager.paneStates[current.paneID]
                } else {
                    coordinator.remoteRoomStore?.paneState(for: current.paneID, hostId: targetRoute)
                }
                guard
                    let pane, current.workspacePane.isSamePane(as: pane.workspaceIdentity),
                    targetRoute == "local" || coordinator.remoteRoomStore?.workspaceCatalogsByHost[targetRoute]?.scope.hostID == current.hostID else {
                    throw AgentWorkflowError("Waiting for the Host’s current terminal layout. Try again.")
                }
                coordinator.routeToWorkflowAgentPane(
                    host: targetRoute,
                    pane: pane,
                    openPanesWindow: { openWindow(id: "panes") },
                    openDetachedWindow: { openWindow(id: "detached-terminal", value: $0) }
                )
            } catch {
                workflowAgentOpenError = error.localizedDescription
            }
        }
    }

    private var fileLinkWorkspace: some View {
        let tabs = currentRoomTabs
        return workspaceContent
            .background(WorkbenchWindowRegistration(
                workspaceID: detachedWorkspace?.id,
                windows: coordinator.detachedWindows,
                diagnosticContext: AppKitWindowDiagnosticContext(
                    kind: detachedWorkspace == nil ? .main : .detached,
                    connection: coordinator.connectedViewerManager?.combinedState ?? .disconnected,
                    paired: settings.isPaired,
                    remote: selectedRemoteRoom != nil,
                    split: tabs?.isSplit == true,
                    browserSelected: tabs?.selectedBrowserTabId != nil,
                    fileSelected: tabs?.selectedFileTabId != nil,
                    rightPaneFocused: tabs?.isRightPaneFocused == true,
                    rightBrowserSelected: tabs?.selectedRight?.kind == .browser,
                    orderedTabCount: tabs?.tabOrder.count ?? 0,
                    browserTabCount: tabs?.openBrowserTabs.count ?? 0,
                    fileTabCount: tabs?.openFileTabs.count ?? 0
                )
            ))
            .environment(coordinator.workspaceRoomStore)
            .environment(\.workbenchWindowID, detachedWorkspace?.id)
            .environment(\.terminalQuickActions, terminalQuickActions)
            .environment(\.remoteTerminalViewCache, remoteTerminalViews)
            .environment(\.agentChatPresentation, chatPresentation)
            .environment(\.agentChatEnabled, settings.experimentalAgentChatEnabled)
            .environment(\.agentModelSwitches, coordinator.agentModelSwitches)
            .environment(\.agentChatQuickPhrases, settings.quickPhrases)
            .environment(\.agentChatVoiceCorrection, settings.voiceCorrection)
            .environment(\.agentWorkflowNavigation, coordinator.workflowNavigation)
            .environment(\.openWorkflowsWindow) {
                coordinator.openMainWorkflows(source: .userSelection, openWindow: openWindow)
            }
            .environment(\.terminalViewportInteraction, fitTerminalOnInteraction)
            .environment(\.terminalContentMenu, terminalContentMenuItems)
            .environment(\.agentManagementMenu, agentManagementMenuItems)
            .environment(\.openTerminalFileLink) { request in pendingFileLink = request }
            .terminalFileLinkTask($pendingFileLink) { request in
                await openTerminalFile(request)
            }
            .task(id: pendingRoomFileLink?.id) {
                guard let pending = pendingRoomFileLink else { return }
                await openTerminalFile(pending.request, roomLink: pending)
                if pendingRoomFileLink?.id == pending.id {
                    pendingRoomFileLink = nil
                }
            }
            .onChange(of: activeWorkspaceRoomID) { pendingRoomFileLink = nil }
            .task(id: coordinator.detachedWindows.mainRequest?.id) {
                guard
                    let request = coordinator.detachedWindows.mainRequest,
                    ownsTerminal(hostID: request.target.hostID, windowID: request.target.windowID) else { return }
                await handleDetachedWindowRequest(request)
                if coordinator.detachedWindows.mainRequest?.id == request.id {
                    coordinator.detachedWindows.mainRequest = nil
                }
            }
            .onChange(of: coordinator.detachedWindows.sourcePaneRequest?.id, initial: true) { consumeSourcePaneRequest() }
            .onChange(of: selectedWindow?.id) { pendingFileLink = nil }
            .onChange(of: selectedRemoteWindowId) { pendingFileLink = nil }
            .onChange(of: selectedRemoteRoom) { pendingFileLink = nil }
            .onDisappear {
                remoteTerminalViews.removeAll()
                artifactPreviewWindow?.close()
                artifactPreviewWindow = nil
            }
            .onChange(of: quickForkObservedSnapshot) { _, snapshot in
                guard let snapshot else { return }
                quickForkTracking?.observe(snapshot)
            }
            .onChange(of: quickForkProgress) { _, progress in
                if progress == nil, quickForkTracking?.isInFlight != true {
                    quickForkTracking = nil
                }
            }
            .onChange(of: automaticTabFitInput) { fitSelectedTerminalIfReady() }
            .onChange(of: coordinator.pendingAgentCLILaunch, initial: true) { launchInstalledAgentIfNeeded() }
            .onChange(of: creatingSelection) { launchInstalledAgentIfNeeded() }
            .onChange(of: appearsActive) {
                guard appearsActive else { return }
                launchInstalledAgentIfNeeded()
                fitSelectedTerminalIfReady()
            }
            .onDisappear { automaticTabFit.cancel() }
    }

    private func launchInstalledAgentIfNeeded() {
        guard
            detachedWorkspace == nil, appearsActive, creatingSelection == nil,
            let pluginID = coordinator.pendingAgentCLILaunch else { return }
        coordinator.pendingAgentCLILaunch = nil
        createNewRoom(request: .directory(
            path: FileManager.default.homeDirectoryForCurrentUser.path,
            pluginID: pluginID,
            worktree: nil,
            providerID: nil
        ))
    }

    private var workspaceChrome: some View {
        VStack(spacing: 0) {
            if detachedWorkspace == nil {
                AgentCLIStartupPrompt()
                WorkspaceNotificationQueueView()
            }
            fileLinkWorkspace
                .fileBrowserCacheMaintenance()
        }
        .modifier(BrowserAnnotationContextModifier { browserAnnotationContext })
        .environment(\.resourceTabActions, resourceTabActions)
        .background(settings.theme.workspaceBackgroundColor)
        .containerBackground(settings.theme.workspaceBackgroundColor, for: .window)
        .toolbarBackground(settings.theme.chromeBackgroundColor, for: .windowToolbar)
        .toolbarBackgroundVisibility(reduceTransparency ? .visible : .automatic, for: .windowToolbar)
        .preferredColorScheme(settings.theme.workspaceColorScheme)
        .foregroundStyle(settings.theme.workspacePrimaryTextColor)
        .tint(settings.theme.workspaceAccentColor)
        .modifier(NavigationTitleModifier { workspaceTitle })
        .toolbar(removing: .title)
        .toolbar {
            toolbarContent
        }
        .modifier(WorkbenchTabDropNotice(presentationID: $rejectedTabDropID))
        .overlay(alignment: .center) {
            if macSwipePreview.direction != 0 {
                HStack(spacing: 6) {
                    if macSwipePreview.direction < 0 {
                        Symbols.chevronLeft.image
                            .font(.caption.weight(.bold))
                    }
                    Text(macSwipePreview.targetTitle ?? (macSwipePreview.direction < 0 ? "Previous Tab" : "Next Tab"))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if macSwipePreview.direction > 0 {
                        Symbols.chevronRight.image
                            .font(.caption.weight(.bold))
                    }
                }
                .foregroundStyle(macSwipePreview.isRubberBanding ? .secondary : (macSwipePreview.isReadyToCommit ? Color.accentColor : Color.primary))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .ctrlxSurface(.floatingPanel, cornerRadius: CtrlxCornerRadius.lg)
                .offset(x: reduceMotion ? 0 : macSwipePreview.offset)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.opacity)
            }
        }
        .ctrlxAnimation(.snappy, value: macSwipePreview.direction == 0)
        .sheet(isPresented: $showingRoomSwitcher, onDismiss: presentPendingSwitcherArchivedPreview) {
            let items = roomSwitcherItems(now: max(sidebarClockNow, Date()))
            RoomSwitcherView(
                items: items,
                current: sidebarRoomSelection.wrappedValue,
                onSelect: { selection in
                    guard items.contains(where: { $0.id == selection && $0.isAvailable }) else { return }
                    sidebarRoomSelection.wrappedValue = selection
                },
                searchArchived: { query in
                    await searchArchivedAgentsAcrossHosts(query: query)
                },
                onSelectArchived: { result in
                    pendingSwitcherArchivedPreview = result
                }
            )
        }
        .task(id: showingRoomSwitcher) {
            guard showingRoomSwitcher else { return }
            sidebarClockNow = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { break }
                sidebarClockNow = Date()
            }
        }
        .onChange(of: settings.effectiveSidebarGroupingMode) { _, mode in
            sidebarCycleSession = nil
            if mode == .activityFirst {
                sidebarClockNow = Date()
            }
        }
        .onChange(of: settings.collapsedSidebarHostIDs) {
            sidebarCycleSession = nil
        }
        .onChange(of: settings.isRecentRoomsSectionCollapsed) {
            sidebarCycleSession = nil
        }
        .onChange(of: settings.recentRoomsRetention) {
            sidebarCycleSession = nil
            sidebarClockNow = Date()
        }
        .sheet(isPresented: $showingNewLocalRoom) {
            VStack(spacing: 0) {
                localNewRoomPopover
                HStack {
                    Spacer()
                    Button("Cancel") { showingNewLocalRoom = false }
                        .keyboardShortcut(.cancelAction)
                }
                .padding()
            }
        }
        .sheet(item: $roomAgentCreationTarget) { target in
            VStack(spacing: 0) {
                workspaceRoomNewAgentSheetContent(target: target)
                HStack {
                    Spacer()
                    Button("Cancel") { roomAgentCreationTarget = nil }
                        .keyboardShortcut(.cancelAction)
                }
                .padding()
            }
        }
        .confirmationDialog(
            "Choose Notes Storage Host for “\(pendingNotesHostChoice?.roomName ?? "")”",
            isPresented: Binding(
                get: { pendingNotesHostChoice != nil },
                set: {
                    if !$0, let choice = pendingNotesHostChoice {
                        pendingNotesHostChoice = nil
                        choice.finish(nil)
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            if let choice = pendingNotesHostChoice {
                ForEach(choice.options) { option in
                    Button(option.displayName) {
                        pendingNotesHostChoice = nil
                        choice.finish(option)
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                let choice = pendingNotesHostChoice
                pendingNotesHostChoice = nil
                choice?.finish(nil)
            }
        } message: {
            Text("Notes for this Room will be stored permanently on the chosen Mac on first save. You can access them whenever that Mac is online.")
        }
        .disabled(!coordinator.workspaceRecoveryReady || coordinator.workspaceRecovery?.phase == .restoring)
        .background(WorkspaceRecoveryWindowAnchor(windows: coordinator.detachedWindows, isMain: detachedWorkspace == nil))
        .background(AgentBrowserWorkspaceAnchor(workspace: agentBrowserWorkspace))
        .onChange(of: tabStore.restorationRevision, initial: true) { applyRecoveredWorkspacePresentation() }
        .onChange(of: coordinator.workspaceRecoveryReady) { applyRecoveredWorkspacePresentation() }
        .onChange(of: coordinator.detachedWindows.restoredWindowIDs, initial: true) {
            guard detachedWorkspace == nil else { return }
            let ids = coordinator.detachedWindows.restoredWindowIDs
            coordinator.detachedWindows.restoredWindowIDs = []
            for id in ids {
                openWindow(id: "detached-terminal", value: id)
            }
        }
        .background(SimulatorWorkspaceAnchor(workspace: simulatorWorkspace))
        .onAppear {
            tabStore.capturePresentation = { recordWorkspacePresentation() }
            tabStore.onResourceTransferred = repairTransferredResource
            if let detachedWorkspace {
                detachedWorkspace.onClose = { [weak service = coordinator.agentBrowser, weak workspace = agentBrowserWorkspace, weak simulator = coordinator.agentSimulator, weak simulatorWorkspace] in
                    guard let service, let workspace else { return }
                    service.unregister(workspace)
                    workspace.acceptsPane = { _ in false }
                    workspace.acceptsSession = { _ in false }
                    workspace.acceptsTab = nil
                    workspace.onCreate = { _, _ in }
                    workspace.onChange = { _ in }
                    workspace.onSelect = { _ in }
                    workspace.onClose = { _ in }
                    workspace.onDetach = { _ in }
                    if let simulator, let simulatorWorkspace {
                        simulator.unregister(simulatorWorkspace)
                        simulatorWorkspace.acceptsPane = { _ in false }
                        simulatorWorkspace.acceptsTab = nil
                    }
                }
                if tabStore.restorationRevision == 0 {
                    selectDetachedWorkspace()
                } else {
                    applyRecoveredWorkspacePresentation()
                }
            }
            if detachedWorkspace != nil {
                consumeSourcePaneRequest()
            }
            registerAgentBrowserWorkspace()
            registerSimulatorWorkspace()
        }
        .onChange(of: detachedWorkspace?.selectionRevision) {
            recordUserTabSelection()
            selectDetachedWorkspace()
        }
        .onChange(of: detachedWorkspace?.tabs.isEmpty) {
            coordinator.detachedWindows.closeEmptyWorkspaces()
        }
        .onChange(of: coordinator.hostFileTabs.tabs, initial: true) { _, tabs in
            syncHostFiles(hostID: nil, descriptors: tabs)
        }
        .onChange(of: remoteFileCatalogs, initial: true) { _, catalogs in
            for (hostID, descriptors) in catalogs {
                syncHostFiles(hostID: hostID, descriptors: descriptors)
            }
        }
        .onChange(of: coordinator.detachedWindows.presentationRevision) {
            coordinator.agentBrowser.register(agentBrowserWorkspace)
            coordinator.agentSimulator.register(simulatorWorkspace)
            repairWorkspaceSelection()
            if let remote = selectedRemoteRoom, !hasDetachedTabs(hostID: remote.hostId, session: remote.sessionName) {
                seedRemoteLayoutIfNeeded()
            }
            if
                let remote = selectedRemoteRoom,
                let client = coordinator.viewerConnectionManager?.connection(for: remote.hostId)?.relayClient {
                syncHostBrowserTabs(hostId: remote.hostId, sessionName: remote.sessionName, client: client)
            }
        }
        .onChange(of: tmuxService.windows.map(\.id)) { _, _ in
            coordinator.agentBrowser.register(agentBrowserWorkspace)
            coordinator.agentSimulator.register(simulatorWorkspace)
        }
        .onChange(of: coordinator.detachedWindows.targets) { _, _ in
            repairWorkspaceSelection()
            coordinator.agentBrowser.register(agentBrowserWorkspace)
            coordinator.agentSimulator.register(simulatorWorkspace)
            if
                let remote = selectedRemoteRoom,
                let client = coordinator.viewerConnectionManager?.connection(for: remote.hostId)?.relayClient {
                syncHostBrowserTabs(hostId: remote.hostId, sessionName: remote.sessionName, client: client)
            }
        }
        .onDisappear {
            recordWorkspacePresentation()
            tabStore.capturePresentation = nil
            tabStore.onResourceTransferred = nil
            browserOpenTask?.cancel()
            filesOpenTask?.cancel()
            if detachedWorkspace == nil {
                coordinator.agentBrowser.unregister(agentBrowserWorkspace)
                coordinator.agentSimulator.unregister(simulatorWorkspace)
            }
        }
        .alert("Notification", isPresented: .init(get: { detachedWorkspace == nil && coordinator.notificationNavigationIssue != nil }, set: {
            if !$0 {
                coordinator.notificationNavigationIssue = nil
            }
        })) {
            Button("OK", role: .cancel) { coordinator.notificationNavigationIssue = nil }
        } message: {
            Text(coordinator.notificationNavigationIssue ?? "")
        }
        .task(id: coordinator.workspaceRecoveryReady) {
            guard coordinator.workspaceRecoveryReady, detachedWorkspace == nil else { return }
            // Initial load only - periodic refresh is handled by MirrorWindowManager
            await refreshPanes()
            applyRecoveredWorkspacePresentation()
            await loadProjects()
            trackedActiveSessionPaneIds = windowManager.activeSessionPaneIds
            // Consume any pending menu bar selection that was set before this view appeared
            applyPendingMenuBarSelection()
            // Garbage-collect stale layout records, then seed whatever session is
            // already selected (e.g. on a cold launch re-attaching to tmux).
            await layoutStore.prune(LayoutStore.defaultMaxAge, LayoutStore.defaultMaxCount)
            // Also drop remote records for hosts we're no longer paired with;
            // local records (host `layoutHost`) are always kept (issue #608).
            await layoutStore.pruneHosts(Set(settings.pairedHosts.map(\.id)).union([layoutHost]))
            isLayoutStoreReady = true
            windowManager.initializeSharedTerminalLayoutsIfNeeded()
            seedLayoutIfNeeded()
            seedRemoteLayoutIfNeeded()
            consumeSourcePaneRequest()
        }
        .task {
            // Silently rescan every 60s so new projects appear without restarting.
            guard detachedWorkspace == nil else { return }
            while true {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    return
                }
                await loadProjects(showLoadingIndicator: false)
            }
        }
        .task {
            // Auto-save the live workbench layout on a steady cadence. The
            // `.onChange(of: tmuxService.panes)` hook only fires on structural
            // pane changes, but opening a file/browser tab or splitting doesn't
            // touch tmux — so persist on a timer too. The per-session change
            // check keeps the disk write rare.
            guard detachedWorkspace == nil else { return }
            while true {
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    return
                }
                persistChangedLayouts()
                persistChangedRemoteLayouts()
            }
        }
    }

    private var workspaceLifecycle: some View {
        workspaceChrome
            .modifier(AlertsModifier(
                attachError: $attachError,
                hookTrustMessage: $hookTrustMessage,
                closeConfirmation: $closeConfirmation,
                logoutConfirmation: $logoutConfirmation,
                pendingArchiveNoteTarget: $pendingArchiveNoteTarget,
                pendingArchiveCloseFailure: $pendingArchiveCloseFailure,
                onPerformClose: {
                    performClose($0.target, skipArchive: $0.skipArchive, archiveNote: $0.archiveNote, expectedSourceToken: $0.sourceToken)
                },
                onCloseWithoutArchiving: { failure in
                    performClose(failure.target, skipArchive: true, archiveNote: nil, expectedSourceToken: failure.sourceToken)
                }
            ))
            .overlay(alignment: .bottomTrailing) {
                Group {
                    if let notice = renameSyncNotice {
                        AgentSessionRenameBannerView(
                            notice: notice,
                            retrying: retryingRenameSync,
                            onRetry: notice.retryRequest == nil ? nil : { retryRenameSync(notice) },
                            onDismiss: { renameSyncNotice = nil }
                        )
                        .frame(maxWidth: 420)
                        .padding(16)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .ctrlxAnimation(.snappy, value: renameSyncNotice?.id)
            }
            .sheet(item: $pendingBrowserURLPrompt) { prompt in
                BrowserURLConfirmationView(
                    url: prompt.url,
                    onResolve: { choice, rememberScope in
                        pendingBrowserURLPrompt = nil
                        resolveBrowserURLPrompt(prompt, choice: choice, rememberScope: rememberScope)
                    },
                    onCancel: {
                        pendingBrowserURLPrompt = nil
                    }
                )
            }
            .modifier(TextEntryPresentation(
                isPresented: Binding(
                    get: { pendingRoomMove != nil },
                    set: {
                        if !$0 {
                            pendingRoomMove = nil
                        }
                    }
                ),
                title: "Move to New Folder Session",
                message: pendingRoomMove?.options.explanation ?? "",
                placeholder: "Folder Label",
                text: $moveRoomName,
                onSave: { name in
                    guard let pendingRoomMove else { return }
                    moveAgentTab(pendingRoomMove.options.request(.newRoom(name)), pairID: pendingRoomMove.pairID)
                }
            ))
            .modifier(TextEntryPresentation(
                isPresented: Binding(
                    get: { pendingNewWorkspaceRoomMember != nil },
                    set: {
                        if !$0 {
                            pendingNewWorkspaceRoomMember = nil
                        }
                    }
                ),
                title: "Move to New Room",
                message: "Create a new Room and move this Agent into it without restarting the Agent.",
                placeholder: "Room Name",
                text: $newWorkspaceRoomMemberName,
                onSave: { name in
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let target = pendingNewWorkspaceRoomMember, !trimmed.isEmpty else { return }
                    pendingNewWorkspaceRoomMember = nil
                    newWorkspaceRoomMemberName = ""
                    Task {
                        do {
                            let created = try await coordinator.workspaceRoomStore.createRoom(name: trimmed)
                            try await coordinator.workspaceRoomStore.assignMember(
                                hostID: target.hostID,
                                paneID: target.paneID,
                                to: created.id
                            )
                            coordinator.activeWorkspaceMode = .room(created.id)
                        } catch {
                            attachError = error.localizedDescription
                        }
                    }
                }
            ))
            .sheet(item: $pendingAgentFork) { configuration in
                AgentForkPanel(configuration: configuration)
            }
            .modifier(TextEntryPresentation(
                isPresented: Binding(
                    get: { pendingTerminalRename != nil },
                    set: {
                        if !$0 {
                            pendingTerminalRename = nil
                        }
                    }
                ),
                title: "Rename Tab",
                message: "Enter a new name for this tab",
                placeholder: "Tab Name",
                text: $terminalRenameName,
                onSave: { name in
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        pendingTerminalRename?(trimmed)
                    }
                }
            ))
            .sheet(item: $pendingTerminalAgent) { configuration in
                NewAgentTabPanel(configuration: configuration)
            }
            .sheet(item: $pendingTerminalPhotos) { destination in
                PhotoLibraryPicker(limit: 5, isSubmitting: $terminalPhotosAreSubmitting) { photos in
                    try await addTerminalPhotos(photos, to: destination)
                }
            }
            .onChange(of: sidebarRoomSelection.wrappedValue) {
                showingNewTabMenu = false
                pendingTerminalAgent = nil
                if !terminalPhotosAreSubmitting {
                    pendingTerminalPhotos = nil
                }
            }
            // Consent dialog for the editor-override conflict (issue #591). Deferred
            // to the first session so "Ctrl-G" has context; fires on whichever of
            // {session appears, probe finishes} happens last.
            .sheet(isPresented: Binding(
                get: { detachedWorkspace == nil && coordinator.isShowingEditorOverrideDialog },
                set: { coordinator.isShowingEditorOverrideDialog = $0 }
            )) {
                EditorOverrideDialog()
            }
            // Session info sheet (right-click a local session → "Agent Info"),
            // the macOS counterpart to the iOS detail popover.
            .sheet(item: $roomInfoSheet) { target in
                LocalRoomInfoSheet(remoteStore: coordinator.remoteRoomStore, hostID: target.hostID, paneId: target.paneID) {
                    roomInfoSheet = nil
                }
            }
            .onChange(of: tmuxService.sessions.isEmpty) { _, isEmpty in
                if detachedWorkspace == nil, !isEmpty {
                    coordinator.maybePresentEditorOverrideDialog()
                }
            }
            .onChange(of: coordinator.editorOverrideProbeResult) {
                if detachedWorkspace == nil {
                    coordinator.maybePresentEditorOverrideDialog()
                }
            }
    }

    private var paneLifecycle: some View {
        workspaceLifecycle
            .onChange(of: tmuxService.panes) { oldPanes, newPanes in
                let selectedWasClosed = selectedWindow.map { selected in
                    !newPanes.contains { $0.sessionName == selected.sessionName && $0.stableWindowId == selected.stableId }
                } ?? false
                // Ensure pane states exist for all known panes so the detail view
                // can render immediately when a window is selected (without waiting
                // for the periodic validation timer).
                windowManager.updatePaneStates(from: newPanes)

                // A session rename keeps the exact pane set but changes every
                // session/window textual ID. Migrate private view state before the
                // stale-session cleanup below can interpret the old key as deleted.
                for rename in RoomRenameMapping.detect(from: oldPanes, to: newPanes) {
                    migrateLocalSessionState(rename)
                    if let renamedID = newPanes.first(where: { $0.sessionName == rename.newName })?.workspaceIdentity?.sessionID {
                        coordinator.archivedAgents.updateRoomName(rename.newName, for: renamedID)
                    }
                }

                if tmuxService.hasAuthoritativePaneSnapshot {
                    coordinator.detachedWindows.releaseMovedWindows(hostID: nil, session: terminalSession)
                }

                // A reorder changes executable `session:index` targets even when
                // it was initiated by a remote viewer or directly in tmux. Migrate
                // target-keyed UI state before stale-window cleanup can discard it.
                let reindexedWindowIDs = WindowReindexMapping.detect(from: oldPanes, to: newPanes)
                if !reindexedWindowIDs.isEmpty {
                    for tabs in roomFileTabsStates.values {
                        tabs.remapWindowIDs(reindexedWindowIDs)
                    }
                    fileBrowserActiveWindowIds = Set(fileBrowserActiveWindowIds.map {
                        reindexedWindowIDs[$0] ?? $0
                    })
                }

                // Clean up explorer-active flags for windows that no longer exist
                let currentWindows = tmuxService.windows
                let currentWindowIds = Set(currentWindows.map(\.id))
                for key in fileBrowserActiveWindowIds where !currentWindowIds.contains(key) {
                    fileBrowserActiveWindowIds.remove(key)
                }

                // Prune any right-side window entries that point at terminals
                // that tmux has just removed (user typed `exit`, hit the X
                // button, killed the window, etc.). Without this, isSplit stays
                // true and the right pane shows "No Tab Selected" forever even
                // though there's no real tab on the right anymore.
                let windowsBySession = Dictionary(grouping: currentWindows, by: \.sessionName)
                for (sessionName, tabs) in roomFileTabsStates {
                    let windows = windowsBySession[sessionName, default: []]
                    projectLocalSharedTerminalVisibility(sessionName: sessionName, tabs: tabs, windows: windows)
                    let liveStableIds = Set(windows.map(\.stableId))
                    let stale = tabs.rightSide.filter {
                        if case let .window(id) = $0 {
                            !liveStableIds.contains(id)
                        } else {
                            false
                        }
                    }
                    if !stale.isEmpty {
                        tabs.rightSide.subtract(stale)
                        if let sel = tabs.selectedRight, stale.contains(sel) {
                            tabs.selectedRight = nil
                        }
                        reconcileRightPaneSelection(sessionName: sessionName)
                    }
                }

                // Restore Host authority for every live session, not only the
                // selected one. A Viewer may open a background session first after
                // the Host restarts, so every session needs an explicit canonical
                // layout before it can accept Viewer layout requests.
                if isLayoutStoreReady {
                    windowManager.initializeSharedTerminalLayoutsIfNeeded()
                }

                // Retry seeding the selected session's private workbench in case its
                // folder only became resolvable now that panes have loaded. Cheap: a
                // no-op once the session has a restored folder.
                seedLayoutIfNeeded()

                // Auto-save each session's live workbench layout (skips unchanged
                // ones). Runs before cleanup so a session still present this refresh
                // gets its final state captured.
                persistChangedLayouts()

                // Clean up session-scoped state for sessions that no longer exist
                let currentSessionNames = Set(tmuxService.sessions.map(\.sessionName))
                for key in fileBrowserStates.keys where !currentSessionNames.contains(key) {
                    fileBrowserStates.removeValue(forKey: key)
                }
                for key in roomFileTabsStates.keys where !currentSessionNames.contains(key) {
                    roomFileTabsStates[key]?.cancelActiveBrowserDownloads()
                    roomFileTabsStates.removeValue(forKey: key)
                }
                // Forget seed/persist bookkeeping for removed sessions so a recycled
                // session name re-seeds from scratch next time.
                seededFolders = seededFolders.filter { currentSessionNames.contains($0.key) }
                mainTabStore.closedEditorPaths = mainTabStore.closedEditorPaths.filter { currentSessionNames.contains($0.key) }
                seedingSessions.formIntersection(currentSessionNames)
                for key in lastObservedLayouts.keys where !currentSessionNames.contains(key) {
                    lastObservedLayouts.removeValue(forKey: key)
                }
                for key in pendingFolderLayouts.keys where !currentSessionNames.contains(key) {
                    pendingFolderLayouts.removeValue(forKey: key)
                }
                // Drop the save-chain reference (not cancelled — let the final write
                // for a torn-down session land).
                for key in pendingLayoutSaves.keys where !currentSessionNames.contains(key) {
                    pendingLayoutSaves.removeValue(forKey: key)
                }
                for key in gitWorkbenchStores.keys where !currentSessionNames.contains(key) {
                    gitWorkbenchStores.removeValue(forKey: key)
                }

                // Clear pending markdown-open suggestions for removed sessions.
                for sessionName in markdownOpenSuggestionStore.suggestionsBySession.keys
                    where !currentSessionNames.contains(sessionName) {
                    markdownOpenSuggestionStore.sessionRemoved(sessionName: sessionName)
                }

                guard let sessionName = currentLocalRoom()?.sessionName ?? selectedWindow?.sessionName else { return }
                if selectedWasClosed, !currentSessionNames.contains(sessionName), tmuxService.hasAuthoritativePaneSnapshot {
                    selectedWindow = nil
                    selectedLocalRoomName = nil
                    return
                }
                // Metadata refreshes must not overwrite a restored or optimistic
                // selection with tmux's unchanged active-window value.
                let previousActive = oldPanes.first { $0.sessionName == sessionName && $0.isWindowActive }?.stableWindowId
                let active = newPanes.first { $0.sessionName == sessionName && $0.isWindowActive }?.stableWindowId
                let previousIDs = Set(oldPanes.filter { $0.sessionName == sessionName }.map(\.stableWindowId))
                let currentIDs = Set(newPanes.filter { $0.sessionName == sessionName }.map(\.stableWindowId))
                let restoredSharedLeft = windowManager.sharedTerminalLayouts[sessionName].map {
                    $0.leftWindowId == selectedWindow?.stableId && !previousIDs.contains($0.leftWindowId)
                } ?? false
                let sessionPanes = newPanes.filter { $0.sessionName == sessionName }
                let activePanes = active.map { id in
                    sessionPanes.filter { $0.stableWindowId == id }
                } ?? []
                let activeScope = QuickForkInstanceScope.resolve(
                    hostID: nil,
                    sessionName: sessionName,
                    activeIdentities: activePanes.compactMap(\.workspaceIdentity),
                    roomIdentities: sessionPanes.compactMap(\.workspaceIdentity),
                    fallbackServerID: activePanes.compactMap(\.tmuxServerID).first
                )
                let baseFollowsActive = !restoredSharedLeft && !selectedWasClosed && previousIDs.isSubset(of: currentIDs)
                    && previousActive != nil && previousActive != active
                let followsActive = coordinator.detachedWindows.quickForkWindowGuard.shouldFollowActive(
                    baseFollowsActive: baseFollowsActive,
                    hostID: nil,
                    sessionName: sessionName,
                    serverID: activeScope.serverID,
                    sessionID: activeScope.sessionID,
                    previousWindowIDs: previousIDs,
                    newActiveWindowID: active,
                    newActiveWindowName: activePanes.first?.windowName,
                    newActiveWindowPaneIDs: Set(activePanes.map(\.paneId))
                )
                repairLocalLeftSelection(sessionName: sessionName, followsActive: followsActive)
            }
    }

    public var body: some View {
        paneLifecycle
            .environment(\.macKeyboardShortcuts, settings.keyboardShortcuts)
            .background(AgentNotesWindowAnchor(controller: agentNotesPanel).frame(width: 0, height: 0))
            .background(ArchivedAgentsWindowAnchor(controller: archivedAgentsPanel).frame(width: 0, height: 0))
            .background(Group {
                if detachedWorkspace == nil {
                    WorkflowDetailWindowAnchor(controller: workflowDetailPanel).frame(width: 0, height: 0)
                }
            })
            .modifier(RemoteRoomStructureModifier(
                structure: RemoteRoomStructure(snapshot: coordinator.remoteRoomStore?.routingSnapshot ?? RemoteRoomRoutingSnapshot()),
                browserCatalogs: remoteBrowserCatalogs,
                simulatorCatalogs: remoteSimulatorCatalogs,
                selection: selectedRemoteRoom,
                onRename: { hostID, rename in
                    migrateRemoteSessionState(hostId: hostID, from: rename.oldName, to: rename.newName, windowIDs: rename.windowIDs)
                },
                onSyncBrowserTabs: syncRemoteBrowserCatalogs,
                onPrune: pruneStaleRemoteRightSideEntries
            ))
            .onChange(of: claimedWorkspaceAgentIDs) {
                guard detachedWorkspace == nil else { return }
                let localSessionNames = Set(roomFileTabsStates.keys).union(currentLocalRoomName.map { [$0] } ?? [])
                for sessionName in localSessionNames {
                    reconcileRightPaneSelection(sessionName: sessionName)
                }
                if let localName = currentLocalRoomName {
                    repairLocalLeftSelection(sessionName: localName)
                }
                pruneStaleRemoteRightSideEntries()
                if let remote = selectedRemoteRoom {
                    let visible = remoteRoomWindows(hostId: remote.hostId, sessionName: remote.sessionName)
                    if let currentID = selectedRemoteWindowId, !visible.contains(where: { $0.id == currentID }) {
                        selectedRemoteWindowId = (visible.first(where: \.isWindowActive) ?? visible.first)?.id
                    }
                    remoteRoomTabsStates[remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)]?
                        .repairLeftContent(hasTerminal: selectedRemoteWindow != nil)
                }
            }
            .onChange(of: selectedWindow) { previous, current in
                if let current {
                    selectedLocalRoomName = current.sessionName
                }
                if
                    let current,
                    !ownsTerminal(hostID: nil, windowID: current.stableId)
                    || roomFileTabsStates[current.sessionName]?.rightSide.contains(.window(current.stableId)) == true {
                    repairLocalLeftSelection(sessionName: current.sessionName)
                    return
                }
                let changedSelection = previous?.stableId != current?.stableId
                    || previous?.sessionName != current?.sessionName
                if previous?.sessionName != current?.sessionName {
                    showingNewTabMenu = false
                }
                // Pane dimensions, titles and process state refresh inside the same
                // selected window too. Treating those metadata updates as a user
                // selection used to make the Host resize straight back to its own
                // viewport after honoring a Viewer's resize command.
                if changedSelection {
                    handleSelectionChanged()
                }
            }
            .onChange(of: selectedRemoteRoom) {
                showingNewTabMenu = false
                handleSelectionChanged()
            }
            .onChange(of: selectedRemoteWindowId) { handleSelectionChanged() }
            .modifier(ObservedChangeModifier(value: { selectedRemoteWindowSelection }, initial: true) { previous, current in
                reconcileRemoteWindowSelection(previous: previous, current: current)
                if
                    let remote = selectedRemoteRoom,
                    coordinator.remoteRoomStore?.hasReceivedState(for: remote.hostId) == true {
                    remoteRoomTabsStates[remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)]?
                        .repairLeftContent(hasTerminal: selectedRemoteWindow != nil)
                }
                // Retry seeding once the remote session's window (and thus its
                // folder) first resolves after panes sync — the analogue of the
                // local `onChange(of: tmuxService.panes)` seed retry. No-op once
                // the session is already seeded (issue #608).
                seedRemoteLayoutIfNeeded()
                scheduleSharedTerminalLayoutSync()
            })
            .onChange(of: settings.pairedHosts.map(\.id)) { _, currentHostIds in
                coordinator.retainWorkspaceRecoveryHosts()
                remoteHostHeaderFrames.frames = remoteHostHeaderFrames.frames.filter { currentHostIds.contains($0.key) }
                if let targetID = remoteHostDropTargetID, !currentHostIds.contains(targetID) {
                    remoteHostDropTargetID = nil
                }
                if let sourceID = remoteHostDragSourceID, !currentHostIds.contains(sourceID) {
                    remoteHostDragSourceID = nil
                }

                // Drop browser-tab state for hosts that are no longer paired so
                // the live `WKWebView` instances in `browserStates` aren't held
                // forever. Per-session cleanup for sessions killed on a still-
                // *connected* host is handled by `pruneStaleRemoteRoomBookkeeping`;
                // this host-level pass covers full unpair.
                let currentHostIdsSet = Set(currentHostIds)
                for key in remoteRoomTabsStates.keys where !currentHostIdsSet.contains(key.hostId) {
                    remoteRoomTabsStates[key]?.cancelActiveBrowserDownloads()
                    remoteRoomTabsStates.removeValue(forKey: key)
                }
                // Drop the per-session layout bookkeeping for unpaired hosts in
                // lockstep with `remoteRoomTabsStates` above, so it doesn't leak.
                // The on-disk records for those hosts are GC'd by `pruneHosts` on the
                // next launch (issue #608). The save-chain tasks aren't cancelled —
                // a final write for a just-unpaired host is allowed to land.
                for key in seededRemoteSessions where !currentHostIdsSet.contains(key.hostId) {
                    seededRemoteSessions.remove(key)
                }
                for key in seedingRemoteSessions.keys where !currentHostIdsSet.contains(key.hostId) {
                    seedingRemoteSessions.removeValue(forKey: key)
                }
                for key in lastPersistedRemoteLayouts.keys where !currentHostIdsSet.contains(key.hostId) {
                    lastPersistedRemoteLayouts.removeValue(forKey: key)
                }
                for key in pendingRemoteLayoutSaves.keys where !currentHostIdsSet.contains(key.hostId) {
                    pendingRemoteLayoutSaves.removeValue(forKey: key)
                }
            }
            .modifier(SharedTerminalLayoutSyncModifier(
                splitSignal: currentSessionSplitSignal,
                onSplitChanged: {
                    scheduleSharedTerminalLayoutSync()
                }
            ))
            .modifier(SharedTerminalLayoutObserversModifier(
                session: sidebarRoomSelection.wrappedValue,
                layout: selectedRemoteRoom == nil ? selectedLocalSharedTerminalLayout : selectedRemoteSharedTerminalLayout,
                pendingPaneSelectionID: tabStore.pendingPaneSelection?.id,
                isPaneSelectionReady: isPaneSelectionReady,
                onLayoutChanged: { session in
                    guard session == sidebarRoomSelection.wrappedValue else { return }
                    if selectedRemoteRoom == nil {
                        applySelectedLocalSharedTerminalLayout()
                    } else {
                        applySelectedRemoteSharedTerminalLayout()
                    }
                },
                onSelectPane: applyPendingPaneSelection,
                onDisappear: {
                    sharedLayoutSyncTask?.cancel()
                    pendingArchivedLaunchFocusTask?.cancel()
                    pendingArchivedLaunchFocusTask = nil
                }
            ))
            .onChange(of: Set(windowManager.sharedTerminalLayouts.keys).subtracting(windowManager.sharedLayoutsAwaitingFolder)) {
                seedLayoutIfNeeded()
            }
            .onChange(of: readyPendingLocalSplitSessions, initial: true) { _, sessions in
                for sessionName in sessions {
                    applyPendingLocalSplits(sessionName: sessionName)
                }
            }
            .focusedSceneValue(\.closeCurrentTabAction, isRoomWorkspaceVisible ? handleCloseCurrentTab : nil)
            .onChange(of: terminalQuickActions.active?.id) {
                guard
                    let endpoint = terminalQuickActions.active, endpoint.isAvailable,
                    endpoint.hostID == selectedRemoteRoom?.hostId else { return }
                let windowID: String?
                if let hostID = endpoint.hostID {
                    windowID = coordinator.remoteRoomStore?.paneState(for: endpoint.paneID, hostId: hostID)?.stableWindowId
                } else {
                    windowID = windowManager.paneStates[endpoint.paneID]?.stableWindowId
                }
                if let windowID {
                    currentRoomTabs?.isRightPaneFocused = currentRoomTabs?.rightSide.contains(.window(windowID)) == true
                }
            }
            .modifier(ObservedModifierScope { menuCommands })
            .modifier(ObservedChangeModifier(value: { roomNoteTarget?.scope }) { _, _ in
                agentNotesPanel.dismiss()
            })
            .onDisappear { agentNotesPanel.dismiss() }
            .onChange(of: coordinator.pendingMenuBarSelection) {
                applyPendingMenuBarSelection()
            }
    }

    private func openRoomSwitcher() {
        showingRoomSwitcher = true
    }

    private var isPresentingRoomPicker: Bool {
        showingRoomSwitcher || showingNewLocalRoom
    }

    private var menuCommands: MenuCommandsModifier {
        let panelFocused = detachedWorkspace == nil && workflowDetailPanel.state.isPanelOrSheetKey
        let directorySessionActive = isDirectorySessionDetailActive && !panelFocused
        let workspaceRoomID = activeWorkspaceRoomID
        let activeWorkspaceRoom = workspaceRoomID.flatMap { coordinator.workspaceRoomStore.room(id: $0) }
        let switchRoom: (@MainActor () -> Void)? = detachedWorkspace == nil && !panelFocused && !isPresentingRoomPicker ? openRoomSwitcher : nil
        let voice: (@MainActor () -> Void)? = !panelFocused && settings.showStatusBar && terminalQuickActions.active?.isAvailable == true && !isPresentingRoomPicker
            ? terminalQuickActions.toggleVoiceInput : nil
        let directoryNotesSupported = directorySessionActive && roomNoteTarget != nil && hostSupportsRoomNotes
        let newNote: (@MainActor () -> Void)? = if isPresentingRoomPicker || panelFocused {
            nil
        } else if let activeWorkspaceRoom {
            { @MainActor in openWorkspaceRoomNotes(activeWorkspaceRoom, newNote: true) }
        } else if directoryNotesSupported {
            { @MainActor in showRoomNotes(newNote: true) }
        } else {
            nil
        }
        let showNotes: (@MainActor () -> Void)? = if isPresentingRoomPicker || panelFocused {
            nil
        } else if let activeWorkspaceRoom {
            { @MainActor in openWorkspaceRoomNotes(activeWorkspaceRoom, newNote: false, toggle: true) }
        } else if directoryNotesSupported {
            { @MainActor in showRoomNotes(newNote: false, toggle: true) }
        } else {
            nil
        }
        let activeForkAction: (@MainActor () -> Void)? = if directorySessionActive {
            forkShortcutAction
        } else if let workspaceRoomID, !panelFocused {
            workspaceRoomForkShortcutAction(for: workspaceRoomID)
        } else {
            nil
        }
        return MenuCommandsModifier(
            onOpenContentSearch: {
                if directorySessionActive {
                    handleOpenContentSearch()
                }
            },
            tabCount: directorySessionActive ? navigableTabCount : activeWorkspaceRoomNavigableTabCount,
            canSelectAdjacentTab: directorySessionActive ? canSelectAdjacentTab : canSelectAdjacentWorkspaceRoomTab,
            onSelectTabAtIndex: { index in
                if directorySessionActive {
                    selectTab(at: index)
                } else {
                    selectWorkspaceRoomTab(at: index)
                }
            },
            onSelectPreviousTab: {
                if directorySessionActive {
                    selectAdjacentTab(direction: -1)
                } else {
                    selectAdjacentWorkspaceRoomTab(direction: -1)
                }
            },
            onSelectNextTab: {
                if directorySessionActive {
                    selectAdjacentTab(direction: 1)
                } else {
                    selectAdjacentWorkspaceRoomTab(direction: 1)
                }
            },
            onSelectPreviousRoom: {
                if !panelFocused {
                    selectAdjacentRoom(direction: -1)
                }
            },
            onSelectNextRoom: {
                if !panelFocused {
                    selectAdjacentRoom(direction: 1)
                }
            },
            onNewLocalRoom: {
                showingNewLocalRoom = true
            },
            onNewTab: directorySessionActive ? newTabShortcutAction : nil,
            onNewTerminal: directorySessionActive ? newTerminalShortcutAction : nil,
            onFork: activeForkAction,
            onSwitchRoom: switchRoom,
            onToggleVoiceInput: voice,
            allowsRoomNavigation: detachedWorkspace == nil && !panelFocused && !isPresentingRoomPicker,
            onNewAgentNote: newNote,
            onShowAgentNotes: showNotes,
            onShowWorkflows: {
                if detachedWorkspace == nil {
                    toggleOrRevealWorkflowsSidebar()
                } else {
                    let fallbackRoute = coordinator.workflowNavigation.path.isEmpty
                        ? (selectedRemoteRoom?.hostId ?? "local")
                        : nil
                    coordinator.openMainWorkflows(
                        route: fallbackRoute,
                        source: .userSelection,
                        openWindow: openWindow
                    )
                }
            },
            reloadsBrowser: directorySessionActive && menuBrowserIsSelected,
            allowsRoomContentActions: directorySessionActive
        )
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        let hasWorkspaceRooms = !coordinator.workspaceRoomStore.rooms.isEmpty || coordinator.workspaceRoomStore.canMutate
        return Group {
            if tmuxService.isRefreshing && tmuxService.panes.isEmpty && !settings.hasRemoteHosts && !hasWorkspaceRooms {
                loadingView
            } else if let error = tmuxService.lastError, tmuxService.panes.isEmpty, !settings.hasRemoteHosts, !hasWorkspaceRooms {
                errorView(error)
            } else if tmuxService.panes.isEmpty && !settings.hasRemoteHosts && !hasWorkspaceRooms {
                emptyView
            } else {
                windowList
            }
        }
        .frame(minWidth: 200)
    }

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Loading rooms...")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(_ message: String) -> some View {
        ContentUnavailableView(
            "Error Loading Rooms",
            symbol: .exclamationmarkTriangle,
            description: message
        )
    }

    private var emptyView: some View {
        ContentUnavailableView(
            "No Rooms",
            symbol: .terminal
        )
    }

    private var claimedWorkspaceAgentIDs: Set<AgentID> {
        coordinator.workspaceRoomStore.claimedAgentIDs
    }

    private var promotedWorkspaceRoomIDs: Set<UUID> {
        Set(coordinator.workspaceRoomStore.rooms.map(\.id))
    }

    /// Sidebar-ordered unassigned local sessions, excluding panes already claimed by unified
    /// `WorkspaceRoom`s so no Agent ever appears twice in the sidebar.
    private var sortedLocalRooms: [LocalRoom] {
        let paneStates = windowManager.sidebarPaneStates(includeTelemetry: settings.sidebarFields.contains(.tokenUsage))
        return sortedLocalRooms(paneStates: paneStates)
    }

    private func sortedLocalRooms(paneStates: [String: PaneState]) -> [LocalRoom] {
        let localHostID = coordinator.workspaceRecovery?.hostID
        let claimed = claimedWorkspaceAgentIDs
        let promoted = promotedWorkspaceRoomIDs
        let unassigned = tmuxService.sessions.compactMap {
            $0.excludingClaimedPanes(hostID: localHostID, claimedAgentIDs: claimed, promotedRoomIDs: promoted)
        }
        return RoomSortData.sortedLocalRooms(
            unassigned,
            mode: settings.sidebarSortMode,
            paneStates: paneStates,
            lastActivity: { paneStates[$0]?.lastAgentActivityAt },
            sidebarFields: settings.sidebarFields,
            sidebarTerminalFields: settings.sidebarTerminalFields,
            preferredSessionNames: settings.localSessionOrder
        )
    }

    private func unassignedRemoteRooms(for hostID: String) -> [RemoteRoom] {
        guard let roomStore = coordinator.remoteRoomStore else { return [] }
        let hostUUID = roomStore.workspaceCatalogsByHost[hostID]?.scope.hostID
        let claimed = claimedWorkspaceAgentIDs
        let promoted = promotedWorkspaceRoomIDs
        return roomStore.roomsForSidebar(for: hostID).compactMap {
            $0.excludingClaimedPanes(hostID: hostUUID, claimedAgentIDs: claimed, promotedRoomIDs: promoted)
        }
    }

    private enum MacSidebarRoomPayload {
        case workspaceRoom(WorkspaceRoom)
        case local(LocalRoom)
        case remote(host: PairedHost, room: RemoteRoom)
    }

    private func memberPaneStates(
        for routes: [WorkspaceRoomPaneRoute],
        localPaneStates: [String: PaneState]
    ) -> [PaneState] {
        routes.compactMap { route -> PaneState? in
            guard route.isOnline, let paneID = route.tmuxPaneID else { return nil }
            if route.host == .local {
                return localPaneStates[paneID] ?? windowManager.paneStates[paneID]
            }
            guard let pairID = route.pairID else { return nil }
            return coordinator.remoteRoomStore?.paneState(for: paneID, hostId: pairID)
        }
    }

    private func crossHostRoomsLayout(
        localSessions: [LocalRoom],
        localPaneStates: [String: PaneState]? = nil,
        now: Date? = nil
    ) -> CrossHostRoomsLayout<MacSidebarRoomPayload> {
        let paneStates = localPaneStates ?? windowManager.sidebarPaneStates(includeTelemetry: settings.sidebarFields.contains(.tokenUsage))
        let localRoomOrder = RemoteRoomOrder.rankByName(settings.localSessionOrder)
        var inputs: [CrossHostRoomInput<MacSidebarRoomPayload>] = []

        for (index, room) in coordinator.workspaceRoomStore.rooms.enumerated() {
            let routes = MacWorkspaceRoomRouteResolver.routes(
                for: room,
                coordinator: coordinator,
                tmuxService: tmuxService,
                windowManager: windowManager,
                settings: settings
            )
            let memberPanes = memberPaneStates(for: routes, localPaneStates: paneStates)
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
                    host: WorkspaceRoomActivityAggregate.visitHostKey,
                    sessionName: room.id.uuidString
                ),
                searchableTexts: aggregate.searchableTexts,
                payload: .workspaceRoom(room)
            ))
        }

        for session in localSessions {
            let states = session.windows.flatMap(\.panes).compactMap { paneStates[$0.paneId] }
            let representative = states.representativeAgentPane
            let cliState = states.lazy.compactMap(\.cliSessionState).first
            let displayed = if cliState == nil, representative?.agentSession?.hasPendingQuestions == true {
                CLIRoomState.waiting
            } else {
                CLIRoomState.displayed(override: cliState, agentState: representative?.agentSession?.state)
            }
            let workflows = states.activeWorkflowStatuses
            let searchable = [
                session.sessionName,
                "This Mac",
                "Local",
                localRoomSortData(session, paneStates: paneStates).primaryLabel,
                representative?.agentSession?.displayName,
            ].compactMap { $0 }.filter { !$0.isEmpty }
            inputs.append(CrossHostRoomInput(
                key: CrossHostRoomKey(host: .local, sessionName: session.sessionName),
                hostDisplayName: "This Mac",
                hostOrderIndex: 0,
                roomOrderIndex: localRoomOrder[session.sessionName],
                isHostOnline: true,
                isOrbie: session.isOrbie,
                isPinned: session.isPinned(paneStates: paneStates),
                displayedState: displayed,
                hasPendingQuestions: representative?.agentSession?.hasPendingQuestions == true,
                hasProgress: states.effectiveProgress != nil,
                hasActiveWorkflow: !workflows.isEmpty,
                hasWorkflowAttention: workflows.contains(where: \.needsAttention),
                lastAgentActivityAt: states.compactMap(\.lastAgentActivityAt).max(),
                lastUserInteractionAt: session.lastUserInteractionAt(paneStates: paneStates),
                localLastVisitedAt: settings.lastVisitedRoom(host: .local, sessionName: session.sessionName),
                searchableTexts: searchable,
                payload: .local(session)
            ))
        }

        if settings.hasRemoteHosts, let roomStore = coordinator.remoteRoomStore {
            for (index, host) in settings.pairedHosts.enumerated() {
                let connection = coordinator.viewerConnectionManager?.connection(for: host.id)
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
                        hostOrderIndex: index + 1,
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
                        localLastVisitedAt: settings.lastVisitedRoom(host: .remote(hostID: host.id), sessionName: room.sessionName),
                        searchableTexts: searchable,
                        payload: .remote(host: host, room: room)
                    ))
                }
            }
        }
        return CrossHostRoomGrouping.layout(
            inputs,
            now: now ?? sidebarClockNow,
            recentWindow: settings.recentRoomsRetention.window
        )
    }

    private var windowList: some View {
        let localPaneStates = windowManager.sidebarPaneStates(includeTelemetry: settings.sidebarFields.contains(.tokenUsage))
        let sortedSessions = sortedLocalRooms(paneStates: localPaneStates)
        let layout = crossHostRoomsLayout(localSessions: sortedSessions, localPaneStates: localPaneStates)
        let isActivityFirst = settings.effectiveSidebarGroupingMode == .activityFirst
        let needsPeriodicClock = isActivityFirst && layout.hasTopRooms

        return ScrollViewReader { proxy in
            List(selection: sidebarRoomSelection) {
                sidebarGroupingToolbar
                if isActivityFirst {
                    crossHostActivitySections(layout: layout, localPaneStates: localPaneStates)
                }
                MacWorkspaceRoomsSection(
                    onOpenNotes: { room, newNote in
                        openWorkspaceRoomNotes(room, newNote: newNote)
                    },
                    onSelectRoom: { roomID in
                        selectWorkspaceRoom(roomID)
                    }
                )
                localRoomsSection(sessions: sortedSessions, summary: layout.summary(for: .local), localPaneStates: localPaneStates)
                remoteHostSections(layout: layout)
            }
            .listStyle(.sidebar)
            .overlay {
                SidebarAgentTabDrop(
                    currentOptions: roomMoveOptions(for:),
                    move: moveAgentTabToRoom,
                    canAssignWorkspaceRoom: { drag, _ in
                        canAssignDraggedTabToWorkspaceRoom(drag)
                    },
                    assignWorkspaceRoom: { drag, roomID in
                        Task { await assignDraggedTabToWorkspaceRoom(drag, roomID: roomID) }
                    },
                    canPromoteFallbackRoom: { drag, selection, targetRoomID in
                        canPromoteFallbackRoom(withDraggedTab: drag, target: selection, targetRoomID: targetRoomID)
                    },
                    promoteFallbackRoom: { drag, selection, targetRoomID in
                        Task { await promoteFallbackRoom(withDraggedTab: drag, target: selection, targetRoomID: targetRoomID) }
                    },
                    canPhysicallyMoveTab: { drag, selection, targetRoomID in
                        canPhysicallyMoveDraggedTab(drag, to: selection, targetRoomID: targetRoomID)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
            }
            .scrollContentBackground(.hidden)
            .background(settings.theme.sidebarBackgroundColor)
            .task(id: needsPeriodicClock) {
                guard needsPeriodicClock else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                    guard !Task.isCancelled else { break }
                    sidebarClockNow = Date()
                }
            }
            .refreshable {
                await refreshPanes()
                await coordinator.viewerConnectionManager?.requestAllSessionStates()
            }
            .onChange(of: scrollToWindowId) { _, windowId in
                guard let windowId else { return }
                withAnimation {
                    proxy.scrollTo(windowId, anchor: .center)
                }
                Task { @MainActor in scrollToWindowId = nil }
            }
            .onChange(of: windowManager.activeSessionPaneIds) {
                handleActiveSessionsChanged()
            }
        }
    }

    private var sidebarGroupingToolbar: some View {
        HStack(spacing: 6) {
            Text(settings.effectiveSidebarGroupingMode == .activityFirst ? "Activity First" : "Grouped by Host")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            Menu {
                Button {
                    settings.sidebarGroupingMode = .activityFirst
                } label: {
                    if settings.effectiveSidebarGroupingMode == .activityFirst {
                        Label("Activity First", symbol: .checkmark)
                    } else {
                        Text("Activity First")
                    }
                }
                Button {
                    settings.sidebarGroupingMode = .byHost
                } label: {
                    if settings.effectiveSidebarGroupingMode == .byHost {
                        Label("Grouped by Host", symbol: .checkmark)
                    } else {
                        Text("Grouped by Host")
                    }
                }
                if settings.hasRemoteHosts {
                    Divider()
                    Button("Expand All Hosts") {
                        settings.expandAllSidebarHosts()
                    }
                    Button("Collapse All Hosts") {
                        settings.collapseAllSidebarHosts()
                    }
                }
            } label: {
                Symbols.sliderHorizontal3.image
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Sidebar Layout Options")
            .accessibilityIdentifier("sidebar-grouping-menu")
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
    }

    @ViewBuilder
    private func crossHostActivitySections(
        layout: CrossHostRoomsLayout<MacSidebarRoomPayload>,
        localPaneStates: [String: PaneState]
    ) -> some View {
        if !layout.pinnedRooms.isEmpty {
            Section {
                ForEach(layout.pinnedRooms) { entry in
                    crossHostSidebarRow(entry, localPaneStates: localPaneStates)
                }
            } header: {
                HStack(spacing: 6) {
                    Symbols.pinFill.image
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text("Pinned · \(layout.pinnedRooms.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
        }

        if !layout.activeRooms.isEmpty {
            Section {
                ForEach(layout.activeRooms) { entry in
                    crossHostSidebarRow(entry, localPaneStates: localPaneStates)
                }
            } header: {
                HStack(spacing: 6) {
                    Symbols.boltFill.image
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text("Active · \(layout.activeRooms.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
        }

        if !layout.recentRooms.isEmpty {
            Section {
                if !settings.isRecentRoomsSectionCollapsed {
                    ForEach(layout.recentRooms) { entry in
                        crossHostSidebarRow(entry, localPaneStates: localPaneStates)
                    }
                }
            } header: {
                Button {
                    settings.isRecentRoomsSectionCollapsed.toggle()
                } label: {
                    HStack(spacing: 5) {
                        (settings.isRecentRoomsSectionCollapsed ? Symbols.chevronRight.image : Symbols.chevronDown.image)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)
                        Text("Recent · \(layout.recentRooms.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                .accessibilityIdentifier("sidebar-recent-rooms-toggle")
            }
        }
    }

    private func selectWorkspaceRoom(_ roomID: UUID) {
        noteQuickForkUserNavigation()
        sidebarCycleSession = nil
        settings.recordRoomVisit(
            host: WorkspaceRoomActivityAggregate.visitHostKey,
            sessionName: roomID.uuidString
        )
        sidebarClockNow = Date()
        coordinator.activeWorkspaceMode = .room(roomID)
    }

    @ViewBuilder
    private func crossHostSidebarRow(
        _ entry: CrossHostRoomEntry<MacSidebarRoomPayload>,
        localPaneStates: [String: PaneState]
    ) -> some View {
        let timeLabel = RoomActivityRelativeTime.label(for: entry.effectiveRecencyTimestamp, relativeTo: sidebarClockNow)
        let hostBadge: String? = settings.hasRemoteHosts ? entry.hostDisplayName : nil
        switch entry.payload {
        case let .workspaceRoom(room):
            let routes = MacWorkspaceRoomRouteResolver.routes(
                for: room,
                coordinator: coordinator,
                tmuxService: tmuxService,
                windowManager: windowManager,
                settings: settings
            )
            let summary = WorkspaceRoomLiveSummary(routes: routes)
            let isSelected = settings.highlightSelectedSidebarSession && coordinator.activeWorkspaceMode == .room(room.id)
            let color = room.color.flatMap(RoomColor.init(rawValue:))
            SidebarRoomNewNoteContainer(
                roomName: room.name,
                accessibilityID: "sidebar-activity-room-new-note-\(room.id.uuidString)",
                onNewNote: { openWorkspaceRoomNotes(room, newNote: true) }
            ) {
                Button {
                    selectWorkspaceRoom(room.id)
                } label: {
                    HStack(spacing: 8) {
                        RoomColorBar(color: color, width: 3)
                            .frame(height: 22)
                        if let emoji = room.emoji, !emoji.isEmpty {
                            RoomEmojiBadge(emoji: emoji)
                                .font(.callout)
                                .frame(width: 18)
                        } else {
                            Symbols.rectangleStackFill.image
                                .font(.callout)
                                .foregroundStyle(color?.swiftUIColor ?? Color.accentColor)
                                .frame(width: 18)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(room.name)
                                    .font(.callout.weight(isSelected ? .semibold : .medium))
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
                                } else if summary.workingCount > 0 {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 6, height: 6)
                                }
                                Spacer(minLength: 4)
                                if let timeLabel {
                                    Text(timeLabel)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            HStack(spacing: 6) {
                                if summary.totalMembers > 0 {
                                    Text("\(summary.onlineCount)/\(summary.totalMembers) Agents")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                if let hostBadge, !hostBadge.isEmpty {
                                    Text(hostBadge)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .tag(SidebarRoomSelection.workspaceRoom(id: room.id))
            .id(SidebarRoomCycling.aggregateScrollID(for: .workspaceRoom(id: room.id)))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? settings.theme.selectedSidebarRowBackgroundColor : .clear, in: .rect(cornerRadius: 5))
            .background(
                SidebarSelectionBackground(
                    room: .workspaceRoom(id: room.id),
                    roomID: room.id,
                    suppressNativeHighlight: !settings.highlightSelectedSidebarSession
                )
            )
            .listRowBackground(Color.clear)
        case let .local(session):
            roomButton(
                session: session,
                paneStates: localPaneStates,
                hostBadge: hostBadge,
                activityTimeLabel: timeLabel,
                renameScope: "aggregate",
                usesScrollID: false
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(localSessionBackground(session) ?? .clear, in: .rect(cornerRadius: 5))
            .listRowBackground(Color.clear)
        case let .remote(host, room):
            if let roomStore = coordinator.remoteRoomStore {
                let isSelected = settings.highlightSelectedSidebarSession
                    && selectedRemoteRoom?.hostId == host.id
                    && selectedRemoteRoom?.sessionName == room.sessionName
                RemoteRoomSidebarButton(
                    host: host,
                    connection: coordinator.viewerConnectionManager?.connection(for: host.id),
                    roomStore: roomStore,
                    session: room,
                    hostBadge: hostBadge,
                    activityTimeLabel: timeLabel,
                    onSelect: selectRemoteRoomFromSidebar,
                    onDetachSession: { name, point in detachSession(hostID: host.id, name: name, position: point) },
                    onRename: { sessionName, newName in
                        let binding = coordinator.viewerConnectionManager?.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
                        renameRemoteRoom(on: host, from: sessionName, to: newName, inputBinding: binding)
                    },
                    onSetDescription: { sessionName, description in
                        sendRemoteRoomDescription(description, for: sessionName, on: host)
                    },
                    onSetColor: { sessionName, color in
                        sendRemoteRoomColor(color, for: sessionName, on: host)
                    },
                    onSetEmoji: { sessionName, emoji in
                        sendRemoteRoomEmoji(emoji, for: sessionName, on: host)
                    },
                    onSetState: { sessionName, state in
                        sendRemoteRoomState(state, for: sessionName, on: host)
                    },
                    onSetPinned: { sessionName, pinned in
                        sendRemoteRoomPinned(pinned, for: sessionName, on: host)
                    },
                    onNewNote: {
                        if let target = remoteRoomNoteTarget(for: room, hostID: host.id) {
                            showRoomNotes(target: target, newNote: true)
                        }
                    },
                    onToggleYolo: { paneId, enabled in
                        sendRemoteRoomYolo(enabled, paneId: paneId, on: host)
                    },
                    onCloseSession: { sessionName in
                        requestCloseRemoteRoom(sessionName, hostId: host.id)
                    }
                )
                .id(SidebarRoomCycling.aggregateScrollID(for: .remote(hostID: host.id, sessionName: room.sessionName)))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(isSelected ? settings.theme.selectedSidebarRowBackgroundColor : .clear, in: .rect(cornerRadius: 5))
                .listRowBackground(Color.clear)
            }
        }
    }

    private var sidebarRoomSelection: Binding<SidebarRoomSelection?> {
        Binding {
            if let workspaceRoomID = activeWorkspaceRoomID {
                return .workspaceRoom(id: workspaceRoomID)
            }
            if let remote = selectedRemoteRoom {
                return .remote(hostID: remote.hostId, sessionName: remote.sessionName)
            }
            return currentLocalRoom().map { .local(sessionName: $0.sessionName) }
        } set: { selection in
            // List can echo a programmatically restored selection. Treat only
            // an actual session change as navigation back to tmux's active tab.
            guard let selection, selection != sidebarRoomSelection.wrappedValue else { return }
            switch selection {
            case let .workspaceRoom(id):
                selectWorkspaceRoom(id)
            case let .local(name):
                guard let session = tmuxService.room(named: name) else { return }
                selectLocalRoom(session)
            case let .remote(hostID, name):
                guard let host = settings.pairedHosts.first(where: { $0.id == hostID }) else { return }
                selectRemoteRoom(.init(hostId: hostID, hostName: host.displayName, sessionName: name))
                selectedRemoteWindowId = nil
                selectedWindow = nil
                requestAutomaticTabFit()
            }
        }
    }

    private func localRoomsSection(
        sessions: [LocalRoom],
        summary: CrossHostHostSummary,
        localPaneStates: [String: PaneState]
    ) -> some View {
        let isExpanded = settings.isSidebarHostExpanded("local")
        return Section {
            if isExpanded {
                // Host's own cross-session usage rollup (issue #598), collapsed to
                // the "Today" line until the disclosure chevron expands it.
                if let overview = coordinator.usageOverview, !overview.isEmpty {
                    UsageOverviewView(overview: overview)
                        .padding(.vertical, 2)
                        .accessibilityIdentifier("usage-overview-local")
                }
                if sessions.isEmpty && settings.hasRemoteHosts {
                    Text("No local folders")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                } else {
                    RoomReorderableRows(
                        sessions: sessions, sessionName: \.sessionName,
                        selection: { .local(sessionName: $0.sessionName) },
                        roomID: { $0.resourceRoom?.id ?? $0.windows.first?.panes.first?.workspaceIdentity?.sessionID },
                        onMove: moveLocalRoom, rowBackground: localSessionBackground,
                        isSelected: { selectedRemoteRoom == nil && currentLocalRoomName == $0.sessionName },
                        usesNativeHighlight: settings.highlightSelectedSidebarSession,
                        onDetach: { session, point in detachSession(hostID: nil, name: session.sessionName, position: point) },
                        canReorder: { !$0.isOrbie }
                    ) { session in
                        roomButton(session: session, paneStates: localPaneStates)
                    }
                }
            }
        } header: {
            SectionHeader(
                title: "Local",
                symbol: .house,
                newRoomButtonIdentifier: "new-session-local",
                orbieButtonIdentifier: "host-orbie-local",
                orbieButtonHelp: "Open Orbie on this Mac",
                onOpenOrbie: { coordinator.presentOrbiePanel(openWindow: openWindow, hostID: OrbiePanelController.localHostID, source: terminalSplitTarget) },
                hasManualRoomOrder: !settings.localSessionOrder.isEmpty,
                onRestoreAutomaticOrder: { settings.setLocalSessionOrder([]) },
                isExpanded: isExpanded,
                collapsedSummary: summary.summaryText(isOnline: true),
                hasCollapsedAttention: summary.attentionCount > 0,
                onToggleExpanded: { settings.toggleSidebarHostExpanded("local") }
            ) {
                localNewRoomPopover
            }
            .contextMenu {
                Button {
                    coordinator.presentOrbiePanel(openWindow: openWindow, hostID: OrbiePanelController.localHostID, source: terminalSplitTarget)
                } label: {
                    Label("Open Orbie on this Mac", symbol: .sparkles)
                }
                Divider()
                Button("Restore Automatic Order") { settings.setLocalSessionOrder([]) }
                    .disabled(settings.localSessionOrder.isEmpty)
            }
        }
    }

    private func moveLocalRoom(_ source: String, to target: RoomDropTarget) {
        settings.setLocalSessionOrder(target.moving(sortedLocalRooms.map(\.sessionName), source: source))
    }

    private func localSessionBackground(_ session: LocalRoom) -> Color? {
        guard
            SidebarRoomCycling.isLocalRoomHighlighted(
                sessionName: session.sessionName,
                currentLocalRoomName: currentLocalRoomName,
                highlightEnabled: settings.highlightSelectedSidebarSession
            ) else { return nil }
        return settings.theme.selectedSidebarRowBackgroundColor
    }

    /// The local session that owns `selectedWindow`, or nil when the current
    /// selection is remote or empty. Centralizes the "find the session for the
    /// selected window" lookup shared by the navigation title, session
    /// cycling, and ⌘⌥F content search so they all resolve it the same
    /// way.
    private func visibleLocalRoomWindows(sessionName: String) -> [LocalTmuxWindow] {
        let all = tmuxService.windows.filter { $0.sessionName == sessionName }
        guard
            detachedWorkspace == nil,
            let localHostID = coordinator.workspaceRecovery?.hostID,
            !claimedWorkspaceAgentIDs.isEmpty else {
            return all
        }
        return all.compactMap { $0.excludingClaimedPanes(hostID: localHostID, claimedAgentIDs: claimedWorkspaceAgentIDs) }
    }

    private func sessionHasClaimedPanes(hostID: String?, sessionID: UUID? = nil, sessionName: String) -> Bool {
        let claimed = claimedWorkspaceAgentIDs
        guard !claimed.isEmpty else { return false }
        if let hostID {
            guard
                let roomStore = coordinator.remoteRoomStore,
                let hostUUID = roomStore.workspaceCatalogsByHost[hostID]?.scope.hostID else {
                return true
            }
            let matchingPanes: [PaneState] = if let sessionID {
                roomStore.windows(for: hostID)
                    .flatMap(\.panes)
                    .filter { $0.workspaceIdentity?.sessionID == sessionID }
            } else {
                roomStore.windows(for: hostID)
                    .filter { $0.sessionName == sessionName }
                    .flatMap(\.panes)
            }
            return matchingPanes.contains { pane in
                guard let paneUUID = pane.workspaceIdentity?.paneID else { return true }
                return claimed.contains(AgentID(hostID: hostUUID, paneID: paneUUID))
            }
        }
        guard let localHostID = coordinator.workspaceRecovery?.hostID else { return true }
        let matchingPanes: [PaneInfo] = if let sessionID {
            tmuxService.panes.filter { $0.workspaceIdentity?.sessionID == sessionID }
        } else {
            tmuxService.panes.filter { $0.sessionName == sessionName }
        }
        return matchingPanes.contains { pane in
            guard let paneUUID = pane.workspaceIdentity?.paneID else { return true }
            return claimed.contains(AgentID(hostID: localHostID, paneID: paneUUID))
        }
    }

    private func physicalWindowHasClaimedPanes(
        hostID: String?,
        sessionName: String,
        windowStableID: String,
        windowID: UUID? = nil
    ) -> Bool {
        let claimed = claimedWorkspaceAgentIDs
        guard !claimed.isEmpty else { return false }
        if let hostID {
            guard
                let roomStore = coordinator.remoteRoomStore,
                let hostUUID = roomStore.workspaceCatalogsByHost[hostID]?.scope.hostID else {
                return true
            }
            let window = roomStore.windows(for: hostID).first { candidate in
                if let windowID, candidate.panes.contains(where: { $0.workspaceIdentity?.windowID == windowID }) {
                    return true
                }
                return candidate.sessionName == sessionName && candidate.stableId == windowStableID
            }
            guard let window else { return true }
            return window.panes.contains { pane in
                guard let paneUUID = pane.workspaceIdentity?.paneID else { return true }
                return claimed.contains(AgentID(hostID: hostUUID, paneID: paneUUID))
            }
        }
        guard let localHostID = coordinator.workspaceRecovery?.hostID else { return true }
        let window = tmuxService.windows.first { candidate in
            if let windowID, candidate.panes.contains(where: { $0.workspaceIdentity?.windowID == windowID }) {
                return true
            }
            return candidate.sessionName == sessionName && candidate.stableId == windowStableID
        }
        guard let window else { return true }
        return window.panes.contains { pane in
            guard let paneUUID = pane.workspaceIdentity?.paneID else { return true }
            return claimed.contains(AgentID(hostID: localHostID, paneID: paneUUID))
        }
    }

    private func isPaneClaimedByWorkspaceRoom(hostID: String?, paneID: UUID?) -> Bool {
        guard let paneID else { return false }
        let claimed = claimedWorkspaceAgentIDs
        guard !claimed.isEmpty else { return false }
        let hostUUID: UUID? = if let hostID {
            coordinator.remoteRoomStore?.workspaceCatalogsByHost[hostID]?.scope.hostID
        } else {
            coordinator.workspaceRecovery?.hostID
        }
        guard let hostUUID else { return false }
        return claimed.contains(AgentID(hostID: hostUUID, paneID: paneID))
    }

    private func currentLocalRoom() -> LocalRoom? {
        guard let name = currentLocalRoomName else { return nil }
        guard let room = tmuxService.room(named: name) else { return nil }
        guard detachedWorkspace == nil else { return room }
        return room.excludingClaimedPanes(
            hostID: coordinator.workspaceRecovery?.hostID,
            claimedAgentIDs: claimedWorkspaceAgentIDs,
            promotedRoomIDs: promotedWorkspaceRoomIDs
        )
    }

    private var currentLocalRoomName: String? {
        guard selectedRemoteRoom == nil else { return nil }
        let name = detachedWorkspace?.resolvedSession(using: terminalSession)
            ?? selectedWindow?.sessionName ?? selectedLocalRoomName
        guard let name, tmuxService.containsSession(named: name) else { return nil }
        return name
    }

    /// Primary label for the currently selected session, used as the navigation title.
    /// Returns nil when nothing is selected so the default fallback can be shown.
    private var selectedRoomTitle: String? {
        if let remote = selectedRemoteRoom {
            return remoteRoomPrimaryLabel(hostId: remote.hostId, sessionName: remote.sessionName)
        }
        if let session = currentLocalRoom() {
            return localRoomSortData(session).primaryLabel
        }
        return nil
    }

    /// Computes the primary sidebar label for a remote session using the same logic as `RemoteHostSidebarSection.sortedSessions`.
    private func remoteRoomPrimaryLabel(hostId: String, sessionName: String) -> String? {
        guard let roomStore = coordinator.remoteRoomStore else { return nil }
        guard let session = roomStore.roomsForSidebar(for: hostId).first(where: { $0.sessionName == sessionName }) else {
            return nil
        }
        return RoomSortData.forRemoteRoom(
            session,
            sidebarFields: settings.sidebarFields,
            sidebarTerminalFields: settings.sidebarTerminalFields,
            homeDirectory: roomStore.homeDirectoryByHost[hostId]
        ).primaryLabel
    }

    /// Sort data for a local session, via the shared builder so the sidebar
    /// and the menu bar dropdown order sessions identically.
    private func localRoomSortData(_ session: LocalRoom, paneStates: [String: PaneState]? = nil) -> RoomSortData {
        let states = paneStates ?? windowManager.sidebarPaneStates(includeTelemetry: settings.sidebarFields.contains(.tokenUsage))
        return RoomSortData.forLocalRoom(
            session,
            paneStates: states,
            lastActivity: { states[$0]?.lastAgentActivityAt },
            sidebarFields: settings.sidebarFields,
            sidebarTerminalFields: settings.sidebarTerminalFields
        )
    }

    @ViewBuilder
    private func remoteHostSections(layout: CrossHostRoomsLayout<MacSidebarRoomPayload>) -> some View {
        if settings.hasRemoteHosts, let roomStore = coordinator.remoteRoomStore {
            ForEach(settings.pairedHosts) { host in
                RemoteHostSidebarSection(
                    host: host,
                    connection: coordinator.viewerConnectionManager?.connection(for: host.id),
                    roomStore: roomStore,
                    creatingSelection: creatingSelection,
                    selectedRemoteRoom: $selectedRemoteRoom,
                    isHostDragging: remoteHostDragSourceID == host.id,
                    isHostDropTargeted: remoteHostDropTargetID == host.id,
                    isExpanded: settings.isSidebarHostExpanded(host.id),
                    summary: layout.summary(for: .remote(hostID: host.id)),
                    onToggleExpanded: { settings.toggleSidebarHostExpanded(host.id) },
                    onOpenOrbie: {
                        coordinator.presentOrbiePanel(
                            openWindow: openWindow,
                            hostID: host.id,
                            expectedHostUUID: roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID
                        )
                    },
                    onHeaderFrameChange: { frame in
                        if let frame {
                            remoteHostHeaderFrames.frames[host.id] = frame
                        } else {
                            remoteHostHeaderFrames.frames.removeValue(forKey: host.id)
                        }
                    },
                    onHostDragChanged: { location in
                        remoteHostDragSourceID = host.id
                        remoteHostDropTargetID = remoteHostTarget(
                            for: host.id,
                            at: location
                        )
                    },
                    onHostDragEnded: { location in
                        defer {
                            remoteHostDragSourceID = nil
                            remoteHostDropTargetID = nil
                        }
                        guard let targetID = remoteHostTarget(for: host.id, at: location) else { return }
                        settings.moveHostPairing(sourceID: host.id, targetID: targetID)
                    },
                    onSelect: selectRemoteRoomFromSidebar,
                    onDetachSession: { name, point in detachSession(hostID: host.id, name: name, position: point) },
                    onCreate: { request in
                        Task {
                            await createRemoteRoom(on: host, request: request)
                        }
                    },
                    onRename: { sessionName, newName in
                        let binding = coordinator.viewerConnectionManager?.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
                        renameRemoteRoom(on: host, from: sessionName, to: newName, inputBinding: binding)
                    },
                    onSetDescription: { sessionName, description in
                        sendRemoteRoomDescription(description, for: sessionName, on: host)
                    },
                    onSetColor: { sessionName, color in
                        sendRemoteRoomColor(color, for: sessionName, on: host)
                    },
                    onSetEmoji: { sessionName, emoji in
                        sendRemoteRoomEmoji(emoji, for: sessionName, on: host)
                    },
                    onSetState: { sessionName, state in
                        sendRemoteRoomState(state, for: sessionName, on: host)
                    },
                    onSetPinned: { sessionName, pinned in
                        sendRemoteRoomPinned(pinned, for: sessionName, on: host)
                    },
                    onNewNote: { room in
                        if let target = remoteRoomNoteTarget(for: room, hostID: host.id) {
                            showRoomNotes(target: target, newNote: true)
                        }
                    },
                    claimedAgentIDs: claimedWorkspaceAgentIDs,
                    promotedRoomIDs: promotedWorkspaceRoomIDs,
                    onPromoteToRoom: coordinator.workspaceRoomStore.canMutate && coordinator.workspaceRoomStore.allowsRemoteHost(pairID: host.id)
                        ? { room in promoteRemoteSessionToWorkspaceRoom(room, host: host) }
                        : nil,
                    onToggleYolo: { paneId, enabled in
                        sendRemoteRoomYolo(enabled, paneId: paneId, on: host)
                    },
                    onCloseSession: { sessionName in
                        requestCloseRemoteRoom(sessionName, hostId: host.id)
                    }
                )
            }
        }
    }

    private func remoteHostTarget(for sourceID: String, at location: CGPoint) -> String? {
        RemoteHostDropTarget.hostID(
            at: location,
            orderedHostIDs: settings.pairedHosts.map(\.id),
            headerFrames: remoteHostHeaderFrames.frames,
            excluding: sourceID
        )
    }

    private func roomButton(
        session: LocalRoom,
        paneStates: [String: PaneState],
        help: String? = nil,
        hostBadge: String? = nil,
        activityTimeLabel: String? = nil,
        renameScope: String = "local",
        usesScrollID: Bool = true
    ) -> some View {
        let activeWindow = session.activeWindow
        let data = RoomSidebarData(session: session, paneStates: paneStates, includeTelemetry: settings.sidebarFields.contains(.tokenUsage))
        let renameKey = "\(renameScope):\(session.sessionName)"
        let noteTarget = localRoomNoteTarget(for: session)
        let newNoteAction: (() -> Void)? = noteTarget.map { target in
            { showRoomNotes(target: target, newNote: true) }
        }
        return SidebarRoomNewNoteContainer(
            roomName: session.sessionName,
            accessibilityID: "room-row-new-note-local-\(session.sessionName)",
            onNewNote: newNoteAction
        ) {
            Button {
                if NSApp.currentEvent?.clickCount == 2 {
                    localSessionRenameRequest = renameKey
                } else {
                    selectLocalRoom(session)
                }
            } label: {
                RoomSidebarRow(
                    data: data,
                    hostBadge: hostBadge,
                    activityTimeLabel: activityTimeLabel
                ).equatable()
            }
            .buttonStyle(.plain)
            .help(help ?? "")
            .accessibilityChildren {
                // When the row contains a "Working" ProgressView, SwiftUI merges
                // the Button's children into one `AXBusyIndicator` element and
                // its numeric value clobbers the inner `TerminalProgressBar`'s
                // string `accessibilityValue`. The proxy injects an AX-only child
                // that sits outside that merge so e2e queries (and VoiceOver) can
                // read `Terminal progress` + `60%` regardless of working status.
                RoomProgressAccessibilityProxy(progress: data.progress)
            }
        }
        .id(usesScrollID ? session.sessionName : renameKey)
        .modifier(DescriptionEditingModifier(
            sessionName: session.sessionName,
            currentDescription: data.customDescription,
            currentEmoji: data.customEmoji,
            renameRequest: Binding(
                get: { localSessionRenameRequest == renameKey },
                set: { requested in
                    if !requested, localSessionRenameRequest == renameKey {
                        localSessionRenameRequest = nil
                    }
                }
            ),
            onRename: { sessionName, newName in
                renameLocalRoom(from: sessionName, to: newName, expectedWorkspacePane: session.windows.first?.panes.first?.workspaceIdentity)
            },
            onSetDescription: { sessionName, description in
                guard let identity = session.windows.first?.panes.first?.workspaceIdentity else {
                    attachError = "The terminal is still being discovered. Try again in a moment."
                    return
                }
                Task {
                    do {
                        try await windowManager.setSessionDescription(description, for: sessionName, expectedWorkspacePane: identity)
                    } catch {
                        attachError = error.localizedDescription
                    }
                }
            },
            onSetEmoji: { sessionName, emoji in
                guard let identity = session.windows.first?.panes.first?.workspaceIdentity else {
                    attachError = "The terminal is still being discovered. Try again in a moment."
                    return
                }
                Task {
                    do {
                        try await windowManager.setSessionEmoji(emoji, for: sessionName, expectedWorkspacePane: identity)
                    } catch {
                        attachError = error.localizedDescription
                    }
                }
            },
            additionalMenu: {
                if
                    !session.isOrbie,
                    coordinator.workspaceRoomStore.canMutate,
                    coordinator.workspaceRoomStore.allowsLocalHostForRooms(),
                    coordinator.workspaceRecovery?.hostID != nil,
                    (session.resourceRoom?.id ?? session.windows.lazy.flatMap(\.panes).compactMap { $0.workspaceIdentity?.sessionID }.first) != nil {
                    Button {
                        promoteLocalSessionToWorkspaceRoom(session, data: data)
                    } label: {
                        Label("Promote to Room", symbol: .rectangleStackBadgePlus)
                    }
                }
                if let newNoteAction {
                    Button(action: newNoteAction) {
                        Label("New Note", symbol: .noteTextBadgePlus)
                    }
                }
                Button {
                    toggleLocalRoomPinned(session, pinned: !data.isPinned)
                } label: {
                    Label(
                        data.isPinned ? "Unpin Folder" : "Pin Folder",
                        symbol: data.isPinned ? .pinSlash : .pin
                    )
                }
                Button {
                    detachSession(hostID: nil, name: session.sessionName, position: nil)
                } label: {
                    Label("Open in New Window", symbol: .macwindow)
                }
                Divider()
                ColorContextMenuButtons(currentColor: data.customColor) { newColor in
                    guard let identity = session.windows.first?.panes.first?.workspaceIdentity else {
                        attachError = "The terminal is still being discovered. Try again in a moment."
                        return
                    }
                    Task {
                        do {
                            try await windowManager.setSessionColor(newColor, for: session.sessionName, expectedWorkspacePane: identity)
                        } catch {
                            attachError = error.localizedDescription
                        }
                    }
                }

                StateContextMenuButtons(
                    currentState: data.displayedState,
                    hasOverride: data.cliState != nil
                ) { newState in
                    guard
                        let identity = session.windows.first?.panes.first?.workspaceIdentity,
                        windowManager.setCLISessionState(newState, forSession: session.sessionName, expectedWorkspacePane: identity) else {
                        attachError = "The folder changed. Select the restored folder and try again."
                        return
                    }
                    // A pin that lowers the pending count has no notification;
                    // push the badge down explicitly (issue #702).
                    Task {
                        await coordinator.broadcastBadgeDecreaseIfNeeded()
                    }
                }

                Divider()

                if let agentPaneID = data.agentPaneID {
                    Toggle(isOn: localYoloModeBinding(for: agentPaneID)) {
                        Label("Yolo Mode", symbol: .bolt)
                    }

                    Divider()
                }

                if let activeWindow, let activePane = activeWindow.activePane {
                    Button {
                        attachToTerminal(activePane)
                    } label: {
                        Label("Open in Terminal", symbol: .macwindow)
                    }

                    Divider()
                }

                Divider()

                if let agentPaneID = data.agentPaneID {
                    Button {
                        roomInfoSheet = RoomInfoSheetTarget(paneID: agentPaneID)
                    } label: {
                        Label("Agent Info", symbol: .infoCircle)
                    }
                }

                Button(role: .destructive) {
                    requestCloseRoom(session.sessionName)
                } label: {
                    Label("Close Folder", symbol: .folderBadgeMinus)
                }

                Divider()
            }
        ))
    }

    // MARK: - Detail View

    /// The currently selected remote window, resolved from session store.
    /// Excludes any window pinned to the right pane (`RoomFileTabsState.rightSide`)
    /// from the "follow tmux-active" override — otherwise toggling split on
    /// the active window would leave both panes rendering it.
    private var selectedRemoteWindow: TmuxWindow? {
        guard let remote = selectedRemoteRoom else { return nil }
        let windows = remoteRoomWindows(hostId: remote.hostId, sessionName: remote.sessionName)
        let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
        let rightWindowIds = remoteRoomTabsStates[key]?.rightSideWindowIds ?? []
        let id = WorkspaceTerminalSelection.leftWindowID(
            current: windows.first { $0.id == selectedRemoteWindowId }?.stableId ?? selectedRemoteWindowId,
            orderedIDs: windows.map(\.stableId), activeID: windows.first(where: \.isWindowActive)?.stableId,
            rightSide: rightWindowIds,
            owns: { ownsTerminal(hostID: remote.hostId, windowID: $0) }
        )
        return windows.first { $0.stableId == id }
    }

    /// All windows in the selected remote session
    private var selectedRemoteRoomWindows: [TmuxWindow] {
        guard let remote = selectedRemoteRoom else { return [] }
        return remoteRoomWindows(hostId: remote.hostId, sessionName: remote.sessionName)
    }

    private var selectedRemoteWindowSelection: [WorkspaceTerminalSelection.Window] {
        guard let remote = selectedRemoteRoom else { return [] }
        return selectedRemoteRoomWindows.map { .init($0, hostID: remote.hostId) }
    }

    private func reconcileRemoteWindowSelection(previous: [WorkspaceTerminalSelection.Window], current: [WorkspaceTerminalSelection.Window]) {
        guard let remote = selectedRemoteRoom else { return }
        let old = previous.filter { $0.hostID == remote.hostId && $0.sessionName == remote.sessionName }
        let selected = old.first { $0.id == selectedRemoteWindowId }?.stableId
            ?? current.first { $0.id == selectedRemoteWindowId }?.stableId ?? selectedRemoteWindowId
        let oldActive = old.first(where: \.isWindowActive)?.stableId
        let active = current.first(where: \.isWindowActive)?.stableId
        let tabs = remoteRoomTabsStates[remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)]
        let previousIDs = Set(old.map(\.stableId))
        let currentIDs = Set(current.map(\.stableId))
        let activeWindow = active.flatMap { id in selectedRemoteRoomWindows.first { $0.stableId == id } }
        let activeScope = QuickForkInstanceScope.resolve(
            hostID: remote.hostId,
            sessionName: remote.sessionName,
            activeIdentities: activeWindow?.panes.compactMap(\.workspaceIdentity) ?? [],
            roomIdentities: selectedRemoteRoomWindows.flatMap(\.panes).compactMap(\.workspaceIdentity)
        )
        let baseFollowsActive = detachedWorkspace == nil && oldActive != nil && oldActive != active
            && previousIDs.isSubset(of: currentIDs)
        let followsActive = coordinator.detachedWindows.quickForkWindowGuard.shouldFollowActive(
            baseFollowsActive: baseFollowsActive,
            hostID: remote.hostId,
            sessionName: remote.sessionName,
            serverID: activeScope.serverID,
            sessionID: activeScope.sessionID,
            previousWindowIDs: previousIDs,
            newActiveWindowID: active,
            newActiveWindowName: activeWindow?.windowName,
            newActiveWindowPaneIDs: Set(activeWindow?.panes.map(\.paneId) ?? [])
        )
        let id = WorkspaceTerminalSelection.leftWindowID(
            current: selected, orderedIDs: current.map(\.stableId), activeID: active,
            rightSide: tabs?.rightSideWindowIds ?? [],
            followsActive: followsActive,
            owns: { ownsTerminal(hostID: remote.hostId, windowID: $0) }
        )
        selectedRemoteWindowId = current.first { $0.stableId == id }?.id
    }

    @ViewBuilder private var detailContent: some View {
        if
            detachedWorkspace == nil,
            case let .room(roomID) = coordinator.activeWorkspaceMode {
            MacWorkspaceRoomWorkbenchView(
                roomID: roomID,
                workbenchState: roomWorkbenchRegistry.state(for: roomID),
                onForkRoute: { route in
                    forkWorkspaceRoomRoute(route, roomID: roomID)
                },
                onOpenNotes: { room, newNote in
                    openWorkspaceRoomNotes(room, newNote: newNote)
                },
                onCreateLocalAgent: { rid in
                    roomAgentCreationTarget = WorkspaceRoomAgentCreationTarget(roomID: rid, remoteHost: nil)
                },
                onCreateRemoteAgent: { host, rid in
                    roomAgentCreationTarget = WorkspaceRoomAgentCreationTarget(roomID: rid, remoteHost: host)
                },
                onOpenLocalURL: { url, dirPath, session, window, paneID, behavior, route in
                    handleTerminalURLClick(
                        url,
                        directoryPath: dirPath,
                        session: session,
                        window: window,
                        paneID: paneID,
                        behaviorOverride: behavior,
                        sourceRoomID: roomID,
                        sourceHostID: route.hostID,
                        sourceSessionID: route.directorySessionID
                    )
                },
                onOpenRemoteURL: { url, hostId, sessionName, windowId, paneID, behavior, route in
                    handleRemoteTerminalURLClick(
                        url,
                        hostId: hostId,
                        sessionName: sessionName,
                        windowId: windowId,
                        paneID: paneID,
                        behaviorOverride: behavior,
                        sourceRoomID: roomID,
                        sourceHostID: route.hostID,
                        sourceSessionID: route.directorySessionID
                    )
                },
                onOpenTerminalFileLink: { request, route in
                    guard let sessionName = route.sessionName else { return }
                    pendingRoomFileLink = WorkspaceRoomPendingFileLink(
                        request: request,
                        roomID: roomID,
                        hostID: route.hostID,
                        agentPaneUUID: route.agentID.paneID,
                        pairID: route.pairID,
                        sessionName: sessionName,
                        sessionID: route.directorySessionID,
                        initialSelection: workspaceRoomSelectionSnapshot(for: roomID)
                    )
                },
                roomResources: workspaceRoomResources(for:routes:),
                onOpenResource: openWorkspaceRoomResource(kind:room:route:onOpened:),
                onCloseResource: closeWorkspaceRoomResource(_:),
                resourceContent: workspaceRoomResourceContent(for:room:routes:),
                onUserNavigation: { noteQuickForkUserNavigation() }
            )
        } else if
            let remote = selectedRemoteRoom,
            let connection = coordinator.viewerConnectionManager?.connection(for: remote.hostId) {
            let window = selectedRemoteWindow
            let windows = selectedRemoteRoomWindows.filter { ownsTerminal(hostID: remote.hostId, windowID: $0.stableId) }
            let tabsKey = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
            let remoteTabs = remoteRoomTabsStates[tabsKey]
            let selectedBrowserTab: BrowserTab? = {
                guard
                    let remoteTabs,
                    let selectedId = remoteTabs.selectedBrowserTabId
                else { return nil }
                return remoteTabs.openBrowserTabs.first(where: { $0.id == selectedId })
            }()
            VStack(spacing: 0) {
                RemoteWindowTabBar(
                    windows: windows,
                    sourcePanes: selectedRemoteRoomWindows.flatMap(\.panes),
                    selectedWindow: window,
                    isHostConnected: connection.isHostConnected,
                    hasCurrentHostState: connection.isHostConnected && coordinator.remoteRoomStore?.hasReceivedState(for: remote.hostId) == true,
                    openBrowserTabs: remoteTabs?.openBrowserTabs ?? [],
                    selectedBrowserTabId: remoteTabs?.selectedBrowserTabId,
                    sessionTabs: remoteTabs,
                    onSelectWindow: { newWindow in
                        if !ownsTerminal(hostID: remote.hostId, windowID: newWindow.stableId), coordinator.detachedWindows.focus(hostID: remote.hostId, windowID: newWindow.stableId) {
                            return
                        }
                        let tabs = remoteRoomTabsStates[tabsKey]
                        let payload = TabDragPayload.window(newWindow.stableId)
                        if tabs?.rightSide.contains(payload) == true {
                            // Right-side window: route the click to the
                            // right pane's selection so the left pane
                            // keeps showing whatever it had.
                            if tabs?.selectedRight != payload || !targetsRightPane {
                                noteQuickForkUserNavigation()
                            }
                            recordUserTabSelection()
                            tabs?.selectRemoteRightTerminal(newWindow.stableId)
                            requestAutomaticTabFit(windowID: newWindow.stableId)
                            return
                        }
                        selectTerminalWindow(stableId: newWindow.stableId)
                    },
                    onCloseWindow: { windowToClose in
                        requestCloseRemoteWindow(windowToClose, hostId: remote.hostId)
                    },
                    onNewWindow: { createTerminalTab() },
                    isNewTabMenuPresented: $showingNewTabMenu,
                    agentConfiguration: agentTabConfiguration(
                        sessionName: remote.sessionName,
                        hostID: remote.hostId,
                        fallbackDirectory: window?.activePane?.currentPath
                    ),
                    onRenameWindow: { window in
                        beginTerminalTabRename(hostID: remote.hostId, pane: window.activePane)
                    },
                    onSelectBrowserTab: { tabId in
                        selectRemoteBrowserTab(
                            tabId,
                            hostId: remote.hostId,
                            sessionName: remote.sessionName
                        )
                    },
                    onCloseBrowserTab: { tabId in
                        closeRemoteBrowserTab(
                            tabId,
                            hostId: remote.hostId,
                            sessionName: remote.sessionName
                        )
                    },
                    onToggleSplit: { payload in
                        toggleRemoteSplit(payload, hostId: remote.hostId, sessionName: remote.sessionName)
                    },
                    onReorderWindows: { newOrder, rollbackOrder in
                        reorderRemoteWindows(
                            hostId: remote.hostId,
                            sessionName: remote.sessionName,
                            to: newOrder,
                            rollbackOrder: rollbackOrder,
                            connection: connection
                        )
                    },
                    onReorderBrowserTabs: { newOrder in
                        reorderRemoteBrowserTabs(
                            hostId: remote.hostId,
                            sessionName: remote.sessionName,
                            to: newOrder
                        )
                    },
                    onSelectFileTab: { id in
                        selectRemoteFileTab(id, hostID: remote.hostId, sessionName: remote.sessionName)
                    },
                    onCloseFileTab: { id in
                        closeRemoteFileTab(id, hostID: remote.hostId, sessionName: remote.sessionName)
                    },
                    onNewResource: supportsIndependentResources(hostID: remote.hostId) ? { openIndependentResource($0, hostID: remote.hostId, sessionName: remote.sessionName) } : nil,
                    onDetachWindow: { sourceWindow, point in
                        detachTerminal(hostID: remote.hostId, windowID: sourceWindow.stableId, position: point)
                    }
                )
                .environment(\.workbenchTabContext, tabContext(hostID: remote.hostId, session: remote.sessionName))

                remoteDetailContentArea(
                    remote: remote,
                    connection: connection,
                    window: window,
                    sessionTabs: remoteTabs,
                    selectedBrowserTab: selectedBrowserTab
                )
                .backgroundPreferenceValue(WorkbenchTabSwipeExclusionKey.self) { exclusions in
                    if let remoteTabs {
                        GeometryReader { geometry in
                            WorkbenchTabSwipe(
                                tabs: remoteTabs,
                                isEnabled: !isPresentingRoomPicker && isRoomWorkspaceVisible,
                                excludedRects: exclusions.map { geometry[$0] },
                                allowsSwipe: { remoteTabs.allowsTabSwipe(onRight: $0) },
                                hasTarget: { swipedTabPreviewTitle(direction: $0, onRight: $1) != nil },
                                onProgress: updateMacTabSwipePreview,
                                onSwipe: selectSwipedTab
                            )
                        }
                    }
                }
            }
            .background {
                if let remoteTabs {
                    WorkbenchSplitFocus(tabs: remoteTabs, isEnabled: isRoomWorkspaceVisible) { recordUserTabSelection() }
                }
            }
            .id("\(remote.hostId)-\(remote.sessionName)")
        } else if let session = currentLocalRoom() {
            let window = selectedWindow.flatMap { selected in
                session.windows.first { $0.stableId == selected.stableId }
            }
            // Legacy utility-tab flags are presentation-only, never tmux targets.
            let windowID = window?.id ?? ""
            let browserState = fileBrowserStates[session.sessionName]
            let sessionTabs = roomFileTabsStates[session.sessionName]
            let directoryPath = localDirectoryPath(sessionName: session.sessionName, window: window)
            let selectedFileTab: OpenFileTab? = {
                guard let sessionTabs, let id = sessionTabs.selectedFileTabId else { return nil }
                return sessionTabs.openFileTabs.first(where: { $0.id == id })
            }()
            let selectedBrowserTab: BrowserTab? = {
                guard let sessionTabs, let id = sessionTabs.selectedBrowserTabId else { return nil }
                return sessionTabs.openBrowserTabs.first(where: { $0.id == id })
            }()
            let isFileBrowserActive = showsLocalFileTree(for: window)
            let isGitActive = sessionTabs?.isGitSelected == true
            let isAnyFileViewActive = isFileBrowserActive || isGitActive
                || selectedFileTab != nil || selectedBrowserTab != nil
            VStack(spacing: 0) {
                if let sessionTabs {
                    WindowTabBar(
                        session: LocalRoom(sessionName: session.sessionName, windows: session.windows.filter { ownsTerminal(hostID: nil, windowID: $0.stableId) }),
                        selectedWindow: window,
                        isFileBrowserSelected: isFileBrowserActive && selectedFileTab == nil && selectedBrowserTab == nil,
                        isGitBrowserSelected: isGitActive,
                        gitChangedFileCount: gitChangedFileCount(
                            sessionName: session.sessionName,
                            directoryPath: directoryPath
                        ),
                        isAnyFileViewActive: isAnyFileViewActive,
                        sessionTabs: sessionTabs,
                        onSelectWindow: { newWindow in
                            if !ownsTerminal(hostID: nil, windowID: newWindow.stableId), coordinator.detachedWindows.focus(hostID: nil, windowID: newWindow.stableId) {
                                return
                            }
                            let tabs = roomFileTabsStates[session.sessionName]
                            let payload = TabDragPayload.window(newWindow.stableId)
                            if tabs?.rightSide.contains(payload) == true {
                                // Right-side window: route the click to the
                                // right pane's selection so the left pane
                                // keeps showing whatever it had.
                                if let tabs {
                                    if tabs.selectedRight != payload || !targetsRightPane {
                                        noteQuickForkUserNavigation()
                                    }
                                    selectLocalRightTerminal(newWindow.stableId, sessionName: session.sessionName, tabs: tabs)
                                }
                                requestAutomaticTabFit(windowID: newWindow.stableId)
                                return
                            }
                            selectTerminalWindow(stableId: newWindow.stableId)
                        },
                        onCloseWindow: { windowToClose in
                            requestCloseWindow(windowToClose)
                        },
                        onNewWindow: { createTerminalTab() },
                        isNewTabMenuPresented: $showingNewTabMenu,
                        agentConfiguration: agentTabConfiguration(
                            sessionName: session.sessionName,
                            hostID: nil,
                            fallbackDirectory: directoryPath
                        ),
                        onRenameWindow: { window in
                            let pane = localTerminalMenuPanes(for: window).first { $0.paneId == window.activePane?.paneId }
                            beginTerminalTabRename(hostID: nil, pane: pane)
                        },
                        onSelectFileBrowser: {
                            noteQuickForkUserNavigation()
                            if fileBrowserStates[session.sessionName] == nil {
                                fileBrowserStates[session.sessionName] = FileBrowserState()
                            }
                            let tabs = tabStore.tabs(hostID: nil, session: session.sessionName)
                            let onRight = tabs.rightSide.contains(.fileExplorer)
                            tabStore.userDidSelectTab(hostID: nil, session: session.sessionName, onRight: onRight)
                            if onRight {
                                // Folder button lives on the right pane:
                                // route the click to the right-side
                                // selection so the left pane is untouched.
                                tabs.selectedRight = .fileExplorer
                                return
                            }
                            fileBrowserActiveWindowIds.insert(windowID)
                            tabs.isGitSelected = false
                            tabs.selectedFileTabId = nil
                            tabs.selectedBrowserTabId = nil
                        },
                        onSelectGitBrowser: {
                            openGitTab(sessionName: session.sessionName, directory: directoryPath, windowID: windowID)
                        },
                        onCloseGitBrowser: {
                            closeGitTab(sessionName: session.sessionName)
                        },
                        onSelectFileTab: { tabId in
                            selectFileTab(tabId, sessionName: session.sessionName, windowId: windowID)
                        },
                        onCloseFileTab: { tabId in
                            closeOpenFileTab(tabId, sessionName: session.sessionName)
                        },
                        onSelectBrowserTab: { tabId in
                            selectBrowserTab(tabId, sessionName: session.sessionName, windowId: windowID)
                        },
                        onCloseBrowserTab: { tabId in
                            closeBrowserTab(tabId, sessionName: session.sessionName)
                        },
                        onToggleSplit: { payload in
                            toggleSplit(payload, sessionName: session.sessionName, windowId: windowID)
                        },
                        onMoveTab: { tab in
                            switch tab {
                            case .file:
                                rememberFolderForOpenFile(tab, sessionName: session.sessionName, tabs: sessionTabs, layoutChanged: true)
                                if let folder = resolveFolder(forSession: session.sessionName) {
                                    pendingFolderLayouts[session.sessionName]?[folder]?.updatesTabOrder = true
                                    pendingFolderLayouts[session.sessionName]?[folder]?.privateTabOrder = nil
                                }
                            case let .browser(id):
                                rememberBrowserPlacement(id, sessionName: session.sessionName, tabs: sessionTabs, updatesTabOrder: true)
                            default: break
                            }
                        },
                        onShowInFileExplorer: { path in
                            revealInFileExplorer(
                                path: path,
                                sessionName: session.sessionName,
                                windowId: windowID
                            )
                        },
                        onAcceptOpenSuggestion: { suggestion in
                            openFileInNewTab(
                                path: suggestion.filePath,
                                directoryPath: suggestion.directoryPath,
                                sessionName: session.sessionName,
                                windowId: windowID,
                                origin: openSuggestionOrigin(
                                    for: windowID,
                                    sessionName: session.sessionName
                                )
                            )
                            markdownOpenSuggestionStore.dismiss(sessionName: session.sessionName)
                        },
                        onReorderWindows: { newOrder, rollbackOrder in
                            reorderWindows(
                                in: session.sessionName,
                                to: newOrder,
                                rollbackOrder: rollbackOrder
                            )
                        },
                        onReorderFileTabs: { newOrder in
                            reorderFileTabs(in: session.sessionName, to: newOrder)
                        },
                        onReorderBrowserTabs: { newOrder in
                            reorderBrowserTabs(in: session.sessionName, to: newOrder)
                        },
                        onNewResource: { openIndependentResource($0, hostID: nil, sessionName: session.sessionName) },
                        onDetachWindow: { sourceWindow, point in
                            detachTerminal(hostID: nil, windowID: sourceWindow.stableId, position: point)
                        }
                    )
                    .environment(\.workbenchTabContext, tabContext(hostID: nil, session: session.sessionName))
                }

                detailContentArea(
                    window: window,
                    session: session,
                    directoryPath: directoryPath,
                    isFileBrowserActive: isFileBrowserActive,
                    isGitActive: isGitActive,
                    browserState: browserState,
                    sessionTabs: roomFileTabsStates[session.sessionName],
                    selectedBrowserTab: selectedBrowserTab
                )
                .backgroundPreferenceValue(WorkbenchTabSwipeExclusionKey.self) { exclusions in
                    if let sessionTabs {
                        GeometryReader { geometry in
                            WorkbenchTabSwipe(
                                tabs: sessionTabs,
                                isEnabled: !isPresentingRoomPicker && isRoomWorkspaceVisible,
                                excludedRects: exclusions.map { geometry[$0] },
                                allowsSwipe: { sessionTabs.allowsTabSwipe(onRight: $0, leftFileBrowserActive: isFileBrowserActive) },
                                hasTarget: { swipedTabPreviewTitle(direction: $0, onRight: $1) != nil },
                                onProgress: updateMacTabSwipePreview,
                                onSwipe: selectSwipedTab
                            )
                        }
                    }
                }
            }
            .background {
                if let sessionTabs {
                    WorkbenchSplitFocus(tabs: sessionTabs, isEnabled: isRoomWorkspaceVisible) {
                        tabStore.pendingPaneSelection = nil
                        if coordinator.workspaceRecoveryReady, coordinator.workspaceRecovery?.phase != .restoring {
                            tabStore.userDidSelectRoom()
                        }
                    }
                }
            }
            .id(session.sessionName)
            .task(id: coordinator.workspaceRecoveryReady && sessionTabs?.isGitOpen == true ? directoryPath : nil) {
                guard sessionTabs?.isGitOpen == true else { return }
                // Keep an open Git tab's badge current even when another tab is selected.
                await eagerlyLoadGitStatus(
                    sessionName: session.sessionName,
                    directoryPath: directoryPath
                )
            }
        } else if tmuxService.panes.isEmpty && !settings.hasRemoteHosts {
            NewRoomContent(
                title: "Start in Folder",
                projects: projects,
                isLoadingProjects: isLoadingProjects,
                creatingSelection: creatingSelection,
                onCreate: { request in
                    createNewRoom(request: request)
                },
                launchAgents: localLaunchAgents,
                directorySource: localDirectorySource,
                pluginShortName: { coordinator.pluginRegistry?.manifest($0)?.shortName ?? $0 },
                popover: false
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    ContentUnavailableView(
                        "Select a Room or Folder",
                        symbol: .terminal,
                        description: "Choose a room or folder from the sidebar to open its workspace."
                    )
                    Spacer()
                }
                Spacer()
            }
        }
    }

    // MARK: - Remote Detail Body

    /// Renders the remote session detail area below the tab bar. When the
    /// session has any tabs flipped to the right pane
    /// (`RoomFileTabsState.isSplit`), draws a left pane + draggable
    /// divider + right pane laid out side by side. Otherwise renders the
    /// single-pane content unchanged.
    @ViewBuilder
    private func remoteDetailContentArea(
        remote: RemoteRoomSelection,
        connection: ViewerConnection,
        window: TmuxWindow?,
        sessionTabs: RoomFileTabsState?,
        selectedBrowserTab: BrowserTab?
    ) -> some View {
        if let sessionTabs, sessionTabs.isSplit {
            SplitDetailContent(
                sessionTabs: sessionTabs,
                onSplitRatioEdited: sessionTabs.recordRemoteSplitRatio,
                left: {
                    remoteLeftPaneContent(
                        remote: remote,
                        connection: connection,
                        window: window,
                        selectedBrowserTab: selectedBrowserTab
                    )
                },
                right: {
                    remoteRightPaneContent(
                        remote: remote,
                        connection: connection,
                        sessionTabs: sessionTabs
                    )
                }
            )
        } else {
            remoteLeftPaneContent(
                remote: remote,
                connection: connection,
                window: window,
                selectedBrowserTab: selectedBrowserTab
            )
        }
    }

    @ViewBuilder
    private func remoteFilesContent(_ tab: FileBrowserTab, remote: RemoteRoomSelection, connection: ViewerConnection) -> some View {
        if
            tabStore.unavailableRemoteFileIDs.contains(tab.id)
            || !coordinator.viewerWorkspaceRecovery.allowsRendering(hostID: remote.hostId, session: remote.sessionName, store: tabStore) {
            ContentUnavailableView(
                "Files Source Unavailable", symbol: .exclamationmarkTriangle,
                description: "The saved Files tab will reconnect when its original terminal is available."
            )
        } else {
            let hostID = remote.hostId
            let manager = coordinator.viewerConnectionManager
            WorkspaceFileBrowserView(
                tab: tab,
                source: .remote(
                    hostID: hostID,
                    paneID: tab.sourcePaneID,
                    resourceSessionID: tab.hostTab?.resourceSessionID,
                    connection: connection
                )
            ) {
                .remote(
                    hostID: hostID,
                    paneID: tab.sourcePaneID,
                    resourceSessionID: tab.hostTab?.resourceSessionID,
                    connection: manager?.connection(for: hostID)
                )
            }
        }
    }

    /// Renders the body of a remote session's detail pane: either the live
    /// in-app browser tab content (when one is selected) or the remote tmux
    /// pane layout. Web links clicked in the remote terminal flow through
    /// `handleRemoteTerminalURLClick` so the per-domain rules and
    /// `browserLinkBehavior` prompt apply identically to local sessions.
    @ViewBuilder
    private func remoteLeftPaneContent(
        remote: RemoteRoomSelection,
        connection: ViewerConnection,
        window: TmuxWindow?,
        selectedBrowserTab: BrowserTab?
    ) -> some View {
        let tabsKey = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
        if let tabs = remoteRoomTabsStates[tabsKey], let id = tabs.selectedFileTabId, let tab = tabs.directoryTabs[id] {
            remoteFilesContent(tab, remote: remote, connection: connection)
                .id(tab.id)
        } else if let selectedBrowserTab, let tab = remoteRoomTabsStates[tabsKey]?.remoteSimulatorTabs[selectedBrowserTab.id] {
            RemoteSimulatorView(tab: tab, client: connection.relayClient).id("\(tab.id):\(tab.sessionName)")
        } else if let selectedBrowserTab, let tab = remoteRoomTabsStates[tabsKey]?.remoteBrowserTabs[selectedBrowserTab.id] {
            RemoteBrowserView(tab: tab, client: connection.relayClient, onOpenFile: { path in
                openIndependentResource(.files, hostID: remote.hostId, sessionName: remote.sessionName, location: (path as NSString).deletingLastPathComponent, selectedFile: path)
            }) { opened in
                claimBrowser(opened.id, hostID: remote.hostId, session: remote.sessionName, windowID: opened.windowID)
                syncHostBrowserTabs(hostId: remote.hostId, sessionName: remote.sessionName, client: connection.relayClient)
                selectRemoteBrowserTab(opened.id, hostId: remote.hostId, sessionName: remote.sessionName)
            }.id("\(tab.id):\(tab.sessionName)")
        } else if let selectedBrowserTab, let state = remoteRoomTabsStates[tabsKey]?.agentBrowserStates[selectedBrowserTab.id] {
            AgentBrowserTabContentView(state: state, workspaceID: agentBrowserWorkspace.id)
                .id(selectedBrowserTab.id)
        } else if
            let selectedBrowserTab,
            let browserTabState = remoteRoomTabsStates[tabsKey]?.browserStates[selectedBrowserTab.id] {
            BrowserTabContentView(
                state: browserTabState,
                onTitleChange: { newTitle in
                    updateRemoteBrowserTabTitle(
                        tabId: selectedBrowserTab.id,
                        hostId: remote.hostId,
                        sessionName: remote.sessionName,
                        title: newTitle
                    )
                },
                onURLChange: { newURL in
                    updateRemoteBrowserTabURL(
                        tabId: selectedBrowserTab.id,
                        hostId: remote.hostId,
                        sessionName: remote.sessionName,
                        url: newURL
                    )
                },
                onRequestNewTab: { newURL in
                    openRemoteBrowserTab(
                        url: newURL,
                        hostId: remote.hostId,
                        sessionName: remote.sessionName,
                        originWindowId: selectedBrowserTab.originWindowId,
                        parentTabId: selectedBrowserTab.id
                    )
                },
                onRequestClose: {
                    closeRemoteBrowserTab(
                        selectedBrowserTab.id,
                        hostId: remote.hostId,
                        sessionName: remote.sessionName
                    )
                }
            )
            .id(selectedBrowserTab.id)
        } else if let window, ownsTerminal(hostID: remote.hostId, windowID: window.stableId) {
            RemoteWindowPaneLayoutView(
                window: window,
                connection: connection,
                settings: settings,
                onOpenURL: { url, paneID, behavior in
                    handleRemoteTerminalURLClick(
                        url,
                        hostId: remote.hostId,
                        sessionName: remote.sessionName,
                        windowId: window.id,
                        paneID: paneID,
                        behaviorOverride: behavior
                    )
                }
            )
            .modifier(DetachedTerminalPresentation(hostID: remote.hostId, windowID: window.stableId))
        } else {
            emptyLeftPane
        }
    }

    /// Renders the right pane of the remote split layout by dispatching on
    /// the `selectedRight` payload — window terminal or browser tab. File
    /// explorer / file tab payloads can't reach here for remote sessions
    /// (no source view emits them), so those branches fall back to the
    /// placeholder.
    @ViewBuilder
    private func remoteRightPaneContent(
        remote: RemoteRoomSelection,
        connection: ViewerConnection,
        sessionTabs: RoomFileTabsState
    ) -> some View {
        switch sessionTabs.selectedRight {
        case let .window(id):
            if let rightWindow = selectedRemoteRoomWindows.first(where: { $0.stableId == id }) {
                RemoteWindowPaneLayoutView(
                    window: rightWindow,
                    connection: connection,
                    settings: settings,
                    onOpenURL: { url, paneID, behavior in
                        handleRemoteTerminalURLClick(
                            url,
                            hostId: remote.hostId,
                            sessionName: remote.sessionName,
                            windowId: rightWindow.id,
                            paneID: paneID,
                            behaviorOverride: behavior
                        )
                    }
                )
                .id("right-remote-\(rightWindow.id)")
                .modifier(DetachedTerminalPresentation(hostID: remote.hostId, windowID: rightWindow.stableId))
                .accessibilityIdentifier("split-right-pane")
            } else {
                rightPanePlaceholder
            }
        case let .browser(id):
            if let tab = sessionTabs.remoteSimulatorTabs[id] {
                RemoteSimulatorView(tab: tab, client: connection.relayClient)
                    .id("\(tab.id):\(tab.sessionName)")
                    .accessibilityIdentifier("split-right-pane")
            } else if let tab = sessionTabs.remoteBrowserTabs[id] {
                RemoteBrowserView(tab: tab, client: connection.relayClient, onOpenFile: { path in
                    openIndependentResource(.files, hostID: remote.hostId, sessionName: remote.sessionName, location: (path as NSString).deletingLastPathComponent, selectedFile: path)
                }) { opened in
                    claimBrowser(opened.id, hostID: remote.hostId, session: remote.sessionName, windowID: opened.windowID)
                    syncHostBrowserTabs(hostId: remote.hostId, sessionName: remote.sessionName, client: connection.relayClient)
                    sessionTabs.rightSide.insert(.browser(opened.id))
                    selectRemoteBrowserTab(opened.id, hostId: remote.hostId, sessionName: remote.sessionName)
                }
                .id("\(tab.id):\(tab.sessionName)")
                .accessibilityIdentifier("split-right-pane")
            } else if let state = sessionTabs.agentBrowserStates[id] {
                AgentBrowserTabContentView(state: state, workspaceID: agentBrowserWorkspace.id)
                    .id(id)
                    .accessibilityIdentifier("split-right-pane")
            } else if
                let tab = sessionTabs.openBrowserTabs.first(where: { $0.id == id }),
                let tabState = sessionTabs.browserStates[id] {
                BrowserTabContentView(
                    state: tabState,
                    onTitleChange: { newTitle in
                        updateRemoteBrowserTabTitle(
                            tabId: id,
                            hostId: remote.hostId,
                            sessionName: remote.sessionName,
                            title: newTitle
                        )
                    },
                    onURLChange: { newURL in
                        updateRemoteBrowserTabURL(
                            tabId: id,
                            hostId: remote.hostId,
                            sessionName: remote.sessionName,
                            url: newURL
                        )
                    },
                    onRequestNewTab: { newURL in
                        openRemoteBrowserTab(
                            url: newURL,
                            hostId: remote.hostId,
                            sessionName: remote.sessionName,
                            originWindowId: tab.originWindowId,
                            parentTabId: tab.id
                        )
                    },
                    onRequestClose: {
                        closeRemoteBrowserTab(
                            tab.id,
                            hostId: remote.hostId,
                            sessionName: remote.sessionName
                        )
                    }
                )
                .id("right-remote-\(tab.id)")
                .accessibilityIdentifier("split-right-pane")
            } else {
                rightPanePlaceholder
            }
        case let .file(id):
            if let tab = sessionTabs.directoryTabs[id] {
                remoteFilesContent(tab, remote: remote, connection: connection)
                    .id(tab.id)
            } else {
                rightPanePlaceholder
            }
        case .fileExplorer,
             .git,
             nil:
            rightPanePlaceholder
        }
    }

    // MARK: - Detail Content Area (split-aware)

    /// Renders the content area below the tab bar. When the session has any
    /// tabs sent to the right pane (`RoomFileTabsState.isSplit`), draws a
    /// left pane + draggable divider + right pane laid out side by side.
    /// Otherwise renders the single-pane content unchanged.
    @ViewBuilder
    private func detailContentArea(
        window: LocalTmuxWindow?,
        session: LocalRoom?,
        directoryPath: String,
        isFileBrowserActive: Bool,
        isGitActive: Bool,
        browserState: FileBrowserState?,
        sessionTabs: RoomFileTabsState?,
        selectedBrowserTab: BrowserTab?
    ) -> some View {
        if let sessionTabs, sessionTabs.isSplit, let session {
            SplitDetailContent(
                sessionTabs: sessionTabs,
                onSplitRatioChanged: { rememberLocalSplitRatio(sessionName: session.sessionName, tabs: sessionTabs) },
                left: {
                    leftPaneContent(
                        window: window,
                        session: session,
                        directoryPath: directoryPath,
                        isFileBrowserActive: isFileBrowserActive,
                        isGitActive: isGitActive,
                        browserState: browserState,
                        sessionTabs: sessionTabs,
                        selectedBrowserTab: selectedBrowserTab
                    )
                },
                right: {
                    rightPaneContent(
                        sessionName: session.sessionName,
                        directoryPath: directoryPath,
                        browserState: browserState,
                        sessionTabs: sessionTabs
                    )
                }
            )
        } else {
            leftPaneContent(
                window: window,
                session: session,
                directoryPath: directoryPath,
                isFileBrowserActive: isFileBrowserActive,
                isGitActive: isGitActive,
                browserState: browserState,
                sessionTabs: sessionTabs,
                selectedBrowserTab: selectedBrowserTab
            )
        }
    }

    @ViewBuilder
    private func leftPaneContent(
        window: LocalTmuxWindow?,
        session: LocalRoom?,
        directoryPath: String,
        isFileBrowserActive: Bool,
        isGitActive: Bool,
        browserState: FileBrowserState?,
        sessionTabs: RoomFileTabsState?,
        selectedBrowserTab: BrowserTab?
    ) -> some View {
        if let id = sessionTabs?.selectedFileTabId, let tab = sessionTabs?.directoryTabs[id] {
            WorkspaceFileBrowserView(
                tab: tab,
                source: .local(
                    paneID: tab.sourcePaneID,
                    tmux: tmuxService,
                    windows: windowManager
                ) { operation in
                    guard AppCoordinator.isFileBrowserUserInteraction(operation) else { return }
                    coordinator.recordFileBrowserUserInteraction(
                        paneID: tab.sourcePaneID,
                        resourceSessionID: tab.hostTab?.resourceSessionID
                    )
                }
            )
            .id(tab.id)
        } else if
            let sessionTabs, let id = sessionTabs.selectedFileTabId,
            let tab = sessionTabs.openFileTabs.first(where: { $0.id == id }) {
            OpenFileTabContentView(tab: tab, sessionTabs: sessionTabs)
                .id(tab.id)
        } else if let selectedBrowserTab, let state = sessionTabs?.simulatorStates[selectedBrowserTab.id] {
            SimulatorTabContentView(state: state, workspaceID: simulatorWorkspace.id)
                .id(selectedBrowserTab.id)
        } else if let selectedBrowserTab, let state = sessionTabs?.agentBrowserStates[selectedBrowserTab.id] {
            AgentBrowserTabContentView(state: state, workspaceID: agentBrowserWorkspace.id)
                .id(selectedBrowserTab.id)
        } else if
            let selectedBrowserTab,
            let session,
            let browserTabState = roomFileTabsStates[session.sessionName]?.browserStates[selectedBrowserTab.id] {
            BrowserTabContentView(
                state: browserTabState,
                onTitleChange: { newTitle in
                    updateBrowserTabTitle(
                        tabId: selectedBrowserTab.id,
                        sessionName: session.sessionName,
                        title: newTitle
                    )
                },
                onURLChange: { newURL in
                    updateBrowserTabURL(
                        tabId: selectedBrowserTab.id,
                        sessionName: session.sessionName,
                        url: newURL
                    )
                },
                onRequestNewTab: { newURL in
                    openBrowserTab(
                        url: newURL,
                        sessionName: session.sessionName,
                        windowId: window?.id ?? "",
                        originWindowId: selectedBrowserTab.originWindowId,
                        parentTabId: selectedBrowserTab.id
                    )
                },
                onRequestClose: {
                    closeBrowserTab(selectedBrowserTab.id, sessionName: session.sessionName)
                }
            )
            .id(selectedBrowserTab.id)
        } else if
            isFileBrowserActive,
            let browserState,
            let session,
            let sessionTabs {
            FileBrowserView(
                directoryPath: directoryPath,
                state: browserState,
                sessionTabs: sessionTabs,
                onOpenFileInNewTab: { path in
                    openFileInNewTab(
                        path: path,
                        directoryPath: directoryPath,
                        sessionName: session.sessionName,
                        windowId: window?.id ?? ""
                    )
                }
            )
        } else if isGitActive, let session {
            gitPane(windowId: window?.id ?? "", sessionName: session.sessionName, directoryPath: directoryPath)
        } else if
            let window, ownsTerminal(hostID: nil, windowID: window.stableId),
            sessionTabs?.rightSide.contains(.window(window.stableId)) != true {
            WindowPaneLayoutView(
                window: window,
                onOpenURL: { url, paneID, behavior in
                    handleTerminalURLClick(
                        url,
                        directoryPath: directoryPath,
                        session: session,
                        window: window,
                        paneID: paneID,
                        behaviorOverride: behavior
                    )
                }
            )
            .modifier(DetachedTerminalPresentation(hostID: nil, windowID: window.stableId))
        } else {
            emptyLeftPane
        }
    }

    private var emptyLeftPane: some View {
        ContentUnavailableView(
            "No Tab Selected",
            symbol: .terminal,
            description: "Select a tab or create a new terminal using +."
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The Git tab's content (issue #258), backed by a per-session
    /// ``GitWorkbenchStore`` cached in `gitWorkbenchStores`. The store is built
    /// lazily here (in `.task`, never during `body` evaluation) so the git state
    /// survives tab/session switches, and rebuilt when the working directory
    /// changes so it tracks the same folder as the file explorer.
    @ViewBuilder
    private func gitPane(
        windowId: String,
        sessionName: String,
        directoryPath requestedPath: String
    ) -> some View {
        let existing = gitWorkbenchStores[sessionName]
        let directoryPath = existing?.directory(for: requestedPath) ?? requestedPath
        if let entry = gitWorkbenchStores[sessionName], entry.path == directoryPath {
            GitRecoveryContent(entry: entry) {
                GitBrowserView(
                    store: entry.store,
                    directoryPath: directoryPath,
                    onOpenFileInNewTab: { path in
                        openFileInNewTab(
                            path: path,
                            directoryPath: directoryPath,
                            sessionName: sessionName,
                            windowId: windowId,
                            // Remember the file came from the Git tab so closing it
                            // returns here instead of the File Explorer.
                            origin: .gitTab(windowId: windowId)
                        )
                    },
                    onShowInFileExplorer: { path in
                        revealInFileExplorer(
                            path: path,
                            sessionName: sessionName,
                            windowId: windowId
                        )
                    }
                )
            }
            .id(ObjectIdentifier(entry))
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: coordinator.workspaceRecoveryReady ? directoryPath : nil) {
                    ensureGitStore(sessionName: sessionName, directoryPath: directoryPath)
                }
        }
    }

    /// Changed-file count for a session's Git tab badge (issue #573), read live
    /// from the session's cached GitWorkbench store's `summary`. The store keeps
    /// it fresh on its own (via the provider's repository watcher). Returns 0
    /// until the store exists for this directory and has finished its first load
    /// (`summary == nil`), so a clean repository shows no badge.
    @MainActor
    private func gitChangedFileCount(sessionName: String, directoryPath: String) -> Int {
        guard
            let entry = gitWorkbenchStores[sessionName],
            entry.path == directoryPath || entry.retainsDirectory
        else { return 0 }
        return entry.store.summary?.changedFileCount ?? 0
    }

    /// Loads an open Git tab's status while another tab is selected.
    /// The per-session store and its repository watcher keep the badge current.
    @MainActor
    private func eagerlyLoadGitStatus(sessionName: String, directoryPath: String) async {
        guard coordinator.workspaceRecoveryReady else { return }
        ensureGitStore(sessionName: sessionName, directoryPath: directoryPath)
        await gitWorkbenchStores[sessionName]?.load()
    }

    /// Creates (or rebuilds, on a directory change) the cached GitWorkbench
    /// store for a session. Safe to call from `.task`/event handlers; never call
    /// it during `body` evaluation since it mutates `@State`. The working-tree
    /// root is passed as `repositoryURL` so the Changes-tab file callbacks get
    /// absolute URLs.
    @MainActor
    private func ensureGitStore(sessionName: String, directoryPath requestedPath: String, selectingDirectory: Bool = false) {
        guard coordinator.workspaceRecoveryReady else { return }
        let recovery = tabStore.takeGitRecovery(for: sessionName)
        let directoryPath = selectingDirectory ? requestedPath
            : recovery?.directory ?? gitWorkbenchStores[sessionName]?.directory(for: requestedPath) ?? requestedPath
        if recovery == nil, let entry = gitWorkbenchStores[sessionName], entry.path == directoryPath {
            if selectingDirectory {
                entry.retainsDirectory = true
            }
            return
        }
        let provider = gitProviderClient.provider(URL(fileURLWithPath: directoryPath))
        let entry = GitStoreEntry(
            path: directoryPath,
            provider: provider,
            configuration: .ctrlx(
                repositoryURL: URL(fileURLWithPath: directoryPath),
                preferences: preferences
            ),
            recovery: recovery,
            retainsDirectory: selectingDirectory
        )
        gitWorkbenchStores[sessionName] = entry
    }

    private func localDirectoryPath(sessionName: String, window: LocalTmuxWindow?, onRight: Bool = false) -> String {
        WorkbenchDirectoryContext.resolve(
            terminalPath: window?.activePane?.currentPath,
            tabs: roomFileTabsStates[sessionName],
            retainedGitPath: gitWorkbenchStores[sessionName]?.path,
            homeDirectory: NSHomeDirectory(),
            onRight: onRight
        )
    }

    /// Switches the given window to the File Explorer and asks it to reveal
    /// `path`. Shared by the tab bar's "Show in File Explorer" affordance and
    /// the Git tab's right-click menu so both behave identically.
    @MainActor
    private func revealInFileExplorer(path: String, sessionName: String, windowId: String) {
        openDirectoryTab(
            sessionName: sessionName,
            windowID: windowId,
            hostID: nil,
            paneIDs: [],
            fallbackPaneID: nil,
            path: (path as NSString).deletingLastPathComponent,
            selectedFile: path
        )
    }

    /// Renders the right pane of the split layout by dispatching on the
    /// `selectedRight` payload — window terminal, file explorer, browser
    /// tab, or file tab — and falls back to a placeholder when nothing is
    /// picked or the referenced content has gone away.
    @ViewBuilder
    private func rightPaneContent(
        sessionName: String,
        directoryPath: String,
        browserState: FileBrowserState?,
        sessionTabs: RoomFileTabsState
    ) -> some View {
        switch sessionTabs.selectedRight {
        case let .window(id):
            if
                let window = tmuxService.windows.first(where: {
                    $0.sessionName == sessionName && $0.stableId == id
                }) {
                WindowPaneLayoutView(
                    window: window,
                    onOpenURL: { url, paneID, behavior in
                        handleTerminalURLClick(
                            url,
                            directoryPath: directoryPath,
                            session: tmuxService.room(named: sessionName),
                            window: window,
                            paneID: paneID,
                            behaviorOverride: behavior
                        )
                    }
                )
                .id("right-window-\(window.id)")
                .modifier(DetachedTerminalPresentation(hostID: nil, windowID: window.stableId))
                .accessibilityIdentifier("split-right-pane")
            } else {
                rightPanePlaceholder
            }
        case .fileExplorer:
            if let browserState {
                FileBrowserView(
                    directoryPath: directoryPath,
                    state: browserState,
                    sessionTabs: sessionTabs,
                    onOpenFileInNewTab: { path in
                        openFileInNewTab(
                            path: path,
                            directoryPath: directoryPath,
                            sessionName: sessionName,
                            windowId: selectedWindow?.id ?? ""
                        )
                    }
                )
                .id("right-file-explorer")
                .accessibilityIdentifier("split-right-pane")
            } else {
                rightPanePlaceholder
            }
        case .git:
            gitPane(windowId: selectedWindow?.id ?? "", sessionName: sessionName, directoryPath: directoryPath)
                .id("right-git")
                .accessibilityIdentifier("split-right-pane")
        case let .browser(id):
            if let state = sessionTabs.simulatorStates[id] {
                SimulatorTabContentView(state: state, workspaceID: simulatorWorkspace.id)
                    .id("right-\(id)")
                    .accessibilityIdentifier("split-right-pane")
            } else if let state = sessionTabs.agentBrowserStates[id] {
                AgentBrowserTabContentView(state: state, workspaceID: agentBrowserWorkspace.id)
                    .id("right-\(id)")
                    .accessibilityIdentifier("split-right-pane")
            } else if
                let tab = sessionTabs.openBrowserTabs.first(where: { $0.id == id }),
                let tabState = sessionTabs.browserStates[id] {
                BrowserTabContentView(
                    state: tabState,
                    onTitleChange: { newTitle in
                        updateBrowserTabTitle(tabId: id, sessionName: sessionName, title: newTitle)
                    },
                    onURLChange: { newURL in
                        updateBrowserTabURL(tabId: id, sessionName: sessionName, url: newURL)
                    },
                    onRequestNewTab: { newURL in
                        openBrowserTab(
                            url: newURL,
                            sessionName: sessionName,
                            windowId: selectedWindow?.id ?? "",
                            originWindowId: tab.originWindowId,
                            parentTabId: tab.id
                        )
                    },
                    onRequestClose: {
                        closeBrowserTab(tab.id, sessionName: sessionName)
                    }
                )
                .id("right-\(tab.id)")
                .accessibilityIdentifier("split-right-pane")
            } else {
                rightPanePlaceholder
            }
        case let .file(id):
            if let tab = sessionTabs.directoryTabs[id] {
                WorkspaceFileBrowserView(
                    tab: tab,
                    source: .local(
                        paneID: tab.sourcePaneID,
                        tmux: tmuxService,
                        windows: windowManager
                    ) { operation in
                        guard AppCoordinator.isFileBrowserUserInteraction(operation) else { return }
                        coordinator.recordFileBrowserUserInteraction(
                            paneID: tab.sourcePaneID,
                            resourceSessionID: tab.hostTab?.resourceSessionID
                        )
                    }
                )
                .id(tab.id)
            } else if let tab = sessionTabs.openFileTabs.first(where: { $0.id == id }) {
                OpenFileTabContentView(tab: tab, sessionTabs: sessionTabs)
                    .id("right-\(tab.id)")
                    .accessibilityIdentifier("split-right-pane")
            } else {
                rightPanePlaceholder
            }
        case nil:
            rightPanePlaceholder
        }
    }

    private var rightPanePlaceholder: some View {
        VStack {
            Spacer()
            ContentUnavailableView(
                "No Tab Selected",
                symbol: .rectangleSplit2x1,
                description: "Pick a tab on the right side to view it."
            )
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("split-right-pane")
    }

    // MARK: - Toolbar

    private var globalWorkflowSummary: WorkflowEntrySummary {
        let local = windowManager.presentedPaneStates.values.compactMap(\.workflow)
        let remote = coordinator.remoteRoomStore?.paneStates.values.compactMap(\.workflow) ?? []
        return WorkflowEntrySummary(statuses: local + remote)
    }

    private var workspaceTitle: String {
        if let roomID = activeWorkspaceRoomID, let room = coordinator.workspaceRoomStore.room(id: roomID) {
            return room.name
        }
        let title = selectedRoomTitle ?? "CtrlX"
        return detachedWorkspace == nil ? title : "\(title) — Workspace"
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        if detachedWorkspace == nil {
            ToolbarItem(id: "ctrlx.toolbar.orbie", placement: .automatic) {
                Button {
                    if let roomID = activeWorkspaceRoomID, let route = activeWorkspaceRoomRoute(for: roomID) {
                        if let pairID = route.pairID {
                            coordinator.presentOrbiePanel(
                                openWindow: openWindow,
                                hostID: pairID,
                                expectedHostUUID: route.hostID
                            )
                        } else {
                            coordinator.presentOrbiePanel(
                                openWindow: openWindow,
                                hostID: OrbiePanelController.localHostID,
                                source: nil
                            )
                        }
                    } else if let remote = selectedRemoteRoom {
                        coordinator.presentOrbiePanel(
                            openWindow: openWindow,
                            hostID: remote.hostId,
                            expectedHostUUID: coordinator.remoteRoomStore?.workspaceCatalogsByHost[remote.hostId]?.scope.hostID
                        )
                    } else {
                        coordinator.presentOrbiePanel(
                            openWindow: openWindow,
                            hostID: OrbiePanelController.localHostID,
                            source: terminalSplitTarget
                        )
                    }
                } label: { Label("Orbie", symbol: .sparkles) }
                    .help(selectedRemoteRoom.map { "Open Orbie on \($0.hostName)" } ?? "Open Orbie on this Mac")
                    .accessibilityIdentifier("orbie-open")
            }
            if columnVisibility == .detailOnly {
                ToolbarItem(id: "ctrlx.toolbar.workflows", placement: .automatic) {
                    WorkflowEntryButton(summary: globalWorkflowSummary) {
                        toggleOrRevealWorkflowsSidebar()
                    }
                    .macShortcutHelp("Workflows", action: .showWorkflows)
                }
            }
            ToolbarItem(id: "ctrlx.toolbar.dashboard", placement: .automatic) {
                Button { openWindow(id: "dashboard") } label: {
                    Label("Dashboard", symbol: .gaugeWithDotsNeedle50percent)
                }
                .help("Dashboard")
                .accessibilityIdentifier("dashboard-open")
            }
            ToolbarItem(id: "ctrlx.toolbar.session-switcher", placement: .navigation) {
                Button { showingRoomSwitcher = true } label: {
                    Label("Switch Room", symbol: .magnifyingglass)
                }
                .help(settings.keyboardShortcuts.help("Switch Room", for: .switchRoom))
                .accessibilityIdentifier("session-switcher-button")
            }
        }
        ToolbarItem(id: "ctrlx.toolbar.quotas", placement: .automatic) {
            DashboardQuotaToolbar(
                store: coordinator.dashboardStore,
                openDashboard: {
                    openWindow(id: "dashboard")
                },
                canPerformLocalAction: { localAccount in
                    coordinator.providerID(forDashboardAccount: localAccount) != nil
                },
                onSetDefault: { localAccount in
                    Task { await coordinator.setDefaultFromDashboardAccount(localAccount) }
                },
                onNewSession: { localAccount in
                    guard let providerID = coordinator.providerID(forDashboardAccount: localAccount) else { return }
                    let path = coordinator.currentAgentProjects().first(where: { $0.pluginID == localAccount.pluginID })?.path
                        ?? FileManager.default.homeDirectoryForCurrentUser.path
                    createNewRoom(request: .directory(
                        path: path,
                        pluginID: localAccount.pluginID,
                        providerID: providerID
                    ))
                },
                onRefresh: {
                    Task { await coordinator.refreshDashboardNow(force: true) }
                }
            )
        }
        if detachedWorkspace == nil {
            ToolbarItem(id: "ctrlx.toolbar.attention", placement: .automatic) {
                MacPendingAttentionButton()
            }
        }
        WorkbenchWindowTitle { workspaceTitle }
        ToolbarItem(id: "ctrlx.toolbar.trial", placement: .automatic) {
            TrialStatusToolbarItem()
        }

        ToolbarItem(id: "ctrlx.toolbar.connection", placement: .automatic) {
            ObservationScope { connectionStatusView }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            ObservationScope {
                if let roomID = activeWorkspaceRoomID {
                    workspaceRoomActiveWorkflowControl(roomID: roomID)
                } else if isDirectorySessionDetailActive, selectedRemoteRoom != nil || currentLocalRoomName != nil {
                    activeWorkflowControl
                }
            }
            ObservationScope {
                if let roomID = activeWorkspaceRoomID {
                    workspaceRoomToolbarActions(roomID: roomID)
                } else if isDirectorySessionDetailActive, let sessionName = selectedRemoteRoom?.sessionName ?? currentLocalRoomName {
                    makeTabToolbar(sessionName: sessionName)
                }
            }
        }
    }

    @ViewBuilder
    private func workspaceRoomActiveWorkflowControl(roomID: UUID) -> some View {
        if
            let route = activeWorkspaceRoomRoute(for: roomID),
            route.isOnline,
            let paneID = route.tmuxPaneID {
            let hostID: String? = route.host == .local ? nil : route.pairID
            if
                let pane = terminalMenuPane(hostID: hostID, paneID: paneID),
                pane.agentSession != nil,
                let identity = pane.workspaceIdentity {
                let endpoint: AgentWorkflowEndpoint? = hostID == nil
                    ? coordinator.localWorkflowEndpoint()
                    : hostID.flatMap { id in
                        settings.pairedHosts.first { $0.id == id }
                            .map { AgentWorkflowEndpoint.remote($0, manager: coordinator.viewerConnectionManager) }
                    }
                if let endpoint {
                    MacAgentWorkflowsButton(endpoint: endpoint, pane: identity)
                        .id("\(hostID ?? "local"):\(identity.paneID)")
                }
            }
        }
    }

    @ViewBuilder
    private func workspaceRoomToolbarActions(roomID: UUID) -> some View {
        if let room = coordinator.workspaceRoomStore.room(id: roomID) {
            let route = activeWorkspaceRoomRoute(for: roomID)
            let hostID: String? = route.flatMap { $0.host == .local ? nil : $0.pairID }
            let canFit: Bool = if let route, route.isOnline {
                hostID.map { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.hostSupportsTerminalFit == true } ?? true
            } else {
                false
            }
            let panesForFork: [PaneState] = route.flatMap(workspaceRoomMemberPane(for:)).map { [$0] } ?? []
            let supportsHandoff = hostSupportsAgentHandoff(hostID: hostID)
            HStack(spacing: 4) {
                AgentForkButton(
                    sources: AgentForkConfiguration.orderedSources(
                        panes: panesForFork,
                        focusedPaneID: route?.tmuxPaneID,
                        hostSupportsHandoff: supportsHandoff
                    ),
                    unavailableReason: hostID.flatMap { agentForkUnavailableReason(hostID: $0) },
                    sourceUnavailableReason: AgentForkSource.unavailableReason(
                        panes: panesForFork,
                        hostSupportsHandoff: supportsHandoff
                    )
                ) {
                    if let route {
                        forkWorkspaceRoomRoute(route, roomID: roomID)
                    }
                }
                .labelStyle(.iconOnly)
                .help("Fork Agent")

                Button {
                    openWorkspaceRoomNotes(room, newNote: false, toggle: true)
                } label: {
                    Label("Room Notes", symbol: .noteText)
                }
                .labelStyle(.iconOnly)
                .help("Room Notes")

                Button {
                    fitVisibleWorkspaceRoomTerminals(roomID: roomID)
                } label: {
                    Label("Fit Terminal to Screen", symbol: .arrowUpLeftAndArrowDownRight)
                }
                .labelStyle(.iconOnly)
                .disabled(!canFit)
                .help("Fit Terminal to Screen")
                .accessibilityIdentifier("workspace-room-fit-terminal")
            }
        }
    }

    private func fitVisibleWorkspaceRoomTerminals(roomID: UUID) {
        guard let room = coordinator.workspaceRoomStore.room(id: roomID) else { return }
        automaticTabFit.cancel()
        attachError = nil
        let routes = MacWorkspaceRoomRouteResolver.routes(
            for: room,
            coordinator: coordinator,
            tmuxService: tmuxService,
            windowManager: windowManager,
            settings: settings
        )
        let state = roomWorkbenchRegistry.state(for: roomID)
        var targets: [(route: WorkspaceRoomPaneRoute, width: CGFloat?)] = []
        if let left = state.resolvedLeft(in: routes), left.isOnline {
            let width: CGFloat? = state.isSplit
                ? max(0, detailPaneSize.width * state.splitRatio - SplitLayout.dividerWidth / 2)
                : nil
            targets.append((left, width))
        }
        if state.isSplit, let right = state.resolvedRight(in: routes), right.isOnline {
            let width = max(0, detailPaneSize.width * (1 - state.splitRatio) - SplitLayout.dividerWidth / 2)
            targets.append((right, width))
        }
        let requests: [TerminalFitRequest] = targets.compactMap { entry in
            guard let sessionName = entry.route.sessionName, let windowID = entry.route.windowStableID else {
                return nil
            }
            let hostID: String? = entry.route.host == .local ? nil : entry.route.pairID
            if let hostID, coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsTerminalFit != true {
                return nil
            }
            return resizeRequest(
                hostID: hostID,
                sessionName: sessionName,
                windowTarget: windowID,
                width: entry.width
            )
        }
        guard !requests.isEmpty else { return }
        Task {
            await performResize(requests)
        }
    }

    @ViewBuilder private var activeWorkflowControl: some View {
        let hostID = selectedRemoteRoom?.hostId
        let target = terminalSplitTarget
        if let target, let pane = terminalMenuPane(hostID: hostID, paneID: target.paneID), pane.agentSession != nil, let identity = pane.workspaceIdentity {
            let endpoint: AgentWorkflowEndpoint? = hostID == nil ? coordinator.localWorkflowEndpoint() : hostID.flatMap { id in
                settings.pairedHosts.first { $0.id == id }.map { AgentWorkflowEndpoint.remote($0, manager: coordinator.viewerConnectionManager) }
            }
            if let endpoint {
                MacAgentWorkflowsButton(endpoint: endpoint, pane: identity)
                    .id("\(hostID ?? "local"):\(identity.paneID)")
            }
        }
    }

    private func makeTabToolbar(sessionName: String) -> WorkbenchTabToolbar {
        let hostID = selectedRemoteRoom?.hostId
        let tabs = currentRoomTabs
        let target = terminalSplitTarget
        let panes: [PaneState] = target.map { target in
            hostID.map { coordinator.remoteRoomStore?.windows(for: $0).flatMap(\.panes) ?? [] }
                .map { $0.filter { target.matchesWindow(pane: $0) } }
                ?? windowManager.paneStates.values.filter { target.matchesWindow(pane: $0) }
        } ?? []
        let connected = hostID.map { coordinator.viewerConnectionManager?.connection(for: $0)?.isHostConnected == true } ?? true
        let directory = tabs?.selectedDirectoryPath(onRight: targetsRightPane) ?? target?.directory ?? (hostID == nil ? localDirectoryPath(sessionName: sessionName, window: selectedWindow, onRight: targetsRightPane) : nil)
        let configuration = agentTabConfiguration(sessionName: sessionName, hostID: hostID, fallbackDirectory: directory, sourcePaneID: target?.paneID)
        let linked = linkedTabActions(hostID: hostID, sessionName: sessionName)
        let independent = supportsIndependentResources(hostID: hostID)
        var resources: (@MainActor (ResourceTabKind) -> Void)?
        if independent || target != nil {
            resources = { kind in
                if independent {
                    openIndependentResource(kind, hostID: hostID, sessionName: sessionName, location: kind == .files ? directory : nil)
                } else if let target {
                    switch kind {
                    case .files:
                        openDirectoryTab(sessionName: sessionName, windowID: panes.first?.windowId ?? target.windowID, hostID: hostID, paneIDs: panes.map(\.paneId), fallbackPaneID: target.paneID, new: true)
                    case .browser: linked.onOpenBrowser(target.paneID)
                    case .simulator: linked.onOpenSimulator(target.paneID)
                    }
                }
            }
        }
        var git: (@MainActor () -> Void)?
        if hostID == nil {
            git = {
                openGitTab(sessionName: sessionName, directory: directory ?? NSHomeDirectory(), windowID: selectedWindow?.id ?? "", selectingDirectory: true)
            }
        }
        let items = NewTabMenuItem.creationItems(
            isTerminalDisabled: !canCreateTerminal,
            onNewAgent: { pendingTerminalAgent = configuration },
            onNewTerminal: { createTerminalTab() }, onNewResource: resources, onOpenGit: git
        )
        let availableItems = items.filter { item in
            guard !independent else { return true }
            switch item.id {
            case .resource(.files): return linked.canOpenFiles
            case .resource(.browser): return linked.canOpenBrowser
            case .resource(.simulator): return linked.canOpenSimulator
            default: return true
            }
        }
        let selected = targetsRightPane ? tabs?.selectedRight
            : tabs?.selectedFileTabId.map(TabDragPayload.file) ?? tabs?.selectedBrowserTabId.map(TabDragPayload.browser)
        let sourcePaneID = selected.flatMap { tabs?.sourcePaneID(for: $0) }
        let source = sourcePaneID.flatMap { terminalMenuPane(hostID: hostID, paneID: $0) }
        let reveal: (() -> Void)? = source.map { pane in { linked.onRevealSource(pane.paneId) } }
        let supportsHandoff = hostSupportsAgentHandoff(hostID: hostID)
        return WorkbenchTabToolbar(
            files: (tabs?.openFileTabs ?? []).compactMap { tabs?.directoryTabs[$0.id] },
            browsers: tabs?.openBrowserTabs ?? [], creationItems: availableItems,
            fork: AgentForkButton(
                sources: AgentForkConfiguration.orderedSources(
                    panes: panes,
                    focusedPaneID: target?.paneID,
                    hostSupportsHandoff: supportsHandoff
                ),
                unavailableReason: hostID.flatMap { agentForkUnavailableReason(hostID: $0) },
                sourceUnavailableReason: AgentForkSource.unavailableReason(
                    panes: panes,
                    hostSupportsHandoff: supportsHandoff
                )
            ) {
                pendingAgentFork = agentForkConfiguration(panes: panes, hostID: hostID, focusedPaneID: target?.paneID)
            },
            isConnected: connected, showsTerminal: target != nil,
            canFit: hostID.map { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.hostSupportsTerminalFit == true } ?? true,
            sourceIsAgent: source?.agentSession != nil, revealSource: reveal,
            notesBadgeProvider: { roomNotesBadge },
            showNotes: (roomNoteTarget != nil && hostSupportsRoomNotes) ? { showRoomNotes(newNote: $0) } : nil,
            archivedAgentsCountProvider: { archivedAgentsCount },
            showArchivedAgents: (roomNoteTarget != nil && hostSupportsArchivedAgents) ? { showArchivedAgents() } : nil,
            showsTabLifecycleActions: detachedWorkspace != nil,
            select: { payload in
                tabs?.isRightPaneFocused = tabs?.rightSide.contains(payload) == true
                if let remote = selectedRemoteRoom {
                    selectRemoteTab(payload, remote: remote)
                } else {
                    switch payload {
                    case let .file(id): selectFileTab(id, sessionName: sessionName, windowId: selectedWindow?.id)
                    case let .browser(id): selectBrowserTab(id, sessionName: sessionName, windowId: selectedWindow?.id)
                    default: break
                    }
                }
            },
            fit: resizeVisibleTerminalsToFit, close: handleCloseCurrentTab
        )
    }

    // MARK: - Connection Status View

    private var connectionStatusView: some View {
        HStack(spacing: 6) {
            connectionStatusIcon
                .font(.caption)

            connectionActionButton
        }
        .onChange(of: coordinator.connectedViewerManager?.combinedState) { _, _ in
            showingDisconnectConfirmation = false
        }
    }

    @ViewBuilder private var connectionStatusIcon: some View {
        let connectionManager = coordinator.connectedViewerManager
        let combinedState = connectionManager?.combinedState ?? .disconnected
        let anyViewerConnected = connectionManager?.anyViewerConnected ?? false

        switch combinedState {
        case .disconnected:
            Symbols.wifiSlash.image
                .foregroundStyle(.secondary)
                .help("Disconnected from relay server")
        case .connecting:
            ProgressView()
                .controlSize(.small)
                .help("Connecting...")
        case let .reconnecting(attempt):
            ProgressView()
                .controlSize(.small)
                .help("Reconnecting (attempt \(attempt))...")
        case .connected:
            Symbols.wifi.image
                .foregroundStyle(.green)
                .help(
                    anyViewerConnected
                        ? "Connected - viewer online"
                        : "Connected - waiting for viewer"
                )
        case let .error(message):
            Symbols.exclamationmarkTriangle.image
                .foregroundStyle(.red)
                .help("Error: \(message)")
        }
    }

    @ViewBuilder private var connectionActionButton: some View {
        let connectionManager = coordinator.connectedViewerManager
        let combinedState = connectionManager?.combinedState ?? .disconnected

        if !settings.isPaired {
            // Not paired - show generate pair button
            Button("Generate Pair") {
                openSettingsToRemoteAccess()
            }
            .controlSize(.small)
            .help("Open Remote Access settings to pair with iOS")
        } else if combinedState.isConnected {
            // Connected - show disconnect button with confirmation popover
            Button("Disconnect") {
                showingDisconnectConfirmation = true
            }
            .controlSize(.small)
            .help("Disconnect from relay server")
            .popover(isPresented: $showingDisconnectConfirmation, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Disconnect from relay server?")
                        .font(.headline)
                    Text("Paired iOS viewers will stop receiving updates until you reconnect.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel", role: .cancel) {
                            showingDisconnectConfirmation = false
                        }
                        .keyboardShortcut(.cancelAction)
                        Button("Disconnect", role: .destructive) {
                            showingDisconnectConfirmation = false
                            Task {
                                await connectionManager?.disconnectAll()
                            }
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(16)
                .frame(width: 320)
            }
        } else if case .connecting = combinedState {
            // Connecting - no button
            EmptyView()
        } else if case .reconnecting = combinedState {
            // Reconnecting - show cancel button
            Button("Cancel") {
                Task {
                    await connectionManager?.disconnectAll()
                }
            }
            .controlSize(.small)
            .help("Cancel reconnection attempts")
        } else {
            // Disconnected but paired - show connect button
            Button("Connect") {
                Task {
                    await connectionManager?.connectAll()
                }
            }
            .controlSize(.small)
            .help("Connect to relay server for iOS monitoring")
        }
    }

    // MARK: - Resize

    private func localYoloModeBinding(for paneId: String) -> Binding<Bool> {
        let identity = windowManager.paneStates[paneId]?.workspaceIdentity
        return Binding(
            get: { windowManager.isYoloModeEnabled(for: paneId) },
            set: { newValue in
                guard let identity, windowManager.setYoloMode(enabled: newValue, for: paneId, expectedWorkspacePane: identity) else { return }
                Task {
                    await coordinator.connectedViewerManager?.pushSessionStateToAll()
                }
            }
        )
    }

    /// Manual Fit also consumes any pending automatic fit for this entry.
    private func resizeVisibleTerminalsToFit() {
        automaticTabFit.cancel()
        attachError = nil

        if let remote = selectedRemoteRoom {
            let requests = visibleRemoteResizeRequests(remote: remote)
            Task {
                await performResize(requests)
            }
            return
        }

        let requests = visibleLocalResizeRequests()
        guard !requests.isEmpty else { return }
        Task {
            await performResize(requests)
        }
    }

    /// Common reaction for local and remote selection changes. Selection updates
    /// persistence and shared logical layout, but never tmux dimensions. Read
    /// acknowledgements are owned by the actually displayed terminal tiles.
    private func handleSelectionChanged() {
        seedLayoutIfNeeded()
        seedRemoteLayoutIfNeeded()
        scheduleSharedTerminalLayoutSync()
    }

    private func requestAutomaticTabFit(windowID: String? = nil) {
        if let remote = selectedRemoteRoom {
            automaticTabFit.request(.init(hostID: remote.hostId, sessionName: remote.sessionName, windowID: windowID))
        } else if let session = currentLocalRoom() {
            automaticTabFit.request(.init(hostID: nil, sessionName: session.sessionName, windowID: windowID))
        }
    }

    private func fitTerminalOnInteraction(hostID: String?, paneID: String, interaction: TerminalViewportInteraction) {
        guard
            appearsActive,
            let focused = terminalQuickActions.active, focused.isAvailable,
            focused.hostID == hostID, focused.paneID == paneID,
            let windowID = focusedTerminalWindowID else { return }
        let target = TerminalTabFit.Target(
            hostID: hostID,
            sessionName: selectedRemoteRoom?.sessionName ?? currentLocalRoom()?.sessionName ?? "",
            windowID: windowID
        )
        let input = terminalFitInput(for: target)
        guard
            input.current == target, input.isAvailable, input.isReady, input.isVisible,
            let request = input.request else { return }
        interaction.requestFit(&automaticTabFit, target: target, measuredRequest: request)
        fitSelectedTerminalIfReady()
    }

    private var focusedTerminalWindowID: String? {
        guard
            let focused = terminalQuickActions.active, focused.isAvailable,
            focused.hostID == selectedRemoteRoom?.hostId else { return nil }
        if selectedRemoteRoom != nil {
            return selectedRemoteRoomWindows.first { $0.panes.contains { $0.paneId == focused.paneID } }?.stableId
        }
        return tmuxService.windows.first {
            $0.sessionName == currentLocalRoom()?.sessionName && $0.panes.contains { $0.paneId == focused.paneID }
        }?.stableId
    }

    private struct AutomaticTabFitInput: Equatable {
        let pending: TerminalTabFit.Target
        let current: TerminalTabFit.Target
        let request: ResizeTmuxPane?
        let isAvailable: Bool
        let isReady: Bool
        let isVisible: Bool
    }

    private var automaticTabFitInput: AutomaticTabFitInput? {
        guard let pending = automaticTabFit.target else { return nil }
        return terminalFitInput(for: pending)
    }

    private func terminalFitInput(for pending: TerminalTabFit.Target) -> AutomaticTabFitInput {
        let hostID = selectedRemoteRoom?.hostId
        let sessionName = selectedRemoteRoom?.sessionName ?? currentLocalRoom()?.sessionName ?? ""
        let tabs: RoomFileTabsState?
        let windowID: String?
        let isAvailable: Bool
        let isSeeded: Bool
        if let remote = selectedRemoteRoom {
            let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
            tabs = remoteRoomTabsStates[key]
            windowID = selectedRemoteWindow?.stableId
            let client = coordinator.viewerConnectionManager?.connection(for: remote.hostId)?.relayClient
            isAvailable = client?.isHostConnected == true && client?.hostSupportsTerminalFit == true
            isSeeded = detachedWorkspace != nil || seededRemoteSessions.contains(key)
                || tabStore.restoredRemoteSessions.contains(key)
        } else {
            tabs = roomFileTabsStates[sessionName]
            windowID = selectedWindow?.stableId
            isAvailable = currentLocalRoom() != nil
            isSeeded = detachedWorkspace != nil || seededFolders[sessionName] != nil
                || tabStore.restoredLocalSessions.contains(sessionName)
        }
        let selectedRightID: String? = if
            let tabs, tabs.isSplit,
            case let .window(id) = tabs.selectedRight {
            id
        } else {
            nil
        }
        let targetsRight = selectedRightID != nil && pending.windowID == selectedRightID
        let pendingRightIsHidden = pending.windowID.map {
            tabs?.rightSide.contains(.window($0)) == true && selectedRightID != $0
        } ?? false
        let targetID = targetsRight ? selectedRightID : windowID
        let leftIsVisible = tabs?.selectedFileTabId == nil && tabs?.selectedBrowserTabId == nil
            && (hostID != nil || (!showsLocalFileTree(for: selectedWindow)
                    && tabs?.isGitSelected != true))
        let width = targetID.flatMap { effectiveTerminalWidth(tabs: tabs, windowId: $0) }
        let identityReady: Bool
        if let hostID, let targetID {
            let binding = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.workspaceInputState.windowBinding(target: targetID)
            identityReady = (binding ?? .unavailable) != .unavailable
        } else {
            identityReady = hostID == nil
        }
        let isReady = identityReady && isSeeded && (width ?? detailPaneSize.width) >= 100 && detailPaneSize.height >= 100
        let dimensions = calculateOptimalTerminalDimensions(widthOverride: width)
        return AutomaticTabFitInput(
            pending: pending,
            current: .init(hostID: hostID, sessionName: sessionName, windowID: targetID),
            request: isReady ? ResizeTmuxPane(width: dimensions.columns, height: dimensions.rows, userInitiated: true) : nil,
            isAvailable: isAvailable,
            isReady: isReady,
            isVisible: (targetID.map { ownsTerminal(hostID: hostID, windowID: $0) } ?? true)
                && !pendingRightIsHidden && (targetsRight || leftIsVisible)
        )
    }

    private func fitSelectedTerminalIfReady() {
        guard appearsActive, let input = automaticTabFitInput else { return }
        guard input.isVisible else {
            automaticTabFit.cancel()
            return
        }
        guard
            let request = automaticTabFit.takeRequest(
                for: input.current,
                isAvailable: input.isAvailable,
                isPresentationReady: input.isReady,
                measuredRequest: input.request
            ), let windowID = input.current.windowID else { return }
        let requests = [resizeRequest(
            hostID: input.current.hostID, sessionName: input.current.sessionName,
            windowTarget: windowID, resize: request
        )]
        Task {
            await performResize(requests)
        }
    }

    private func visibleLocalResizeRequests() -> [TerminalFitRequest] {
        guard let session = currentLocalRoom() else { return [] }
        var visibleWindows = selectedWindow.map { [$0] } ?? []
        if
            let rightWindow = rightPaneTerminalWindow(),
            rightWindow.stableId != selectedWindow?.stableId {
            visibleWindows.append(rightWindow)
        }

        let tabs = roomFileTabsStates[session.sessionName]
        return visibleWindows.filter { ownsTerminal(hostID: nil, windowID: $0.stableId) }.map { window in
            resizeRequest(
                hostID: nil, sessionName: session.sessionName,
                windowTarget: window.stableId,
                width: effectiveTerminalWidth(tabs: tabs, windowId: window.stableId)
            )
        }
    }

    private func visibleRemoteResizeRequests(
        remote: RemoteRoomSelection
    ) -> [TerminalFitRequest] {
        let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
        let tabs = remoteRoomTabsStates[key]
        var visibleWindows = selectedRemoteWindow.map { [$0] } ?? []
        if
            let tabs,
            tabs.isSplit,
            case let .window(rightWindowId) = tabs.selectedRight,
            rightWindowId != selectedRemoteWindow?.stableId,
            let rightWindow = selectedRemoteRoomWindows.first(where: {
                $0.stableId == rightWindowId
            }) {
            visibleWindows.append(rightWindow)
        }

        return visibleWindows.filter { ownsTerminal(hostID: remote.hostId, windowID: $0.stableId) }.map { window in
            resizeRequest(
                hostID: remote.hostId, sessionName: remote.sessionName,
                windowTarget: window.stableId,
                width: effectiveTerminalWidth(tabs: tabs, windowId: window.stableId)
            )
        }
    }

    private func resizeRequest(
        hostID: String?,
        sessionName: String,
        windowTarget: String,
        width: CGFloat?
    ) -> TerminalFitRequest {
        let dimensions = calculateOptimalTerminalDimensions(widthOverride: width)
        return resizeRequest(
            hostID: hostID, sessionName: sessionName, windowTarget: windowTarget,
            resize: .init(width: dimensions.columns, height: dimensions.rows, userInitiated: true)
        )
    }

    private func resizeRequest(
        hostID: String?,
        sessionName: String,
        windowTarget: String,
        resize: ResizeTmuxPane
    ) -> TerminalFitRequest {
        return TerminalFitRequest(
            hostID: hostID, sessionName: sessionName,
            windowTarget: windowTarget,
            columns: resize.width,
            rows: resize.height,
            workspaceScope: hostID.flatMap {
                coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.workspaceInputState.catalog?.scope
            },
            inputBinding: hostID.flatMap {
                coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.workspaceInputState.windowBinding(target: windowTarget)
            },
            workspacePane: hostID == nil ? windowManager.paneStates.values.first(where: { $0.stableWindowId == windowTarget })?.workspaceIdentity : nil
        )
    }

    private func performResize(_ requests: [TerminalFitRequest]) async {
        do {
            try await TerminalFitRequest.perform(requests, isCurrent: { request in
                guard let hostID = request.hostID else {
                    guard let identity = request.workspacePane else { return true }
                    return windowManager.paneStates.values.contains { identity.isSameWindow(as: $0.workspaceIdentity) }
                }
                guard let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient else { return false }
                guard client.isHostConnected, client.workspaceInputState.catalog?.scope == request.workspaceScope else { return false }
                guard let binding = request.inputBinding else { return true }
                do {
                    _ = try binding.expectedPane(current: client.workspaceInputState.windowBinding(target: request.windowTarget))
                    return true
                } catch { return false }
            }, willStart: { request in
                automaticTabFit.invalidateFit(for: request.target)
            }, resize: { request in
                if let hostID = request.hostID {
                    guard let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient else {
                        throw ViewerRelayClientError.notConnected
                    }
                    _ = try await client.sendCommand(
                        request.resize, paneId: request.windowTarget, inputBinding: request.inputBinding
                    ).get()
                } else {
                    try await tmuxService.fitWindow(
                        request.windowTarget, width: request.columns, height: request.rows,
                        expectedWorkspacePane: request.workspacePane
                    )
                }
            }, didSucceed: { request in
                automaticTabFit.recordFit(for: request.target, request: request.resize)
            })
        } catch {
            attachError = "Failed to resize: \(error.localizedDescription)"
        }
    }

    /// The tmux window currently rendered in the split-view right pane (if any).
    /// Returns `nil` when the right pane is empty, holds non-terminal content
    /// (file explorer, file tab, browser tab), or when the layout is not split.
    private func rightPaneTerminalWindow() -> LocalTmuxWindow? {
        guard
            let sessionName = currentLocalRoom()?.sessionName,
            let tabs = roomFileTabsStates[sessionName],
            tabs.isSplit,
            case let .window(rightWindowId) = tabs.selectedRight
        else {
            return nil
        }
        return tmuxService.windows.first {
            $0.sessionName == sessionName && $0.stableId == rightWindowId && ownsTerminal(hostID: nil, windowID: $0.stableId)
        }
    }

    private func remoteRightPaneTerminalWindow() -> TmuxWindow? {
        guard
            let remote = selectedRemoteRoom,
            let tabs = remoteRoomTabsStates[remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)],
            case let .window(id) = tabs.selectedRight,
            tabs.rightSide.contains(.window(id)) else { return nil }
        return selectedRemoteRoomWindows.first {
            $0.stableId == id && ownsTerminal(hostID: remote.hostId, windowID: id)
        }
    }

    // MARK: - Session Tracking

    private func handleActiveSessionsChanged() {
        let currentIds = windowManager.activeSessionPaneIds
        let previousIds = trackedActiveSessionPaneIds

        // Detect newly added Claude sessions
        let newSessionPaneIds = currentIds.subtracting(previousIds)
        // Detect removed Claude sessions (sessions moving from Claude Sessions → Terminals)
        let removedSessionPaneIds = previousIds.subtracting(currentIds)

        if
            let selected = selectedWindow, newSessionPaneIds.contains(where: { paneId in
                selected.panes.contains { $0.paneId == paneId }
            }) {
            // The currently selected window just got a Claude session - scroll to its session
            let sessionName = selected.sessionName
            scrollToWindowId = sessionName
        } else if !removedSessionPaneIds.isEmpty, let selected = selectedWindow {
            // A session ended, causing entries to move between sections - scroll to keep visible
            let sessionName = selected.sessionName
            scrollToWindowId = sessionName
        } else if
            selectedWindow == nil, selectedRemoteRoom == nil, newSessionPaneIds.count == 1,
            let newPaneId = newSessionPaneIds.first,
            let containingWindow = tmuxService.windows.first(where: { $0.panes.contains { $0.paneId == newPaneId } }),
            let session = tmuxService.room(named: containingWindow.sessionName) {
            // Nothing selected and a single new session appeared - auto-select its
            // tmux-active window, mirroring the sidebar-click behavior. Selecting the
            // window that merely *contains* the agent pane would show the wrong window
            // whenever tmux's active window differs from the agent's window (issue #653).
            let rightSideIds = roomFileTabsStates[session.sessionName]?.rightSideWindowIds ?? []
            if let pick = session.leftPaneWindow(excludingRightSide: rightSideIds) {
                selectedWindow = pick
                scrollToWindowId = pick.sessionName
            }
        }

        trackedActiveSessionPaneIds = currentIds
    }

    // MARK: - Pending Menu Bar Selection

    /// Applies a pending menu bar selection, if any.
    /// Called both from `.task` (when the view first appears) and `.onChange` (when already visible).
    private func applyPendingMenuBarSelection() {
        guard detachedWorkspace == nil else { return }
        guard let pending = coordinator.pendingMenuBarSelection else { return }
        guard let selection = coordinator.resolveNotificationSelection(pending) else {
            coordinator.pendingMenuBarSelection = nil
            coordinator.notificationNavigationIssue = "The notification target is no longer available. Choose another tab."
            return
        }
        coordinator.pendingMenuBarSelection = nil
        tabStore.pendingPaneSelection = nil
        switch selection {
        case .agent: return
        case let .local(paneId):
            guard
                let pane = windowManager.paneStates[paneId],
                let session = tmuxService.room(named: pane.sessionName) else { return }
            if selectedRemoteRoom != nil || currentLocalRoom()?.sessionName != pane.sessionName {
                selectLocalRoom(session)
            }
            tabStore.requestPaneSelection(hostID: nil, pane: pane)
        case let .remote(hostId, hostName, paneId):
            guard let pane = coordinator.remoteRoomStore?.paneState(for: paneId, hostId: hostId) else { return }
            selectRemoteRoom(.init(hostId: hostId, hostName: hostName, sessionName: pane.sessionName))
            selectedWindow = nil
            tabStore.requestPaneSelection(hostID: hostId, pane: pane)
        }
    }

    private var isPaneSelectionReady: Bool {
        guard isLayoutStoreReady, coordinator.workspaceRecoveryReady else { return false }
        if let remote = selectedRemoteRoom {
            return seedingRemoteSessions[remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)] == nil
        }
        guard let sessionName = currentLocalRoomName, !seedingSessions.contains(sessionName) else { return false }
        return seededFolders[sessionName] != nil || tabStore.restoredLocalSessions.contains(sessionName)
            || resolveFolder(forSession: sessionName) == nil
    }

    private func applyPendingPaneSelection(in session: SidebarRoomSelection?, requestID: UUID) {
        guard
            detachedWorkspace == nil, isPaneSelectionReady,
            session == sidebarRoomSelection.wrappedValue,
            tabStore.pendingPaneSelection?.id == requestID,
            let request = tabStore.takePaneSelection(in: session) else { return }
        showSourcePane(request.pane, hostID: request.hostID, localOnly: request.isRoomMove)
    }

    // MARK: - Actions

    private func refreshPanes() async {
        await tmuxService.refreshPanes()
    }

    private func renameLocalRoom(from sessionName: String, to newName: String, expectedWorkspacePane: WorkspacePaneIdentity?) {
        guard let expectedWorkspacePane else {
            attachError = "The terminal is still being discovered. Try again in a moment."
            return
        }
        let oldPanes = tmuxService.panes
        Task {
            do {
                try await tmuxService.renameSession(from: sessionName, to: newName, expectedWorkspacePane: expectedWorkspacePane)
                let newPanes = await tmuxService.refreshPanes()
                windowManager.updatePaneStates(from: newPanes)
                for rename in RoomRenameMapping.detect(from: oldPanes, to: newPanes) {
                    migrateLocalSessionState(rename)
                    if let renamedID = newPanes.first(where: { $0.sessionName == rename.newName })?.workspaceIdentity?.sessionID {
                        coordinator.archivedAgents.updateRoomName(rename.newName, for: renamedID)
                    }
                }
                await coordinator.paneStreamManager.updateMonitoring(panes: newPanes)
                await coordinator.connectedViewerManager?.pushSessionStateToAll()
            } catch {
                attachError = error.localizedDescription
            }
        }
    }

    /// Moves every MainView-owned cache that uses the mutable tmux session or
    /// window ID as a key. This is idempotent because the old keys disappear on
    /// the first pass; both the explicit rename action and pane-snapshot change
    /// detection may call it during the same render cycle.
    private func migrateLocalSessionState(_ rename: RoomRenameMapping) {
        let oldName = rename.oldName
        let newName = rename.newName

        coordinator.detachedWindows.renameSession(hostID: nil, from: oldName, to: newName, windowIDs: rename.windowIDs)
        if selectedLocalRoomName == oldName {
            selectedLocalRoomName = newName
        }

        coordinator.agentBrowser.renameManualTabs(
            in: agentBrowserWorkspace,
            from: ManualBrowserTarget(sessionName: oldName),
            to: ManualBrowserTarget(sessionName: newName)
        )

        if let state = fileBrowserStates.removeValue(forKey: oldName) {
            fileBrowserStates[newName] = state
        }
        if let store = gitWorkbenchStores.removeValue(forKey: oldName) {
            gitWorkbenchStores[newName] = store
        }
        if let folder = seededFolders.removeValue(forKey: oldName) {
            seededFolders[newName] = folder
        }
        if let paths = mainTabStore.closedEditorPaths.removeValue(forKey: oldName) {
            mainTabStore.closedEditorPaths[newName] = paths
        }
        // Let the renamed session start a fresh read. The old in-flight task
        // observes that `oldName` no longer exists and exits without applying.
        seedingSessions.remove(oldName)
        if let layout = lastObservedLayouts.removeValue(forKey: oldName) {
            lastObservedLayouts[newName] = layout
        }
        if let pending = pendingFolderLayouts.removeValue(forKey: oldName) {
            pendingFolderLayouts[newName] = pending
        }
        if let save = pendingLayoutSaves.removeValue(forKey: oldName) {
            pendingLayoutSaves[newName] = save
        }

        fileBrowserActiveWindowIds = Set(fileBrowserActiveWindowIds.map { rename.windowIDs[$0] ?? $0 })
        if scrollToWindowId == oldName {
            scrollToWindowId = newName
        }
        markdownOpenSuggestionStore.sessionRenamed(from: oldName, to: newName)

        guard let selected = selectedWindow, selected.sessionName == oldName else { return }
        if
            let newWindowID = rename.windowIDs[selected.id],
            let replacement = tmuxService.windows.first(where: { $0.id == newWindowID }) {
            selectedWindow = replacement
        } else if
            let paneID = selected.activePane?.paneId ?? selected.panes.first?.paneId,
            let replacement = tmuxService.windows.first(where: { window in
                window.panes.contains(where: { $0.paneId == paneID })
            }) {
            selectedWindow = replacement
        }
    }

    private func attachToTerminal(_ pane: PaneInfo) {
        let launcher = TerminalLauncher(settings: settings)
        Task {
            do {
                try await launcher.attachToSession(pane.sessionName)
            } catch {
                attachError = error.localizedDescription
            }
        }
    }

    private func requestCloseRoom(_ sessionName: String) {
        let sourceToken = coordinator.workspaceRoomStore.captureSourceToken()
        let resolvedSessionID = coordinator.resourceRooms.sessions.first(where: { $0.name == sessionName })?.id
            ?? tmuxService.panes.first(where: { $0.sessionName == sessionName })?.workspaceIdentity?.sessionID
        if sessionHasClaimedPanes(hostID: nil, sessionID: resolvedSessionID, sessionName: sessionName) {
            attachError = "This folder still contains Agents belonging to a Room and cannot be closed as a whole. Close individual unassigned tabs instead."
            return
        }
        let confirmedPaneIDs: [String] = Array(
            Set(
                tmuxService.panes
                    .filter { pane in
                        if let resolvedSessionID {
                            return pane.workspaceIdentity?.sessionID == resolvedSessionID
                        }
                        return pane.sessionName == sessionName
                    }
                    .map(\.paneId)
            )
        ).sorted()
        if let session = coordinator.resourceRooms.sessions.first(where: { $0.name == sessionName }) {
            closeConfirmation = .init(
                target: .resourceRoom(session, hostID: nil, confirmedPaneIDs: confirmedPaneIDs),
                runningProcesses: [],
                sourceToken: sourceToken
            )
            return
        }
        guard let identity = tmuxService.panes.first(where: { $0.sessionName == sessionName })?.workspaceIdentity else {
            attachError = "The terminal is still being discovered. Try again shortly."
            return
        }
        let target = CloseConfirmation.Target.session(sessionName, identity: identity, confirmedPaneIDs: confirmedPaneIDs)
        Task {
            let processes = await tmuxService.runningProcesses(inSession: sessionName)
            guard coordinator.workspaceRoomStore.captureSourceToken() == sourceToken else {
                attachError = "Active Room storage changed while closing. Verify Room membership and try again."
                return
            }
            guard !sessionHasClaimedPanes(hostID: nil, sessionID: identity.sessionID, sessionName: sessionName) else {
                attachError = "This folder now contains Agents belonging to a Room and cannot be closed as a whole."
                return
            }
            if processes.isEmpty {
                performClose(target, expectedSourceToken: sourceToken)
            } else {
                closeConfirmation = CloseConfirmation(
                    target: target,
                    localProcesses: processes,
                    sourceToken: sourceToken
                )
            }
        }
    }

    private func requestCloseWindow(
        _ window: LocalTmuxWindow,
        skipArchive: Bool = false,
        archiveNote: String? = nil,
        expectedSourceToken: WorkspaceRoomSourceToken? = nil
    ) {
        let liveSourceToken = coordinator.workspaceRoomStore.captureSourceToken()
        if
            let sourceError = WorkspaceRoomCloseGuard.validateSourceToken(
                expected: expectedSourceToken,
                current: liveSourceToken
            ) {
            attachError = sourceError
            return
        }
        let sourceToken = expectedSourceToken ?? liveSourceToken
        guard ownsTerminal(hostID: nil, windowID: window.stableId) else { return }
        let effectiveWindow: LocalTmuxWindow
        if detachedWorkspace == nil {
            guard
                let visible = visibleLocalRoomWindows(sessionName: window.sessionName).first(where: { $0.stableId == window.stableId }),
                !visible.panes.isEmpty else {
                attachError = "This Agent now belongs to a Room and cannot be closed from this folder."
                repairLocalLeftSelection(sessionName: window.sessionName)
                return
            }
            effectiveWindow = visible
        } else {
            effectiveWindow = window
        }
        let physicalWindow = tmuxService.windows.first { $0.sessionName == effectiveWindow.sessionName && $0.stableId == effectiveWindow.stableId }
        let sharesWindowWithOtherPanes = (physicalWindow?.panes.count ?? effectiveWindow.panes.count) > effectiveWindow.panes.count
            || physicalWindowHasClaimedPanes(hostID: nil, sessionName: effectiveWindow.sessionName, windowStableID: effectiveWindow.stableId)
        if sharesWindowWithOtherPanes {
            guard
                effectiveWindow.panes.count == 1,
                let onlyPane = effectiveWindow.panes.first,
                let paneIdentity = onlyPane.workspaceIdentity,
                !isPaneClaimedByWorkspaceRoom(hostID: nil, paneID: paneIdentity.paneID) else {
                attachError = "This window is shared with an Agent in another Room and cannot be closed as a whole."
                return
            }
            let target = CloseConfirmation.Target.pane(paneID: onlyPane.paneId, window: effectiveWindow, identity: paneIdentity)
            Task {
                let processes = await tmuxService.runningProcesses(inWindow: effectiveWindow.stableId)
                    .filter { $0.paneIndex == onlyPane.paneIndex }
                guard coordinator.workspaceRoomStore.captureSourceToken() == sourceToken else {
                    attachError = "Active Room storage changed while closing. Verify Room membership and try again."
                    return
                }
                guard ownsTerminal(hostID: nil, windowID: effectiveWindow.stableId) else { return }
                guard !isPaneClaimedByWorkspaceRoom(hostID: nil, paneID: paneIdentity.paneID) else {
                    attachError = "This Agent now belongs to a Room and cannot be closed from this folder."
                    return
                }
                if processes.isEmpty {
                    performClose(target, skipArchive: skipArchive, archiveNote: archiveNote, expectedSourceToken: sourceToken)
                } else {
                    closeConfirmation = CloseConfirmation(
                        target: target,
                        localProcesses: processes,
                        closesLastWindow: false,
                        skipArchive: skipArchive,
                        archiveNote: archiveNote,
                        sourceToken: sourceToken
                    )
                }
            }
            return
        }
        guard let identity = effectiveWindow.panes.first?.workspaceIdentity else {
            attachError = "The terminal is still being discovered. Try again shortly."
            return
        }
        let target = CloseConfirmation.Target.window(effectiveWindow, identity: identity)
        Task {
            let processes = await tmuxService.runningProcesses(inWindow: effectiveWindow.stableId)
            guard coordinator.workspaceRoomStore.captureSourceToken() == sourceToken else {
                attachError = "Active Room storage changed while closing. Verify Room membership and try again."
                return
            }
            guard ownsTerminal(hostID: nil, windowID: effectiveWindow.stableId) else { return }
            guard !physicalWindowHasClaimedPanes(hostID: nil, sessionName: effectiveWindow.sessionName, windowStableID: effectiveWindow.stableId) else {
                attachError = "This window now contains an Agent belonging to a Room and cannot be closed as a whole."
                return
            }
            let unfilteredWindows = tmuxService.windows.filter { $0.sessionName == effectiveWindow.sessionName }
            let closesSession = unfilteredWindows.count == 1
                && unfilteredWindows.first?.stableId == effectiveWindow.stableId
                && !sessionHasClaimedPanes(hostID: nil, sessionName: effectiveWindow.sessionName)
                && !hasIndependentResources(hostID: nil, sessionName: effectiveWindow.sessionName)
            if processes.isEmpty, !closesSession {
                performClose(target, skipArchive: skipArchive, archiveNote: archiveNote, expectedSourceToken: sourceToken)
            } else {
                let frozenWindowPaneIDs = Array(Set(effectiveWindow.panes.map(\.paneId))).sorted()
                closeConfirmation = CloseConfirmation(
                    target: closesSession ? .session(effectiveWindow.sessionName, identity: identity, confirmedPaneIDs: frozenWindowPaneIDs) : target,
                    localProcesses: processes,
                    closesLastWindow: closesSession,
                    skipArchive: skipArchive,
                    archiveNote: archiveNote,
                    sourceToken: sourceToken
                )
            }
        }
    }

    private func roomSwitcherItems(now: Date) -> [RoomSwitcherItem] {
        var result: [RoomSwitcherItem] = MacWorkspaceRoomRouteResolver.orderedRooms(coordinator.workspaceRoomStore.rooms).map { room in
            let routes = MacWorkspaceRoomRouteResolver.routes(
                for: room,
                coordinator: coordinator,
                tmuxService: tmuxService,
                windowManager: windowManager,
                settings: settings
            )
            let summary = WorkspaceRoomLiveSummary(routes: routes)
            let subtitleHost: String = if summary.totalMembers == 0 {
                "Room"
            } else if summary.hostCount > 1 {
                "\(summary.hostCount) Hosts · \(summary.onlineCount)/\(summary.totalMembers) online"
            } else {
                routes.first?.hostDisplayName ?? "Room"
            }
            return RoomSwitcherItem(
                id: .workspaceRoom(id: room.id),
                name: room.description ?? room.name,
                title: room.name,
                host: subtitleHost,
                isAvailable: true,
                status: nil,
                isPinned: room.isPinned,
                activityTimeLabel: nil
            )
        }
        let layout = crossHostRoomsLayout(localSessions: sortedLocalRooms, now: now)
        result.append(contentsOf: layout.allEntries.compactMap { entry -> RoomSwitcherItem? in
            let timeLabel = RoomActivityRelativeTime.label(for: entry.effectiveRecencyTimestamp, relativeTo: now)
            switch entry.payload {
            case .workspaceRoom:
                return nil
            case let .local(session):
                let data = RoomSidebarData(session: session, paneStates: windowManager.paneStates, includeTelemetry: false)
                return RoomSwitcherItem(
                    id: .local(sessionName: session.sessionName),
                    name: session.sessionName,
                    title: localRoomSortData(session).primaryLabel,
                    host: "This Mac",
                    isAvailable: true,
                    status: data.status,
                    isPinned: data.isPinned,
                    activityTimeLabel: timeLabel
                )
            case let .remote(host, session):
                if coordinator.viewerConnectionManager?.connection(for: host.id)?.versionMismatch != nil {
                    return nil
                }
                let data = RoomSidebarData(session: session)
                return RoomSwitcherItem(
                    id: .remote(hostID: host.id, sessionName: session.sessionName),
                    name: session.sessionName,
                    title: remoteRoomPrimaryLabel(hostId: host.id, sessionName: session.sessionName) ?? session.sessionName,
                    host: entry.hostDisplayName,
                    isAvailable: entry.isHostOnline,
                    status: data.status,
                    isPinned: data.isPinned,
                    activityTimeLabel: timeLabel
                )
            }
        })
        return result
    }

    private func toggleLocalRoomPinned(_ session: LocalRoom, pinned: Bool) {
        sidebarCycleSession = nil
        let identity = session.windows.first?.panes.first?.workspaceIdentity
        let resourceSessionID = identity == nil ? session.resourceRoom?.id : nil
        Task {
            do {
                try await coordinator.setRoomPinned(
                    pinned,
                    for: session.sessionName,
                    expectedWorkspacePane: identity,
                    resourceSessionID: resourceSessionID
                )
            } catch {
                attachError = error.localizedDescription
            }
        }
    }

    private func selectRemoteRoomFromSidebar(_ selection: RemoteRoomSelection) {
        selectRemoteRoom(selection)
        selectedRemoteWindowId = nil
        selectedWindow = nil
        requestAutomaticTabFit()
    }

    private func sendRemoteRoomDescription(_ description: String?, for sessionName: String, on host: PairedHost) {
        let binding = coordinator.viewerConnectionManager?.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
        Task {
            guard let manager = coordinator.viewerConnectionManager else { return }
            let command = SetSessionDescription(sessionName: sessionName, description: description)
            if case let .failure(error) = await manager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                attachError = error.localizedDescription
            }
        }
    }

    private func sendRemoteRoomColor(_ color: RoomColor?, for sessionName: String, on host: PairedHost) {
        let binding = coordinator.viewerConnectionManager?.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
        Task {
            guard let manager = coordinator.viewerConnectionManager else { return }
            let command = SetSessionColor(sessionName: sessionName, color: color)
            if case let .failure(error) = await manager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                attachError = error.localizedDescription
            }
        }
    }

    private func sendRemoteRoomEmoji(_ emoji: String?, for sessionName: String, on host: PairedHost) {
        let binding = coordinator.viewerConnectionManager?.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
        Task {
            guard let manager = coordinator.viewerConnectionManager else { return }
            let command = SetSessionEmoji(sessionName: sessionName, emoji: emoji)
            if case let .failure(error) = await manager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                attachError = error.localizedDescription
            }
        }
    }

    private func sendRemoteRoomState(_ state: CLIRoomState?, for sessionName: String, on host: PairedHost) {
        let binding = coordinator.viewerConnectionManager?.connection(for: host.id)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
        Task {
            guard let manager = coordinator.viewerConnectionManager else { return }
            let command = SetSessionState(sessionName: sessionName, state: state)
            if case let .failure(error) = await manager.sendCommand(command, paneId: "", hostId: host.id, inputBinding: binding) {
                attachError = error.localizedDescription
            }
        }
    }

    private func sendRemoteRoomYolo(_ enabled: Bool, paneId: String, on host: PairedHost) {
        guard let manager = coordinator.viewerConnectionManager else { return }
        let binding = manager.connection(for: host.id)?.relayClient.workspaceInputState.binding(paneID: paneId) ?? .unavailable
        Task {
            _ = await manager.sendCommand(
                SetYoloMode(enabled: enabled),
                paneId: paneId,
                hostId: host.id,
                inputBinding: binding
            )
        }
    }

    private func sendRemoteRoomPinned(_ pinned: Bool, for sessionName: String, on host: PairedHost) {
        guard coordinator.remoteRoomStore?.hostsSupportingSessionPinning.contains(host.id) == true else { return }
        sidebarCycleSession = nil
        let client = coordinator.viewerConnectionManager?.connection(for: host.id)?.relayClient
        let binding = client?.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
        let resourceSessionID: UUID? = if case .unavailable = binding {
            client?.resourceRooms.first(where: { $0.name == sessionName })?.id
        } else {
            nil
        }
        Task {
            guard let manager = coordinator.viewerConnectionManager else { return }
            let command = SetSessionPinned(
                sessionName: sessionName,
                pinned: pinned,
                resourceSessionID: resourceSessionID
            )
            if
                case let .failure(error) = await manager.sendCommand(
                    command,
                    paneId: "",
                    hostId: host.id,
                    inputBinding: resourceSessionID == nil ? binding : nil
                ) {
                attachError = error.localizedDescription
            }
        }
    }

    private var currentRoomTabs: RoomFileTabsState? {
        if let remote = selectedRemoteRoom {
            return remoteRoomTabsStates[remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)]
        }
        return currentLocalRoomName.flatMap { roomFileTabsStates[$0] }
    }

    private var targetsRightPane: Bool {
        currentRoomTabs?.isSplit == true && currentRoomTabs?.isRightPaneFocused == true
    }

    private var menuBrowserIsSelected: Bool {
        guard let tabs = currentRoomTabs else { return false }
        let selected = targetsRightPane ? tabs.selectedRight : tabs.selectedBrowserTabId.map(TabDragPayload.browser)
        guard case let .browser(id) = selected else { return false }
        return tabs.agentBrowserStates[id] != nil || tabs.remoteBrowserTabs[id] != nil || tabs.browserStates[id] != nil
    }

    private var menuTerminalWindowID: String? {
        if targetsRightPane {
            return currentRoomTabs?.selectedRight?.windowId
        }
        return selectedRemoteRoom == nil ? selectedWindow?.stableId : selectedRemoteWindow?.stableId
    }

    private var terminalSplitTarget: TerminalContentMenuTarget? {
        guard !isPresentingRoomPicker, let windowID = menuTerminalWindowID else { return nil }
        if !targetsRightPane {
            guard
                currentRoomTabs?.selectedFileTabId == nil, currentRoomTabs?.selectedBrowserTabId == nil,
                selectedRemoteRoom != nil || (currentRoomTabs?.isGitSelected != true && !showsLocalFileTree(for: selectedWindow)) else { return nil }
        }
        let hostID = selectedRemoteRoom?.hostId
        let sessionName = selectedRemoteRoom?.sessionName ?? currentLocalRoom()?.sessionName ?? ""
        let panes = hostID.map { coordinator.remoteRoomStore?.windows(for: $0).flatMap(\.panes) ?? [] }
            ?? Array(windowManager.paneStates.values)
        return TerminalContentMenuTarget.focused(
            hostID: hostID, sessionName: sessionName, windowID: windowID,
            panes: panes, endpoint: terminalQuickActions.active
        )
    }

    private func localRoomNoteTarget(for session: LocalRoom) -> (scope: RoomNoteScope, title: String)? {
        guard let roomID = session.resourceRoom?.id ?? session.windows.lazy.flatMap(\.panes).compactMap({ $0.workspaceIdentity?.sessionID }).first else {
            return nil
        }
        return (.init(hostID: nil, roomID: roomID), session.sessionName)
    }

    private func remoteRoomNoteTarget(for session: RemoteRoom, hostID: String) -> (scope: RoomNoteScope, title: String)? {
        guard
            hostSupportsRoomNotes(hostID: hostID),
            let roomID = session.resourceRoom?.id ?? session.windows.lazy.flatMap(\.panes).compactMap({ $0.workspaceIdentity?.sessionID }).first
        else { return nil }
        return (.init(hostID: hostID, roomID: roomID), session.sessionName)
    }

    private var roomNoteTarget: (scope: RoomNoteScope, title: String)? {
        if let remote = selectedRemoteRoom {
            guard let room = coordinator.remoteRoomStore?.room(named: remote.sessionName, hostId: remote.hostId) else { return nil }
            guard let roomID = room.resourceRoom?.id ?? room.windows.lazy.flatMap(\.panes).compactMap({ $0.workspaceIdentity?.sessionID }).first else { return nil }
            return (.init(hostID: remote.hostId, roomID: roomID), room.sessionName)
        }
        guard let room = currentLocalRoom() else { return nil }
        return localRoomNoteTarget(for: room)
    }

    private var hostSupportsRoomNotes: Bool {
        hostSupportsRoomNotes(hostID: selectedRemoteRoom?.hostId)
    }

    private func hostSupportsRoomNotes(hostID: String?) -> Bool {
        guard let hostID else { return true }
        guard let connection = coordinator.viewerConnectionManager?.connection(for: hostID), connection.isHostConnected else {
            return false
        }
        return connection.relayClient.hostSupportsRoomNotes
    }

    private var hostSupportsArchivedAgents: Bool {
        hostSupportsArchivedAgents(hostID: selectedRemoteRoom?.hostId)
    }

    private func hostSupportsArchivedAgents(hostID: String?) -> Bool {
        guard let hostID else { return true }
        guard let connection = coordinator.viewerConnectionManager?.connection(for: hostID), connection.isHostConnected else {
            return false
        }
        return connection.relayClient.hostSupportsArchivedAgents
    }

    private var archivedAgentsCount: Int? {
        guard let target = roomNoteTarget, hostSupportsArchivedAgents else { return nil }
        if let hostID = target.scope.hostID {
            guard let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient else { return nil }
            return client.archivedAgentsCache.peekCount(roomID: target.scope.roomID, revision: client.archivedAgentsRevision)
        }
        _ = coordinator.archivedAgents.revision
        return coordinator.archivedAgents.count(for: target.scope.roomID)
    }

    private var roomNotesBadge: RoomNotesBadge? {
        guard let target = roomNoteTarget else { return nil }
        if let hostID = target.scope.hostID {
            return coordinator.viewerConnectionManager?.connection(for: hostID)?
                .relayClient.cachedRoomNotesBadge(roomID: target.scope.roomID)
        }
        // Observe `agentNotes.revision` so local Mac badge updates immediately on mutations.
        _ = coordinator.agentNotes.revision
        return RoomNotesBadge.from(notes: coordinator.agentNotes.notes(for: target.scope))
    }

    private func roomNoteTerminalSender(for scope: RoomNoteScope) -> RoomNoteTerminalSender {
        RoomNoteTerminalSender(
            canSendImages: {
                guard let hostID = scope.hostID else { return true }
                return coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteImages == true
            },
            lockTarget: {
                lockRoomNoteTerminalTarget(for: scope)
            }
        )
    }

    private func lockRoomNoteTerminalTarget(for scope: RoomNoteScope) -> RoomNoteTerminalTarget? {
        guard roomNoteTarget?.scope == scope, let target = terminalSplitTarget, target.hostID == scope.hostID else {
            return nil
        }
        if let hostID = scope.hostID {
            guard
                let connection = coordinator.viewerConnectionManager?.connection(for: hostID),
                connection.isHostConnected else { return nil }
            let client = connection.relayClient
            guard client.hostSupportsTerminalPaste, client.workspaceInputState.supportsIdentity else { return nil }
            let binding = client.workspaceInputState.binding(paneID: target.paneID)
            guard case let .pane(_, _, identity) = binding, identity.sessionID == scope.roomID else { return nil }
            let lockedPaneID = target.paneID
            let lockedEpoch = client.hostConnectionEpoch
            let canSendImages = client.hostSupportsRoomNoteImages
            return RoomNoteTerminalTarget(canSendImages: canSendImages) { content in
                let isTargetStillActive: @MainActor () -> Bool = {
                    guard
                        roomNoteTarget?.scope == scope,
                        terminalSplitTarget?.hostID == hostID,
                        terminalSplitTarget?.paneID == lockedPaneID,
                        let liveConnection = coordinator.viewerConnectionManager?.connection(for: hostID),
                        liveConnection.isHostConnected,
                        liveConnection.relayClient === client,
                        client.hostSupportsTerminalPaste,
                        client.hostConnectionEpoch == lockedEpoch,
                        client.workspaceInputState.binding(paneID: lockedPaneID) == binding else {
                        return false
                    }
                    return true
                }
                guard isTargetStillActive() else {
                    throw RoomNotesWire.Failure("The target terminal changed, disconnected, or closed. Try sending again.")
                }
                try await client.pasteRoomNote(
                    content,
                    paneID: lockedPaneID,
                    binding: binding,
                    expectedEpoch: lockedEpoch,
                    validateTarget: isTargetStillActive
                )
            }
        }

        guard
            let lockedIdentity = target.workspacePane,
            lockedIdentity.sessionID == scope.roomID,
            tmuxService.workflowInputGate?.canAcceptEdit(paneID: target.paneID) != false else { return nil }
        let lockedPaneID = target.paneID
        let lockedSessionName = target.sessionName
        // Capture initiation timestamp once at target-lock time so an Agent restart completing
        // during async saveDraft() or image preparation rejects this delayed batch.
        let lockedAt = ContinuousClock.now
        return RoomNoteTerminalTarget(canSendImages: true) { content in
            @Dependency(RoomNotePasteClient.self) var pasteClient
            guard
                roomNoteTarget?.scope == scope,
                terminalSplitTarget?.hostID == nil,
                terminalSplitTarget?.paneID == lockedPaneID,
                let pane = windowManager.paneStates[lockedPaneID],
                pane.sessionName == lockedSessionName,
                pane.workspaceIdentity?.isSamePane(as: lockedIdentity) == true,
                tmuxService.workflowInputGate?.canAcceptEdit(paneID: lockedPaneID) != false else {
                throw RoomNotesWire.Failure("The target terminal changed or closed. Switch back to the terminal and try sending again.")
            }
            let parts = try await pasteClient.localPastes(content)
            var sentCount = 0
            for part in parts {
                try Task.checkCancellation()
                guard
                    roomNoteTarget?.scope == scope,
                    terminalSplitTarget?.hostID == nil,
                    terminalSplitTarget?.paneID == lockedPaneID,
                    let livePane = windowManager.paneStates[lockedPaneID],
                    livePane.sessionName == lockedSessionName,
                    livePane.workspaceIdentity?.isSamePane(as: lockedIdentity) == true,
                    tmuxService.workflowInputGate?.admitEdit(paneID: lockedPaneID, receivedAt: lockedAt) != false else {
                    let changed = RoomNotesWire.Failure("The target terminal changed or closed.")
                    if sentCount > 0 {
                        throw RoomNotesWire.Failure(RoomNoteTerminalPaste.partialSendFailureMessage(underlying: changed))
                    }
                    throw changed
                }
                do {
                    try await AgentWorkflowInputGate.$receivedAt.withValue(lockedAt) {
                        try await tmuxService.loadAndPasteBuffer(
                            target: lockedPaneID,
                            content: part,
                            bufferName: "ctrlx-note-\(UUID())",
                            preserveLineFeeds: true,
                            expectedWorkspacePane: lockedIdentity
                        )
                    }
                    sentCount += 1
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if sentCount > 0 {
                        throw RoomNotesWire.Failure(RoomNoteTerminalPaste.partialSendFailureMessage(underlying: error))
                    }
                    throw RoomNotesWire.Failure(RoomNoteTerminalPaste.uncertainSendFailureMessage(underlying: error))
                }
            }
            coordinator.recordRoomUserInteraction(paneID: lockedPaneID, sessionName: lockedSessionName, sessionID: scope.roomID)
        }
    }

    private func chooseWorkspaceNotesHost(
        roomName: String,
        options: [WorkspaceRoomNotesHostOption]
    ) async -> WorkspaceRoomNotesHostOption? {
        await withCheckedContinuation { continuation in
            var resumed = false
            pendingNotesHostChoice = PendingMacNotesHostChoice(roomName: roomName, options: options) { selected in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: selected)
            }
        }
    }

    private func makeWorkspaceRoomNotesAccess(
        roomID: UUID,
        preferredOption: WorkspaceRoomNotesHostOption? = nil
    ) -> RoomNotesAccess {
        var pendingPreferred = preferredOption
        return RoomNotesAccess.deferredWorkspaceRoom(
            currentFixedAccess: { [coordinator, settings] in
                guard
                    let latest = coordinator.workspaceRoomStore.room(id: roomID),
                    let fixedHostID = latest.notesHostID else {
                    return nil
                }
                let available = MacWorkspaceRoomRouteResolver.availableNotesHosts(
                    coordinator: coordinator,
                    settings: settings,
                    fixedNotesHostID: fixedHostID
                )
                guard let match = available.first(where: { $0.hostID == fixedHostID }) else {
                    return nil
                }
                return coordinator.roomNotesAccess(for: RoomNoteScope(hostID: match.pairID, roomID: roomID))
            },
            resolveForFirstWrite: { [coordinator, settings] in
                guard let latest = coordinator.workspaceRoomStore.room(id: roomID) else {
                    throw RoomNotesWire.Failure("This Room is no longer available.")
                }
                let available = MacWorkspaceRoomRouteResolver.availableNotesHosts(
                    coordinator: coordinator,
                    settings: settings,
                    fixedNotesHostID: latest.notesHostID
                )
                let knownNames = MacWorkspaceRoomRouteResolver.knownHostNamesByID(
                    coordinator: coordinator,
                    settings: settings
                )
                switch WorkspaceRoomNotesPolicy.resolve(
                    room: latest,
                    availableHosts: available,
                    knownHostNamesByID: knownNames,
                    canMutate: coordinator.workspaceRoomStore.canMutate,
                    forWrite: true
                ) {
                case let .ready(match):
                    return coordinator.roomNotesAccess(for: RoomNoteScope(hostID: match.pairID, roomID: roomID))
                case let .autoClaim(option):
                    let updated = try await coordinator.workspaceRoomStore.claimNotesHostIfUnset(
                        roomID: roomID,
                        hostID: option.hostID
                    )
                    let refreshedAvailable = MacWorkspaceRoomRouteResolver.availableNotesHosts(
                        coordinator: coordinator,
                        settings: settings,
                        fixedNotesHostID: updated.notesHostID
                    )
                    let resolved = refreshedAvailable.first(where: { $0.hostID == updated.notesHostID }) ?? option
                    return coordinator.roomNotesAccess(for: RoomNoteScope(hostID: resolved.pairID, roomID: updated.id))
                case let .needsHostSelection(options):
                    let chosen: WorkspaceRoomNotesHostOption?
                    if let preferred = pendingPreferred, options.contains(where: { $0.hostID == preferred.hostID }) {
                        chosen = preferred
                        pendingPreferred = nil
                    } else {
                        chosen = await chooseWorkspaceNotesHost(roomName: latest.name, options: options)
                    }
                    guard let chosen else {
                        throw CancellationError()
                    }
                    let updated = try await coordinator.workspaceRoomStore.claimNotesHostIfUnset(
                        roomID: roomID,
                        hostID: chosen.hostID
                    )
                    let refreshedAvailable = MacWorkspaceRoomRouteResolver.availableNotesHosts(
                        coordinator: coordinator,
                        settings: settings,
                        fixedNotesHostID: updated.notesHostID
                    )
                    let resolved = refreshedAvailable.first(where: { $0.hostID == updated.notesHostID }) ?? chosen
                    return coordinator.roomNotesAccess(for: RoomNoteScope(hostID: resolved.pairID, roomID: updated.id))
                case let .unavailable(message):
                    throw RoomNotesWire.Failure(message)
                case .unclaimedEmpty:
                    throw RoomNotesWire.Failure("Unable to determine Notes storage Host for “\(latest.name)”.")
                }
            }
        )
    }

    private func openWorkspaceRoomNotes(_ room: WorkspaceRoom, newNote: Bool, toggle: Bool = false) {
        let availableHosts = MacWorkspaceRoomRouteResolver.availableNotesHosts(
            coordinator: coordinator,
            settings: settings,
            fixedNotesHostID: room.notesHostID
        )
        let knownNames = MacWorkspaceRoomRouteResolver.knownHostNamesByID(
            coordinator: coordinator,
            settings: settings
        )
        switch WorkspaceRoomNotesPolicy.resolve(
            room: room,
            availableHosts: availableHosts,
            knownHostNamesByID: knownNames,
            canMutate: coordinator.workspaceRoomStore.canMutate,
            forWrite: newNote
        ) {
        case let .ready(option):
            let scope = RoomNoteScope(hostID: option.pairID, roomID: room.id)
            showRoomNotes(target: (scope, room.name), newNote: newNote, toggle: toggle)
        case .unclaimedEmpty:
            let scope = RoomNoteScope(hostID: nil, roomID: room.id)
            let access = makeWorkspaceRoomNotesAccess(roomID: room.id)
            Task {
                await agentNotesPanel.show(
                    scope: scope,
                    access: access,
                    title: room.name,
                    newNote: false,
                    toggle: toggle,
                    shortcuts: settings.keyboardShortcuts,
                    terminalSender: nil
                )
            }
        case let .autoClaim(option):
            let scope = RoomNoteScope(hostID: option.pairID, roomID: room.id)
            let access = makeWorkspaceRoomNotesAccess(roomID: room.id, preferredOption: option)
            Task {
                await agentNotesPanel.show(
                    scope: scope,
                    access: access,
                    title: room.name,
                    newNote: true,
                    toggle: toggle,
                    shortcuts: settings.keyboardShortcuts,
                    terminalSender: nil
                )
            }
        case let .needsHostSelection(options):
            pendingNotesHostChoice = PendingMacNotesHostChoice(roomName: room.name, options: options) { selected in
                guard let selected else { return }
                let scope = RoomNoteScope(hostID: selected.pairID, roomID: room.id)
                let access = makeWorkspaceRoomNotesAccess(roomID: room.id, preferredOption: selected)
                Task {
                    await agentNotesPanel.show(
                        scope: scope,
                        access: access,
                        title: room.name,
                        newNote: true,
                        toggle: toggle,
                        shortcuts: settings.keyboardShortcuts,
                        terminalSender: nil
                    )
                }
            }
        case let .unavailable(message):
            attachError = message
        }
    }

    private func promoteLocalSessionToWorkspaceRoom(_ session: LocalRoom, data: RoomSidebarData) {
        guard
            let localHostID = coordinator.workspaceRecovery?.hostID,
            let sessionID = session.resourceRoom?.id ?? session.windows.lazy.flatMap(\.panes).compactMap({ $0.workspaceIdentity?.sessionID }).first
        else { return }
        let paneIDs = session.windows.flatMap(\.panes).compactMap { pane -> UUID? in
            pane.workspaceIdentity?.paneID ?? windowManager.paneStates[pane.paneId]?.workspaceIdentity?.paneID
        }
        Task {
            do {
                let room = try await coordinator.promoteLocalSessionWithProtectedNotes(
                    sessionID: sessionID,
                    hostID: localHostID,
                    name: session.sessionName,
                    description: data.customDescription,
                    emoji: data.customEmoji,
                    color: data.customColor?.rawValue,
                    isPinned: data.isPinned,
                    sessionPaneIDs: paneIDs
                )
                coordinator.activeWorkspaceMode = .room(room.id)
            } catch {
                attachError = error.localizedDescription
            }
        }
    }

    private func promoteRemoteSessionToWorkspaceRoom(_ session: RemoteRoom, host: PairedHost) {
        guard
            let remoteHostID = coordinator.remoteRoomStore?.workspaceCatalogsByHost[host.id]?.scope.hostID,
            let sessionID = session.resourceRoom?.id ?? session.windows.lazy.flatMap(\.panes).compactMap({ $0.workspaceIdentity?.sessionID }).first
        else { return }
        let paneIDs = session.windows.flatMap(\.panes).compactMap { $0.workspaceIdentity?.paneID }
        Task {
            do {
                let room = try await coordinator.promoteRemoteSessionWithProtectedNotes(
                    pairID: host.id,
                    sessionID: sessionID,
                    hostID: remoteHostID,
                    name: session.sessionName,
                    description: session.customDescription,
                    emoji: session.customEmoji,
                    color: session.customColor?.rawValue,
                    isPinned: session.isPinned,
                    sessionPaneIDs: paneIDs
                )
                coordinator.activeWorkspaceMode = .room(room.id)
            } catch {
                attachError = error.localizedDescription
            }
        }
    }

    private func resolveDraggedAgentForWorkspaceRoom(_ drag: WorkbenchTabDrag) -> MacWorkspaceRoomRouteResolver.DraggedAgentResolution {
        guard case let .window(stableWindowID) = drag.tab else { return .unresolved }
        let store = coordinator.workspaceRoomStore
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
        return MacWorkspaceRoomRouteResolver.resolveDraggedAgent(
            drag,
            allowsHost: allowsHost,
            expectedHostUUID: expectedHostUUID,
            windowPaneIDs: windowPaneIDs
        )
    }

    private func canAssignDraggedTabToWorkspaceRoom(_ drag: WorkbenchTabDrag) -> Bool {
        guard coordinator.workspaceRoomStore.canMutate else { return false }
        if case .resolved = resolveDraggedAgentForWorkspaceRoom(drag) {
            return true
        }
        return false
    }

    private enum FallbackMoveDirectoryRelation {
        case sameDirectory
        case distinctDirectory
        case unknownDirectory
    }

    private func fallbackMoveDirectoryRelation(
        for drag: WorkbenchTabDrag,
        target: SidebarRoomSelection
    ) -> FallbackMoveDirectoryRelation {
        let sourceDir: String?
        let targetDir: String?
        switch target {
        case .workspaceRoom:
            return .unknownDirectory
        case let .local(name):
            let sourcePane = tmuxService.windows
                .first(where: { $0.stableId == drag.tab.windowId })?
                .panes
                .first(where: { drag.agentID == nil || $0.workspaceIdentity?.paneID == drag.agentID?.paneID })
            sourceDir = sourcePane?.directoryPath ?? sourcePane?.currentPath
            let targetPane = tmuxService.panes.first(where: { $0.sessionName == name && $0.orbieHostID == nil })
            targetDir = targetPane?.directoryPath ?? targetPane?.currentPath
                ?? coordinator.resourceRooms.sessions.first(where: { $0.name == name })?.directory
        case let .remote(pairID, name):
            // Prefer Host-reported ResourceRoom directory anchors over mutable shell `currentPath`,
            // and never apply Viewer-local symlink resolution to remote filesystem paths.
            let remoteResourceRooms = coordinator.viewerConnectionManager?.connection(for: pairID)?.relayClient.resourceRooms ?? []
            let sourceResourceDir = remoteResourceRooms.first(where: { $0.name == drag.sessionName })?.directory
            let targetResourceDir = remoteResourceRooms.first(where: { $0.name == name })?.directory
            guard
                let rawSource = sourceResourceDir?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSource.isEmpty,
                let rawTarget = targetResourceDir?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTarget.isEmpty else {
                return .unknownDirectory
            }
            let normalizedSource = URL(fileURLWithPath: rawSource).standardizedFileURL.path
            let normalizedTarget = URL(fileURLWithPath: rawTarget).standardizedFileURL.path
            return normalizedSource == normalizedTarget ? .sameDirectory : .distinctDirectory
        }
        guard
            let sourceDir = sourceDir?.trimmingCharacters(in: .whitespacesAndNewlines), !sourceDir.isEmpty,
            let targetDir = targetDir?.trimmingCharacters(in: .whitespacesAndNewlines), !targetDir.isEmpty else {
            return .unknownDirectory
        }
        return HostDirectoryPath.canonicalize(sourceDir) == HostDirectoryPath.canonicalize(targetDir)
            ? .sameDirectory
            : .distinctDirectory
    }

    private func canPhysicallyMoveDraggedTab(
        _ drag: WorkbenchTabDrag,
        to target: SidebarRoomSelection,
        targetRoomID: UUID
    ) -> Bool {
        switch target {
        case .workspaceRoom:
            return false
        case .local:
            guard drag.hostID == nil else { return false }
        case let .remote(pairID, _):
            guard drag.hostID == pairID else { return false }
        }
        guard fallbackMoveDirectoryRelation(for: drag, target: target) == .sameDirectory else {
            return false
        }
        _ = targetRoomID
        return true
    }

    private func canPromoteFallbackRoom(
        withDraggedTab drag: WorkbenchTabDrag,
        target: SidebarRoomSelection,
        targetRoomID: UUID
    ) -> Bool {
        guard coordinator.workspaceRoomStore.canMutate else { return false }
        guard case .resolved = resolveDraggedAgentForWorkspaceRoom(drag) else {
            return false
        }
        let targetPairID: String?
        let targetHostUUID: UUID?
        switch target {
        case .workspaceRoom:
            return false
        case let .local(name):
            targetPairID = nil
            targetHostUUID = coordinator.workspaceRecovery?.hostID
            guard
                let localRoom = tmuxService.room(named: name)?.excludingClaimedPanes(
                    hostID: targetHostUUID,
                    claimedAgentIDs: claimedWorkspaceAgentIDs,
                    promotedRoomIDs: promotedWorkspaceRoomIDs
                ),
                !localRoom.isOrbie else {
                return false
            }
            if
                drag.hostID == nil,
                let sourceSessionID = tmuxService.windows.first(where: { $0.stableId == drag.tab.windowId })?.panes.first?.workspaceIdentity?.sessionID,
                sourceSessionID == targetRoomID {
                return false
            }
        case let .remote(pairID, name):
            targetPairID = pairID
            targetHostUUID = coordinator.remoteRoomStore?.workspaceCatalogsByHost[pairID]?.scope.hostID
            guard
                let remoteRoom = coordinator.remoteRoomStore?.room(named: name, hostId: pairID)?.excludingClaimedPanes(
                    hostID: targetHostUUID,
                    claimedAgentIDs: claimedWorkspaceAgentIDs,
                    promotedRoomIDs: promotedWorkspaceRoomIDs
                ),
                !remoteRoom.isOrbie else {
                return false
            }
            if
                drag.hostID == pairID,
                let sourceSessionID = coordinator.remoteRoomStore?.windows(for: pairID).first(where: { $0.stableId == drag.tab.windowId })?.panes.first?.workspaceIdentity?.sessionID,
                sourceSessionID == targetRoomID {
                return false
            }
        }
        guard targetHostUUID != nil, coordinator.workspaceRoomStore.allowsRoomHost(pairID: targetPairID) else {
            return false
        }
        // Always promote in-place for cross-Host drops. For same-Host drops, promote in-place
        // only when moving physically would mix two distinct directories into one tmux session
        // (preserving same-Host same-directory physical window moves).
        if drag.hostID != targetPairID {
            return true
        }
        return fallbackMoveDirectoryRelation(for: drag, target: target) == .distinctDirectory
    }

    private func promoteFallbackRoom(
        withDraggedTab drag: WorkbenchTabDrag,
        target: SidebarRoomSelection,
        targetRoomID: UUID
    ) async {
        guard case let .resolved(draggedAgent) = resolveDraggedAgentForWorkspaceRoom(drag) else {
            attachError = "Could not identify the dropped Agent tab."
            return
        }
        let additional = WorkspaceRoomInitialMember(hostID: draggedAgent.hostID, paneID: draggedAgent.paneID)
        do {
            let promoted: WorkspaceRoom
            switch target {
            case .workspaceRoom:
                return
            case let .local(name):
                guard
                    let localHostID = coordinator.workspaceRecovery?.hostID,
                    let session = tmuxService.room(named: name)?.excludingClaimedPanes(
                        hostID: localHostID,
                        claimedAgentIDs: claimedWorkspaceAgentIDs,
                        promotedRoomIDs: promotedWorkspaceRoomIDs
                    ) else {
                    attachError = "The target folder is no longer available."
                    return
                }
                let data = RoomSidebarData(
                    session: session,
                    paneStates: windowManager.sidebarPaneStates(includeTelemetry: false),
                    includeTelemetry: false
                )
                let paneIDs = session.windows.flatMap(\.panes).compactMap { pane -> UUID? in
                    pane.workspaceIdentity?.paneID ?? windowManager.paneStates[pane.paneId]?.workspaceIdentity?.paneID
                }
                promoted = try await coordinator.promoteLocalSessionWithProtectedNotes(
                    sessionID: targetRoomID,
                    hostID: localHostID,
                    name: session.sessionName,
                    description: data.customDescription,
                    emoji: data.customEmoji,
                    color: data.customColor?.rawValue,
                    isPinned: data.isPinned,
                    sessionPaneIDs: paneIDs,
                    additionalMember: additional
                )
            case let .remote(pairID, name):
                guard
                    let remoteHostID = coordinator.remoteRoomStore?.workspaceCatalogsByHost[pairID]?.scope.hostID,
                    let session = coordinator.remoteRoomStore?.room(named: name, hostId: pairID)?.excludingClaimedPanes(
                        hostID: remoteHostID,
                        claimedAgentIDs: claimedWorkspaceAgentIDs,
                        promotedRoomIDs: promotedWorkspaceRoomIDs
                    ) else {
                    attachError = "The target folder is no longer available."
                    return
                }
                let paneIDs = session.windows.flatMap(\.panes).compactMap { $0.workspaceIdentity?.paneID }
                promoted = try await coordinator.promoteRemoteSessionWithProtectedNotes(
                    pairID: pairID,
                    sessionID: targetRoomID,
                    hostID: remoteHostID,
                    name: session.sessionName,
                    description: session.customDescription,
                    emoji: session.customEmoji,
                    color: session.customColor?.rawValue,
                    isPinned: session.isPinned,
                    sessionPaneIDs: paneIDs,
                    additionalMember: additional
                )
            }
            coordinator.activeWorkspaceMode = .room(promoted.id)
        } catch {
            attachError = error.localizedDescription
        }
    }

    private func assignDraggedTabToWorkspaceRoom(_ drag: WorkbenchTabDrag, roomID: UUID) async {
        switch resolveDraggedAgentForWorkspaceRoom(drag) {
        case let .resolved(agentID):
            do {
                try await coordinator.workspaceRoomStore.assignMember(
                    hostID: agentID.hostID,
                    paneID: agentID.paneID,
                    to: roomID
                )
                coordinator.activeWorkspaceMode = .room(roomID)
            } catch {
                attachError = error.localizedDescription
            }
        case .disallowedAccount:
            attachError = "This Agent belongs to a Host on another Relay account and cannot be added to this account's Rooms."
        case .ambiguousMultiPane:
            attachError = "This window has multiple panes. Use the Agent’s Move to Room menu to choose which pane to move."
        case .unresolved:
            attachError = "Could not identify the dropped Agent tab."
        }
    }

    private func showRoomNotes(
        target overrideTarget: (scope: RoomNoteScope, title: String)? = nil,
        newNote: Bool,
        toggle: Bool = false
    ) {
        guard let target = overrideTarget ?? roomNoteTarget, hostSupportsRoomNotes(hostID: target.scope.hostID) else { return }
        let scope = target.scope
        let access = coordinator.roomNotesAccess(for: scope)
        let sender = roomNoteTerminalSender(for: scope)
        Task {
            await agentNotesPanel.show(
                scope: scope,
                access: access,
                title: target.title,
                newNote: newNote,
                toggle: toggle,
                shortcuts: settings.keyboardShortcuts,
                terminalSender: sender
            )
        }
    }

    private func showArchivedAgents(
        scope overrideScope: RoomNoteScope? = nil,
        title overrideTitle: String? = nil,
        isHiddenRoomPreview: Bool = false,
        highlightedEntryID: UUID? = nil
    ) {
        let scope: RoomNoteScope
        let title: String
        if let overrideScope {
            scope = overrideScope
            title = overrideTitle ?? "Room"
        } else {
            guard let target = roomNoteTarget else { return }
            scope = target.scope
            title = target.title
        }
        guard hostSupportsArchivedAgents(hostID: scope.hostID) else { return }
        let access = coordinator.archivedAgentsAccess(for: scope)
        archivedAgentsPanel.show(
            scope: scope,
            access: access,
            title: title,
            isHiddenRoomPreview: isHiddenRoomPreview,
            highlightedEntryID: highlightedEntryID,
            onLaunched: { result in
                handleArchivedAgentLaunched(result, hostID: scope.hostID)
            }
        )
    }

    private func handleArchivedAgentLaunched(_ result: ArchivedAgentLaunchResult, hostID: String?) {
        pendingArchivedLaunchFocusTask?.cancel()
        pendingArchivedLaunchFocusTask = nil

        let expectedEpoch = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.hostConnectionEpoch }
        let target = PendingArchivedLaunchTarget(
            hostID: hostID,
            roomID: result.roomID,
            roomName: result.roomName,
            windowID: result.windowID,
            paneID: result.paneID,
            hostConnectionEpoch: expectedEpoch
        )

        let pane = hostID.flatMap { coordinator.remoteRoomStore?.paneState(for: result.paneID, hostId: $0) }
            ?? (hostID == nil ? windowManager.paneStates[result.paneID] : nil)

        if let pane, target.matches(pane: pane, hostID: hostID) {
            focusLaunchedArchivedPane(pane, hostID: hostID)
            return
        }

        if result.paneID.isEmpty, !ownsTerminal(hostID: hostID, windowID: result.windowID) {
            coordinator.detachedWindows.focus(hostID: hostID, windowID: result.windowID)
            return
        }

        if let hostID {
            let hostName = settings.pairedHosts.first { $0.id == hostID }?.displayName ?? hostID
            if selectedRemoteRoom?.hostId != hostID || selectedRemoteRoom?.sessionName != result.roomName {
                selectRemoteRoom(.init(hostId: hostID, hostName: hostName, sessionName: result.roomName))
                selectedWindow = nil
            }
            if let window = remoteRoomWindows(hostId: hostID, sessionName: result.roomName).first(where: { target.matches(window: $0, hostID: hostID) }) {
                if !result.paneID.isEmpty, let matchedPane = window.panes.first(where: { $0.paneId == result.paneID }) {
                    focusLaunchedArchivedPane(matchedPane, hostID: hostID)
                } else {
                    selectTerminalWindow(stableId: window.stableId)
                }
            } else if let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient {
                pendingArchivedLaunchFocusTask = Task {
                    defer { pendingArchivedLaunchFocusTask = nil }
                    await client.requestSessionState()
                    for attempt in 0..<30 {
                        guard !Task.isCancelled, client.isHostConnected, client.hostConnectionEpoch == target.hostConnectionEpoch else {
                            return
                        }
                        guard
                            sidebarRoomSelection.wrappedValue == .remote(hostID: hostID, sessionName: result.roomName)
                            || !ownsTerminal(hostID: hostID, windowID: result.windowID) else {
                            return
                        }
                        if
                            let refreshedPane = coordinator.remoteRoomStore?.paneState(for: result.paneID, hostId: hostID),
                            target.matches(pane: refreshedPane, hostID: hostID) {
                            focusLaunchedArchivedPane(refreshedPane, hostID: hostID)
                            return
                        }
                        if
                            let window = remoteRoomWindows(hostId: hostID, sessionName: result.roomName)
                                .first(where: { target.matches(window: $0, hostID: hostID) }) {
                            if !result.paneID.isEmpty, let matchedPane = window.panes.first(where: { $0.paneId == result.paneID }) {
                                focusLaunchedArchivedPane(matchedPane, hostID: hostID)
                            } else {
                                selectTerminalWindow(stableId: window.stableId)
                            }
                            return
                        }
                        if attempt == 10 {
                            await client.requestSessionState()
                        }
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                }
            }
        } else {
            if let session = tmuxService.room(named: result.roomName) {
                if selectedRemoteRoom != nil || currentLocalRoom()?.sessionName != result.roomName {
                    selectLocalRoom(session)
                }
            } else {
                sidebarRoomSelection.wrappedValue = .local(sessionName: result.roomName)
                selectedLocalRoomName = result.roomName
            }
            if
                let window = windows(forSession: result.roomName).first(where: { window in
                    let matchedPane: PaneInfo? = if !result.paneID.isEmpty {
                        window.panes.first(where: { $0.paneId == result.paneID })
                    } else if window.stableId == result.windowID {
                        window.panes.first
                    } else {
                        nil
                    }
                    guard let matchedPane else { return false }
                    if let sessionID = matchedPane.workspaceIdentity?.sessionID ?? window.panes.first?.workspaceIdentity?.sessionID {
                        return sessionID == result.roomID
                    }
                    return window.sessionName == result.roomName
                }) {
                if !result.paneID.isEmpty, let paneState = windowManager.paneStates[result.paneID] {
                    focusLaunchedArchivedPane(paneState, hostID: nil)
                } else {
                    selectTerminalWindow(stableId: window.stableId)
                }
            }
        }
    }

    private func focusLaunchedArchivedPane(_ pane: PaneState, hostID: String?) {
        if !ownsTerminal(hostID: hostID, windowID: pane.stableWindowId) {
            coordinator.detachedWindows.sourcePaneRequest = .init(hostID: hostID, pane: pane)
            coordinator.detachedWindows.focusNativeWindow(
                workspaceID: coordinator.detachedWindows.owner(hostID: hostID, windowID: pane.stableWindowId)
            )
            return
        }
        if detachedWorkspace != nil {
            showSourcePane(pane, hostID: hostID)
            return
        }
        if let hostID {
            let hostName = settings.pairedHosts.first { $0.id == hostID }?.displayName ?? hostID
            if selectedRemoteRoom?.hostId != hostID || selectedRemoteRoom?.sessionName != pane.sessionName {
                selectRemoteRoom(.init(hostId: hostID, hostName: hostName, sessionName: pane.sessionName))
                selectedWindow = nil
            }
        } else if selectedRemoteRoom != nil || currentLocalRoom()?.sessionName != pane.sessionName {
            if let session = tmuxService.room(named: pane.sessionName) {
                selectLocalRoom(session)
            } else {
                sidebarRoomSelection.wrappedValue = .local(sessionName: pane.sessionName)
                selectedLocalRoomName = pane.sessionName
            }
        }
        tabStore.requestPaneSelection(hostID: hostID, pane: pane)
    }

    private func searchArchivedAgentsAcrossHosts(query: String) async -> [RoomSwitcherArchivedResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let activeLocalRoomIDs = Set(
            tmuxService.panes.compactMap { $0.workspaceIdentity?.sessionID }
                + coordinator.resourceRooms.availableSessions.map(\.id)
        )
        var results = coordinator.searchLocalArchivedAgents(query: trimmed).map { summary in
            RoomSwitcherArchivedResult(
                hostID: nil,
                hostName: "This Mac",
                summary: summary,
                isHiddenRoom: !activeLocalRoomIDs.contains(summary.roomID)
            )
        }

        struct RemoteArchiveSearchTarget: Sendable {
            let id: String
            let name: String
            let activeRoomIDs: Set<UUID>
        }

        let remoteHosts: [RemoteArchiveSearchTarget] = settings.pairedHosts.compactMap { host -> RemoteArchiveSearchTarget? in
            guard
                let connection = coordinator.viewerConnectionManager?.connection(for: host.id),
                connection.isHostConnected,
                connection.versionMismatch == nil,
                connection.relayClient.hostSupportsArchivedAgents else {
                return nil
            }
            let activeRemoteIDs = Set(
                (coordinator.remoteRoomStore?.windows(for: host.id).flatMap(\.panes).compactMap { $0.workspaceIdentity?.sessionID } ?? [])
                    + connection.relayClient.resourceRooms.map(\.id)
            )
            return RemoteArchiveSearchTarget(id: host.id, name: host.displayName, activeRoomIDs: activeRemoteIDs)
        }

        if !remoteHosts.isEmpty {
            let coordinator = self.coordinator
            let tasks = remoteHosts.map { remote in
                Task { @MainActor () -> [RoomSwitcherArchivedResult] in
                    guard !Task.isCancelled else { return [] }
                    guard let client = coordinator.viewerConnectionManager?.connection(for: remote.id)?.relayClient else {
                        return []
                    }
                    let found = (try? await client.searchArchivedAgents(query: trimmed)) ?? []
                    guard !Task.isCancelled else { return [] }
                    return found.map { summary in
                        RoomSwitcherArchivedResult(
                            hostID: remote.id,
                            hostName: remote.name,
                            summary: summary,
                            isHiddenRoom: !remote.activeRoomIDs.contains(summary.roomID)
                        )
                    }
                }
            }
            let remoteResults: [RoomSwitcherArchivedResult] = await withTaskCancellationHandler {
                var collected: [RoomSwitcherArchivedResult] = []
                for task in tasks {
                    collected.append(contentsOf: await task.value)
                }
                return collected
            } onCancel: {
                for task in tasks {
                    task.cancel()
                }
            }
            results.append(contentsOf: remoteResults)
        }

        results.sort { lhs, rhs in
            if lhs.summary.isPinned != rhs.summary.isPinned {
                return lhs.summary.isPinned && !rhs.summary.isPinned
            }
            if lhs.summary.archivedAt != rhs.summary.archivedAt {
                return lhs.summary.archivedAt > rhs.summary.archivedAt
            }
            return lhs.id < rhs.id
        }
        return results
    }

    private func presentPendingSwitcherArchivedPreview() {
        guard let result = pendingSwitcherArchivedPreview else { return }
        pendingSwitcherArchivedPreview = nil
        if !result.isHiddenRoom {
            if let hostID = result.hostID {
                sidebarRoomSelection.wrappedValue = .remote(hostID: hostID, sessionName: result.summary.roomName)
            } else {
                sidebarRoomSelection.wrappedValue = .local(sessionName: result.summary.roomName)
            }
        }
        showArchivedAgents(
            scope: RoomNoteScope(hostID: result.hostID, roomID: result.summary.roomID),
            title: result.summary.roomName,
            isHiddenRoomPreview: result.isHiddenRoom,
            highlightedEntryID: result.summary.id
        )
    }

    private var newTerminalShortcutAction: (@MainActor () -> Void)? {
        guard
            canCreateTerminal, let target = terminalSplitTarget,
            terminalMenuTargetIsCurrent(target, binding: terminalMenuBinding(for: target)) else { return nil }
        if let hostID = target.hostID {
            guard coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsPaneSplitSizing == true else { return nil }
        }
        return { createTerminalBelow() }
    }

    private var newTabShortcutAction: (@MainActor () -> Void)? {
        guard !isPresentingRoomPicker, pendingTerminalAgent == nil else { return nil }
        if let remote = selectedRemoteRoom {
            guard coordinator.viewerConnectionManager?.connection(for: remote.hostId) != nil else { return nil }
        } else {
            guard currentLocalRoom() != nil else { return nil }
        }
        return { showingNewTabMenu = true }
    }

    private func createTerminalBelow() {
        guard canCreateTerminal, let target = terminalSplitTarget else { return }
        let binding = terminalMenuBinding(for: target)
        guard terminalMenuTargetIsCurrent(target, binding: binding) else { return }
        let selection = sidebarRoomSelection.wrappedValue
        isCreatingTerminal = true
        Task {
            defer { isCreatingTerminal = false }
            do {
                let paneID: String
                if let hostID = target.hostID {
                    guard let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient else { return }
                    let response = try await client.sendCommand(
                        SplitTmuxPane(direction: .vertical, sizeFraction: 1.0 / 6.0),
                        paneId: target.paneID, inputBinding: binding
                    ).get()
                    guard let created = response.paneId else {
                        throw ViewerRelayClientError.commandFailed("The Host did not return the new terminal.")
                    }
                    paneID = created
                    await client.requestSessionState()
                } else {
                    paneID = try await tmuxService.splitPane(
                        target.paneID, horizontal: false, sizeFraction: 1.0 / 6.0,
                        expectedWorkspacePane: target.workspacePane
                    )
                    guard
                        await PaneSurfaceRetry.localWindow(
                            containing: paneID, serverID: target.workspacePane?.serverID,
                            windows: { tmuxService.windows }, refresh: { _ = await tmuxService.refreshPanes() }
                        ) != nil else {
                        throw ViewerRelayClientError.commandFailed("Terminal created but not visible yet. Try selecting its tab again.")
                    }
                    windowManager.updatePaneStates(from: tmuxService.panes)
                    coordinator.scheduleTerminalTargetUserInteraction(
                        target: target.paneID,
                        expectedWorkspacePane: target.workspacePane,
                        scope: .pane
                    )
                }
                guard
                    sidebarRoomSelection.wrappedValue == selection,
                    let current = terminalSplitTarget, current.hostID == target.hostID,
                    current.windowID == target.windowID,
                    current.workspacePane?.isSameWindow(as: target.workspacePane) == true else { return }
                terminalQuickActions.requestFocus(hostID: target.hostID, paneID: paneID)
            } catch is CancellationError {
                return
            } catch {
                attachError = "Failed to open terminal below: \(error.localizedDescription)"
            }
        }
    }

    private var detailPaneWithOverlays: some View {
        ObservationScope { detailContent }
            .macAgentReplyReadWindowGate()
            .overlay(alignment: .top) {
                QuickForkProgressOverlay(progress: $quickForkProgress)
            }
    }

    private func showsLocalFileTree(for window: LocalTmuxWindow?) -> Bool {
        fileBrowserActiveWindowIds.contains(window?.id ?? "")
    }

    private var forkShortcutAction: (@MainActor () -> Void)? {
        guard forkShortcutTarget != nil else { return nil }
        return AgentForkShortcut.action(resolve: { forkShortcutTarget }) { target, request in
            guard
                let active = QuickForkProgressState.begin(
                    current: quickForkProgress,
                    sourceTabName: target.tabName,
                    opensInSplit: target.opensInSplit
                ) else { return }
            recordUserTabSelection()
            let origin = target.origin
            let scope = quickForkScope(hostID: origin.hostID, source: target.source)
            coordinator.detachedWindows.quickForkWindowGuard.begin(
                requestID: active.id,
                hostID: scope.hostID,
                sessionName: scope.sessionName,
                serverID: scope.serverID,
                sessionID: scope.sessionID,
                expectedWindowName: request.windowName
            )
            quickForkTracking = QuickForkTracking(
                requestID: active.id,
                origin: origin,
                initialSnapshot: currentQuickForkInteractionSnapshot()
            )
            quickForkProgress = active
            Task {
                defer {
                    coordinator.detachedWindows.quickForkWindowGuard.end(requestID: active.id)
                }
                do {
                    let outcome = try await createAgentFork(
                        request,
                        hostID: target.hostID,
                        inputState: target.inputState,
                        quickForkOrigin: origin,
                        quickForkRequestID: active.id
                    )
                    if quickForkTracking?.requestID == active.id {
                        quickForkTracking?.isInFlight = false
                    }
                    quickForkProgress = QuickForkProgressState.finish(
                        current: quickForkProgress,
                        requestID: active.id,
                        outcome: outcome
                    )
                } catch is CancellationError {
                    if quickForkTracking?.requestID == active.id {
                        quickForkTracking = nil
                    }
                    quickForkProgress = QuickForkProgressState.fail(
                        current: quickForkProgress,
                        requestID: active.id
                    )
                } catch {
                    if quickForkTracking?.requestID == active.id {
                        quickForkTracking = nil
                    }
                    quickForkProgress = QuickForkProgressState.fail(
                        current: quickForkProgress,
                        requestID: active.id
                    )
                    attachError = error.localizedDescription
                }
            }
        }
    }

    private var forkShortcutTarget: AgentForkShortcut.Target? {
        guard !isPresentingRoomPicker, pendingAgentFork == nil, !isCreatingAgentTab, !isQuickForkPending, let id = menuTerminalWindowID else { return nil }
        if !targetsRightPane {
            guard
                currentRoomTabs?.selectedFileTabId == nil, currentRoomTabs?.selectedBrowserTabId == nil,
                selectedRemoteRoom != nil || (currentRoomTabs?.isGitSelected != true && !showsLocalFileTree(for: selectedWindow))
            else { return nil }
        }
        let hostID = selectedRemoteRoom?.hostId
        let panes: [PaneState]
        if let hostID {
            guard
                agentForkUnavailableReason(hostID: hostID) == nil,
                coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsAgentForkInheritance == true else { return nil }
            panes = selectedRemoteRoomWindows.first { $0.stableId == id }?.panes ?? []
        } else {
            panes = currentLocalRoom()?.windows.first { $0.stableId == id }?.panes
                .compactMap { windowManager.paneStates[$0.paneId] } ?? []
        }
        let focused = terminalQuickActions.active.flatMap { $0.hostID == hostID && $0.isAvailable ? $0.paneID : nil }
        guard
            let source = AgentForkConfiguration.orderedSources(panes: panes, focusedPaneID: focused).first,
            let pane = panes.first(where: { $0.paneId == source.paneID }) else { return nil }
        let name = windowTabLabel(windowName: pane.windowName, windowIndex: pane.windowIndex)
        let inputState = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.workspaceInputState }
        return .init(
            source: source,
            tabName: name,
            hostID: hostID,
            inputState: inputState,
            sourceOnRight: targetsRightPane,
            wasSplit: currentRoomTabs?.isSplit == true,
            opensInSplit: settings.openQuickForkInSplit,
            focusedPaneID: focused
        )
    }

    private func currentQuickForkInteractionSnapshot() -> QuickForkInteractionSnapshot {
        let currentHostID = selectedRemoteRoom?.hostId
        let currentSessionName = selectedRemoteRoom?.sessionName ?? currentLocalRoomName
        let tabs = currentRoomTabs
        let isSplit = tabs?.isSplit == true
        let isRightFocused = targetsRightPane
        let activeTerminalWindowID: String?
        if isPresentingRoomPicker || pendingAgentFork != nil {
            activeTerminalWindowID = nil
        } else if isRightFocused {
            activeTerminalWindowID = tabs?.selectedRight?.windowId
        } else if
            tabs?.selectedFileTabId != nil || tabs?.selectedBrowserTabId != nil
            || (selectedRemoteRoom == nil && (tabs?.isGitSelected == true || showsLocalFileTree(for: selectedWindow))) {
            activeTerminalWindowID = nil
        } else {
            activeTerminalWindowID = selectedRemoteRoom == nil ? selectedWindow?.stableId : selectedRemoteWindow?.stableId
        }
        let focusedPaneID = terminalQuickActions.active.flatMap { $0.hostID == currentHostID && $0.isAvailable ? $0.paneID : nil }
        return QuickForkInteractionSnapshot(
            hostID: currentHostID,
            sessionName: currentSessionName,
            activeTerminalWindowID: activeTerminalWindowID,
            isRightPaneFocused: isRightFocused,
            isSplit: isSplit,
            rightSide: tabs?.rightSide ?? [],
            selectedRight: tabs?.selectedRight,
            focusedPaneID: focusedPaneID,
            detachedSelectionRevision: detachedWorkspace?.selectionRevision,
            navigationRevision: quickForkUserNavigationRevision
        )
    }

    private func currentQuickForkLiveState(for origin: QuickForkOrigin, snapshot: QuickForkInteractionSnapshot) -> QuickForkLiveState {
        let originTabs = tabStore.existing(hostID: origin.hostID, session: origin.sessionName)
        return QuickForkLiveState(
            hostID: snapshot.hostID,
            sessionName: snapshot.sessionName,
            activeTerminalWindowID: snapshot.activeTerminalWindowID,
            isRightPaneFocused: snapshot.isRightPaneFocused,
            isSplit: snapshot.isSplit,
            ownsSourceWindow: ownsTerminal(hostID: origin.hostID, windowID: origin.sourceWindowID),
            sourceStillOnRight: originTabs?.rightSide.contains(.window(origin.sourceWindowID)) == true,
            focusedPaneID: snapshot.focusedPaneID
        )
    }

    private func quickForkScope(hostID: String?, source: AgentForkSource) -> QuickForkInstanceScope {
        let roomIdentities: [WorkspacePaneIdentity] = if let hostID {
            remoteRoomWindows(hostId: hostID, sessionName: source.sessionName).flatMap(\.panes).compactMap(\.workspaceIdentity)
        } else {
            tmuxService.panes.filter { $0.sessionName == source.sessionName }.compactMap(\.workspaceIdentity)
        }
        let fallbackServerID = hostID == nil
            ? tmuxService.panes.first(where: { $0.paneId == source.paneID })?.tmuxServerID
            : nil
        return QuickForkInstanceScope.resolve(
            hostID: hostID,
            sessionName: source.sessionName,
            activeIdentities: source.workspaceIdentity.map { [$0] } ?? [],
            roomIdentities: roomIdentities,
            fallbackServerID: fallbackServerID
        )
    }

    private func recordRecentQuickForkWindow(
        hostID: String?,
        source: AgentForkSource,
        windowID: String,
        requestID: UUID?
    ) {
        if let requestID, quickForkTracking?.requestID == requestID {
            quickForkTracking?.createdWindowID = windowID
        }
        let scope = quickForkScope(hostID: hostID, source: source)
        coordinator.detachedWindows.quickForkWindowGuard.recordCreated(
            hostID: scope.hostID,
            sessionName: scope.sessionName,
            serverID: scope.serverID,
            sessionID: scope.sessionID,
            windowID: windowID
        )
    }

    private func focusRightTerminal(_ id: String) {
        let paneID: String?
        if selectedRemoteRoom != nil {
            paneID = selectedRemoteRoomWindows.first { $0.stableId == id }?.activePane?.paneId
        } else {
            paneID = currentLocalRoom()?.windows.first { $0.stableId == id }?.activePane?.paneId
        }
        if let paneID {
            terminalQuickActions.requestFocus(hostID: selectedRemoteRoom?.hostId, paneID: paneID)
        }
        requestAutomaticTabFit(windowID: id)
    }

    private var rightTabEntries: [TabDragPayload] {
        guard let tabs = currentRoomTabs else { return [] }
        guard let session = selectedRemoteRoom?.sessionName ?? currentLocalRoomName else { return [] }
        let ids = selectedRemoteRoom == nil
            ? currentLocalRoom()?.windows.map(\.stableId) ?? [] : selectedRemoteRoomWindows.map(\.stableId)
        let order = TabDragPayload.reconciledOrder(
            windowIds: ids.filter { ownsTerminal(hostID: selectedRemoteRoom?.hostId, windowID: $0) },
            fileTabIds: tabs.openFileTabs.map(\.id), browserTabIds: tabs.openBrowserTabs.map(\.id),
            storedOrder: tabs.tabOrder, includeFileExplorer: false, includeGit: selectedRemoteRoom == nil
        )
        return tabNavigationOrder(order, tabs: tabs, session: session, hostID: selectedRemoteRoom?.hostId, rightSide: true)
    }

    private func tabNavigationOrder(_ order: [TabDragPayload], tabs: RoomFileTabsState?, session: String, hostID: String?, rightSide: Bool = false) -> [TabDragPayload] {
        guard let tabs else { return order }
        let displayed = tabs.presentedTabOrder(order, panes: navigationSourcePanes, layout: sharedTabLayout(hostID: hostID, session: session)?.snapshot)
        return tabs.tabStripEntries(displayed.filter { tabs.rightSide.contains($0) == rightSide }).flatMap(\.tabs)
    }

    private func selectAdjacentRightTab(direction: Int) {
        guard let tabs = currentRoomTabs else { return }
        let entries = rightTabEntries
        guard
            let selected = tabs.selectedRight,
            let next = adjacentTab(to: selected, in: entries, direction: direction) else { return }
        selectRightTab(next)
    }

    private var navigationSourcePanes: [PaneState] {
        let panes: [PaneState]
        if selectedRemoteRoom != nil {
            panes = selectedRemoteRoomWindows.flatMap(\.panes)
        } else {
            guard let session = currentLocalRoom() else { return [] }
            panes = tmuxService.windows.filter { $0.sessionName == session.sessionName }
                .flatMap(\.panes).compactMap { windowManager.paneStates[$0.paneId] }
        }
        let windows = PaneLinkedTabs.ordered(panes.map(\.stableWindowId), stored: currentRoomTabs?.tabOrder.compactMap(\.windowId) ?? [])
        return windows.flatMap { id in panes.filter { $0.stableWindowId == id } }
    }

    private func adjacentTab(to current: TabDragPayload, in order: [TabDragPayload], direction: Int) -> TabDragPayload? {
        let entries = currentRoomTabs?.tabStripEntries(order) ?? order.map(RoomTabEntry<TabDragPayload>.tab)
        switch RoomTabEntry.navigationDestination(
            from: current,
            in: entries,
            direction: direction,
            sourcePane: { tab in
                currentRoomTabs?.sourcePaneID(for: tab).flatMap { id in
                    navigationSourcePanes.contains(where: { $0.paneId == id }) ? id : nil
                }
            }
        ) {
        case let .tab(tab): return tab
        case let .sourcePane(id):
            guard let pane = navigationSourcePanes.first(where: { $0.paneId == id }) else { return nil }
            showSourcePane(pane, hostID: selectedRemoteRoom?.hostId)
            return nil
        case nil: return nil
        }
    }

    private func consumeSourcePaneRequest() {
        guard
            detachedWorkspace != nil || isLayoutStoreReady,
            let request = coordinator.detachedWindows.sourcePaneRequest,
            ownsTerminal(hostID: request.hostID, windowID: request.pane.stableWindowId) else { return }
        coordinator.detachedWindows.sourcePaneRequest = nil
        if request.isRoomMove {
            let name = request.pane.sessionName
            if let hostID = request.hostID {
                selectRemoteRoom(.init(hostId: hostID, hostName: settings.pairedHosts.first { $0.id == hostID }?.displayName ?? hostID, sessionName: name))
                selectedWindow = nil
            } else if let session = tmuxService.room(named: name) {
                selectLocalRoom(session)
            } else {
                return
            }
            tabStore.requestPaneSelection(hostID: request.hostID, pane: request.pane)
            tabStore.pendingPaneSelection?.isRoomMove = true
            return
        }
        showSourcePane(request.pane, hostID: request.hostID)
    }

    private func showSourcePane(_ pane: PaneState, hostID: String?, localOnly: Bool = false) {
        let live = hostID.flatMap { coordinator.remoteRoomStore?.paneState(for: pane.paneId, hostId: $0) }
            ?? (hostID == nil ? windowManager.paneStates[pane.paneId] : nil)
        guard
            let live, live.sessionName == pane.sessionName, live.stableWindowId == pane.stableWindowId,
            pane.workspaceIdentity == nil || pane.workspaceIdentity?.isSamePane(as: live.workspaceIdentity) == true else { return }
        if !ownsTerminal(hostID: hostID, windowID: pane.stableWindowId) {
            coordinator.detachedWindows.sourcePaneRequest = .init(hostID: hostID, pane: pane)
            coordinator.detachedWindows.focusNativeWindow(workspaceID: coordinator.detachedWindows.owner(hostID: hostID, windowID: pane.stableWindowId))
            return
        }
        if detachedWorkspace == nil {
            if let paneUUID = live.workspaceIdentity?.paneID {
                let resolvedHostID: UUID? = if let hostID {
                    coordinator.remoteRoomStore?.workspaceCatalogsByHost[hostID]?.scope.hostID
                } else {
                    coordinator.workspaceRecovery?.hostID
                }
                if
                    let resolvedHostID,
                    let room = coordinator.workspaceRoomStore.room(containing: AgentID(hostID: resolvedHostID, paneID: paneUUID)) {
                    coordinator.activeWorkspaceMode = .room(room.id)
                    roomWorkbenchRegistry.state(for: room.id).select(AgentID(hostID: resolvedHostID, paneID: paneUUID))
                    terminalQuickActions.requestFocus(hostID: hostID, paneID: pane.paneId)
                    return
                }
            }
            coordinator.activeWorkspaceMode = .directorySession
        }
        if let hostID {
            if selectedRemoteRoom?.hostId != hostID || selectedRemoteRoom?.sessionName != pane.sessionName {
                selectRemoteRoom(.init(hostId: hostID, hostName: settings.pairedHosts.first { $0.id == hostID }?.displayName ?? hostID, sessionName: pane.sessionName))
            }
        } else if selectedRemoteRoom != nil || currentLocalRoom()?.sessionName != pane.sessionName {
            guard let session = tmuxService.room(named: pane.sessionName) else { return }
            selectLocalRoom(session)
        }
        let onRight = currentRoomTabs?.rightSide.contains(.window(pane.stableWindowId)) == true
        currentRoomTabs?.isRightPaneFocused = onRight
        if onRight, localOnly {
            recordUserTabSelection(onRight: true)
            currentRoomTabs?.selectedRight = .window(pane.stableWindowId)
        } else if onRight {
            selectRightTab(.window(pane.stableWindowId))
        } else {
            selectTerminalWindow(stableId: pane.stableWindowId, localOnly: localOnly)
        }
        terminalQuickActions.requestFocus(hostID: hostID, paneID: pane.paneId)
        guard !localOnly else { return }
        let client = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient }
        let binding = client?.workspaceInputState.binding(paneID: pane.paneId)
        Task {
            if let client {
                _ = await client.sendCommand(SelectTmuxPane(), paneId: pane.paneId, inputBinding: binding)
            } else if hostID == nil {
                do { try await tmuxService.selectPane(pane.paneId, expectedWorkspacePane: pane.workspaceIdentity) }
                catch { attachError = error.localizedDescription }
            }
        }
    }

    private func selectRightTab(_ entry: TabDragPayload) {
        if currentRoomTabs?.selectedRight != entry || !targetsRightPane {
            noteQuickForkUserNavigation()
        }
        if case let .window(id) = entry, let sessionName = currentLocalRoomName, let tabs = currentRoomTabs {
            selectLocalRightTerminal(id, sessionName: sessionName, tabs: tabs)
        } else if case let .file(id) = entry, let sessionName = currentLocalRoomName {
            selectFileTab(id, sessionName: sessionName, windowId: selectedWindow?.id)
        } else if case let .browser(id) = entry, let sessionName = currentLocalRoomName {
            selectBrowserTab(id, sessionName: sessionName, windowId: selectedWindow?.id)
        } else {
            recordUserTabSelection(onRight: true)
            if let id = entry.windowId {
                currentRoomTabs?.selectRemoteRightTerminal(id)
            } else {
                currentRoomTabs?.selectedRight = entry
            }
        }
        if case let .window(id) = entry {
            focusRightTerminal(id)
        }
    }

    private func closeRightTab() {
        guard let selected = currentRoomTabs?.selectedRight else { return }
        if let remote = selectedRemoteRoom {
            switch selected {
            case let .window(id):
                if let window = selectedRemoteRoomWindows.first(where: { $0.stableId == id }) {
                    requestCloseRemoteWindow(window, hostId: remote.hostId)
                }
            case let .file(id): closeRemoteFileTab(id, hostID: remote.hostId, sessionName: remote.sessionName)
            case let .browser(id): closeRemoteBrowserTab(id, hostId: remote.hostId, sessionName: remote.sessionName)
            case .fileExplorer,
                 .git: break
            }
        } else if let session = currentLocalRoom() {
            switch selected {
            case let .window(id):
                if let window = session.windows.first(where: { $0.stableId == id }) {
                    requestCloseWindow(window)
                }
            case let .file(id): closeOpenFileTab(id, sessionName: session.sessionName)
            case let .browser(id): closeBrowserTab(id, sessionName: session.sessionName)
            case .git: closeGitTab(sessionName: session.sessionName)
            case .fileExplorer: break
            }
        }
    }

    private var canCreateTerminal: Bool {
        guard !isCreatingTerminal else { return false }
        if let remote = selectedRemoteRoom {
            return coordinator.viewerConnectionManager?.connection(for: remote.hostId)?.isHostConnected == true
        }
        return currentLocalRoom() != nil
    }

    private func terminalMenuPane(hostID: String?, paneID: String) -> PaneState? {
        if let hostID {
            return coordinator.remoteRoomStore?.paneState(for: paneID, hostId: hostID)
        }
        return windowManager.paneStates[paneID]
    }

    private func localTerminalMenuPanes(for window: LocalTmuxWindow) -> [PaneState] {
        window.panes.compactMap { pane in
            guard
                let state = windowManager.paneStates[pane.paneId], state.sessionName == window.sessionName,
                state.stableWindowId == window.stableId, state.workspaceIdentity == pane.workspaceIdentity else { return nil }
            return state
        }
    }

    private func terminalMenuWindowMatches(_ target: TerminalContentMenuTarget) -> Bool {
        if case let .room(roomID) = coordinator.activeWorkspaceMode, detachedWorkspace == nil {
            guard let room = coordinator.workspaceRoomStore.room(id: roomID) else { return false }
            let targetHostUUID: UUID? = if let hostID = target.hostID {
                coordinator.remoteRoomStore?.workspaceCatalogsByHost[hostID]?.scope.hostID
            } else {
                coordinator.workspaceRecovery?.hostID
            }
            guard let targetHostUUID, let paneUUID = target.workspacePane?.paneID else { return false }
            return room.contains(hostID: targetHostUUID, paneID: paneUUID)
        }
        return target.hostID == selectedRemoteRoom?.hostId
            && target.sessionName == (selectedRemoteRoom?.sessionName ?? currentLocalRoom()?.sessionName)
            && ownsTerminal(hostID: target.hostID, windowID: target.windowID)
    }

    private func terminalMenuTargetMatches(_ target: TerminalContentMenuTarget) -> Bool {
        terminalMenuWindowMatches(target)
            && target.matches(hostID: target.hostID, pane: terminalMenuPane(hostID: target.hostID, paneID: target.paneID))
    }

    private func terminalMenuTargetIsCurrent(_ target: TerminalContentMenuTarget, binding: ViewerWorkspaceInputBinding) -> Bool {
        guard terminalMenuTargetMatches(target) else { return false }
        if let hostID = target.hostID {
            guard let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient, client.isHostConnected else { return false }
            do { _ = try binding.expectedPane(current: client.workspaceInputState.binding(paneID: target.paneID)) }
            catch { return false }
            return true
        }
        return coordinator.workspaceRecoveryReady && target.workspacePane != nil
    }

    private func terminalMenuBinding(for target: TerminalContentMenuTarget) -> ViewerWorkspaceInputBinding {
        let inputState = target.hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.workspaceInputState }
        return inputState?.binding(paneID: target.paneID) ?? .unavailable
    }

    private func terminalMenuWindowBinding(for target: TerminalContentMenuTarget) -> ViewerWorkspaceInputBinding {
        let client = target.hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient }
        return client?.workspaceInputState.windowBinding(target: target.windowID) ?? .unavailable
    }

    private func terminalMenuWindowIsCurrent(_ target: TerminalContentMenuTarget, binding: ViewerWorkspaceInputBinding) -> Bool {
        guard terminalMenuWindowMatches(target) else { return false }
        guard let hostID = target.hostID else {
            return coordinator.workspaceRecoveryReady && windowManager.paneStates.values.contains { target.matchesWindow(pane: $0) }
        }
        guard
            let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient,
            client.isHostConnected else { return false }
        if case .legacy = binding {
            return false
        }
        if case let .window(_, _, identity) = binding, !identity.isSameWindow(as: target.workspacePane) {
            return false
        }
        do {
            _ = try binding.expectedPane(current: client.workspaceInputState.windowBinding(target: target.windowID))
            return true
        } catch { return false }
    }

    private func validateTerminalMenuWindow(_ target: TerminalContentMenuTarget, binding: ViewerWorkspaceInputBinding) -> Bool {
        guard terminalMenuWindowIsCurrent(target, binding: binding) else {
            attachError = "This terminal window changed. Reopen its menu."
            return false
        }
        return true
    }

    private func performTerminalMenuAction(
        _ target: TerminalContentMenuTarget, binding: ViewerWorkspaceInputBinding,
        windowBinding: ViewerWorkspaceInputBinding, action: () -> Void
    ) {
        guard validateTerminalMenuWindow(target, binding: windowBinding) else { return }
        guard terminalMenuTargetIsCurrent(target, binding: binding) else {
            attachError = "This terminal changed or disconnected. Reopen its menu."
            return
        }
        action()
    }

    private func beginTerminalTabRename(hostID: String?, pane: PaneState?) {
        guard let pane, let target = TerminalContentMenuTarget(hostID: hostID, pane: pane) else { return }
        let binding = terminalMenuBinding(for: target)
        guard terminalMenuTargetIsCurrent(target, binding: binding) else { return }
        let windowBinding = terminalMenuWindowBinding(for: target)
        terminalTabRenameAction(target, binding: windowBinding, currentName: pane.windowName)()
    }

    private func terminalTabRenameAction(
        _ target: TerminalContentMenuTarget, binding: ViewerWorkspaceInputBinding, currentName: String
    ) -> @MainActor () -> Void {
        let legacyEpoch: UUID? = if case .legacyWindow = binding, let hostID = target.hostID {
            coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostConnectionEpoch
        } else {
            nil
        }

        return {
            guard validateTerminalMenuWindow(target, binding: binding) else { return }
            if let hostID = target.hostID {
                guard let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient else { return }
                guard client.workspaceInputState.supportsGuardedAgentControl else {
                    attachError = "Update the Host Mac to rename tabs from this device."
                    return
                }
            }
            let capturedAgentTarget: AgentSessionControlTarget? = if target.hostID == nil {
                coordinator.windowManager.liveAgentControlTarget(forPane: target.paneID) ?? target.agentControlTarget
            } else {
                target.agentControlTarget
            }
            terminalRenameName = currentName
            pendingTerminalRename = { name in
                guard validateTerminalMenuWindow(target, binding: binding) else { return }
                renameTerminalTab(
                    target,
                    binding: binding,
                    legacyEpoch: legacyEpoch,
                    expectedAgentTarget: capturedAgentTarget,
                    name: name
                )
            }
        }
    }

    private func renameTerminalTab(
        _ target: TerminalContentMenuTarget, binding: ViewerWorkspaceInputBinding,
        legacyEpoch: UUID?, expectedAgentTarget: AgentSessionControlTarget?, name: String
    ) {
        if let hostID = target.hostID {
            guard let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient else { return }
            guard client.workspaceInputState.supportsGuardedAgentControl else {
                attachError = "Update the Host Mac to rename tabs from this device."
                return
            }
            Task {
                do {
                    let response = try await client.sendCommand(
                        SetWindowName(windowId: target.windowID, name: name, expectedAgentTarget: expectedAgentTarget),
                        paneId: "",
                        timeout: SetWindowName.commandTimeout,
                        inputBinding: binding,
                        expectedHostConnectionEpoch: legacyEpoch
                    ).get()
                    if !response.success {
                        attachError = response.error
                    } else {
                        renameSyncNotice = AgentSessionRenameNotice.make(
                            feedback: response.agentSessionRenameFeedback,
                            legacyWarning: response.agentSessionRenameWarning,
                            windowID: target.windowID,
                            expectedTitle: name,
                            target: expectedAgentTarget,
                            hostID: hostID,
                            windowBinding: binding
                        )
                    }
                } catch { attachError = error.localizedDescription }
            }
        } else if let identity = target.workspacePane {
            Task {
                do {
                    let feedback = try await coordinator.renameTerminalWindow(
                        target.windowID,
                        name: name,
                        expectedWorkspacePane: identity,
                        expectedAgentTarget: expectedAgentTarget
                    )
                    renameSyncNotice = AgentSessionRenameNotice.make(
                        feedback: feedback,
                        windowID: target.windowID,
                        expectedTitle: name,
                        target: expectedAgentTarget,
                        hostID: nil,
                        windowBinding: nil
                    )
                } catch { attachError = error.localizedDescription }
            }
        }
    }

    private func retryRenameSync(_ notice: AgentSessionRenameNotice) {
        guard !retryingRenameSync, let request = notice.retryRequest else { return }
        retryingRenameSync = true
        Task {
            defer { retryingRenameSync = false }
            if let hostID = notice.hostID {
                guard let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient else {
                    renameSyncNotice = AgentSessionRenameNotice(message: "The Host is disconnected.", outcome: .notSent)
                    return
                }
                do {
                    let response = try await client.sendCommand(
                        request,
                        paneId: "",
                        timeout: SyncAgentSessionTitle.commandTimeout,
                        inputBinding: notice.windowBinding
                    ).get()
                    if !response.success {
                        renameSyncNotice = AgentSessionRenameNotice(message: response.error ?? "Could not sync Agent session title.", outcome: .notSent)
                    } else {
                        renameSyncNotice = AgentSessionRenameNotice.make(
                            feedback: response.agentSessionRenameFeedback,
                            legacyWarning: response.agentSessionRenameWarning,
                            windowID: request.windowId,
                            expectedTitle: request.expectedTitle,
                            target: request.target,
                            hostID: hostID,
                            windowBinding: notice.windowBinding
                        )
                    }
                } catch {
                    renameSyncNotice = AgentSessionRenameNotice(message: error.localizedDescription, outcome: .notSent)
                }
            } else {
                let feedback = await coordinator.syncAgentSessionTitle(request, expectedWorkspacePane: request.target.workspacePane)
                renameSyncNotice = AgentSessionRenameNotice.make(
                    feedback: feedback,
                    windowID: request.windowId,
                    expectedTitle: request.expectedTitle,
                    target: request.target,
                    hostID: nil,
                    windowBinding: nil
                )
            }
        }
    }

    private func requestCloseSpecificPane(
        hostID: String?,
        paneID: String,
        windowStableID: String,
        sessionName: String,
        expectedIdentity: WorkspacePaneIdentity,
        workspaceRoomID: UUID?,
        skipArchive: Bool = false,
        archiveNote: String? = nil,
        expectedSourceToken: WorkspaceRoomSourceToken? = nil
    ) {
        let liveSourceToken = coordinator.workspaceRoomStore.captureSourceToken()
        if
            let sourceError = WorkspaceRoomCloseGuard.validateSourceToken(
                expected: expectedSourceToken,
                current: liveSourceToken
            ) {
            attachError = sourceError
            return
        }
        let sourceToken = expectedSourceToken ?? liveSourceToken
        let hostUUID: UUID? = if let hostID {
            coordinator.remoteRoomStore?.workspaceCatalogsByHost[hostID]?.scope.hostID
        } else {
            coordinator.workspaceRecovery?.hostID
        }
        if let workspaceRoomID {
            guard
                let hostUUID,
                coordinator.workspaceRoomStore.room(id: workspaceRoomID)?.contains(hostID: hostUUID, paneID: expectedIdentity.paneID) == true else {
                attachError = "This Agent is no longer a member of this Room."
                return
            }
        } else if isPaneClaimedByWorkspaceRoom(hostID: hostID, paneID: expectedIdentity.paneID) {
            attachError = "This Agent now belongs to a Room and cannot be closed from this folder."
            return
        }

        if let hostID {
            guard
                let manager = coordinator.viewerConnectionManager,
                let client = manager.connection(for: hostID)?.relayClient,
                let physicalWindow = coordinator.remoteRoomStore?.windows(for: hostID).first(where: {
                    $0.sessionName == sessionName && $0.stableId == windowStableID
                }),
                let livePane = physicalWindow.panes.first(where: {
                    $0.paneId == paneID && $0.workspaceIdentity == expectedIdentity
                }) else {
                attachError = "This terminal changed. Reopen its menu and try again."
                return
            }
            let useSinglePaneClose = workspaceRoomID != nil || physicalWindow.panes.count > 1
            if useSinglePaneClose {
                guard client.hostSupportsWorkspaceRooms else {
                    attachError = "Update the Host Mac to close an individual Agent inside a shared window."
                    return
                }
                let paneBinding = client.workspaceInputState.binding(paneID: livePane.paneId)
                guard case .pane = paneBinding else {
                    attachError = "Cannot verify this Agent's pane identity yet. Refresh and try again."
                    return
                }
                let scopedWindow = physicalWindow.scopedToPane(paneID: livePane.paneId) ?? physicalWindow
                let target = CloseConfirmation.Target.remotePane(
                    paneID: livePane.paneId,
                    window: scopedWindow,
                    hostId: hostID,
                    binding: paneBinding,
                    workspaceRoomID: workspaceRoomID
                )
                Task {
                    let spec = CheckRunningProcesses(target: .window(physicalWindow.stableId))
                    let result = await manager.sendCommand(
                        spec,
                        paneId: "",
                        hostId: hostID,
                        inputBinding: client.workspaceInputState.windowBinding(target: physicalWindow.stableId)
                    )
                    guard coordinator.workspaceRoomStore.captureSourceToken() == sourceToken else {
                        attachError = "Active Room storage changed while closing. Verify Room membership and try again."
                        return
                    }
                    switch result {
                    case let .success(response):
                        let processes = (response.runningProcesses ?? []).filter { $0.paneIndex == livePane.paneIndex }
                        if processes.isEmpty {
                            performClose(target, skipArchive: skipArchive, archiveNote: archiveNote, expectedSourceToken: sourceToken)
                        } else {
                            closeConfirmation = CloseConfirmation(
                                target: target,
                                runningProcesses: processes,
                                closesLastWindow: false,
                                skipArchive: skipArchive,
                                archiveNote: archiveNote,
                                sourceToken: sourceToken
                            )
                        }
                    case let .failure(error):
                        attachError = error.localizedDescription
                    }
                }
            } else if let visible = remoteRoomWindows(hostId: hostID, sessionName: sessionName).first(where: { $0.stableId == windowStableID }) {
                requestCloseRemoteWindow(
                    visible,
                    hostId: hostID,
                    skipArchive: skipArchive,
                    archiveNote: archiveNote,
                    expectedSourceToken: sourceToken
                )
            }
            return
        }

        guard
            let physicalWindow = tmuxService.windows.first(where: {
                $0.sessionName == sessionName && $0.stableId == windowStableID
            }),
            let livePane = physicalWindow.panes.first(where: {
                $0.paneId == paneID && $0.workspaceIdentity == expectedIdentity
            }) else {
            attachError = "This terminal changed. Reopen its menu and try again."
            return
        }
        let useSinglePaneClose = workspaceRoomID != nil || physicalWindow.panes.count > 1
        if useSinglePaneClose {
            let scopedWindow = physicalWindow.scopedToPane(paneID: livePane.paneId) ?? physicalWindow
            let target = CloseConfirmation.Target.pane(
                paneID: livePane.paneId,
                window: scopedWindow,
                identity: expectedIdentity,
                workspaceRoomID: workspaceRoomID
            )
            Task {
                let processes = await tmuxService.runningProcesses(inWindow: physicalWindow.stableId)
                    .filter { $0.paneIndex == livePane.paneIndex }
                guard coordinator.workspaceRoomStore.captureSourceToken() == sourceToken else {
                    attachError = "Active Room storage changed while closing. Verify Room membership and try again."
                    return
                }
                if processes.isEmpty {
                    performClose(target, skipArchive: skipArchive, archiveNote: archiveNote, expectedSourceToken: sourceToken)
                } else {
                    closeConfirmation = CloseConfirmation(
                        target: target,
                        localProcesses: processes,
                        closesLastWindow: false,
                        skipArchive: skipArchive,
                        archiveNote: archiveNote,
                        sourceToken: sourceToken
                    )
                }
            }
        } else if let visible = windows(forSession: sessionName).first(where: { $0.stableId == windowStableID }) {
            requestCloseWindow(visible, skipArchive: skipArchive, archiveNote: archiveNote, expectedSourceToken: sourceToken)
        }
    }

    private func terminalTabMenuItems(hostID: String?, panes: [PaneState], clickedPane: PaneState? = nil, terminalItems: [ContextMenuItem] = []) -> [ContextMenuItem] {
        let activeWorkspaceRoomID: UUID? = if case let .room(roomID) = coordinator.activeWorkspaceMode, detachedWorkspace == nil {
            roomID
        } else {
            nil
        }
        let scopedPanes: [PaneState] = if let clickedPane, activeWorkspaceRoomID != nil || isPaneClaimedByWorkspaceRoom(hostID: hostID, paneID: clickedPane.workspaceIdentity?.paneID) {
            [clickedPane]
        } else if detachedWorkspace == nil {
            panes.filter { !isPaneClaimedByWorkspaceRoom(hostID: hostID, paneID: $0.workspaceIdentity?.paneID) }
        } else {
            panes
        }
        guard
            let pane = clickedPane ?? scopedPanes.first(where: \.isActive) ?? scopedPanes.first,
            let target = TerminalContentMenuTarget(hostID: hostID, pane: pane) else { return [] }
        let panes = scopedPanes
        let binding = terminalMenuBinding(for: target)
        let windowBinding = terminalMenuWindowBinding(for: target)
        let available = terminalMenuTargetIsCurrent(target, binding: binding)
        let client = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient }
        let store = coordinator.remoteRoomStore
        let hasCurrentHostState = hostID.map { store?.hasReceivedState(for: $0) == true } ?? true
        let unavailableReason = available ? nil : "This terminal changed or is not ready."
        let restartReason = hostID.flatMap { agentRestartUnavailableReason(hostID: $0) } ?? unavailableReason
        let logoutReason = hostID.flatMap { agentRestartUnavailableReason(hostID: $0, logoutBeforeResume: true) } ?? unavailableReason
        let busyPaneIDs = restartingAgentPaneIDs(hostID: hostID)
        func performInWindow(_ action: () -> Void) {
            guard validateTerminalMenuWindow(target, binding: windowBinding) else { return }
            action()
        }
        func performFromSource(_ action: () -> Void) {
            if clickedPane == nil {
                performInWindow(action)
            } else {
                performTerminalMenuAction(target, binding: binding, windowBinding: windowBinding, action: action)
            }
        }
        func performOnAgent(_ source: PaneState, action: () -> Void) {
            guard let sourceTarget = TerminalContentMenuTarget(hostID: hostID, pane: source) else { return }
            performTerminalMenuAction(
                sourceTarget, binding: terminalMenuBinding(for: sourceTarget), windowBinding: windowBinding, action: action
            )
        }
        let items: [ContextMenuItem] = [
            AgentForkButton(
                sources: AgentForkConfiguration.orderedSources(
                    panes: panes,
                    focusedPaneID: clickedPane?.paneId,
                    hostSupportsHandoff: hostSupportsAgentHandoff(hostID: hostID)
                ),
                unavailableReason: hostID.flatMap { agentForkUnavailableReason(hostID: $0) } ?? unavailableReason,
                sourceUnavailableReason: AgentForkSource.unavailableReason(
                    panes: panes,
                    hostSupportsHandoff: hostSupportsAgentHandoff(hostID: hostID)
                ),
                open: {
                    performFromSource {
                        let supportsHandoff = hostSupportsAgentHandoff(hostID: hostID)
                        let sources = panes.compactMap { pane -> PaneState? in
                            guard
                                let expected = AgentForkSource(pane: pane),
                                expected.supportsForkOrHandoff(hostSupportsHandoff: supportsHandoff),
                                let live = terminalMenuPane(hostID: hostID, paneID: pane.paneId),
                                let current = AgentForkSource(pane: live), expected.matches(current) else { return nil }
                            return live
                        }
                        guard !sources.isEmpty else {
                            attachError = "The source Agent is no longer available in this window. Reopen its menu to fork."
                            return
                        }
                        pendingAgentFork = agentForkConfiguration(panes: sources, hostID: hostID, focusedPaneID: clickedPane?.paneId)
                    }
                }
            ).contextMenuItem,
        ]
        let actionPanes = clickedPane.map { [$0] } ?? panes
        let restartFromMenu: (RestartAgentSession) -> Void = { request in
            guard let source = actionPanes.first(where: { $0.paneId == request.source.paneID }) else { return }
            performOnAgent(source) { restartAgent(request, hostID: hostID) }
        }
        let restart = AgentRestartMenu(panes: actionPanes, unavailableReason: restartReason, busyPaneIDs: busyPaneIDs, choose: restartFromMenu)
        let logout = AgentRestartMenu(panes: actionPanes, unavailableReason: logoutReason, busyPaneIDs: busyPaneIDs, logoutBeforeResume: true, choose: restartFromMenu)
        let hooks = AgentHookTrustMenu.items(
            panes: actionPanes, isEnabled: available && hasCurrentHostState,
            approve: hostID == nil || client?.hostSupportsAgentHookTrust == true ? { pane in
                performOnAgent(pane) { trustAgentHooks(pane, hostID: hostID) }
            } : nil
        )
        var sessionItems: [ContextMenuItem] = []
        if available, clickedPane != nil || panes.count == 1, let roomMove = moveAgentToWorkspaceRoomMenu(pane, pairID: hostID) {
            sessionItems.append(roomMove)
        } else if available, panes.count == 1, let move = moveAgentTabMenu(pane, pairID: hostID) {
            sessionItems.append(move)
        }
        if pane.agentSession != nil {
            let enabled = hostID.map { store?.isYoloModeEnabled(paneId: pane.paneId, hostId: $0) == true }
                ?? windowManager.isYoloModeEnabled(for: pane.paneId)
            sessionItems.append(.button(title: enabled ? "Disable Yolo Mode" : "Enable Yolo Mode", symbol: .bolt, isEnabled: available) {
                performOnAgent(pane) {
                    if let hostID, let manager = coordinator.viewerConnectionManager {
                        Task { _ = await manager.sendCommand(SetYoloMode(enabled: !enabled), paneId: pane.paneId, hostId: hostID, inputBinding: binding) }
                    } else {
                        localYoloModeBinding(for: pane.paneId).wrappedValue = !enabled
                    }
                }
            })
            sessionItems.append(.button(title: "Agent Info", symbol: .infoCircle, isEnabled: available) {
                performOnAgent(pane) { roomInfoSheet = RoomInfoSheetTarget(paneID: pane.paneId, hostID: hostID) }
            })
        }
        var closeItems: [ContextMenuItem] = []
        let closeClickedTarget: (Bool, String?, WorkspaceRoomSourceToken?) -> Void = { skipArchive, archiveNote, expectedSourceToken in
            if
                let sourceError = WorkspaceRoomCloseGuard.validateSourceToken(
                    expected: expectedSourceToken,
                    current: coordinator.workspaceRoomStore.captureSourceToken()
                ) {
                attachError = sourceError
                return
            }
            if let clickedPane, let expectedIdentity = clickedPane.workspaceIdentity {
                requestCloseSpecificPane(
                    hostID: hostID,
                    paneID: clickedPane.paneId,
                    windowStableID: target.windowID,
                    sessionName: target.sessionName,
                    expectedIdentity: expectedIdentity,
                    workspaceRoomID: activeWorkspaceRoomID,
                    skipArchive: skipArchive,
                    archiveNote: archiveNote,
                    expectedSourceToken: expectedSourceToken
                )
            } else if let hostID, let window = remoteRoomWindows(hostId: hostID, sessionName: target.sessionName).first(where: { $0.stableId == target.windowID }) {
                requestCloseRemoteWindow(
                    window,
                    hostId: hostID,
                    skipArchive: skipArchive,
                    archiveNote: archiveNote,
                    expectedSourceToken: expectedSourceToken
                )
            } else if hostID == nil, let window = windows(forSession: target.sessionName).first(where: { $0.stableId == target.windowID }) {
                requestCloseWindow(
                    window,
                    skipArchive: skipArchive,
                    archiveNote: archiveNote,
                    expectedSourceToken: expectedSourceToken
                )
            }
        }
        if hostSupportsArchivedAgents(hostID: hostID) {
            let tabTitle = panes.first?.windowName ?? target.sessionName
            closeItems.append(.button(title: "Archive with Note…", symbol: .archivebox, isEnabled: available) {
                performFromSource {
                    let frozenSourceToken = coordinator.workspaceRoomStore.captureSourceToken()
                    pendingArchiveNoteTarget = PendingArchiveNoteTarget(title: tabTitle) { note in
                        closeClickedTarget(false, note, frozenSourceToken)
                    }
                }
            })
            closeItems.append(.destructive(.button(title: "Close without Archiving", symbol: .xmark, isEnabled: available) {
                performFromSource {
                    closeClickedTarget(true, nil, nil)
                }
            }))
        }
        let closeTab = ContextMenuItem.destructive(.button(title: "Close Tab", symbol: .rectangleBadgeMinus, isEnabled: available) {
            performFromSource {
                closeClickedTarget(false, nil, nil)
            }
        })
        closeItems.append(closeTab)
        return restart.contextMenuItems + logout.contextMenuItems + sessionItems + [.divider] + items
            + terminalItems + (hooks.isEmpty ? [] : [.divider] + hooks) + [.divider] + closeItems
    }

    private func roomMoveOptions(for drag: WorkbenchTabDrag) -> AgentTabMoveOptions? {
        guard
            !movingAgentTab, pendingRoomMove == nil, drag.group == nil, case let .window(id) = drag.tab,
            coordinator.detachedWindows.owner(hostID: drag.hostID, windowID: id) == drag.workspaceID else { return nil }
        let pane: PaneState
        if let pairID = drag.hostID {
            guard
                let window = coordinator.remoteRoomStore?.windows(for: pairID).first(where: { $0.stableId == id && $0.sessionName == drag.sessionName }),
                window.panes.count == 1, let state = window.panes.first else { return nil }
            pane = state
        } else {
            guard
                let window = tmuxService.windows.first(where: { $0.stableId == id && $0.sessionName == drag.sessionName }),
                window.isSinglePane, let info = window.panes.first, let state = windowManager.paneStates[info.paneId],
                state.workspaceIdentity == info.workspaceIdentity else { return nil }
            pane = state
        }
        guard pane.agentSession != nil else { return nil }
        return agentTabMoveOptions(pane, pairID: drag.hostID)
    }

    private func agentTabMoveOptions(_ pane: PaneState, pairID: String?) -> AgentTabMoveOptions? {
        if let pairID {
            return coordinator.remoteAgentTabMoveOptions(for: pane, pairID: pairID)
        }
        guard let hostID = coordinator.workspaceRecovery?.hostID else { return nil }
        return .init(pane: pane, hostID: hostID, rooms: coordinator.resourceRooms.availableSessions, moves: coordinator.agentTabMoveCatalog)
    }

    private func moveAgentTabToRoom(_ options: AgentTabMoveOptions, pairID: String?, roomID: UUID?) {
        if let roomID {
            moveAgentTab(options.request(.room(roomID)), pairID: pairID)
        } else {
            moveRoomName = ""
            pendingRoomMove = (options, pairID)
        }
    }

    private func moveAgentToWorkspaceRoomMenu(_ pane: PaneState, pairID: String?) -> ContextMenuItem? {
        guard let paneID = pane.workspaceIdentity?.paneID else { return nil }
        let store = coordinator.workspaceRoomStore
        guard store.allowsRoomHost(pairID: pairID) else { return nil }
        let hostID: UUID? = if let pairID {
            coordinator.remoteRoomStore?.workspaceCatalogsByHost[pairID]?.scope.hostID
        } else {
            coordinator.workspaceRecovery?.hostID
        }
        guard let hostID else { return nil }
        let rooms = MacWorkspaceRoomRouteResolver.orderedRooms(store.rooms)
        let agentID = AgentID(hostID: hostID, paneID: paneID)
        let currentRoom = store.room(containing: agentID)
        let enabled = store.canMutate

        var items: [ContextMenuItem] = rooms.map { room in
            if room.id == currentRoom?.id {
                return .button(title: room.name, symbol: .checkmark, isEnabled: false) { }
            }
            return .button(title: room.name, isEnabled: enabled) {
                Task {
                    do {
                        try await store.assignMember(hostID: hostID, paneID: paneID, to: room.id)
                    } catch {
                        attachError = error.localizedDescription
                    }
                }
            }
        }
        if !items.isEmpty {
            items.append(.divider)
        }
        items.append(.button(title: "New Room…", symbol: .plus, isEnabled: enabled) {
            newWorkspaceRoomMemberName = ""
            pendingNewWorkspaceRoomMember = (hostID: hostID, paneID: paneID)
        })
        if currentRoom != nil {
            items.append(.divider)
            items.append(.destructive(.button(title: "Remove from Room", symbol: .xmark, isEnabled: enabled) {
                Task {
                    do {
                        try await store.assignMember(hostID: hostID, paneID: paneID, to: nil)
                    } catch {
                        attachError = error.localizedDescription
                    }
                }
            }))
        }
        return .submenu(title: "Move to Room…", isEnabled: enabled, items: items)
    }

    private func activeWorkspaceRoomRoute(for roomID: UUID) -> WorkspaceRoomPaneRoute? {
        guard let room = coordinator.workspaceRoomStore.room(id: roomID) else { return nil }
        let routes = MacWorkspaceRoomRouteResolver.routes(
            for: room,
            coordinator: coordinator,
            tmuxService: tmuxService,
            windowManager: windowManager,
            settings: settings
        )
        return roomWorkbenchRegistry.state(for: roomID).activeRoute(in: routes)
    }

    /// Resolves ONLY the exact physical pane matching `route`'s durable `AgentID` and live tmux
    /// pane ID so unified-Room Fork operations never bleed onto a sibling Room's pane sharing the
    /// same tmux window.
    private func workspaceRoomMemberPane(for route: WorkspaceRoomPaneRoute) -> PaneState? {
        guard route.isOnline, let tmuxPaneID = route.tmuxPaneID else { return nil }
        let candidate: PaneState?
        if route.host == .local {
            candidate = windowManager.paneStates[tmuxPaneID]
        } else if let pairID = route.pairID {
            candidate = coordinator.remoteRoomStore?.paneState(for: tmuxPaneID, hostId: pairID)
        } else {
            candidate = nil
        }
        guard
            let candidate,
            candidate.paneId == tmuxPaneID,
            candidate.workspaceIdentity?.paneID == route.agentID.paneID else {
            return nil
        }
        return candidate
    }

    private func forkWorkspaceRoomRoute(_ route: WorkspaceRoomPaneRoute, roomID: UUID) {
        guard let memberPane = workspaceRoomMemberPane(for: route) else { return }
        let hostID: String? = route.host == .local ? nil : route.pairID
        let supportsHandoff = hostSupportsAgentHandoff(hostID: hostID)
        guard
            !AgentForkConfiguration.orderedSources(
                panes: [memberPane],
                focusedPaneID: memberPane.paneId,
                hostSupportsHandoff: supportsHandoff
            ).isEmpty else {
            return
        }
        pendingAgentFork = agentForkConfiguration(
            panes: [memberPane],
            hostID: hostID,
            focusedPaneID: memberPane.paneId,
            bindToWorkspaceRoomID: roomID
        )
    }

    private func workspaceRoomForkShortcutTarget(for roomID: UUID) -> AgentForkShortcut.Target? {
        guard
            !isPresentingRoomPicker, pendingAgentFork == nil, !isCreatingAgentTab, !isQuickForkPending,
            let route = activeWorkspaceRoomRoute(for: roomID),
            let memberPane = workspaceRoomMemberPane(for: route) else { return nil }
        let hostID: String? = route.host == .local ? nil : route.pairID
        if let hostID {
            guard
                agentForkUnavailableReason(hostID: hostID) == nil,
                coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsAgentForkInheritance == true else {
                return nil
            }
        }
        guard
            let source = AgentForkConfiguration.orderedSources(panes: [memberPane], focusedPaneID: memberPane.paneId).first,
            source.paneID == memberPane.paneId else { return nil }
        let name = windowTabLabel(windowName: memberPane.windowName, windowIndex: memberPane.windowIndex)
        let inputState = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.workspaceInputState }
        let state = roomWorkbenchRegistry.state(for: roomID)
        return .init(
            source: source,
            tabName: name,
            hostID: hostID,
            inputState: inputState,
            sourceOnRight: state.isSplit && state.focusedSide == .right,
            wasSplit: state.isSplit,
            opensInSplit: settings.openQuickForkInSplit,
            focusedPaneID: memberPane.paneId
        )
    }

    private func workspaceRoomForkShortcutAction(for roomID: UUID) -> (@MainActor () -> Void)? {
        guard workspaceRoomForkShortcutTarget(for: roomID) != nil else { return nil }
        return AgentForkShortcut.action(resolve: { workspaceRoomForkShortcutTarget(for: roomID) }) { target, request in
            guard
                let active = QuickForkProgressState.begin(
                    current: quickForkProgress,
                    sourceTabName: target.tabName,
                    opensInSplit: target.opensInSplit
                ) else { return }
            recordUserTabSelection()
            let origin = target.origin
            let scope = quickForkScope(hostID: origin.hostID, source: target.source)
            coordinator.detachedWindows.quickForkWindowGuard.begin(
                requestID: active.id,
                hostID: scope.hostID,
                sessionName: scope.sessionName,
                serverID: scope.serverID,
                sessionID: scope.sessionID,
                expectedWindowName: request.windowName
            )
            quickForkTracking = QuickForkTracking(
                requestID: active.id,
                origin: origin,
                initialSnapshot: currentQuickForkInteractionSnapshot()
            )
            quickForkProgress = active
            Task {
                defer {
                    coordinator.detachedWindows.quickForkWindowGuard.end(requestID: active.id)
                }
                do {
                    let outcome = try await createAgentFork(
                        request,
                        hostID: target.hostID,
                        inputState: target.inputState,
                        quickForkOrigin: origin,
                        quickForkRequestID: active.id,
                        bindToWorkspaceRoomID: roomID
                    )
                    if quickForkTracking?.requestID == active.id {
                        quickForkTracking?.isInFlight = false
                    }
                    quickForkProgress = QuickForkProgressState.finish(
                        current: quickForkProgress,
                        requestID: active.id,
                        outcome: outcome
                    )
                } catch is CancellationError {
                    if quickForkTracking?.requestID == active.id {
                        quickForkTracking = nil
                    }
                    quickForkProgress = QuickForkProgressState.fail(
                        current: quickForkProgress,
                        requestID: active.id
                    )
                } catch {
                    if quickForkTracking?.requestID == active.id {
                        quickForkTracking = nil
                    }
                    quickForkProgress = QuickForkProgressState.fail(
                        current: quickForkProgress,
                        requestID: active.id
                    )
                    attachError = error.localizedDescription
                }
            }
        }
    }

    private func workspaceRoomTabsState(for route: WorkspaceRoomPaneRoute) -> RoomFileTabsState? {
        guard let sessionName = route.sessionName else { return nil }
        if route.host == .local {
            return roomFileTabsStates[sessionName]
        }
        guard let pairID = route.pairID else { return nil }
        return remoteRoomTabsStates[remoteTabsKey(hostId: pairID, sessionName: sessionName)]
    }

    private func workspaceRoomResources(
        for room: WorkspaceRoom,
        routes: [WorkspaceRoomPaneRoute]
    ) -> [WorkspaceRoomResourceEntry] {
        var candidates: [WorkspaceRoomTabAggregator.Candidate] = []

        // 1. Local Mac Host resources (Host-authoritative tabs first, then viewer-local tabs).
        if
            let localHostID = coordinator.workspaceRecovery?.hostID,
            coordinator.workspaceRoomStore.allowsLocalHostForRooms() {
            let localHostName = Host.current().localizedName ?? "This Mac"
            var sessionIDByName: [String: UUID] = [:]
            for resource in coordinator.resourceRooms.sessions {
                sessionIDByName[resource.name] = resource.id
            }
            var paneUUIDBySessionAndPane: [String: UUID] = [:]
            for pane in tmuxService.panes {
                if let identity = pane.workspaceIdentity {
                    sessionIDByName[pane.sessionName] = sessionIDByName[pane.sessionName] ?? identity.sessionID
                    paneUUIDBySessionAndPane["\(pane.sessionName):\(pane.paneId)"] = identity.paneID
                }
            }
            for pane in windowManager.paneStates.values {
                if let identity = pane.workspaceIdentity {
                    sessionIDByName[pane.sessionName] = sessionIDByName[pane.sessionName] ?? identity.sessionID
                    paneUUIDBySessionAndPane["\(pane.sessionName):\(pane.paneId)"] = paneUUIDBySessionAndPane["\(pane.sessionName):\(pane.paneId)"] ?? identity.paneID
                }
            }
            func localPaneUUID(sessionName: String, paneID: String?) -> UUID? {
                guard let paneID, !paneID.isEmpty else { return nil }
                return paneUUIDBySessionAndPane["\(sessionName):\(paneID)"]
            }

            for file in coordinator.hostFileTabs.tabs {
                guard let sessionID = file.resourceSessionID ?? sessionIDByName[file.sessionName] else { continue }
                let title = roomFileTabsStates[file.sessionName]?.directoryTabs[file.id]?.title
                    ?? URL(fileURLWithPath: file.initialDirectory).lastPathComponent
                candidates.append(.init(
                    id: WorkspaceRoomResourceTabID(hostID: localHostID, sessionID: sessionID, kind: .files, tabID: file.id),
                    pairID: nil,
                    hostDisplayName: localHostName,
                    sessionName: file.sessionName,
                    title: title.isEmpty ? "Files" : title,
                    sourcePaneID: file.sourcePaneID,
                    sourcePaneUUID: localPaneUUID(sessionName: file.sessionName, paneID: file.sourcePaneID),
                    sourceRoomID: file.sourceRoomID,
                    isPrivate: false
                ))
            }
            for browser in coordinator.agentBrowser.sharedBrowserTabs {
                guard let sessionID = browser.resourceSessionID ?? sessionIDByName[browser.sessionName] else { continue }
                candidates.append(.init(
                    id: WorkspaceRoomResourceTabID(hostID: localHostID, sessionID: sessionID, kind: .browser, tabID: browser.id),
                    pairID: nil,
                    hostDisplayName: localHostName,
                    sessionName: browser.sessionName,
                    title: browser.title.isEmpty ? "Browser" : browser.title,
                    sourcePaneID: browser.sourcePaneID,
                    sourcePaneUUID: localPaneUUID(sessionName: browser.sessionName, paneID: browser.sourcePaneID),
                    sourceRoomID: browser.sourceRoomID,
                    isPrivate: false
                ))
            }
            for simulator in coordinator.agentSimulator.sharedSimulatorTabs {
                guard let sessionID = simulator.resourceSessionID ?? sessionIDByName[simulator.sessionName] else { continue }
                candidates.append(.init(
                    id: WorkspaceRoomResourceTabID(hostID: localHostID, sessionID: sessionID, kind: .simulator, tabID: simulator.id),
                    pairID: nil,
                    hostDisplayName: localHostName,
                    sessionName: simulator.sessionName,
                    title: simulator.title.isEmpty ? "Simulator" : simulator.title,
                    sourcePaneID: simulator.sourcePaneID,
                    sourcePaneUUID: localPaneUUID(sessionName: simulator.sessionName, paneID: simulator.sourcePaneID),
                    sourceRoomID: simulator.sourceRoomID,
                    isPrivate: false
                ))
            }
            for (sessionName, tabs) in roomFileTabsStates.sorted(by: { $0.key < $1.key }) {
                guard let sessionID = sessionIDByName[sessionName] else { continue }
                for (_, dirTab) in tabs.directoryTabs.sorted(by: { $0.key.uuidString < $1.key.uuidString })
                    where dirTab.hostTab == nil {
                    candidates.append(.init(
                        id: WorkspaceRoomResourceTabID(hostID: localHostID, sessionID: sessionID, kind: .files, tabID: dirTab.id),
                        pairID: nil,
                        hostDisplayName: localHostName,
                        sessionName: sessionName,
                        title: dirTab.title.isEmpty ? "Files" : dirTab.title,
                        sourcePaneID: dirTab.sourcePaneID,
                        sourcePaneUUID: localPaneUUID(sessionName: sessionName, paneID: dirTab.sourcePaneID),
                        sourceRoomID: dirTab.sourceRoomID,
                        isPrivate: true
                    ))
                }
                for fileTab in tabs.openFileTabs where tabs.directoryTabs[fileTab.id] == nil {
                    let frozenPaneUUID = fileTab.sourcePaneUUID ?? localPaneUUID(sessionName: sessionName, paneID: fileTab.sourcePaneID)
                    candidates.append(.init(
                        id: WorkspaceRoomResourceTabID(hostID: localHostID, sessionID: sessionID, kind: .files, tabID: fileTab.id),
                        pairID: nil,
                        hostDisplayName: localHostName,
                        sessionName: sessionName,
                        title: fileTab.name.isEmpty ? "File" : fileTab.name,
                        sourcePaneID: fileTab.sourcePaneID,
                        sourcePaneUUID: frozenPaneUUID,
                        sourceRoomID: fileTab.sourceRoomID,
                        isPrivate: true
                    ))
                }
                for browserTab in tabs.openBrowserTabs where !browserTab.isTransient {
                    let paneID = browserTab.sourcePaneID
                    candidates.append(.init(
                        id: WorkspaceRoomResourceTabID(hostID: localHostID, sessionID: sessionID, kind: .browser, tabID: browserTab.id),
                        pairID: nil,
                        hostDisplayName: localHostName,
                        sessionName: sessionName,
                        title: browserTab.tabLabel.isEmpty ? "Browser" : browserTab.tabLabel,
                        sourcePaneID: paneID,
                        sourcePaneUUID: localPaneUUID(sessionName: sessionName, paneID: paneID),
                        sourceRoomID: browserTab.sourceRoomID,
                        isPrivate: true
                    ))
                }
            }
        }

        // 2. Paired Remote Hosts (only allowed & connected Hosts).
        for host in settings.pairedHosts where coordinator.workspaceRoomStore.allowsRemoteHost(pairID: host.id) {
            guard
                let connection = coordinator.viewerConnectionManager?.connection(for: host.id),
                connection.isHostConnected,
                let remoteHostID = coordinator.remoteRoomStore?.workspaceCatalogsByHost[host.id]?.scope.hostID else {
                continue
            }
            let client = connection.relayClient
            var sessionIDByName: [String: UUID] = [:]
            for resource in coordinator.remoteRoomStore?.resourceRoomsByHost[host.id] ?? [] {
                sessionIDByName[resource.name] = resource.id
            }
            var paneUUIDBySessionAndPane: [String: UUID] = [:]
            for window in coordinator.remoteRoomStore?.windows(for: host.id) ?? [] {
                for pane in window.panes {
                    if let identity = pane.workspaceIdentity {
                        sessionIDByName[pane.sessionName] = sessionIDByName[pane.sessionName] ?? identity.sessionID
                        paneUUIDBySessionAndPane["\(pane.sessionName):\(pane.paneId)"] = identity.paneID
                    }
                }
            }
            func remotePaneUUID(sessionName: String, paneID: String?) -> UUID? {
                guard let paneID, !paneID.isEmpty else { return nil }
                return paneUUIDBySessionAndPane["\(sessionName):\(paneID)"]
            }

            for file in client.fileTabs {
                guard let sessionID = file.resourceSessionID ?? sessionIDByName[file.sessionName] else { continue }
                let key = remoteTabsKey(hostId: host.id, sessionName: file.sessionName)
                let title = remoteRoomTabsStates[key]?.directoryTabs[file.id]?.title
                    ?? URL(fileURLWithPath: file.initialDirectory).lastPathComponent
                candidates.append(.init(
                    id: WorkspaceRoomResourceTabID(hostID: remoteHostID, sessionID: sessionID, kind: .files, tabID: file.id),
                    pairID: host.id,
                    hostDisplayName: host.displayName,
                    sessionName: file.sessionName,
                    title: title.isEmpty ? "Files" : title,
                    sourcePaneID: file.sourcePaneID,
                    sourcePaneUUID: remotePaneUUID(sessionName: file.sessionName, paneID: file.sourcePaneID),
                    sourceRoomID: file.sourceRoomID,
                    isPrivate: false
                ))
            }
            for browser in client.browserTabs {
                guard let sessionID = browser.resourceSessionID ?? sessionIDByName[browser.sessionName] else { continue }
                candidates.append(.init(
                    id: WorkspaceRoomResourceTabID(hostID: remoteHostID, sessionID: sessionID, kind: .browser, tabID: browser.id),
                    pairID: host.id,
                    hostDisplayName: host.displayName,
                    sessionName: browser.sessionName,
                    title: browser.title.isEmpty ? "Browser" : browser.title,
                    sourcePaneID: browser.sourcePaneID,
                    sourcePaneUUID: remotePaneUUID(sessionName: browser.sessionName, paneID: browser.sourcePaneID),
                    sourceRoomID: browser.sourceRoomID,
                    isPrivate: false
                ))
            }
            for simulator in client.simulatorTabs {
                guard let sessionID = simulator.resourceSessionID ?? sessionIDByName[simulator.sessionName] else { continue }
                candidates.append(.init(
                    id: WorkspaceRoomResourceTabID(hostID: remoteHostID, sessionID: sessionID, kind: .simulator, tabID: simulator.id),
                    pairID: host.id,
                    hostDisplayName: host.displayName,
                    sessionName: simulator.sessionName,
                    title: simulator.title.isEmpty ? "Simulator" : simulator.title,
                    sourcePaneID: simulator.sourcePaneID,
                    sourcePaneUUID: remotePaneUUID(sessionName: simulator.sessionName, paneID: simulator.sourcePaneID),
                    sourceRoomID: simulator.sourceRoomID,
                    isPrivate: false
                ))
            }
            for (key, tabs) in remoteRoomTabsStates
                .filter({ $0.key.hostId == host.id })
                .sorted(by: { $0.key.sessionName < $1.key.sessionName }) {
                let sessionName = key.sessionName
                guard let sessionID = sessionIDByName[sessionName] else { continue }
                for browserTab in tabs.openBrowserTabs where !browserTab.isTransient {
                    let paneID = browserTab.sourcePaneID
                    candidates.append(.init(
                        id: WorkspaceRoomResourceTabID(hostID: remoteHostID, sessionID: sessionID, kind: .browser, tabID: browserTab.id),
                        pairID: host.id,
                        hostDisplayName: host.displayName,
                        sessionName: sessionName,
                        title: browserTab.tabLabel.isEmpty ? "Browser" : browserTab.tabLabel,
                        sourcePaneID: paneID,
                        sourcePaneUUID: remotePaneUUID(sessionName: sessionName, paneID: paneID),
                        sourceRoomID: browserTab.sourceRoomID,
                        isPrivate: true
                    ))
                }
            }
        }

        return WorkspaceRoomTabAggregator.aggregate(room: room, routes: routes, candidates: candidates)
    }

    private func workspaceRoomResourceTabActions(for entry: WorkspaceRoomResourceEntry) -> ResourceTabActions? {
        if let pairID = entry.pairID {
            guard
                let client = coordinator.viewerConnectionManager?.connection(for: pairID)?.relayClient,
                client.hostSupportsIndependentResources else { return nil }
            return .init { try await ResourceTabClient.request($0, client: client) }
        }
        return .init { try await coordinator.handleResourceTab($0) }
    }

    private func workspaceRoomBrowserAnnotationContext(
        for entry: WorkspaceRoomResourceEntry,
        room: WorkspaceRoom,
        routes: [WorkspaceRoomPaneRoute]
    ) -> BrowserAnnotationContext? {
        if let pairID = entry.pairID {
            guard let client = coordinator.viewerConnectionManager?.connection(for: pairID)?.relayClient else { return nil }
            let targets = coordinator.remoteRoomStore?.agentImageTargets(forHost: pairID, sessionName: entry.sessionName) ?? []
            return .remote(targets: targets, client: client) { target in
                if let match = routes.first(where: { $0.pairID == pairID && $0.tmuxPaneID == target.paneID }) {
                    roomWorkbenchRegistry.state(for: room.id).selectTab(.agent(match.agentID))
                }
            }
        }
        let targets = windowManager.agentImageTargets(forSession: entry.sessionName)
        return BrowserAnnotationContext(targets: targets) { image, target in
            try await coordinator.insertBrowserImage(image, target: target)
        } didSend: { target in
            if let match = routes.first(where: { $0.pairID == nil && $0.tmuxPaneID == target.paneID }) {
                roomWorkbenchRegistry.state(for: room.id).selectTab(.agent(match.agentID))
            }
        }
    }

    private func activeWorkspaceRoomNavigationContext() -> (
        room: WorkspaceRoom,
        routes: [WorkspaceRoomPaneRoute],
        resources: [WorkspaceRoomResourceEntry],
        strip: WorkspaceRoomTabStrip,
        state: WorkspaceRoomWorkbenchState
    )? {
        guard
            !isPresentingRoomPicker,
            let roomID = activeWorkspaceRoomID,
            let room = coordinator.workspaceRoomStore.room(id: roomID) else { return nil }
        let routes = MacWorkspaceRoomRouteResolver.routes(
            for: room,
            coordinator: coordinator,
            tmuxService: tmuxService,
            windowManager: windowManager,
            settings: settings
        )
        let resources = workspaceRoomResources(for: room, routes: routes)
        let strip = WorkspaceRoomTabStrip(routes: routes, resources: resources, layout: room.tabLayout)
        return (room, routes, resources, strip, roomWorkbenchRegistry.state(for: roomID))
    }

    private var activeWorkspaceRoomNavigableTabCount: Int {
        activeWorkspaceRoomNavigationContext()?.strip.entries.count ?? 0
    }

    private var canSelectAdjacentWorkspaceRoomTab: Bool {
        guard let ctx = activeWorkspaceRoomNavigationContext() else { return false }
        return ctx.strip.entries.flatMap(\.tabs).count > 1
    }

    private func selectWorkspaceRoomTab(at index: Int) {
        guard let ctx = activeWorkspaceRoomNavigationContext(), ctx.strip.entries.indices.contains(index) else { return }
        let entry = ctx.strip.entries[index]
        let activeTab = ctx.state.activeTab(in: ctx.routes, resources: ctx.resources)
        let target: WorkspaceRoomTabID? = switch entry {
        case let .tab(tab): tab
        case let .group(groupID, members):
            RoomTabEntry.titleMember(
                in: members,
                selected: activeTab,
                lastSelected: ctx.state.lastSelectedGroupTabs[groupID]
            ) ?? members.first
        }
        guard let target else { return }
        ctx.state.selectTab(target)
    }

    private func selectAdjacentWorkspaceRoomTab(direction: Int) {
        guard
            let ctx = activeWorkspaceRoomNavigationContext(),
            let activeTab = ctx.state.activeTab(in: ctx.routes, resources: ctx.resources) else { return }
        let resourcesByID = Dictionary(uniqueKeysWithValues: ctx.resources.map { ($0.id, $0) })
        let liveRouteIDs = Set(ctx.routes.filter(\.isOnline).map(\.agentID))
        let destination = RoomTabEntry.navigationDestination(
            from: activeTab,
            in: ctx.strip.entries,
            direction: direction,
            sourcePane: { tab in
                guard
                    case let .resource(ref) = tab,
                    let sourceAgentID = resourcesByID[ref]?.sourceAgentID,
                    liveRouteIDs.contains(sourceAgentID) else { return nil }
                return "\(sourceAgentID.hostID.uuidString):\(sourceAgentID.paneID.uuidString)"
            }
        )
        switch destination {
        case let .tab(next):
            ctx.state.selectTab(next)
        case let .sourcePane(encoded):
            let parts = encoded.split(separator: ":", maxSplits: 1)
            if
                parts.count == 2,
                let hostID = UUID(uuidString: String(parts[0])),
                let paneID = UUID(uuidString: String(parts[1])) {
                ctx.state.selectTab(.agent(AgentID(hostID: hostID, paneID: paneID)))
            }
        case nil:
            break
        }
    }

    private struct WorkspaceRoomSelectionSnapshot: Equatable {
        let activeRoomID: UUID?
        let selectedLeftTab: WorkspaceRoomTabID?
        let selectedRightTab: WorkspaceRoomTabID?
        let focusedSide: WorkspaceRoomWorkbenchState.SplitSide
    }

    private struct WorkspaceRoomPendingFileLink: Equatable {
        let id = UUID()
        let request: TerminalFileLinkRequest
        let roomID: UUID
        let hostID: UUID
        let agentPaneUUID: UUID
        let pairID: String?
        let sessionName: String
        let sessionID: UUID?
        let initialSelection: WorkspaceRoomSelectionSnapshot
    }

    private func workspaceRoomSelectionSnapshot(for roomID: UUID) -> WorkspaceRoomSelectionSnapshot {
        let state = roomWorkbenchRegistry.state(for: roomID)
        return WorkspaceRoomSelectionSnapshot(
            activeRoomID: activeWorkspaceRoomID,
            selectedLeftTab: state.selectedLeftTab,
            selectedRightTab: state.selectedRightTab,
            focusedSide: state.focusedSide
        )
    }

    private func openWorkspaceRoomResource(
        kind: ResourceTabKind,
        room: WorkspaceRoom,
        route: WorkspaceRoomPaneRoute,
        onOpened: @escaping (WorkspaceRoomTabID) -> Void
    ) {
        guard let sessionName = route.sessionName else { return }
        let resolvedSessionID: UUID? = {
            if let existing = route.directorySessionID {
                return existing
            }
            if let pairID = route.pairID {
                return coordinator.remoteRoomStore?.resourceRoomsByHost[pairID]?.first(where: { $0.name == sessionName })?.id
            }
            return coordinator.resourceRooms.sessions.first(where: { $0.name == sessionName })?.id
        }()
        openIndependentResource(
            kind,
            hostID: route.pairID,
            sessionName: sessionName,
            expectedSessionID: resolvedSessionID,
            sourceRoomID: room.id
        ) { openedID, returnedSessionID in
            let fallbackSessionID: UUID? = if let pairID = route.pairID {
                coordinator.remoteRoomStore?.resourceRoomsByHost[pairID]?.first(where: { $0.name == sessionName })?.id
            } else {
                coordinator.resourceRooms.sessions.first(where: { $0.name == sessionName })?.id
            }
            guard let sessionID = returnedSessionID ?? resolvedSessionID ?? fallbackSessionID else {
                return
            }
            onOpened(.resource(.init(hostID: route.hostID, sessionID: sessionID, kind: kind, tabID: openedID)))
        }
    }

    private func closeWorkspaceRoomResource(_ entry: WorkspaceRoomResourceEntry) {
        if let pairID = entry.pairID {
            let key = remoteTabsKey(hostId: pairID, sessionName: entry.sessionName)
            switch entry.kind {
            case .files:
                if remoteRoomTabsStates[key]?.directoryTabs[entry.tabID] != nil {
                    closeRemoteFileTab(entry.tabID, hostID: pairID, sessionName: entry.sessionName)
                } else {
                    Task {
                        do {
                            try await HostFileTabClient.close(
                                connection: coordinator.viewerConnectionManager?.connection(for: pairID),
                                id: entry.tabID
                            )
                            if let values = coordinator.viewerConnectionManager?.connection(for: pairID)?.relayClient.fileTabs {
                                syncHostFiles(hostID: pairID, descriptors: values)
                            }
                        } catch {
                            attachError = "Cannot close Host Files: \(error.localizedDescription)"
                        }
                    }
                }
            case .browser:
                if remoteRoomTabsStates[key]?.openBrowserTabs.contains(where: { $0.id == entry.tabID }) == true {
                    closeRemoteBrowserTab(entry.tabID, hostId: pairID, sessionName: entry.sessionName)
                } else if
                    let client = coordinator.viewerConnectionManager?.connection(for: pairID)?.relayClient,
                    let tab = client.browserTabs.first(where: { $0.id == entry.tabID }) {
                    Task {
                        do {
                            try await RemoteBrowserSession.close(tab: tab, client: client)
                        } catch {
                            attachError = error.localizedDescription
                        }
                    }
                }
            case .simulator:
                break
            }
        } else {
            switch entry.kind {
            case .files:
                if roomFileTabsStates[entry.sessionName]?.openFileTabs.contains(where: { $0.id == entry.tabID }) == true {
                    closeOpenFileTab(entry.tabID, sessionName: entry.sessionName)
                } else {
                    coordinator.hostFileTabs.close(entry.tabID)
                }
            case .browser:
                if roomFileTabsStates[entry.sessionName]?.openBrowserTabs.contains(where: { $0.id == entry.tabID }) == true {
                    closeBrowserTab(entry.tabID, sessionName: entry.sessionName)
                } else if let state = coordinator.agentBrowser.tabs.values.first(where: { $0.id == entry.tabID }) {
                    coordinator.agentBrowser.close(state)
                }
            case .simulator:
                if roomFileTabsStates[entry.sessionName]?.openBrowserTabs.contains(where: { $0.id == entry.tabID }) == true {
                    closeBrowserTab(entry.tabID, sessionName: entry.sessionName)
                }
            }
        }
    }

    private func workspaceRoomResourceContent(
        for entry: WorkspaceRoomResourceEntry,
        room: WorkspaceRoom,
        routes: [WorkspaceRoomPaneRoute]
    ) -> AnyView {
        let annotationContext = workspaceRoomBrowserAnnotationContext(for: entry, room: room, routes: routes)
        let actions = workspaceRoomResourceTabActions(for: entry)
        let content: AnyView
        if let pairID = entry.pairID {
            guard let connection = coordinator.viewerConnectionManager?.connection(for: pairID) else {
                return AnyView(ContentUnavailableView("Host Disconnected", symbol: .wifiSlash, description: "\(entry.hostDisplayName) is currently offline."))
            }
            let key = remoteTabsKey(hostId: pairID, sessionName: entry.sessionName)
            let remote = RemoteRoomSelection(hostId: pairID, hostName: entry.hostDisplayName, sessionName: entry.sessionName)
            switch entry.kind {
            case .files:
                if let tab = remoteRoomTabsStates[key]?.directoryTabs[entry.tabID] {
                    content = AnyView(remoteFilesContent(tab, remote: remote, connection: connection).id(entry.id))
                } else if let descriptor = connection.relayClient.fileTabs.first(where: { $0.id == entry.tabID }) {
                    let tabs = tabStore.tabs(hostID: pairID, session: entry.sessionName)
                    let tab = tabs.directoryTabs[descriptor.id] ?? FileBrowserTab(hostTab: descriptor)
                    if tabs.directoryTabs[descriptor.id] == nil {
                        tabs.directoryTabs[descriptor.id] = tab
                        tabs.openFileTabs.append(.init(id: descriptor.id, path: descriptor.initialDirectory, directoryPath: descriptor.initialDirectory, isDirectory: true))
                    }
                    content = AnyView(remoteFilesContent(tab, remote: remote, connection: connection).id(entry.id))
                } else {
                    content = AnyView(ContentUnavailableView("Resource Unavailable", symbol: .exclamationmarkTriangle, description: "This linked resource is no longer open."))
                }
            case .simulator:
                if let tab = remoteRoomTabsStates[key]?.remoteSimulatorTabs[entry.tabID]
                    ?? connection.relayClient.simulatorTabs.first(where: { $0.id == entry.tabID }) {
                    content = AnyView(RemoteSimulatorView(tab: tab, client: connection.relayClient).id(entry.id))
                } else {
                    content = AnyView(ContentUnavailableView("Resource Unavailable", symbol: .exclamationmarkTriangle, description: "This linked resource is no longer open."))
                }
            case .browser:
                if let tab = remoteRoomTabsStates[key]?.remoteBrowserTabs[entry.tabID]
                    ?? connection.relayClient.browserTabs.first(where: { $0.id == entry.tabID }) {
                    content = AnyView(
                        RemoteBrowserView(tab: tab, client: connection.relayClient, onOpenFile: { path in
                            openIndependentResource(
                                .files,
                                hostID: pairID,
                                sessionName: entry.sessionName,
                                location: (path as NSString).deletingLastPathComponent,
                                selectedFile: path,
                                expectedSessionID: entry.id.sessionID,
                                sourceRoomID: room.id,
                                onOpened: { openedID, returnedSessionID in
                                    let sessionID = returnedSessionID ?? entry.id.sessionID
                                    roomWorkbenchRegistry.state(for: room.id).selectTab(
                                        .resource(.init(hostID: entry.id.hostID, sessionID: sessionID, kind: .files, tabID: openedID))
                                    )
                                }
                            )
                        }) { opened in
                            claimBrowser(opened.id, hostID: pairID, session: entry.sessionName, windowID: opened.windowID)
                            syncHostBrowserTabs(hostId: pairID, sessionName: entry.sessionName, client: connection.relayClient)
                            let sessionID = opened.resourceSessionID ?? entry.id.sessionID
                            roomWorkbenchRegistry.state(for: room.id).selectTab(
                                .resource(.init(hostID: entry.id.hostID, sessionID: sessionID, kind: .browser, tabID: opened.id))
                            )
                        }
                        .id(entry.id)
                    )
                } else if let state = remoteRoomTabsStates[key]?.agentBrowserStates[entry.tabID] {
                    content = AnyView(AgentBrowserTabContentView(state: state, workspaceID: agentBrowserWorkspace.id).id(entry.id))
                } else if
                    let tabs = remoteRoomTabsStates[key],
                    let tab = tabs.openBrowserTabs.first(where: { $0.id == entry.tabID }),
                    let browserState = tabs.browserStates[entry.tabID] {
                    content = AnyView(
                        BrowserTabContentView(
                            state: browserState,
                            onTitleChange: { updateRemoteBrowserTabTitle(tabId: entry.tabID, hostId: pairID, sessionName: entry.sessionName, title: $0) },
                            onURLChange: { updateRemoteBrowserTabURL(tabId: entry.tabID, hostId: pairID, sessionName: entry.sessionName, url: $0) },
                            onRequestNewTab: { newURL in
                                openRemoteBrowserTab(
                                    url: newURL,
                                    hostId: pairID,
                                    sessionName: entry.sessionName,
                                    originWindowId: tab.originWindowId,
                                    parentTabId: tab.id,
                                    sourceRoomID: tab.sourceRoomID ?? room.id
                                )
                                if let newID = remoteRoomTabsStates[key]?.selectedBrowserTabId {
                                    roomWorkbenchRegistry.state(for: room.id).selectTab(
                                        .resource(.init(hostID: entry.id.hostID, sessionID: entry.id.sessionID, kind: .browser, tabID: newID))
                                    )
                                }
                            },
                            onRequestClose: { closeRemoteBrowserTab(entry.tabID, hostId: pairID, sessionName: entry.sessionName) }
                        )
                        .id(entry.id)
                    )
                } else {
                    content = AnyView(ContentUnavailableView("Resource Unavailable", symbol: .exclamationmarkTriangle, description: "This linked resource is no longer open."))
                }
            }
        } else {
            let tabs = roomFileTabsStates[entry.sessionName]
            let sourceWindow = entry.sourcePaneID.flatMap { paneID in
                tmuxService.windows.first { $0.panes.contains { $0.paneId == paneID } }
            }
            switch entry.kind {
            case .files:
                if let tab = tabs?.directoryTabs[entry.tabID] {
                    content = AnyView(
                        WorkspaceFileBrowserView(
                            tab: tab,
                            source: .local(paneID: tab.sourcePaneID, tmux: tmuxService, windows: windowManager) { operation in
                                guard AppCoordinator.isFileBrowserUserInteraction(operation) else { return }
                                coordinator.recordFileBrowserUserInteraction(
                                    paneID: tab.sourcePaneID,
                                    resourceSessionID: tab.hostTab?.resourceSessionID
                                )
                            }
                        )
                        .id(entry.id)
                    )
                } else if let descriptor = coordinator.hostFileTabs.tabs.first(where: { $0.id == entry.tabID }) {
                    let targetTabs = tabStore.tabs(hostID: nil, session: entry.sessionName)
                    let tab = targetTabs.directoryTabs[descriptor.id] ?? FileBrowserTab(hostTab: descriptor)
                    if targetTabs.directoryTabs[descriptor.id] == nil {
                        targetTabs.directoryTabs[descriptor.id] = tab
                        targetTabs.openFileTabs.append(.init(id: descriptor.id, path: descriptor.initialDirectory, directoryPath: descriptor.initialDirectory, isDirectory: true))
                    }
                    content = AnyView(
                        WorkspaceFileBrowserView(
                            tab: tab,
                            source: .local(paneID: tab.sourcePaneID, tmux: tmuxService, windows: windowManager) { operation in
                                guard AppCoordinator.isFileBrowserUserInteraction(operation) else { return }
                                coordinator.recordFileBrowserUserInteraction(
                                    paneID: tab.sourcePaneID,
                                    resourceSessionID: tab.hostTab?.resourceSessionID
                                )
                            }
                        )
                        .id(entry.id)
                    )
                } else if let tabs, let tab = tabs.openFileTabs.first(where: { $0.id == entry.tabID }) {
                    content = AnyView(OpenFileTabContentView(tab: tab, sessionTabs: tabs).id(entry.id))
                } else {
                    content = AnyView(ContentUnavailableView("Resource Unavailable", symbol: .exclamationmarkTriangle, description: "This linked resource is no longer open."))
                }
            case .simulator:
                if let state = tabs?.simulatorStates[entry.tabID] {
                    content = AnyView(SimulatorTabContentView(state: state, workspaceID: simulatorWorkspace.id).id(entry.id))
                } else {
                    content = AnyView(ContentUnavailableView("Resource Unavailable", symbol: .exclamationmarkTriangle, description: "This linked resource is no longer open."))
                }
            case .browser:
                if let state = tabs?.agentBrowserStates[entry.tabID]
                    ?? coordinator.agentBrowser.tabs.values.first(where: { $0.id == entry.tabID }) {
                    content = AnyView(AgentBrowserTabContentView(state: state, workspaceID: agentBrowserWorkspace.id).id(entry.id))
                } else if
                    let tabs,
                    let tab = tabs.openBrowserTabs.first(where: { $0.id == entry.tabID }),
                    let browserState = tabs.browserStates[entry.tabID] {
                    content = AnyView(
                        BrowserTabContentView(
                            state: browserState,
                            onTitleChange: { updateBrowserTabTitle(tabId: entry.tabID, sessionName: entry.sessionName, title: $0) },
                            onURLChange: { updateBrowserTabURL(tabId: entry.tabID, sessionName: entry.sessionName, url: $0) },
                            onRequestNewTab: { newURL in
                                openBrowserTab(
                                    url: newURL,
                                    sessionName: entry.sessionName,
                                    windowId: sourceWindow?.id ?? "",
                                    originWindowId: tab.originWindowId,
                                    parentTabId: tab.id,
                                    sourceRoomID: tab.sourceRoomID ?? room.id
                                )
                                if let newID = roomFileTabsStates[entry.sessionName]?.selectedBrowserTabId {
                                    roomWorkbenchRegistry.state(for: room.id).selectTab(
                                        .resource(.init(hostID: entry.id.hostID, sessionID: entry.id.sessionID, kind: .browser, tabID: newID))
                                    )
                                }
                            },
                            onRequestClose: { closeBrowserTab(entry.tabID, sessionName: entry.sessionName) }
                        )
                        .id(entry.id)
                    )
                } else {
                    content = AnyView(ContentUnavailableView("Resource Unavailable", symbol: .exclamationmarkTriangle, description: "This linked resource is no longer open."))
                }
            }
        }
        return AnyView(
            content
                .environment(\.browserAnnotationContext, annotationContext)
                .environment(\.resourceTabActions, actions)
        )
    }

    @ViewBuilder
    private func workspaceRoomNewAgentSheetContent(target: WorkspaceRoomAgentCreationTarget) -> some View {
        if let remoteHost = target.remoteHost {
            let store = coordinator.remoteRoomStore
            let connection = coordinator.viewerConnectionManager?.connection(for: remoteHost.id)
            NewRoomContent(
                title: "New Agent on \(remoteHost.displayName)",
                projects: store?.projects(for: remoteHost.id) ?? [],
                isLoadingProjects: false,
                creatingSelection: creatingSelection,
                onCreate: { request in
                    roomAgentCreationTarget = nil
                    Task {
                        await createRemoteRoom(on: remoteHost, request: request, bindToWorkspaceRoomID: target.roomID)
                    }
                },
                launchAgents: store?.launchAgents(for: remoteHost.id) ?? [],
                directorySource: .remote(
                    hostID: remoteHost.id,
                    connection: connection,
                    supportsBrowsing: store?.hostsSupportingDirectoryBrowsing.contains(remoteHost.id) == true,
                    supportsCreation: store?.hostsSupportingDirectoryCreation.contains(remoteHost.id) == true,
                    supportsWorktrees: store?.hostsSupportingSessionWorktrees.contains(remoteHost.id) == true
                ),
                pluginShortName: { store?.presentation(forPluginID: $0)?.shortName ?? $0 }
            )
        } else {
            NewRoomContent(
                title: "New Agent on This Mac",
                projects: projects,
                isLoadingProjects: isLoadingProjects,
                creatingSelection: creatingSelection,
                onCreate: { request in
                    roomAgentCreationTarget = nil
                    createNewRoom(request: request, bindToWorkspaceRoomID: target.roomID)
                },
                launchAgents: localLaunchAgents,
                directorySource: localDirectorySource,
                pluginShortName: { coordinator.pluginRegistry?.manifest($0)?.shortName ?? $0 }
            )
        }
    }

    @discardableResult
    private func bindCreatedAgentToWorkspaceRoom(
        hostID: UUID,
        paneID: UUID,
        displayName: String,
        roomID: UUID,
        openInRightSplit: Bool = false,
        shouldPreserveUserFocus: (() -> Bool)? = nil
    ) async -> Bool {
        let store = coordinator.workspaceRoomStore
        let roomName = store.room(id: roomID)?.name ?? "Room"
        do {
            try await store.assignMember(
                hostID: hostID,
                paneID: paneID,
                to: roomID,
                enforceCurrentSource: false
            )
            let preserveUserFocus = shouldPreserveUserFocus?() == true
            if !preserveUserFocus {
                let state = roomWorkbenchRegistry.state(for: roomID)
                let agentID = AgentID(hostID: hostID, paneID: paneID)
                state.select(agentID, on: openInRightSplit ? .right : nil)
                coordinator.activeWorkspaceMode = .room(roomID)
            }
            return preserveUserFocus
        } catch {
            store.recordPendingBind(
                roomID: roomID,
                roomName: roomName,
                hostID: hostID,
                paneID: paneID,
                agentDisplayName: displayName,
                error: error
            )
            let preserveUserFocus = shouldPreserveUserFocus?() == true
            if !preserveUserFocus {
                coordinator.activeWorkspaceMode = .room(roomID)
            }
            return preserveUserFocus
        }
    }

    private func moveAgentTabMenu(_ pane: PaneState, pairID: String?) -> ContextMenuItem? {
        guard let options = agentTabMoveOptions(pane, pairID: pairID) else { return nil }
        let eligibleRooms: [ResourceRoom]
        if pairID == nil {
            let rawSourceDir = tmuxService.panes.first(where: { $0.paneId == pane.paneId })?.directoryPath ?? pane.currentPath
            let sourceCanonical: String? = rawSourceDir
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : HostDirectoryPath.canonicalize($0) }
            eligibleRooms = options.rooms.filter { room in
                if room.id == options.source.sessionID {
                    return true
                }
                guard let sourceCanonical else { return false }
                let trimmed = room.directory.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return false }
                return HostDirectoryPath.canonicalize(trimmed) == sourceCanonical
            }
        } else {
            let rawSourceDir = options.rooms
                .first(where: { $0.id == options.source.sessionID })?
                .directory
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedSource = rawSourceDir.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).standardizedFileURL.path }
            eligibleRooms = options.rooms.filter { room in
                if room.id == options.source.sessionID {
                    return true
                }
                guard let normalizedSource else { return false }
                let trimmed = room.directory.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return false }
                return URL(fileURLWithPath: trimmed).standardizedFileURL.path == normalizedSource
            }
        }
        var items: [ContextMenuItem] = eligibleRooms.map { room in
            if room.id == options.source.sessionID {
                return .button(title: room.name, symbol: .checkmark, isEnabled: false) { }
            }
            return .button(title: room.name) {
                moveAgentTabToRoom(options, pairID: pairID, roomID: room.id)
            }
        }
        items.append(.divider)
        items.append(.button(title: "New Folder Session…", symbol: .folderBadgePlus) {
            moveAgentTabToRoom(options, pairID: pairID, roomID: nil)
        })
        items.append(.divider)
        items.append(.button(title: options.explanation, isEnabled: false) { })
        return .submenu(title: "Move to Folder…", isEnabled: !movingAgentTab, items: items)
    }

    private func moveAgentTab(_ request: MoveAgentTab, pairID: String?) {
        guard !movingAgentTab else { return }
        movingAgentTab = true
        Task {
            defer { movingAgentTab = false }
            do {
                if let pairID {
                    try await coordinator.moveRemoteAgentTab(request, pairID: pairID)
                } else {
                    try await coordinator.moveAgentTab(request)
                }
                let pane = pairID.flatMap { coordinator.remoteRoomStore?.paneState(for: request.paneID, hostId: $0) }
                    ?? (pairID == nil ? windowManager.paneStates[request.paneID] : nil)
                guard
                    let pane, let identity = pane.workspaceIdentity,
                    request.matchesDestination(identity, name: pane.sessionName) else {
                    throw TmuxError.commandFailed(message: "The Agent moved again. Check its current folder.")
                }
                let windows = coordinator.detachedWindows
                if let target = DetachedTerminalTarget(hostID: pairID, windowID: pane.stableWindowId) {
                    windows.returnToMain(target)
                }
                windows.sourcePaneRequest = .init(hostID: pairID, pane: pane, isRoomMove: true)
                if !windows.focusNativeWindow(workspaceID: nil) {
                    NotificationCenter.default.post(name: .openPanesWindow, object: nil)
                }
            } catch {
                attachError = error.localizedDescription
            }
        }
    }

    private struct TerminalPhotoDestination: Identifiable {
        let id = UUID()
        let target: TerminalContentMenuTarget
        let inputBinding: ViewerWorkspaceInputBinding
    }

    private func addTerminalPhotos(_ photos: [PhotoLibraryPhoto], to destination: TerminalPhotoDestination) async throws {
        var data: [Data] = []
        for photo in photos {
            try data.append(await photo.load())
        }
        let originals = data
        let images = await Task.detached(priority: .userInitiated) {
            RelayImagePreparer.prepareBatch(originals, maxTotalBytes: SendDroppedFiles.maxRawBytes)
        }.value
        try Task.checkCancellation()
        guard let images else {
            throw AgentImageError.message("These photos could not be prepared for the terminal. Try selecting fewer photos.")
        }
        let target = destination.target
        guard terminalMenuTargetIsCurrent(target, binding: destination.inputBinding) else {
            throw AgentImageError.message("The terminal changed or disconnected. Reopen its menu to add photos.")
        }
        let files = images.enumerated().map { index, image in
            DroppedFile(name: "photo-\(index + 1).\(image.format.fileExtension)", data: image.data)
        }
        let command = SendDroppedFiles(files: files)
        terminalPhotosAreSubmitting = true
        defer { terminalPhotosAreSubmitting = false }
        let response: CommandResponseMessage
        if let hostID = target.hostID {
            guard let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient else {
                throw AgentImageError.message("The Host disconnected. Reconnect and try again.")
            }
            do {
                response = try await client.sendCommand(command, paneId: target.paneID, timeout: 30, inputBinding: destination.inputBinding).get()
            } catch ViewerRelayClientError.timeout {
                throw AgentImageError.message("The Host did not confirm the photo upload. Check the terminal before adding the photos again.")
            }
        } else {
            response = await AppCoordinator.handleSendDroppedFiles(
                command: .init(paneId: target.paneID, command: command.commandType, expectedWorkspacePane: target.workspacePane),
                spec: command, tmuxService: tmuxService, currentPane: { [windowManager] in windowManager.paneStates[$0] }
            )
        }
        guard response.success else { throw AgentImageError.message(response.error ?? "Could not add the photos.") }
    }

    private func agentManagementMenuItems(hostID: String?, paneID: String) -> [ContextMenuItem] {
        agentManagementMenuItems(hostID: hostID, paneID: paneID, terminalItems: [])
    }

    private func agentManagementMenuItems(hostID: String?, paneID: String, terminalItems: [ContextMenuItem]) -> [ContextMenuItem] {
        guard let pane = terminalMenuPane(hostID: hostID, paneID: paneID) else { return [] }
        let panes = hostID.map { coordinator.remoteRoomStore?.windows(for: $0).flatMap(\.panes) ?? [] }
            ?? Array(windowManager.paneStates.values)
        return terminalTabMenuItems(hostID: hostID, panes: panes.filter { $0.sessionName == pane.sessionName && $0.stableWindowId == pane.stableWindowId }, clickedPane: pane, terminalItems: terminalItems)
    }

    private func terminalContentMenuItems(hostID: String?, paneID: String) -> [ContextMenuItem] {
        guard let pane = terminalMenuPane(hostID: hostID, paneID: paneID), let target = TerminalContentMenuTarget(hostID: hostID, pane: pane) else { return [] }
        let binding = terminalMenuBinding(for: target)
        let windowBinding = terminalMenuWindowBinding(for: target)
        let available = terminalMenuTargetIsCurrent(target, binding: binding)
        var items: [ContextMenuItem] = []
        items.append(.button(title: "Add Photos…", isEnabled: available) {
            performTerminalMenuAction(target, binding: binding, windowBinding: windowBinding) {
                pendingTerminalPhotos = TerminalPhotoDestination(target: target, inputBinding: binding)
            }
        })
        let canFit = hostID.map { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.hostSupportsTerminalFit == true } ?? true
        items.append(.button(title: "Fit Screen", symbol: .arrowUpLeftAndArrowDownRight, isEnabled: available && canFit) {
            guard validateTerminalMenuWindow(target, binding: windowBinding) else { return }
            let tabs = tabStore.tabs(hostID: hostID, session: target.sessionName)
            let request = resizeRequest(
                hostID: hostID, sessionName: target.sessionName, windowTarget: target.windowID,
                width: effectiveTerminalWidth(tabs: tabs, windowId: target.windowID)
            )
            automaticTabFit.cancel()
            attachError = nil
            Task { await performResize([request]) }
        })
        return pane.agentSession == nil ? items : agentManagementMenuItems(hostID: hostID, paneID: paneID, terminalItems: [.divider] + items)
    }

    private func openGitTab(sessionName: String, directory: String, windowID: String, selectingDirectory: Bool = false) {
        noteQuickForkUserNavigation()
        ensureGitStore(sessionName: sessionName, directoryPath: directory, selectingDirectory: selectingDirectory)
        let tabs = tabStore.tabs(hostID: nil, session: sessionName)
        if !tabs.isGitOpen {
            rememberStartupFolder(for: .git, sessionName: sessionName, tabs: tabs)
        }
        let onRight = tabs.rightSide.contains(.git)
        tabStore.userDidSelectTab(hostID: nil, session: sessionName, onRight: onRight)
        tabs.selectLeftGit(placeAtFront: selectingDirectory)
        if onRight {
            tabs.selectedRight = .git
        } else {
            fileBrowserActiveWindowIds.remove(windowID)
        }
    }

    private func createTerminalTab(source: TerminalContentMenuTarget? = nil) {
        guard canCreateTerminal, let selection = sidebarRoomSelection.wrappedValue else { return }
        recordUserTabSelection()
        let hostID = selectedRemoteRoom?.hostId
        let sessionName = selectedRemoteRoom?.sessionName ?? currentLocalRoom()?.sessionName ?? ""
        let onRight = targetsRightPane
        let tabs = currentRoomTabs
        let sourceID = source?.windowID ?? menuTerminalWindowID
        let focused = terminalQuickActions.active
        let sourcePane = focused.flatMap { endpoint -> PaneState? in
            guard endpoint.isAvailable, endpoint.hostID == hostID else { return nil }
            let pane: PaneState?
            if let hostID {
                pane = coordinator.remoteRoomStore?.paneState(for: endpoint.paneID, hostId: hostID)
            } else {
                pane = windowManager.paneStates[endpoint.paneID]
            }
            return pane?.sessionName == sessionName && pane?.stableWindowId == sourceID ? pane : nil
        }
        let inheritedDirectory = tabs?.selectedDirectoryPath(onRight: onRight) ?? sourcePane?.currentPath ?? (hostID == nil
            ? localDirectoryPath(
                sessionName: sessionName,
                window: currentLocalRoom()?.windows.first { $0.stableId == sourceID },
                onRight: onRight
            )
            : selectedRemoteRoomWindows.first { $0.stableId == sourceID }?.activePane?.currentPath)
        let directory = source.map { $0.directory } ?? inheritedDirectory
        let localIdentity = source?.workspacePane ?? tmuxService.panes.first { $0.sessionName == sessionName }?.workspaceIdentity
        let remoteBinding = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) } ?? .unavailable
        isCreatingTerminal = true
        Task {
            defer { isCreatingTerminal = false }
            do {
                let newWindowID: String
                var routedSessionName: String?
                if let hostID, let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient {
                    let response = try await client.sendCommand(CreateTmuxWindow(sessionName: sessionName, workingDirectory: directory, resourceSessionID: client.resourceRooms.first { $0.name == sessionName }?.id), paneId: "", inputBinding: remoteBinding).get()
                    guard let paneID = response.paneId else { throw ViewerRelayClientError.commandFailed("The Host did not return the new terminal.") }
                    let actualSessionName = response.sessionName ?? sessionName
                    let routedToDirectorySession = actualSessionName != sessionName
                    if routedToDirectorySession {
                        routedSessionName = actualSessionName
                    }
                    await client.requestSessionState()
                    var found: String?
                    for _ in 0..<20 {
                        if !routedToDirectorySession, client.resourceRooms.first(where: { $0.name == sessionName }) == nil {
                            _ = try remoteBinding.expectedPane(current: client.workspaceInputState.sessionBinding(name: sessionName))
                        }
                        found = coordinator.remoteRoomStore?.windows(for: hostID).first {
                            (!routedToDirectorySession || $0.sessionName == actualSessionName)
                                && $0.panes.contains { $0.paneId == paneID }
                        }?.stableId
                        if found != nil {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(150))
                    }
                    guard let found else { throw ViewerRelayClientError.commandFailed("Terminal created but not visible yet. Select it from the tab bar.") }
                    newWindowID = found
                } else if hostID == nil {
                    let resourceID = coordinator.resourceRooms.sessions.first { $0.name == sessionName }?.id
                    guard localIdentity != nil || resourceID != nil else { throw ViewerRelayClientError.commandFailed("Room identity is not available yet. Try again after discovery.") }
                    let routesToDistinctDirectory = TmuxWindowCreation.routesToDistinctDirectory(
                        sessionName: sessionName,
                        workingDirectory: directory,
                        resourceSessionID: resourceID,
                        tmux: tmuxService
                    )
                    let paneID: String
                    let expectedRoutedSession: String?
                    let expectedRoutedServerID: String?
                    if routesToDistinctDirectory, let directory {
                        let created = try await tmuxService.createOrReuseDirectoryPane(
                            workingDirectory: directory,
                            preferredBaseName: nil,
                            width: 120,
                            height: 40
                        )
                        paneID = created.paneId
                        expectedRoutedSession = created.sessionName
                        expectedRoutedServerID = created.serverID.isEmpty ? nil : created.serverID
                        if created.sessionName != sessionName {
                            routedSessionName = created.sessionName
                        }
                    } else {
                        paneID = try await tmuxService.newWindow(
                            sessionName: sessionName,
                            workingDirectory: directory,
                            expectedWorkspacePane: localIdentity,
                            resourceSessionID: resourceID
                        )
                        expectedRoutedSession = nil
                        expectedRoutedServerID = nil
                    }
                    guard let window = await PaneSurfaceRetry.localWindow(containing: paneID, windows: { tmuxService.windows }, refresh: { _ = await tmuxService.refreshPanes() }) else {
                        throw ViewerRelayClientError.commandFailed("Terminal created but not visible yet. Select it from the tab bar.")
                    }
                    if let expectedRoutedSession {
                        guard
                            window.sessionName == expectedRoutedSession,
                            window.panes.contains(where: { pane in
                                pane.paneId == paneID
                                    && (expectedRoutedServerID == nil || pane.workspaceIdentity?.serverID == expectedRoutedServerID)
                            }) else {
                            throw ViewerRelayClientError.commandFailed("The folder changed while creating the terminal. Select the restored folder.")
                        }
                    } else {
                        guard
                            window.panes.contains(where: { pane in
                                if let localIdentity {
                                    return pane.workspaceIdentity?.isSameSession(as: localIdentity) == true
                                }
                                return pane.workspaceIdentity?.sessionID == resourceID
                            }) else {
                            throw ViewerRelayClientError.commandFailed("The folder changed while creating the terminal. Select the restored folder.")
                        }
                    }
                    newWindowID = window.stableId
                } else {
                    return
                }
                adoptCreatedWindow(hostID: hostID, windowID: newWindowID)
                guard sidebarRoomSelection.wrappedValue == selection else { return }
                if let routedSessionName {
                    if let hostID, let remoteRoom = coordinator.remoteRoomStore?.room(named: routedSessionName, hostId: hostID) {
                        selectRemoteRoom(.init(
                            hostId: hostID,
                            hostName: selectedRemoteRoom?.hostName ?? hostID,
                            sessionName: remoteRoom.sessionName
                        ))
                        selectTerminalWindow(stableId: newWindowID)
                    } else if hostID == nil, let targetRoom = tmuxService.sessions.first(where: { $0.sessionName == routedSessionName }) {
                        selectLocalRoom(targetRoom)
                        selectTerminalWindow(stableId: newWindowID)
                    }
                    return
                }
                guard targetsRightPane == onRight else { return }
                if onRight {
                    if hostID == nil, detachedWorkspace == nil, let tabs, let sessionName = currentLocalRoomName {
                        tabStore.userDidSelectTab(hostID: nil, session: sessionName)
                        placeLocalTerminal(newWindowID, onRight: true, sessionName: sessionName, tabs: tabs)
                    } else {
                        if let hostID, detachedWorkspace == nil {
                            tabs?.placeRemoteTerminal(
                                newWindowID, onRight: true,
                                sessionWindowIDs: remoteRoomWindows(hostId: hostID, sessionName: sessionName).map(\.stableId)
                            )
                        } else {
                            tabs?.rightSide.insert(.window(newWindowID))
                            tabs?.selectedRight = .window(newWindowID)
                        }
                    }
                    focusRightTerminal(newWindowID)
                } else {
                    selectTerminalWindow(stableId: newWindowID)
                }
            } catch is CancellationError {
                return
            } catch {
                attachError = "Failed to create terminal: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Menu Commands

    private var canSelectAdjacentTab: Bool {
        guard !isPresentingRoomPicker, let tabs = currentRoomTabs else { return false }
        let order: [TabDragPayload]
        let selected: TabDragPayload?
        if targetsRightPane {
            order = rightTabEntries
            selected = tabs.selectedRight
        } else if let remote = selectedRemoteRoom {
            order = remoteTabEntries(remote: remote)
            selected = tabs.selectedBrowserTabId.map(TabDragPayload.browser)
                ?? tabs.selectedFileTabId.map(TabDragPayload.file)
                ?? selectedRemoteWindow.map { .window($0.stableId) }
        } else if let session = currentLocalRoom() {
            let entries = tabStripEntries(session: session, sessionTabs: tabs)
            order = entries.map(\.payload)
            selected = currentTabIndex(entries: entries, window: selectedWindow, sessionTabs: tabs).map { order[$0] }
        } else {
            return false
        }
        guard let selected else { return false }
        let entries = tabs.tabStripEntries(order)
        return [-1, 1].contains { direction in
            switch RoomTabEntry.navigationDestination(
                from: selected,
                in: entries,
                direction: direction,
                sourcePane: { tab in
                    tabs.sourcePaneID(for: tab).flatMap { id in
                        navigationSourcePanes.contains(where: { $0.paneId == id }) ? id : nil
                    }
                }
            ) {
            case .tab: true
            case let .sourcePane(id): navigationSourcePanes.contains { $0.paneId == id }
            case nil: false
            }
        }
    }

    private var navigableTabCount: Int {
        guard !isPresentingRoomPicker else { return 0 }
        if targetsRightPane {
            return rightTabEntries.count
        }
        if let remote = selectedRemoteRoom {
            return remoteTabEntries(remote: remote).count
        }
        guard let session = currentLocalRoom() else { return 0 }
        return tabStripEntries(session: session, sessionTabs: currentRoomTabs).count
    }

    private func selectTab(at index: Int) {
        guard !isPresentingRoomPicker else { return }
        if targetsRightPane {
            let entries = rightTabEntries
            guard entries.indices.contains(index) else { return }
            selectRightTab(entries[index])
        } else if let remote = selectedRemoteRoom {
            let entries = remoteTabEntries(remote: remote)
            guard entries.indices.contains(index) else { return }
            selectRemoteTab(entries[index], remote: remote)
        } else if let session = currentLocalRoom() {
            let tabs = currentRoomTabs
            let entries = tabStripEntries(session: session, sessionTabs: tabs)
            guard entries.indices.contains(index) else { return }
            applyTabSelection(entry: entries[index], session: session, sessionTabs: tabs, currentWindow: selectedWindow)
        }
    }

    private var resourceTabActions: ResourceTabActions? {
        if let remote = selectedRemoteRoom {
            guard
                let client = coordinator.viewerConnectionManager?.connection(for: remote.hostId)?.relayClient,
                client.hostSupportsIndependentResources else { return nil }
            return .init { try await ResourceTabClient.request($0, client: client) }
        }
        return .init { try await coordinator.handleResourceTab($0) }
    }

    private var browserAnnotationContext: BrowserAnnotationContext? {
        if let remote = selectedRemoteRoom {
            guard let client = coordinator.viewerConnectionManager?.connection(for: remote.hostId)?.relayClient else { return nil }
            let targets = coordinator.remoteRoomStore?.agentImageTargets(forHost: remote.hostId, sessionName: remote.sessionName) ?? []
            return .remote(targets: targets, client: client) { target in
                revealAnnotationTarget(target, hostID: remote.hostId)
            }
        }
        guard let sessionName = currentLocalRoom()?.sessionName else { return nil }
        let targets = windowManager.agentImageTargets(forSession: sessionName)
        return BrowserAnnotationContext(targets: targets) { image, target in
            try await coordinator.insertBrowserImage(image, target: target)
        } didSend: { target in revealAnnotationTarget(target, hostID: nil) }
    }

    private func revealAnnotationTarget(_ target: AgentImageTarget, hostID: String?) {
        // An image handoff can finish after the user has left its session.
        guard
            selectedRemoteRoom?.hostId == hostID,
            (selectedRemoteRoom?.sessionName ?? currentLocalRoom()?.sessionName) == target.sessionName else { return }
        terminalQuickActions.requestFocus(hostID: hostID, paneID: target.paneID)
        let tabs = hostID.map { remoteRoomTabsStates[remoteTabsKey(hostId: $0, sessionName: target.sessionName)] }
            ?? roomFileTabsStates[target.sessionName]
        if let tabs, tabs.rightSide.contains(.window(target.windowID)) {
            if hostID == nil {
                selectLocalRightTerminal(target.windowID, sessionName: target.sessionName, tabs: tabs)
            } else {
                tabs.selectRemoteRightTerminal(target.windowID)
            }
            requestAutomaticTabFit(windowID: target.windowID)
        } else {
            selectTerminalWindow(stableId: target.windowID)
        }
        let client = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient }
        let binding = client?.workspaceInputState.binding(paneID: target.paneID)
        let identity = windowManager.paneStates[target.paneID]?.workspaceIdentity
        Task {
            if hostID != nil {
                guard let client else { return }
                _ = await client.sendCommand(SelectTmuxPane(), paneId: target.paneID, inputBinding: binding)
            } else {
                do { try await tmuxService.selectPane(target.paneID, expectedWorkspacePane: identity) }
                catch { attachError = error.localizedDescription }
            }
        }
    }

    private func browserSourcePane(sessionName: String, hostID: String?, windowID: String?) -> String? {
        let panes: [PaneState] = if let hostID {
            remoteRoomWindows(hostId: hostID, sessionName: sessionName).flatMap(\.panes)
        } else {
            windowManager.paneStates.values.filter { $0.sessionName == sessionName }
        }
        let source = panes.filter { windowID == nil || $0.windowId == windowID || $0.stableWindowId == windowID }
        let focused = terminalQuickActions.active.flatMap { $0.hostID == hostID ? $0.paneID : nil }
        return FileBrowserTab.sourcePaneID(
            in: source.map(\.paneId),
            focusedPaneID: focused,
            activePaneID: source.first(where: \.isActive)?.paneId
        )
    }

    private func browserSourceAgent(sessionName: String, hostID: String?, windowID: String?) -> AgentImageTarget? {
        guard let paneID = browserSourcePane(sessionName: sessionName, hostID: hostID, windowID: windowID) else { return nil }
        if let hostID {
            return remoteRoomWindows(hostId: hostID, sessionName: sessionName).flatMap(\.panes)
                .first { $0.paneId == paneID }.flatMap(AgentImageTarget.init(pane:))
        }
        return windowManager.paneStates[paneID].flatMap(AgentImageTarget.init(pane:))
    }

    private func detachTerminal(hostID: String?, windowID: String, position: CGPoint?) {
        guard let target = DetachedTerminalTarget(hostID: hostID, windowID: windowID) else { return }
        if !ownsTerminal(hostID: hostID, windowID: windowID) {
            coordinator.detachedWindows.focus(hostID: hostID, windowID: windowID)
            return
        }
        if let workspace = coordinator.detachedWindows.detach(target, position: position, session: terminalSession) {
            openWindow(id: "detached-terminal", value: workspace.id)
        }
    }

    private func detachSession(hostID: String?, name: String, position: CGPoint?) {
        guard detachedWorkspace == nil else { return }
        let ids: [String]
        let selectedID: String?
        if let hostID {
            guard coordinator.viewerConnectionManager?.connection(for: hostID)?.isHostConnected == true else { return }
            let windows = remoteRoomWindows(hostId: hostID, sessionName: name)
            ids = windows.map(\.stableId)
            selectedID = selectedRemoteRoom?.hostId == hostID && selectedRemoteRoom?.sessionName == name
                ? selectedRemoteWindow?.stableId : windows.first(where: \.isWindowActive)?.stableId
        } else {
            let windows = tmuxService.windows.filter { $0.sessionName == name }
            ids = windows.map(\.stableId)
            selectedID = selectedRemoteRoom == nil && selectedWindow?.sessionName == name
                ? selectedWindow?.stableId : windows.first(where: \.isWindowActive)?.stableId
        }
        guard
            let workspace = coordinator.detachedWindows.detachSession(
                hostID: hostID, name: name, windowIDs: ids, selectedWindowID: selectedID,
                position: position, allowsResourceOnly: hasIndependentResources(hostID: hostID, sessionName: name), session: terminalSession
            ) else { return }
        openWindow(id: "detached-terminal", value: workspace.id)
        coordinator.detachedWindows.focusNativeWindow(workspaceID: workspace.id)
        coordinator.agentSimulator.register(simulatorWorkspace)
    }

    private func fileLinkIsCurrent(
        _ request: TerminalFileLinkRequest,
        detachedRequestID: UUID?,
        roomLinkID: UUID? = nil
    ) -> Bool {
        if let roomLinkID {
            return pendingRoomFileLink?.id == roomLinkID
        }
        if let detachedRequestID {
            return coordinator.detachedWindows.mainRequest?.id == detachedRequestID
        }
        return pendingFileLink == request
    }

    /// Resolve the captured stable target afresh; never use the main scene's previous selection.
    private func handleDetachedWindowRequest(_ request: DetachedTerminalWindows.Request) async {
        let target = request.target
        let sessionName: String
        let windowID: String
        let panes: [PaneState]
        let activePaneID: String?
        if let host = target.hostID {
            guard
                let window = coordinator.remoteRoomStore?.windows(for: host).first(where: { $0.stableId == target.windowID }),
                let connection = coordinator.viewerConnectionManager?.connection(for: host) else {
                attachError = "The source Host or Window is no longer available."
                return
            }
            sessionName = window.sessionName
            windowID = window.id
            panes = window.panes
            activePaneID = window.activePane?.paneId
            selectedWindow = nil
            selectRemoteRoom(.init(hostId: host, hostName: connection.hostName, sessionName: sessionName))
            let windows = remoteRoomWindows(hostId: host, sessionName: sessionName)
            reconcileRemoteRightPaneSelection(hostId: host, sessionName: sessionName, sessionWindows: windows)
            let tabs = remoteRoomTabsStates[remoteTabsKey(hostId: host, sessionName: sessionName)]
            selectedRemoteWindowId = DetachedTerminalWindows.mainSelection(
                target: window.stableId, current: windows.first { $0.id == selectedRemoteWindowId }?.stableId,
                windows: windows.map { ($0.stableId, $0.id) },
                rightSide: tabs?.rightSideWindowIds ?? [],
                owns: { ownsTerminal(hostID: host, windowID: $0) }
            )
        } else {
            guard let window = tmuxService.windows.first(where: { $0.stableId == target.windowID }) else {
                attachError = "The source Window is no longer available."
                return
            }
            sessionName = window.sessionName
            windowID = window.id
            panes = window.panes.compactMap { windowManager.paneStates[$0.paneId] }
            activePaneID = window.activePane?.paneId
            selectedRemoteRoom = nil
            selectedRemoteWindowId = nil
            selectedLocalRoomName = sessionName
            detachedWorkspace?.sessionName = sessionName
            let selection = DetachedTerminalWindows.mainSelection(
                target: window.stableId, current: selectedWindow?.stableId,
                windows: tmuxService.windows.filter { $0.sessionName == sessionName }.map { ($0.stableId, $0.id) },
                rightSide: roomFileTabsStates[sessionName]?.rightSideWindowIds ?? [],
                owns: { ownsTerminal(hostID: nil, windowID: $0) }
            )
            selectedWindow = tmuxService.windows.first { $0.id == selection }
        }
        switch request.action {
        case let .tab(tab):
            let tabs = tabStore.tabs(hostID: target.hostID, session: sessionName)
            switch tab {
            case let .window(id):
                let sharedRight = windowManager.sharedTerminalLayouts[sessionName]?.rightWindowIds.contains(id) == true
                if target.hostID == nil, tabs.rightSide.contains(tab) || sharedRight {
                    tabs.rightSide.insert(tab)
                    repairLocalLeftSelection(sessionName: sessionName)
                    selectLocalRightTerminal(id, sessionName: sessionName, tabs: tabs)
                    focusRightTerminal(id)
                } else if tabs.rightSide.contains(tab) {
                    tabStore.userDidSelectTab(hostID: target.hostID, session: sessionName)
                    tabs.selectRemoteRightTerminal(id)
                } else {
                    selectTerminalWindow(stableId: id)
                }
            case let .file(id):
                if let host = target.hostID {
                    selectRemoteFileTab(id, hostID: host, sessionName: sessionName)
                } else {
                    selectFileTab(id, sessionName: sessionName, windowId: windowID)
                }
            case let .browser(id):
                if let host = target.hostID {
                    selectRemoteBrowserTab(id, hostId: host, sessionName: sessionName)
                } else {
                    selectBrowserTab(id, sessionName: sessionName, windowId: windowID)
                }
            default: break
            }
        case .show:
            tabStore.userDidSelectTab(hostID: target.hostID, session: sessionName)
            if let host = target.hostID {
                let tabs = remoteRoomTabsStates[remoteTabsKey(hostId: host, sessionName: sessionName)]
                if tabs?.rightSide.contains(.window(target.windowID)) == true {
                    tabs?.selectRemoteRightTerminal(target.windowID)
                } else if tabs?.selectLeftTerminalWindow(target.windowID) == true {
                    tabs?.recordRemoteLeftTerminalSelection(target.windowID)
                }
            } else {
                let tabs = roomFileTabsStates[sessionName]
                if tabs?.rightSide.contains(.window(target.windowID)) == true {
                    tabs?.selectedRight = .window(target.windowID)
                } else {
                    _ = tabs?.selectLeftTerminalWindow(target.windowID)
                }
                fileBrowserActiveWindowIds.remove(windowID)
            }
        case let .files(paneID):
            // Supplying only the captured pane prevents the main router from choosing a different pane.
            let source = panes.first(where: { $0.paneId == paneID })?.paneId ?? activePaneID
            openDirectoryTab(
                sessionName: sessionName,
                windowID: windowID,
                hostID: target.hostID,
                paneIDs: source.map { [$0] } ?? [],
                fallbackPaneID: source
            )
        case let .fork(paneID):
            pendingAgentFork = agentForkConfiguration(panes: panes, hostID: target.hostID, focusedPaneID: paneID)
        case let .fileLink(link, context, workspacePane):
            guard
                link.hostID == target.hostID,
                panes.contains(where: { $0.paneId == link.paneID }) else {
                attachError = "The reply’s source workspace changed. Open the file link again."
                return
            }
            await openTerminalFile(link, detachedRequestID: request.id, requiredContext: context, requiredWorkspacePane: workspacePane)
        case let .url(raw, paneID):
            guard let url = URL(string: raw), let pane = panes.first(where: { $0.paneId == paneID }) else { return }
            if let host = target.hostID {
                _ = handleRemoteTerminalURLClick(
                    url, hostId: host, sessionName: sessionName, windowId: windowID, paneID: paneID, behaviorOverride: nil
                )
            } else if let window = tmuxService.windows.first(where: { $0.stableId == target.windowID }) {
                _ = handleTerminalURLClick(
                    url,
                    directoryPath: pane.currentPath ?? NSHomeDirectory(),
                    session: tmuxService.room(named: sessionName),
                    window: window,
                    paneID: paneID,
                    behaviorOverride: nil
                )
            }
        }
    }

    private func selectTerminalWindow(stableId: String, synchronizeLayout: Bool = true, localOnly: Bool = false) {
        let activeLeftWindowID: String? = if
            currentRoomTabs?.selectedFileTabId != nil || currentRoomTabs?.selectedBrowserTabId != nil
            || (selectedRemoteRoom == nil && (currentRoomTabs?.isGitSelected == true || showsLocalFileTree(for: selectedWindow))) {
            nil
        } else {
            selectedRemoteRoom == nil ? selectedWindow?.stableId : selectedRemoteWindow?.stableId
        }
        if targetsRightPane || activeLeftWindowID != stableId {
            noteQuickForkUserNavigation()
        }
        guard ownsTerminal(hostID: selectedRemoteRoom?.hostId, windowID: stableId) else {
            coordinator.detachedWindows.focus(hostID: selectedRemoteRoom?.hostId, windowID: stableId)
            return
        }
        if let remote = selectedRemoteRoom {
            guard
                let target = selectedRemoteRoomWindows.first(where: { $0.stableId == stableId }),
                let connection = coordinator.viewerConnectionManager?.connection(for: remote.hostId)
            else { return }
            let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
            let tabs = remoteRoomTabsStates[key]
            guard tabs?.selectLeftTerminalWindow(target.stableId) != false else { return }

            recordUserTabSelection()
            tabs?.recordRemoteLeftTerminalSelection(target.stableId)
            selectedRemoteWindowId = target.id
            requestAutomaticTabFit(windowID: target.stableId)
            guard !localOnly else { return }
            let binding = connection.relayClient.workspaceInputState.windowBinding(target: target.id)
            Task {
                _ = await connection.relayClient.sendCommand(
                    SelectTmuxWindow(),
                    paneId: target.id, inputBinding: binding
                )
            }
            return
        }

        guard
            let session = currentLocalRoom(),
            let target = session.windows.first(where: { $0.stableId == stableId })
        else { return }
        let tabs = tabStore.tabs(hostID: nil, session: session.sessionName)
        guard
            tabs.selectLeftTerminalWindow(
                target.stableId, windowID: target.id, previousWindowID: selectedWindow?.id,
                legacyExplorerWindows: &fileBrowserActiveWindowIds
            ) else { return }

        recordUserTabSelection(onRight: false)
        selectedWindow = target
        if localOnly {
            requestAutomaticTabFit(windowID: target.stableId)
            return
        }
        if synchronizeLayout {
            commitLocalTerminalSelection(target.stableId, onRight: false, sessionName: session.sessionName, tabs: tabs)
        }
        requestAutomaticTabFit(windowID: target.stableId)
        let identity = target.panes.first?.workspaceIdentity
        Task {
            try? await tmuxService.selectWindow(target.id, expectedWorkspacePane: identity)
        }
    }

    /// Cmd-W handler exposed to the menu via `.focusedSceneValue` so other
    /// scenes (Settings, About, CLI API Reference) get the default
    /// `performClose:` behaviour while this scene routes through the
    /// existing precedence: remote tab → browser tab → file tab → regular
    /// window. Lifted out so the body's modifier chain stays small enough
    /// for the type checker to handle.
    private func handleCloseCurrentTab() {
        let currentWindow = coordinator.detachedWindows.nativeWindow(workspaceID: detachedWorkspace?.id)
            ?? workflowDetailPanel.attachedParentWindow
        let keyWindow = NSApp?.keyWindow
        let route = Self.resolveCloseTabRoute(
            keyWindow: keyWindow,
            mainWindow: currentWindow,
            workflowPanel: detachedWorkspace == nil ? workflowDetailPanel.window : nil,
            notesPanel: agentNotesPanel.window,
            archivedPanel: archivedAgentsPanel.window,
            isPresentingRoomPicker: isPresentingRoomPicker
        )
        switch route {
        case .closeWorkflowPanel:
            workflowDetailPanel.requestClose()
            return
        case .closeNotesPanel:
            agentNotesPanel.dismiss()
            return
        case .closeArchivedPanel:
            archivedAgentsPanel.dismiss()
            return
        case .dismissRoomPicker:
            showingRoomSwitcher = false
            showingNewLocalRoom = false
            return
        case .closeKeyWindowSheet:
            if let keyWindow, keyWindow.styleMask.contains(.closable) {
                keyWindow.performClose(nil)
            }
            return
        case .forwardToKeyWindow:
            NSApp?.sendAction(#selector(NSWindow.performClose(_:)), to: nil, from: nil)
            return
        case .ignore:
            return
        case .closeMainWindowTab:
            break
        }
        if let roomID = activeWorkspaceRoomID {
            let state = roomWorkbenchRegistry.state(for: roomID)
            if state.isSplit {
                state.closeSplit()
            }
            return
        }
        if targetsRightPane {
            closeRightTab()
            return
        }
        if let remote = selectedRemoteRoom {
            // If a remote browser tab is selected, Cmd-W closes that tab
            // first — mirrors the local "tab over window" precedence.
            let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
            if let id = remoteRoomTabsStates[key]?.selectedFileTabId {
                closeRemoteFileTab(id, hostID: remote.hostId, sessionName: remote.sessionName)
                return
            }
            if let selectedBrowserId = remoteRoomTabsStates[key]?.selectedBrowserTabId {
                closeRemoteBrowserTab(
                    selectedBrowserId,
                    hostId: remote.hostId,
                    sessionName: remote.sessionName
                )
                return
            }
            if let remoteWindow = selectedRemoteWindow {
                requestCloseRemoteWindow(remoteWindow, hostId: remote.hostId)
            }
            return
        }
        let sessionName = currentLocalRoom()?.sessionName
        // If a browser tab is selected, Cmd-W closes that tab first.
        if
            let sessionName,
            let selectedBrowserId = roomFileTabsStates[sessionName]?.selectedBrowserTabId {
            closeBrowserTab(selectedBrowserId, sessionName: sessionName)
            return
        }
        // If a file tab is selected, Cmd-W closes that tab first.
        if
            let sessionName,
            let selectedTabId = roomFileTabsStates[sessionName]?.selectedFileTabId {
            closeOpenFileTab(selectedTabId, sessionName: sessionName)
            return
        }
        if let sessionName, roomFileTabsStates[sessionName]?.isGitSelected == true {
            closeGitTab(sessionName: sessionName)
            return
        }
        // The legacy file explorer has no close action.
        guard
            let session = currentLocalRoom(),
            let selected = selectedWindow,
            let window = session.windows.first(where: { $0.stableId == selected.stableId }) else { return }
        guard !fileBrowserActiveWindowIds.contains(window.id) else { return }
        requestCloseWindow(window)
    }

    private func closeGitTab(sessionName: String) {
        guard let tabs = roomFileTabsStates[sessionName] else { return }
        let wasSelectedRight = tabs.selectedRight == .git
        tabStore.userDidSelectTab(hostID: nil, session: sessionName, onRight: tabs.rightSide.contains(.git))
        tabs.closeGit()
        tabs.tabFolders.removeValue(forKey: .git)
        reconcileRightPaneSelection(sessionName: sessionName, syncCollapse: true, recordRightSelection: wasSelectedRight)
        if currentLocalRoom()?.sessionName == sessionName {
            requestAutomaticTabFit()
        }
    }

    private func selectSwipedTab(direction: Int, onRight: Bool) {
        macSwipePreview = .idle
        guard !isPresentingRoomPicker, let tabs = currentRoomTabs else { return }
        guard !onRight || tabs.isSplit else { return }
        guard swipedTabPreviewTitle(direction: direction, onRight: onRight) != nil else { return }
        tabs.isRightPaneFocused = onRight
        selectAdjacentTab(direction: direction)
    }

    /// Computes a pure directional preview without mounting or activating adjacent tabs.
    /// Reuses the exact same reconciled/grouped entry lists and velocity-projected readiness
    /// as threshold haptics and `selectAdjacentTab`.
    private func updateMacTabSwipePreview(_ progress: WorkbenchTabSwipeProgress?) {
        guard let progress, abs(progress.distance) > 8, !isPresentingRoomPicker else {
            if macSwipePreview != .idle {
                CtrlxMotion.withAnimation(.momentum, reduceMotion: reduceMotion) {
                    macSwipePreview = .idle
                }
            }
            return
        }
        let direction = progress.distance < 0 ? -1 : 1
        let targetTitle = swipedTabPreviewTitle(direction: direction, onRight: progress.onRight)
        let hasTarget = targetTitle != nil
        let shifted = FluidPhysics.previewOffset(
            translation: progress.distance,
            hasTargetInDirection: hasTarget,
            dimension: 200,
            maxFreeShift: 44
        )
        macSwipePreview = FluidSwipePreview(
            offset: shifted,
            direction: direction,
            targetTitle: targetTitle ?? "No Other Tab",
            isRubberBanding: !hasTarget,
            isReadyToCommit: hasTarget && progress.projectedDirection == direction
        )
    }

    private func swipedTabPreviewTitle(direction: Int, onRight: Bool) -> String? {
        guard let tabs = currentRoomTabs else { return nil }
        if onRight {
            guard tabs.isSplit else { return nil }
            let entries = rightTabEntries
            guard
                let current = tabs.selectedRight,
                let next = adjacentTab(to: current, in: entries, direction: direction) else { return nil }
            return tabPreviewTitle(for: next, tabs: tabs)
        }
        if let remote = selectedRemoteRoom {
            guard let next = resolvedAdjacentRemoteTab(remote: remote, direction: direction) else { return nil }
            return tabPreviewTitle(for: next, tabs: tabs)
        }
        guard let session = currentLocalRoom() else { return nil }
        let entries = tabStripEntries(session: session, sessionTabs: tabs)
        guard
            let currentIndex = currentTabIndex(entries: entries, window: selectedWindow, sessionTabs: tabs),
            let next = adjacentTab(to: entries[currentIndex].payload, in: entries.map(\.payload), direction: direction),
            let entry = entries.first(where: { $0.payload == next }) else { return nil }
        switch entry {
        case let .window(window):
            return windowTabLabel(windowName: window.windowName, windowIndex: window.windowIndex)
        case .fileBrowser:
            return "Files"
        case .gitBrowser:
            return "Git"
        case let .fileTab(id):
            return tabs.openFileTabs.first(where: { $0.id == id })?.name ?? "Files"
        case let .browserTab(id):
            return tabs.openBrowserTabs.first(where: { $0.id == id })?.tabLabel ?? "Browser"
        }
    }

    private func tabPreviewTitle(for payload: TabDragPayload, tabs: RoomFileTabsState) -> String? {
        switch payload {
        case let .window(id):
            if selectedRemoteRoom != nil, let remote = selectedRemoteRoomWindows.first(where: { $0.stableId == id }) {
                return windowTabLabel(windowName: remote.windowName, windowIndex: remote.windowIndex)
            }
            if let local = tmuxService.windows.first(where: { $0.stableId == id }) {
                return windowTabLabel(windowName: local.windowName, windowIndex: local.windowIndex)
            }
            return "Terminal"
        case .fileExplorer:
            return "Files"
        case .git:
            return "Git"
        case let .file(id):
            return tabs.openFileTabs.first(where: { $0.id == id })?.name ?? "Files"
        case let .browser(id):
            return tabs.openBrowserTabs.first(where: { $0.id == id })?.tabLabel ?? "Browser"
        }
    }

    /// Cmd-Option-Left / Cmd-Option-Right handler. Walks the active session's tab
    /// strip in visual order, even when only Files / Browser tabs remain.
    /// Wraps at both ends within the focused split.
    private func selectAdjacentTab(direction: Int) {
        guard !isPresentingRoomPicker else { return }
        if targetsRightPane {
            selectAdjacentRightTab(direction: direction)
            return
        }
        if let remote = selectedRemoteRoom {
            cycleRemoteWindowTab(remote: remote, direction: direction)
            return
        }
        guard let session = currentLocalRoom() else { return }
        let window = selectedWindow
        let sessionTabs = roomFileTabsStates[session.sessionName]
        let entries = tabStripEntries(
            session: session,
            sessionTabs: sessionTabs
        )
        let currentIndex = currentTabIndex(
            entries: entries,
            window: window,
            sessionTabs: sessionTabs
        )
        guard let currentIndex else { return }
        guard
            let next = adjacentTab(to: entries[currentIndex].payload, in: entries.map(\.payload), direction: direction),
            let entry = entries.first(where: { $0.payload == next }) else { return }
        applyTabSelection(
            entry: entry,
            session: session,
            sessionTabs: sessionTabs,
            currentWindow: window
        )
    }

    /// Logical tab-strip entries used by `selectAdjacentTab`. The cases mirror
    /// the order rendered by `WindowTabBar.singleSection` so cycling matches
    /// the user's visual mental model.
    private enum TabStripEntry: Equatable {
        case window(LocalTmuxWindow)
        case fileBrowser
        case gitBrowser
        case fileTab(UUID)
        case browserTab(UUID)

        var payload: TabDragPayload {
            switch self {
            case let .window(window): .window(window.stableId)
            case .fileBrowser: .fileExplorer
            case .gitBrowser: .git
            case let .fileTab(id): .file(id)
            case let .browserTab(id): .browser(id)
            }
        }
    }

    private func tabStripEntries(
        session: LocalRoom,
        sessionTabs: RoomFileTabsState?
    ) -> [TabStripEntry] {
        // Walk the same reconciled, drag-reordered order the visible
        // `WindowTabBar` renders — sharing `reconciledOrder` keeps keyboard
        // cycling and the on-screen strip from drifting apart (issue #566).
        // An explicitly opened Git tab participates in the same order.
        let order = TabDragPayload.reconciledOrder(
            windowIds: session.windows.filter { ownsTerminal(hostID: nil, windowID: $0.stableId) }.map(\.stableId),
            fileTabIds: sessionTabs?.openFileTabs.map(\.id) ?? [],
            browserTabIds: sessionTabs?.openBrowserTabs.map(\.id) ?? [],
            storedOrder: sessionTabs?.tabOrder ?? [],
            includeFileExplorer: false
        )
        // Window ids are unique within a session, so assert that invariant
        // rather than silently tolerating a duplicate.
        let windowsById = Dictionary(uniqueKeysWithValues: session.windows.map { ($0.stableId, $0) })
        let grouped = tabNavigationOrder(order, tabs: sessionTabs, session: session.sessionName, hostID: nil)
        return grouped.compactMap { payload in
            return switch payload {
            case let .window(id):
                windowsById[id].map(TabStripEntry.window)
            case .fileExplorer:
                .fileBrowser
            case .git:
                .gitBrowser
            case let .file(id):
                .fileTab(id)
            case let .browser(id):
                .browserTab(id)
            }
        }
    }

    private func currentTabIndex(
        entries: [TabStripEntry],
        window: LocalTmuxWindow?,
        sessionTabs: RoomFileTabsState?
    ) -> Int? {
        // Browser tab > file tab > git > file browser > selected window. The
        // first match wins so the user's actual visible tab is the cycling
        // anchor.
        if let selectedBrowserId = sessionTabs?.selectedBrowserTabId {
            if let idx = entries.firstIndex(of: .browserTab(selectedBrowserId)) {
                return idx
            }
        }
        if let selectedFileId = sessionTabs?.selectedFileTabId {
            if let idx = entries.firstIndex(of: .fileTab(selectedFileId)) {
                return idx
            }
        }
        if sessionTabs?.isGitSelected == true {
            if let idx = entries.firstIndex(of: .gitBrowser) {
                return idx
            }
        }
        if fileBrowserActiveWindowIds.contains(window?.id ?? "") {
            if let idx = entries.firstIndex(of: .fileBrowser) {
                return idx
            }
        }
        return window.flatMap { entries.firstIndex(of: .window($0)) }
    }

    private func applyTabSelection(
        entry: TabStripEntry,
        session: LocalRoom,
        sessionTabs: RoomFileTabsState?,
        currentWindow: LocalTmuxWindow?
    ) {
        let windowID = currentWindow?.id ?? ""
        switch entry {
        case let .window(window):
            selectTerminalWindow(stableId: window.stableId)
        case .fileBrowser:
            noteQuickForkUserNavigation()
            fileBrowserActiveWindowIds.insert(windowID)
            sessionTabs?.isGitSelected = false
            if fileBrowserStates[session.sessionName] == nil {
                fileBrowserStates[session.sessionName] = FileBrowserState()
            }
            if roomFileTabsStates[session.sessionName] == nil {
                roomFileTabsStates[session.sessionName] = RoomFileTabsState()
            }
            tabStore.userDidSelectTab(hostID: nil, session: session.sessionName, onRight: false)
            roomFileTabsStates[session.sessionName]?.selectedFileTabId = nil
            roomFileTabsStates[session.sessionName]?.selectedBrowserTabId = nil
        case .gitBrowser:
            openGitTab(
                sessionName: session.sessionName,
                directory: localDirectoryPath(sessionName: session.sessionName, window: currentWindow),
                windowID: windowID
            )
        case let .fileTab(tabId):
            selectFileTab(tabId, sessionName: session.sessionName, windowId: windowID)
        case let .browserTab(tabId):
            selectBrowserTab(tabId, sessionName: session.sessionName, windowId: windowID)
        }
    }

    private func remoteTabEntries(remote: RemoteRoomSelection) -> [TabDragPayload] {
        let windows = selectedRemoteRoomWindows.filter { ownsTerminal(hostID: remote.hostId, windowID: $0.stableId) }
        let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
        let tabs = remoteRoomTabsStates[key]
        let order = TabDragPayload.reconciledOrder(
            windowIds: windows.map(\.stableId),
            fileTabIds: tabs?.openFileTabs.map(\.id) ?? [],
            browserTabIds: tabs?.openBrowserTabs.map(\.id) ?? [],
            storedOrder: tabs?.tabOrder ?? [],
            includeFileExplorer: false,
            includeGit: false
        )
        return tabNavigationOrder(order, tabs: tabs, session: remote.sessionName, hostID: remote.hostId)
    }

    private func resolvedAdjacentRemoteTab(remote: RemoteRoomSelection, direction: Int) -> TabDragPayload? {
        let tabs = currentRoomTabs
        let entries = remoteTabEntries(remote: remote)

        // File tab > browser tab > selected window. The first match wins so the user's
        // actual visible tab is the cycling anchor.
        let currentIndex: Int?
        if let selectedFileId = tabs?.selectedFileTabId {
            currentIndex = entries.firstIndex(of: .file(selectedFileId))
        } else if let selectedBrowserId = tabs?.selectedBrowserTabId {
            currentIndex = entries.firstIndex(of: .browser(selectedBrowserId))
        } else if let currentId = selectedRemoteWindow?.stableId {
            currentIndex = entries.firstIndex(of: .window(currentId))
        } else {
            currentIndex = nil
        }
        guard let currentIndex else { return nil }
        return adjacentTab(to: entries[currentIndex], in: entries, direction: direction)
    }

    private func cycleRemoteWindowTab(remote: RemoteRoomSelection, direction: Int) {
        guard let next = resolvedAdjacentRemoteTab(remote: remote, direction: direction) else { return }
        selectRemoteTab(next, remote: remote)
    }

    private func selectRemoteTab(_ entry: TabDragPayload, remote: RemoteRoomSelection) {
        switch entry {
        case let .window(id):
            selectTerminalWindow(stableId: id)
        case let .browser(id):
            selectRemoteBrowserTab(id, hostId: remote.hostId, sessionName: remote.sessionName)
        case let .file(id):
            selectRemoteFileTab(id, hostID: remote.hostId, sessionName: remote.sessionName)
        case .fileExplorer,
             .git:
            break
        }
    }

    // MARK: - Session Navigation

    /// Selects a local session for the left pane, skipping any window the user
    /// has parked on the right side so the two panes don't end up showing the
    /// same terminal after a session round-trip. Shared by the sidebar row
    /// button and session navigation.
    private func selectLocalRoom(_ session: LocalRoom) {
        if detachedWorkspace == nil {
            coordinator.activeWorkspaceMode = .directorySession
        }
        if selectedRemoteRoom != nil || currentLocalRoomName != session.sessionName {
            noteQuickForkUserNavigation()
        }
        sidebarCycleSession = nil
        settings.recordRoomVisit(host: .local, sessionName: session.sessionName)
        coordinator.recordLocalRoomInteraction(session)
        sidebarClockNow = Date()
        tabStore.userDidSelectRoom()
        selectedRemoteRoom = nil
        selectedRemoteWindowId = nil
        repairLocalLeftSelection(sessionName: session.sessionName, followsActive: true)
        if selectedWindow?.sessionName == session.sessionName {
            requestAutomaticTabFit()
        }
    }

    /// Rebuilds the sidebar's visible session order in lockstep with `windowList`
    /// and `RemoteHostSidebarSection` so keyboard cycling only lands on visible
    /// rows (skipping collapsed or alert-replaced host sections).
    private func orderedVisibleSidebarItems() -> (items: [SidebarRoomCycling.Item], pinnedRooms: [SidebarRoomSelection]) {
        let localSorted = sortedLocalRooms
        let layout = crossHostRoomsLayout(localSessions: localSorted)
        let pinnedSelections = layout.pinnedRooms.map { sidebarSelection(for: $0.payload) }
        let activeSelections = layout.activeRooms.map { sidebarSelection(for: $0.payload) }
        let recentSelections = layout.recentRooms.map { sidebarSelection(for: $0.payload) }

        var remoteSlices: [SidebarRoomCycling.RemoteHostSlice] = []
        if settings.hasRemoteHosts, let roomStore = coordinator.remoteRoomStore {
            for host in settings.pairedHosts {
                let connection = coordinator.viewerConnectionManager?.connection(for: host.id)
                let isHiddenByAlert = connection?.versionMismatch != nil
                    || connection?.hostSubscriptionInactive == true
                    || connection?.relayClient.relayAccessRestriction != nil
                let sorted = RoomSortData.sortedRemoteRooms(
                    unassignedRemoteRooms(for: host.id),
                    mode: settings.sidebarSortMode,
                    sidebarFields: settings.sidebarFields,
                    sidebarTerminalFields: settings.sidebarTerminalFields,
                    homeDirectory: roomStore.homeDirectoryByHost[host.id],
                    preferredSessionNames: settings.remoteSessionOrder(for: host.id)
                )
                remoteSlices.append(.init(
                    hostID: host.id,
                    isExpanded: settings.isSidebarHostExpanded(host.id),
                    isHiddenByAlert: isHiddenByAlert,
                    rooms: sorted.map(\.sessionName)
                ))
            }
        }

        let workspaceRoomIDs = MacWorkspaceRoomRouteResolver.orderedRooms(coordinator.workspaceRoomStore.rooms).map(\.id)
        let items = SidebarRoomCycling.visibleOrder(
            groupingMode: settings.effectiveSidebarGroupingMode,
            workspaceRooms: workspaceRoomIDs,
            pinnedRooms: pinnedSelections,
            activeRooms: activeSelections,
            recentRooms: recentSelections,
            isRecentCollapsed: settings.isRecentRoomsSectionCollapsed,
            localRooms: localSorted.map(\.sessionName),
            isLocalExpanded: settings.isSidebarHostExpanded("local"),
            remoteHosts: remoteSlices
        )
        return (items: items, pinnedRooms: pinnedSelections)
    }

    private func sidebarSelection(for payload: MacSidebarRoomPayload) -> SidebarRoomSelection {
        switch payload {
        case let .workspaceRoom(room):
            .workspaceRoom(id: room.id)
        case let .local(session):
            .local(sessionName: session.sessionName)
        case let .remote(host, room):
            .remote(hostID: host.id, sessionName: room.sessionName)
        }
    }

    /// Selects the session `direction` steps away from the current one in the
    /// sidebar's visible order, wrapping around the ends. When nothing is
    /// selected yet (or the current room is inside a collapsed host), steps in
    /// from the leading edge (forward) or trailing edge (backward).
    private func selectAdjacentRoom(direction: Int) {
        guard detachedWorkspace == nil else { return }
        let snapshot = orderedVisibleSidebarItems()
        var cycle = sidebarCycleSession
        let orderContext = SidebarRoomCycling.OrderContext(
            localSessionOrder: settings.localSessionOrder,
            remoteSessionOrderByHost: settings.remoteSessionOrderByHost,
            pairedHostIDs: settings.pairedHosts.map(\.id),
            sortMode: settings.sidebarSortMode,
            pinnedRooms: snapshot.pinnedRooms
        )
        guard
            let next = SidebarRoomCycling.nextInCycle(
                session: &cycle,
                liveItems: snapshot.items,
                current: sidebarRoomSelection.wrappedValue,
                direction: direction,
                groupingMode: settings.effectiveSidebarGroupingMode,
                orderContext: orderContext
            ) else {
            sidebarCycleSession = nil
            return
        }

        switch next.selection {
        case let .workspaceRoom(roomID):
            coordinator.activeWorkspaceMode = .room(roomID)
            sidebarCycleSession = cycle
            scrollToWindowId = next.scrollID
        case let .local(sessionName):
            guard let session = tmuxService.room(named: sessionName) else {
                sidebarCycleSession = nil
                return
            }
            selectLocalRoom(session)
            sidebarCycleSession = cycle
            scrollToWindowId = next.scrollID
        case let .remote(hostID, sessionName):
            guard let host = settings.pairedHosts.first(where: { $0.id == hostID }) else {
                sidebarCycleSession = nil
                return
            }
            selectRemoteRoom(.init(
                hostId: host.id,
                hostName: host.displayName,
                sessionName: sessionName
            ))
            sidebarCycleSession = cycle
            selectedRemoteWindowId = nil
            selectedWindow = nil
            scrollToWindowId = next.scrollID
            requestAutomaticTabFit()
        }
    }

    /// Cmd-Option-F opens content search in a Host-backed directory tab.
    private func handleOpenContentSearch() {
        if let remote = selectedRemoteRoom {
            let tabs = tabStore.tabs(hostID: remote.hostId, session: remote.sessionName)
            if tabs.selectedFileTabId.flatMap({ tabs.directoryTabs[$0] }) != nil {
                tabs.focusContentSearch { nil }
            } else if let window = selectedRemoteWindow {
                openDirectoryTab(
                    sessionName: remote.sessionName,
                    windowID: window.id,
                    hostID: remote.hostId,
                    paneIDs: window.panes.map(\.paneId),
                    fallbackPaneID: window.activePane?.paneId, focusSearch: true
                )
            }
        } else if let session = currentLocalRoom() {
            let tabs = tabStore.tabs(hostID: nil, session: session.sessionName)
            if tabs.selectedFileTabId.flatMap({ tabs.directoryTabs[$0] }) != nil {
                tabs.focusContentSearch { nil }
            } else if let window = selectedWindow {
                openDirectoryTab(
                    sessionName: session.sessionName,
                    windowID: window.id,
                    hostID: nil,
                    paneIDs: window.panes.map(\.paneId),
                    fallbackPaneID: window.activePane?.paneId, focusSearch: true
                )
            }
        }
    }

    // MARK: - File Browser Tabs

    /// Picks the return target for a file tab opened from the markdown
    /// "Want to open …?" suggestion, based on what `windowId` is currently
    /// showing (issue #700). The suggestion's "Yes" button lives in the tab
    /// strip, so the user could be on the terminal, the Git tab, or the
    /// file-browser tree when they accept — recording the matching origin makes
    /// closing the opened tab land them back where they were instead of always
    /// dropping onto the file tree (the previous behaviour, since the accept
    /// path passed no origin).
    ///
    /// Only three prior views are expressible as a `FileTabOrigin`: the
    /// terminal, the Git tab, and the tree (`nil`, which keeps the tree
    /// visible underneath). A currently-selected file or browser tab has no
    /// origin case, so it falls back to the window's terminal.
    private func openSuggestionOrigin(for windowId: String, sessionName: String) -> FileTabOrigin? {
        // Git and file-browser modes are mutually exclusive, and selecting any
        // file/browser tab clears git mode, so an active Git tab is unambiguous.
        if roomFileTabsStates[sessionName]?.isGitSelected == true {
            return .gitTab(windowId: windowId)
        }
        // The tree is showing only in file-browser mode with nothing selected on
        // the left; a nil origin preserves the existing "return to tree" flow.
        let tabs = roomFileTabsStates[sessionName]
        let showingTree = fileBrowserActiveWindowIds.contains(windowId)
            && tabs?.selectedFileTabId == nil
            && tabs?.selectedBrowserTabId == nil
        return showingTree ? nil : .terminalWindow(windowId)
    }

    /// Opens a file in a new tab next to the file browser, or selects the existing
    /// tab if the file is already open. Newly opened tabs become the active view.
    /// Tabs are scoped to the tmux session so they remain visible when the user
    /// switches between windows in the same session.
    ///
    /// Also ensures `fileBrowserActiveWindowIds` contains `windowId` so the
    /// FileBrowserView for that window stays mounted while the file tab is
    /// selected — its `directoryChanges` task is what drives tab deletion
    /// state, so it must continue running underneath the visible file content.
    ///
    /// `origin` records where the open came from (a terminal click, or the Git
    /// tab); closing the tab routes the user back there instead of leaving them
    /// on the file browser tree. When an existing tab is re-opened, only a
    /// non-nil incoming origin overwrites the stored value — a tree/context-menu
    /// re-open carries no origin and must not silently clear the
    /// previously-recorded return target.
    @discardableResult
    private func openFileInNewTab(
        path: String,
        directoryPath: String,
        sessionName: String,
        windowId: String,
        origin: FileTabOrigin? = nil,
        sourcePaneID: String? = nil,
        sourcePaneUUID: UUID? = nil,
        sourceRoomID: UUID? = nil
    ) -> UUID {
        fileBrowserActiveWindowIds.insert(windowId)
        if fileBrowserStates[sessionName] == nil {
            fileBrowserStates[sessionName] = FileBrowserState()
        }
        let tabs = tabStore.tabs(hostID: nil, session: sessionName)
        tabs.isGitSelected = false
        // Keep return-on-close navigation (`origin`) strictly separate from Agent/Room ownership.
        // Only explicit terminal/Room callers pass `sourcePaneID` / `sourcePaneUUID` / `sourceRoomID`.
        let resolvedPaneID = sourcePaneID
        let resolvedPaneUUID = sourcePaneUUID ?? resolvedPaneID.flatMap { paneID in
            windowManager.paneStates[paneID]?.workspaceIdentity?.paneID
                ?? tmuxService.windows.first(where: { $0.sessionName == sessionName })?.panes.first(where: { $0.paneId == paneID })?.workspaceIdentity?.paneID
        }
        let existingIndex = tabs.openFileTabs.firstIndex { existing in
            guard existing.path == path else { return false }
            return existing.sourceRoomID == sourceRoomID && existing.sourcePaneUUID == resolvedPaneUUID
        }
        let onRight = existingIndex.map { tabs.rightSide.contains(.file(tabs.openFileTabs[$0].id)) }
            ?? settings.alwaysOpenFilesInSplit
        tabStore.userDidSelectTab(hostID: nil, session: sessionName, onRight: onRight)

        let id: UUID
        let selectionChanged: Bool
        if let existingIndex {
            if let origin {
                tabs.openFileTabs[existingIndex].origin = origin
            }
            id = tabs.openFileTabs[existingIndex].id
            selectionChanged = onRight ? tabs.selectedRight != .file(id) : tabs.selectedFileTabId != id
        } else {
            let newTab = OpenFileTab(
                path: path,
                directoryPath: directoryPath,
                origin: origin,
                sourcePaneID: resolvedPaneID,
                sourcePaneUUID: resolvedPaneUUID,
                sourceRoomID: sourceRoomID
            )
            tabs.openFileTabs.append(newTab)
            id = newTab.id
            selectionChanged = true
            if onRight {
                tabs.rightSide.insert(.file(id))
            }
        }
        if onRight {
            tabs.selectedRight = .file(id)
        } else {
            tabs.selectedFileTabId = id
        }
        rememberFolderForOpenFile(.file(id), sessionName: sessionName, tabs: tabs, layoutChanged: selectionChanged)
        if let folder = resolveFolder(forSession: sessionName) {
            let reopenedKey = LayoutSnapshotMapper.FileAttributionKey(
                path: path,
                sourceRoomID: sourceRoomID,
                sourcePaneUUID: resolvedPaneUUID
            )
            mainTabStore.closedEditorPaths[sessionName]?[folder]?.remove(reopenedKey)
        }
        return id
    }

    /// Bind resolution to the clicked pane, not whichever pane becomes focused later.
    private func openTerminalFile(
        _ request: TerminalFileLinkRequest, detachedRequestID: UUID? = nil,
        requiredContext: RepositoryFileContext? = nil, requiredWorkspacePane: WorkspacePaneIdentity? = nil,
        roomLink: WorkspaceRoomPendingFileLink? = nil
    ) async {
        let source: FileBrowserSource
        let sessionName: String
        let windowID: String
        let stableWindowID: String
        let fileContext: RepositoryFileContext?
        let inputBinding: ViewerWorkspaceInputBinding?
        let expectedWorkspacePane: WorkspacePaneIdentity?
        if let roomLink {
            guard request.hostID == roomLink.pairID else { return }
            if let hostID = roomLink.pairID {
                guard
                    let roomStore = coordinator.remoteRoomStore,
                    roomStore.workspaceCatalogsByHost[hostID]?.scope.hostID == roomLink.hostID else { return }
                // Use the unfiltered remote window catalog matching MacWorkspaceRoomWorkbenchView;
                // `remoteRoomWindows` excludes panes claimed by unified Rooms.
                let windows = roomStore.windows(for: hostID).filter { $0.sessionName == roomLink.sessionName }
                guard
                    let window = windows.first(where: {
                        $0.panes.contains {
                            $0.paneId == request.paneID && $0.workspaceIdentity?.paneID == roomLink.agentPaneUUID
                        }
                    }),
                    let pane = window.panes.first(where: {
                        $0.paneId == request.paneID && $0.workspaceIdentity?.paneID == roomLink.agentPaneUUID
                    }) else { return }
                sessionName = roomLink.sessionName
                windowID = window.id
                stableWindowID = window.stableId
                fileContext = RepositoryFileContext(pane: pane)
                inputBinding = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.workspaceInputState.binding(paneID: request.paneID) ?? .unavailable
                expectedWorkspacePane = nil
                source = .remote(
                    hostID: hostID,
                    paneID: request.paneID,
                    connection: coordinator.viewerConnectionManager?.connection(for: hostID)
                )
            } else {
                guard
                    let window = tmuxService.windows.first(where: {
                        $0.sessionName == roomLink.sessionName && $0.panes.contains { $0.paneId == request.paneID }
                    }),
                    let pane = windowManager.paneStates[request.paneID],
                    pane.workspaceIdentity?.paneID == roomLink.agentPaneUUID else { return }
                sessionName = roomLink.sessionName
                windowID = window.id
                stableWindowID = window.stableId
                fileContext = RepositoryFileContext(pane: pane)
                inputBinding = nil
                expectedWorkspacePane = pane.workspaceIdentity
                source = .local(paneID: request.paneID, tmux: tmuxService, windows: windowManager, expectedWorkspacePane: requiredWorkspacePane)
            }
        } else if let hostID = request.hostID {
            guard
                let remote = selectedRemoteRoom, remote.hostId == hostID,
                let window = selectedRemoteRoomWindows.first(where: { $0.panes.contains { $0.paneId == request.paneID } }),
                ownsTerminal(hostID: hostID, windowID: window.stableId),
                let pane = window.panes.first(where: { $0.paneId == request.paneID }) else { return }
            sessionName = remote.sessionName
            windowID = window.id
            stableWindowID = window.stableId
            fileContext = RepositoryFileContext(pane: pane)
            inputBinding = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.workspaceInputState.binding(paneID: request.paneID) ?? .unavailable
            expectedWorkspacePane = nil
            source = .remote(
                hostID: hostID,
                paneID: request.paneID,
                connection: coordinator.viewerConnectionManager?.connection(for: hostID)
            )
        } else {
            guard
                selectedRemoteRoom == nil,
                let window = tmuxService.windows.first(where: { $0.panes.contains { $0.paneId == request.paneID } }),
                window.sessionName == currentLocalRoom()?.sessionName,
                ownsTerminal(hostID: nil, windowID: window.stableId),
                let pane = windowManager.paneStates[request.paneID] else { return }
            sessionName = window.sessionName
            windowID = window.id
            stableWindowID = window.stableId
            fileContext = RepositoryFileContext(pane: pane)
            inputBinding = nil
            expectedWorkspacePane = pane.workspaceIdentity
            source = .local(paneID: request.paneID, tmux: tmuxService, windows: windowManager, expectedWorkspacePane: requiredWorkspacePane)
        }
        let target = ManualBrowserTarget(hostID: request.hostID, sessionName: sessionName)
        let existingFiles = Set(manualBrowserTabs(for: target)?.openFileTabs.map(\.id) ?? [])
        let initialSelection = browserOpenSelection(for: target)
        do {
            guard
                requiredContext.map({ $0 == fileContext }) ?? true,
                requiredWorkspacePane.map({ $0.isSamePane(as: expectedWorkspacePane) }) ?? true else {
                throw FileBrowserError.message("The reply’s source workspace changed. Open the file link again.")
            }
            let destination = try await TerminalFileDestination.resolve(path: request.path, context: fileContext, source: source)
            let shouldPreview = request.prefersPreview && TerminalArtifactPreview.supports(path: destination.file)
            let descriptor = shouldPreview ? nil : try await requestHostFileTab(
                hostID: request.hostID,
                sessionName: sessionName,
                paneID: request.paneID,
                new: request.opensNewTab,
                inputBinding: inputBinding,
                expectedWorkspacePane: expectedWorkspacePane,
                expectedSessionID: roomLink?.sessionID,
                sourceRoomID: roomLink?.roomID
            )
            try Task.checkCancellation()
            guard fileLinkIsCurrent(request, detachedRequestID: detachedRequestID, roomLinkID: roomLink?.id) else { return }
            if let roomLink {
                if let hostID = roomLink.pairID {
                    guard
                        let roomStore = coordinator.remoteRoomStore,
                        roomStore.workspaceCatalogsByHost[hostID]?.scope.hostID == roomLink.hostID,
                        roomStore.windows(for: hostID).contains(where: {
                            $0.sessionName == sessionName && $0.id == windowID && $0.panes.contains {
                                $0.paneId == request.paneID
                                    && $0.workspaceIdentity?.paneID == roomLink.agentPaneUUID
                                    && RepositoryFileContext(pane: $0) == fileContext
                            }
                        }) else { return }
                } else {
                    guard
                        tmuxService.windows.contains(where: { $0.id == windowID && $0.panes.contains { $0.paneId == request.paneID } }),
                        let pane = windowManager.paneStates[request.paneID],
                        pane.workspaceIdentity?.paneID == roomLink.agentPaneUUID,
                        RepositoryFileContext(pane: pane) == fileContext else { return }
                }
                if shouldPreview, let path = destination.file, let fileContext {
                    guard workspaceRoomSelectionSnapshot(for: roomLink.roomID) == roomLink.initialSelection else { return }
                    if let hostID = roomLink.pairID, let inputBinding {
                        let manager = coordinator.viewerConnectionManager
                        presentArtifactPreview(.init(
                            link: request, context: fileContext, path: path,
                            inputBinding: inputBinding, initialConnectionID: source.connectionID
                        ) {
                            manager?.connection(for: hostID)
                        }, roomLink: roomLink)
                    } else {
                        presentArtifactPreview(.init(link: request, context: fileContext, source: source, path: path), roomLink: roomLink)
                    }
                } else if let descriptor {
                    let tab = try claimHostFileTab(descriptor, hostID: roomLink.pairID)
                    guard workspaceRoomSelectionSnapshot(for: roomLink.roomID) == roomLink.initialSelection else { return }
                    tab.openTerminalFile(destination, paneID: request.paneID)
                    let fallbackSessionID: UUID? = if let pairID = roomLink.pairID {
                        coordinator.remoteRoomStore?.resourceRoomsByHost[pairID]?.first(where: { $0.name == sessionName })?.id
                    } else {
                        coordinator.resourceRooms.sessions.first(where: { $0.name == sessionName })?.id
                    }
                    if let resolvedSessionID = descriptor.resourceSessionID ?? roomLink.sessionID ?? fallbackSessionID {
                        roomWorkbenchRegistry.state(for: roomLink.roomID).selectTab(
                            .resource(.init(hostID: roomLink.hostID, sessionID: resolvedSessionID, kind: .files, tabID: tab.id))
                        )
                    }
                }
                return
            }
            if let hostID = request.hostID {
                guard
                    selectedRemoteRoom?.hostId == hostID, selectedRemoteRoom?.sessionName == sessionName,
                    ownsTerminal(hostID: hostID, windowID: stableWindowID),
                    selectedRemoteRoomWindows.contains(where: { $0.id == windowID && $0.panes.contains { $0.paneId == request.paneID && RepositoryFileContext(pane: $0) == fileContext } }) else { return }
            } else {
                guard
                    selectedRemoteRoom == nil, currentLocalRoom()?.sessionName == sessionName,
                    ownsTerminal(hostID: nil, windowID: stableWindowID),
                    tmuxService.windows.contains(where: { $0.id == windowID && $0.panes.contains { $0.paneId == request.paneID } }),
                    let pane = windowManager.paneStates[request.paneID], RepositoryFileContext(pane: pane) == fileContext else { return }
            }
            guard initialSelection == browserOpenSelection(for: target) else { return }
            if shouldPreview, let path = destination.file, let fileContext {
                if let hostID = request.hostID, let inputBinding {
                    let manager = coordinator.viewerConnectionManager
                    presentArtifactPreview(.init(
                        link: request, context: fileContext, path: path,
                        inputBinding: inputBinding, initialConnectionID: source.connectionID
                    ) {
                        manager?.connection(for: hostID)
                    })
                } else {
                    presentArtifactPreview(.init(link: request, context: fileContext, source: source, path: path))
                }
            } else if let descriptor {
                let tab = try presentHostFileTab(descriptor, hostID: request.hostID, windowID: windowID, placeAtFront: !existingFiles.contains(descriptor.id))
                tab.openTerminalFile(destination, paneID: request.paneID)
            }
        } catch is CancellationError { }
        catch {
            if fileLinkIsCurrent(request, detachedRequestID: detachedRequestID, roomLinkID: roomLink?.id) {
                attachError = "Cannot open Host path: \(error.localizedDescription)"
            }
        }
    }

    private func presentArtifactPreview(
        _ preview: TerminalArtifactPreview,
        roomLink: WorkspaceRoomPendingFileLink? = nil
    ) {
        artifactPreviewWindow?.close()
        artifactPreviewWindow = nil
        let controller = TerminalArtifactPreviewWindowController(
            preview: preview,
            colorScheme: settings.theme.workspaceColorScheme,
            onOpenFiles: { request in
                artifactPreviewWindow?.close()
                artifactPreviewWindow = nil
                if let roomLink {
                    pendingRoomFileLink = WorkspaceRoomPendingFileLink(
                        request: request,
                        roomID: roomLink.roomID,
                        hostID: roomLink.hostID,
                        agentPaneUUID: roomLink.agentPaneUUID,
                        pairID: roomLink.pairID,
                        sessionName: roomLink.sessionName,
                        sessionID: roomLink.sessionID,
                        initialSelection: workspaceRoomSelectionSnapshot(for: roomLink.roomID)
                    )
                } else {
                    pendingFileLink = request
                }
            }
        )
        controller.onWindowClosed = { [weak controller] in
            guard let controller, artifactPreviewWindow === controller else { return }
            artifactPreviewWindow = nil
        }
        artifactPreviewWindow = controller
        controller.show()
    }

    /// Captures a pane in the source window as the initial directory and return target.
    private func openDirectoryTab(sessionName: String, windowID: String, hostID: String?, paneIDs: [String], fallbackPaneID: String?, path: String? = nil, selectedFile: String? = nil, focusSearch: Bool = false, new: Bool = false) {
        if supportsIndependentResources(hostID: hostID) {
            let directory = path ?? (hostID == nil ? windowManager.paneStates[fallbackPaneID ?? ""]?.currentPath : nil)
            openIndependentResource(.files, hostID: hostID, sessionName: sessionName, location: directory, selectedFile: selectedFile, focusSearch: focusSearch)
            return
        }
        tabStore.userDidSelectTab(hostID: hostID, session: sessionName)
        let localWindows = tmuxService.windows.filter { $0.sessionName == sessionName }
        let remoteWindows = hostID.map { remoteRoomWindows(hostId: $0, sessionName: sessionName) } ?? []
        let focused = terminalQuickActions.active.flatMap { $0.hostID == hostID ? $0.paneID : nil }
        let candidates = paneIDs.isEmpty
            ? (hostID == nil ? localWindows.first { $0.id == windowID }?.panes.map(\.paneId) : remoteWindows.first { $0.id == windowID }?.panes.map(\.paneId)) ?? []
            : paneIDs
        guard let paneID = FileBrowserTab.sourcePaneID(in: candidates, focusedPaneID: focused, activePaneID: fallbackPaneID) else {
            attachError = "This window no longer has a source pane."
            return
        }
        let target = ManualBrowserTarget(hostID: hostID, sessionName: sessionName)
        let selection = browserOpenSelection(for: target)
        let inputBinding = hostID.map { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.workspaceInputState.binding(paneID: paneID) ?? .unavailable }
        let expectedWorkspacePane = hostID == nil ? windowManager.paneStates[paneID]?.workspaceIdentity : nil
        filesOpenTask?.cancel()
        filesOpenTask = Task {
            do {
                let descriptor = try await requestHostFileTab(hostID: hostID, sessionName: sessionName, paneID: paneID, new: new, inputBinding: inputBinding, expectedWorkspacePane: expectedWorkspacePane)
                try Task.checkCancellation()
                guard browserOpenSelection(for: target) == selection else { return }
                let tab = try presentHostFileTab(descriptor, hostID: hostID, windowID: windowID)
                if let path {
                    tab.navigate(path)
                    tab.selectedFile = selectedFile
                }
                if focusSearch {
                    tab.searchMode = .content
                    tab.searchFocusRequest += 1
                }
            } catch is CancellationError { }
            catch {
                if !Task.isCancelled {
                    attachError = error.localizedDescription
                }
            }
        }
    }

    private func requestHostFileTab(
        hostID: String?,
        sessionName: String,
        paneID: String,
        new: Bool = false,
        inputBinding: ViewerWorkspaceInputBinding?,
        expectedWorkspacePane: WorkspacePaneIdentity?,
        expectedSessionID: UUID? = nil,
        sourceRoomID: UUID? = nil
    ) async throws -> HostFileTab {
        if supportsIndependentResources(hostID: hostID) {
            let tabs = manualBrowserTabs(for: .init(hostID: hostID, sessionName: sessionName))
            if !new, let reusable = tabs?.directoryTabs.values.filter({
                $0.hostTab?.resourceSessionID != nil
                    && (expectedSessionID == nil || $0.hostTab?.resourceSessionID == expectedSessionID)
                    && $0.hostTab?.sourceRoomID == sourceRoomID
            }).max(by: { $0.lastSelectedAt < $1.lastSelectedAt })?.hostTab {
                return reusable
            }
            let result = try await requestIndependentResource(
                .files,
                hostID: hostID,
                sessionName: sessionName,
                expectedSessionID: expectedSessionID,
                sourceRoomID: sourceRoomID
            )
            guard let file = result.file else { throw FileBrowserError.message("No Files tab was returned.") }
            _ = try claimHostFileTab(file, hostID: hostID)
            return file
        }
        if let hostID {
            return try await HostFileTabClient.open(connection: coordinator.viewerConnectionManager?.connection(for: hostID), sessionName: sessionName, paneID: paneID, new: new, inputBinding: inputBinding)
        }
        let tab = try await coordinator.hostFileTabs.open(sessionName: sessionName, paneID: paneID, new: new, expectedWorkspacePane: expectedWorkspacePane)
        if let expectedWorkspacePane, !expectedWorkspacePane.isSamePane(as: windowManager.paneStates[paneID]?.workspaceIdentity) {
            throw CancellationError()
        }
        return tab
    }

    private func presentHostFileTab(_ descriptor: HostFileTab, hostID: String?, windowID: String?, placeAtFront: Bool = false) throws -> FileBrowserTab {
        let tab = try claimHostFileTab(descriptor, hostID: hostID)
        let tabs = tabStore.tabs(hostID: hostID, session: descriptor.sessionName)
        if placeAtFront, descriptor.sourcePaneID == nil {
            let windows = hostID.map { remoteRoomWindows(hostId: $0, sessionName: descriptor.sessionName).map(\.stableId) }
                ?? self.windows(forSession: descriptor.sessionName).map(\.stableId)
            tabs.placeNewHumanFilesTab(
                tab.id, windows: windows.filter { ownsTerminal(hostID: hostID, windowID: $0) }, panes: navigationSourcePanes,
                shared: sharedTabLayout(hostID: hostID, session: descriptor.sessionName), includeGit: hostID == nil
            )
        }
        let onRight = tabs.rightSide.contains(.file(tab.id))
        if hostID == nil {
            tabStore.userDidSelectTab(hostID: nil, session: descriptor.sessionName, onRight: onRight)
        }
        tab.lastSelectedAt = Date()
        if let windowID, descriptor.resourceSessionID == nil, let index = tabs.openFileTabs.firstIndex(where: { $0.id == tab.id }) {
            tabs.openFileTabs[index].origin = .terminalWindow(windowID)
        }
        if onRight {
            tabs.selectedRight = .file(tab.id)
        } else {
            if hostID == nil {
                let presentationWindowID = selectedWindow.flatMap { $0.sessionName == descriptor.sessionName ? $0.id : nil } ?? windowID
                tabs.selectLeftFileTab(tab.id, windowID: presentationWindowID, legacyExplorerWindows: &fileBrowserActiveWindowIds)
            } else {
                tabs.selectedFileTabId = tab.id
                tabs.selectedBrowserTabId = nil
            }
        }
        return tab
    }

    private func claimHostFileTab(_ descriptor: HostFileTab, hostID: String?) throws -> FileBrowserTab {
        guard coordinator.detachedWindows.store(for: detachedWorkspace?.id) === tabStore else { throw CancellationError() }
        let catalog: [HostFileTab]
        if let hostID {
            catalog = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.fileTabs ?? []
        } else {
            catalog = coordinator.hostFileTabs.tabs
        }
        syncHostFiles(hostID: hostID, descriptors: catalog.filter { $0.id != descriptor.id } + [descriptor])
        coordinator.detachedWindows.claimFile(descriptor.id, hostID: hostID, session: descriptor.sessionName, workspaceID: detachedWorkspace?.id)
        let tabs = tabStore.tabs(hostID: hostID, session: descriptor.sessionName)
        guard let tab = tabs.directoryTabs[descriptor.id] else { throw FileBrowserError.message("The Host Files tab is no longer available.") }
        return tab
    }

    private func selectRemoteFileTab(_ id: UUID, hostID: String, sessionName: String) {
        guard let tabs = remoteRoomTabsStates[remoteTabsKey(hostId: hostID, sessionName: sessionName)] else { return }
        noteQuickForkUserNavigation()
        tabStore.userDidSelectTab(hostID: hostID, session: sessionName)
        if tabs.rightSide.contains(.file(id)) {
            tabs.selectedRight = .file(id)
        } else {
            tabs.selectedFileTabId = id
            tabs.selectedBrowserTabId = nil
        }
    }

    private var remoteFileCatalogs: [String: [HostFileTab]] {
        guard let manager = coordinator.viewerConnectionManager else { return [:] }
        return Dictionary(uniqueKeysWithValues: manager.managedHostIDs.compactMap { hostID in
            guard let client = manager.connection(for: hostID)?.relayClient, client.isHostConnected else { return nil }
            return (hostID, client.fileTabs)
        })
    }

    private func syncHostFiles(hostID: String?, descriptors: [HostFileTab]) {
        let windows: [String: [String]]
        if let hostID {
            windows = Dictionary(grouping: coordinator.remoteRoomStore?.windows(for: hostID) ?? [], by: \.sessionName)
                .mapValues { $0.map(\.stableId) }
        } else {
            windows = Dictionary(grouping: tmuxService.windows, by: \.sessionName).mapValues { $0.map(\.stableId) }
        }
        coordinator.detachedWindows.syncFileTabs(hostID: hostID, descriptors: descriptors, sessionWindows: windows) { session in
            hostID.flatMap { coordinator.remoteRoomStore?.sharedTerminalLayout(for: $0, sessionName: session) }
        }
    }

    private func closeRemoteFileTab(_ id: UUID, hostID: String, sessionName: String) {
        guard let tabs = remoteRoomTabsStates[remoteTabsKey(hostId: hostID, sessionName: sessionName)] else { return }
        if tabs.directoryTabs[id]?.hostTab != nil {
            guard
                tabs.beginClosingHostFileTab(id, onClose: { result in
                    finishRemoteFileTabClose(result, hostID: hostID, sessionName: sessionName)
                }) else { return }
            Task {
                defer { tabs.cancelClosingHostFileTab(id) }
                do {
                    try await HostFileTabClient.close(connection: coordinator.viewerConnectionManager?.connection(for: hostID), id: id)
                    if let values = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient.fileTabs {
                        syncHostFiles(hostID: hostID, descriptors: values)
                    }
                } catch { attachError = "Cannot close Host Files: \(error.localizedDescription)" }
            }
            return
        }
        if let result = tabs.removeFileTab(id) {
            finishRemoteFileTabClose(result, hostID: hostID, sessionName: sessionName)
        }
    }

    private func finishRemoteFileTabClose(_ result: RoomFileTabsState.FileTabCloseResult, hostID: String, sessionName: String) {
        reconcileRemoteRightPaneSelection(
            hostId: hostID,
            sessionName: sessionName,
            sessionWindows: remoteRoomWindows(hostId: hostID, sessionName: sessionName),
            userInitiated: true, recordRightSelection: result.wasSelectedRight
        )
        guard
            result.wasSelectedLeft, selectedRemoteRoom?.hostId == hostID,
            selectedRemoteRoom?.sessionName == sessionName,
            let tabs = remoteRoomTabsStates[remoteTabsKey(hostId: hostID, sessionName: sessionName)] else { return }
        if
            case let .terminalWindow(windowID) = result.origin,
            let window = remoteRoomWindows(hostId: hostID, sessionName: sessionName).first(where: { $0.id == windowID }),
            ownsTerminal(hostID: hostID, windowID: window.stableId),
            !tabs.rightSide.contains(.window(window.stableId)) {
            selectedRemoteWindowId = windowID
        }
        if tabs.selectedFileTabId == nil, tabs.selectedBrowserTabId == nil, !tabs.isGitSelected {
            requestAutomaticTabFit()
        }
    }

    private func selectFileTab(_ tabId: UUID, sessionName: String, windowId: String?) {
        if roomFileTabsStates[sessionName] == nil {
            roomFileTabsStates[sessionName] = RoomFileTabsState()
        }
        guard let tabs = roomFileTabsStates[sessionName] else { return }
        let payload = TabDragPayload.file(tabId)
        let onRight = tabs.rightSide.contains(payload)
        let selectionChanged = onRight ? tabs.selectedRight != payload : tabs.selectedFileTabId != tabId
        noteQuickForkUserNavigation()
        tabStore.userDidSelectTab(hostID: nil, session: sessionName, onRight: onRight)
        if tabs.directoryTabs[tabId] == nil, fileBrowserStates[sessionName] == nil {
            fileBrowserStates[sessionName] = FileBrowserState()
        }
        if onRight {
            tabs.selectedRight = payload
        } else {
            tabs.selectLeftFileTab(tabId, windowID: windowId, legacyExplorerWindows: &fileBrowserActiveWindowIds)
        }
        if
            selectionChanged, tabs.directoryTabs[tabId]?.hostTab == nil,
            let folder = resolveFolder(forSession: sessionName), tabs.tabFolders[payload]?.contains(folder) != false {
            markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
        }
    }

    /// Toggles which side of the split a tab strip entry lives on (issue #498).
    /// The receiving side becomes the entry's selected slot; the originating
    /// side has its selection reset if it pointed at the moved entry. After
    /// every move `reconcileRightPaneSelection` re-picks a right-pane selection
    /// so the pane doesn't show the empty placeholder while content still lives
    /// over there.
    ///
    /// `windowId` is the *current left-pane window* — used to flip
    /// `fileBrowserActiveWindowIds` and `selectedWindow` for moves that land
    /// content back on the left. Terminal-only sessions don't materialise a
    /// `RoomFileTabsState` until the first tab opens, so the state is
    /// created on demand for the very first split-toggle click.
    private func toggleSplit(_ payload: TabDragPayload, sessionName: String, windowId: String?) {
        if roomFileTabsStates[sessionName] == nil {
            roomFileTabsStates[sessionName] = RoomFileTabsState()
        }
        guard let tabs = roomFileTabsStates[sessionName] else { return }
        // Reject payloads whose underlying data has gone away between the
        // last reconcile and the click (extremely rare; we'd otherwise
        // insert a dangling id into `rightSide`).
        switch payload {
        case let .window(id) where !ownsTerminal(hostID: nil, windowID: id): return
        case let .file(id) where !tabs.openFileTabs.contains(where: { $0.id == id }): return
        case let .browser(id) where !tabs.openBrowserTabs.contains(where: { $0.id == id }): return
        default: break
        }

        noteQuickForkUserNavigation()
        tabStore.userDidSelectTab(hostID: nil, session: sessionName, onRight: !tabs.rightSide.contains(payload))
        if case let .window(id) = payload {
            placeLocalTerminal(id, onRight: !tabs.rightSide.contains(payload), sessionName: sessionName, tabs: tabs)
            return
        }

        // Build the Git store before either branch flips state, so whichever
        // pane ends up showing git renders GitBrowserView immediately rather
        // than flashing a ProgressView for one frame.
        if case .git = payload, gitWorkbenchStores[sessionName] == nil {
            let window = tmuxService.windows.first { $0.id == windowId && $0.sessionName == sessionName }
            ensureGitStore(sessionName: sessionName, directoryPath: localDirectoryPath(sessionName: sessionName, window: window))
        }

        let wasSelectedRight = tabs.selectedRight == payload
        if tabs.rightSide.contains(payload) {
            // Moving back to the left side — receiving side becomes this entry.
            tabs.rightSide.remove(payload)
            if tabs.selectedRight == payload {
                tabs.selectedRight = nil
            }
            switch payload {
            case .window: break
            case .fileExplorer:
                if let windowId {
                    fileBrowserActiveWindowIds.insert(windowId)
                }
                tabs.isGitSelected = false
            case .git:
                if let windowId {
                    fileBrowserActiveWindowIds.remove(windowId)
                }
                tabs.selectLeftGit()
            case let .file(id):
                tabs.selectLeftFileTab(id, windowID: windowId, legacyExplorerWindows: &fileBrowserActiveWindowIds)
            case let .browser(id):
                tabs.selectedBrowserTabId = id
                tabs.selectedFileTabId = nil
                if let windowId {
                    fileBrowserActiveWindowIds.remove(windowId)
                }
            }
        } else {
            // Moving to the right side — becomes the right pane's selection.
            tabs.rightSide.insert(payload)
            tabs.selectedRight = payload
            switch payload {
            case .window: break
            case .fileExplorer:
                if let windowId {
                    fileBrowserActiveWindowIds.remove(windowId)
                }
            case .git:
                tabs.isGitSelected = false
            case let .file(id):
                if tabs.selectedFileTabId == id {
                    tabs.selectedFileTabId = nil
                }
            case let .browser(id):
                if tabs.selectedBrowserTabId == id {
                    tabs.selectedBrowserTabId = nil
                }
            }
        }
        reconcileRightPaneSelection(
            sessionName: sessionName, syncCollapse: true,
            recordRightSelection: wasSelectedRight && !tabs.rightSide.contains(payload)
        )
        if case .file = payload {
            rememberFolderForOpenFile(payload, sessionName: sessionName, tabs: tabs, layoutChanged: true)
        } else if case let .browser(id) = payload {
            rememberBrowserPlacement(id, sessionName: sessionName, tabs: tabs)
        }
    }

    /// Keeps the right pane's selection coherent with the tabs still on that
    /// side. Clears a dangling selection, then auto-picks an entry on the
    /// right when nothing is selected but at least one tab remains there.
    /// The auto-pick prefers terminals in visible tab order, avoiding the "No Tab
    /// Selected" placeholder whenever real right-side content exists.
    private func reconcileRightPaneSelection(sessionName: String, syncCollapse: Bool = false, recordRightSelection: Bool = false) {
        defer {
            if currentLocalRoom()?.sessionName == sessionName {
                repairLocalLeftSelection(sessionName: sessionName)
            }
        }
        guard let tabs = roomFileTabsStates[sessionName] else { return }
        let allWindows = windows(forSession: sessionName)
        let sessionWindows = allWindows.filter { ownsTerminal(hostID: nil, windowID: $0.stableId) }
        let ownedIDs = Set(sessionWindows.map(\.stableId))
        let privateRightID = tabs.locallySplitTerminalID
        tabs.rightSide = tabs.rightSide.filter {
            if case let .window(id) = $0 {
                ownedIDs.contains(id)
            } else {
                true
            }
        }
        let collapsed = tabs.reconcileRightPaneSelection(sessionWindowIDs: sessionWindows.map(\.stableId), includeLocalTabs: true)
        guard
            detachedWorkspace == nil, isLocalSplitLayoutReady(sessionName), !hasPendingLocalTerminalEdits(tabs),
            let layout = windowManager.sharedTerminalLayouts[sessionName]
        else { return }
        var right = layout.rightWindowIds
        var selected = layout.selectedRightWindowId
        if
            syncCollapse, collapsed, sessionWindows.count == allWindows.count,
            !windowManager.layoutWindows(forSession: sessionName).contains(where: {
                !right.contains($0.stableId) && $0.stableId != privateRightID
            }) {
            right = []
            selected = nil
        } else if recordRightSelection, let id = tabs.selectedRight?.windowId, right.contains(id) {
            selected = id
        } else {
            return
        }
        let request = SetSharedTerminalLayout(
            sessionName: sessionName, leftWindowId: layout.leftWindowId, rightWindowIds: right,
            selectedRightWindowId: selected, splitRatio: layout.splitRatio
        )
        if updateLocalTerminalLayout(request) {
            Task { await coordinator.connectedViewerManager?.pushSessionStateToAll() }
        }
    }

    /// Routes a URL clicked in the terminal. Three flows are possible:
    ///
    /// - `file://` URL with `openClickedFileInNewTab` enabled: opens the file
    ///   in a new file tab. Returns `true`.
    /// - http/https/ftp URL: the destination depends on the effective behavior
    ///   for the URL — a one-click modifier override, then a per-domain rule,
    ///   then the global `settings.browserLinkBehavior`.
    ///   `.alwaysInApp` opens the source pane's Host browser and returns `true`.
    ///   `.alwaysInDefaultBrowser` returns `false` so the click falls through
    ///   to `NSWorkspace.shared.open`. `.ask` shows a confirmation dialog
    ///   (with "remember my choice" toggles) and returns `true` so the system
    ///   handler doesn't race with the user.
    /// - Anything else: `false`, system handler takes over.
    private func handleTerminalURLClick(
        _ url: URL,
        directoryPath: String,
        session: LocalRoom?,
        window: LocalTmuxWindow,
        paneID: String,
        behaviorOverride: BrowserLinkBehavior?,
        sourceRoomID: UUID? = nil,
        sourceHostID: UUID? = nil,
        sourceSessionID: UUID? = nil
    ) -> Bool {
        if url.isFileURL {
            guard settings.openClickedFileInNewTab, let session else {
                return false
            }
            let paneUUID = windowManager.paneStates[paneID]?.workspaceIdentity?.paneID
                ?? window.panes.first(where: { $0.paneId == paneID })?.workspaceIdentity?.paneID
            let openedID = openFileInNewTab(
                path: url.path,
                directoryPath: directoryPath,
                sessionName: session.sessionName,
                windowId: window.id,
                origin: .terminalWindow(window.id),
                sourcePaneID: paneID,
                sourcePaneUUID: paneUUID,
                sourceRoomID: sourceRoomID
            )
            if
                let sourceRoomID,
                let hostID = sourceHostID ?? coordinator.workspaceRecovery?.hostID,
                let sessionID = sourceSessionID ?? coordinator.resourceRooms.sessions.first(where: { $0.name == session.sessionName })?.id {
                roomWorkbenchRegistry.state(for: sourceRoomID).selectTab(
                    .resource(.init(hostID: hostID, sessionID: sessionID, kind: .files, tabID: openedID))
                )
            }
            return true
        }

        guard let session, BrowserURLDispatcher.canHandle(url) else {
            return false
        }

        let effective = settings.effectiveBrowserBehavior(for: url, override: behaviorOverride)

        switch effective {
        case .alwaysInApp:
            let onOpened: ((UUID, UUID?) -> Void)? = sourceRoomID.map { roomID in
                { openedID, returnedSessionID in
                    guard
                        let hostID = sourceHostID ?? coordinator.workspaceRecovery?.hostID,
                        let sessionID = returnedSessionID ?? sourceSessionID ?? coordinator.resourceRooms.sessions.first(where: { $0.name == session.sessionName })?.id else { return }
                    roomWorkbenchRegistry.state(for: roomID).selectTab(
                        .resource(.init(hostID: hostID, sessionID: sessionID, kind: .browser, tabID: openedID))
                    )
                }
            }
            openPaneBrowser(
                hostID: nil,
                sessionName: session.sessionName,
                paneID: paneID,
                url: url,
                expectedSessionID: sourceSessionID,
                sourceRoomID: sourceRoomID,
                onOpened: onOpened
            )
            return true
        case .alwaysInDefaultBrowser:
            return false
        case .ask:
            pendingBrowserURLPrompt = PendingBrowserURLPrompt(
                url: url,
                sessionName: session.sessionName,
                windowId: window.id,
                hostId: nil,
                paneID: paneID,
                sourceRoomID: sourceRoomID,
                sourceHostID: sourceHostID,
                sourceSessionID: sourceSessionID
            )
            return true
        }
    }

    /// Mirror of `handleTerminalURLClick` for remote sessions. Web link clicks
    /// inside a remote terminal follow the same `browserLinkBehavior` rules as
    /// local clicks — including the per-domain overrides — so the
    /// in-app/system-browser preference is honoured uniformly across
    /// host types. URLs that require Host-local handling (including
    /// `file://` and scheme-less absolute paths) are consumed here: the
    /// file links have their own Host-backed handler; passing them to this
    /// Mac's `NSWorkspace` would target the wrong machine.
    private func handleRemoteTerminalURLClick(
        _ url: URL,
        hostId: String,
        sessionName: String,
        windowId: String,
        paneID: String,
        behaviorOverride: BrowserLinkBehavior?,
        sourceRoomID: UUID? = nil,
        sourceHostID: UUID? = nil,
        sourceSessionID: UUID? = nil
    ) -> Bool {
        if RemoteTerminalURLPolicy.shouldConsumeWithoutOpening(url) {
            return true
        }

        let effective = settings.effectiveBrowserBehavior(for: url, override: behaviorOverride)

        switch effective {
        case .alwaysInApp:
            let onOpened: ((UUID, UUID?) -> Void)? = sourceRoomID.map { roomID in
                { openedID, returnedSessionID in
                    guard
                        let hostID = sourceHostID ?? coordinator.remoteRoomStore?.workspaceCatalogsByHost[hostId]?.scope.hostID,
                        let sessionID = returnedSessionID ?? sourceSessionID ?? coordinator.remoteRoomStore?.resourceRoomsByHost[hostId]?.first(where: { $0.name == sessionName })?.id else { return }
                    roomWorkbenchRegistry.state(for: roomID).selectTab(
                        .resource(.init(hostID: hostID, sessionID: sessionID, kind: .browser, tabID: openedID))
                    )
                }
            }
            openPaneBrowser(
                hostID: hostId,
                sessionName: sessionName,
                paneID: paneID,
                url: url,
                expectedSessionID: sourceSessionID,
                sourceRoomID: sourceRoomID,
                onOpened: onOpened
            )
            return true
        case .alwaysInDefaultBrowser:
            return false
        case .ask:
            pendingBrowserURLPrompt = PendingBrowserURLPrompt(
                url: url,
                sessionName: sessionName,
                windowId: windowId,
                hostId: hostId,
                paneID: paneID,
                sourceRoomID: sourceRoomID,
                sourceHostID: sourceHostID,
                sourceSessionID: sourceSessionID
            )
            return true
        }
    }

    /// Opens (or re-selects) a browser tab for `url` in the given session,
    /// activating it as the visible detail content.
    private func openBrowserTab(
        url: URL,
        sessionName: String,
        windowId: String,
        originWindowId: String? = nil,
        parentTabId: UUID? = nil,
        sourceRoomID: UUID? = nil
    ) {
        let tabs = tabStore.tabs(hostID: nil, session: sessionName)
        // Match on the tab's live `currentURL` (driven by the WKWebView) rather
        // than the value stored on `BrowserTab`. After the user navigates away
        // from the opening URL, `BrowserTab.url` advances with them; re-using
        // that for de-dup would let a second click on the original URL spawn a
        // duplicate tab. Re-focusing is the intended behaviour.
        let sourcePaneID = parentTabId.flatMap { tabs.sourcePaneID(for: .browser($0)) }
            ?? browserSourcePane(sessionName: sessionName, hostID: nil, windowID: originWindowId ?? windowId)
        let resolvedSourceRoomID = parentTabId.flatMap { parent in
            tabs.openBrowserTabs.first(where: { $0.id == parent })?.sourceRoomID
        } ?? sourceRoomID
        let existingIndex = tabs.openBrowserTabs.firstIndex { tab in
            tabs.browserStates[tab.id]?.currentURL == url
                && tab.sourcePaneID == sourcePaneID
                && tab.sourceRoomID == resolvedSourceRoomID
        }
        let onRight = existingIndex.map { tabs.rightSide.contains(.browser(tabs.openBrowserTabs[$0].id)) }
            ?? settings.alwaysOpenLinksInSplit
        tabStore.userDidSelectTab(hostID: nil, session: sessionName, onRight: onRight)

        let id: UUID
        if let existingIndex {
            if let originWindowId {
                tabs.openBrowserTabs[existingIndex].originWindowId = originWindowId
            }
            id = tabs.openBrowserTabs[existingIndex].id
        } else {
            let newTab = BrowserTab(
                url: url,
                originWindowId: originWindowId,
                sourcePaneID: sourcePaneID,
                parentTabId: parentTabId,
                sourceRoomID: resolvedSourceRoomID
            )
            id = newTab.id
            tabs.openBrowserTabs.append(newTab)
            tabs.browserStates[newTab.id] = BrowserTabState(initialURL: url)
            tabs.browserStates[newTab.id]?.sourceAgent = parentTabId.flatMap { tabs.browserStates[$0]?.sourceAgent }
                ?? browserSourceAgent(sessionName: sessionName, hostID: nil, windowID: originWindowId ?? windowId)
            if onRight {
                tabs.rightSide.insert(.browser(id))
            }
        }
        if onRight {
            tabs.selectedRight = .browser(id)
        } else {
            tabs.selectedBrowserTabId = id
            tabs.selectedFileTabId = nil
            fileBrowserActiveWindowIds.remove(windowId)
        }
        if existingIndex == nil {
            let currentFolder = resolveFolder(forSession: sessionName)
            let folders = parentTabId.flatMap { tabs.tabFolders[.browser($0)] } ?? Set([currentFolder].compactMap { $0 })
            if !folders.isEmpty {
                tabs.tabFolders[.browser(id)] = folders
            }
            for folder in folders {
                if folder == currentFolder, detachedWorkspace == nil {
                    markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
                } else {
                    markBrowserTabPending(id, sessionName: sessionName, folder: folder, tabs: tabs)
                }
            }
        }
    }

    /// Selects an existing browser tab and ensures the file tree/file tab views
    /// don't render alongside it.
    private func selectBrowserTab(_ tabId: UUID, sessionName: String, windowId: String?) {
        guard let tabs = roomFileTabsStates[sessionName] else { return }
        let payload = TabDragPayload.browser(tabId)
        let onRight = tabs.rightSide.contains(payload)
        let changed = onRight ? tabs.selectedRight != payload : tabs.selectedBrowserTabId != tabId
        noteQuickForkUserNavigation()
        tabStore.userDidSelectTab(hostID: nil, session: sessionName, onRight: onRight)
        if tabs.selectLinkedBrowserTab(tabId) {
            if let windowId {
                fileBrowserActiveWindowIds.remove(windowId)
            }
        }
        if changed {
            rememberBrowserPlacement(tabId, sessionName: sessionName, tabs: tabs)
        }
    }

    /// Commits one optimistic tab reorder to tmux. Stable window ids keep the
    /// selected logical window and split state intact across index changes;
    /// target-based file/browser state is remapped before publishing refresh.
    private func reorderWindows(
        in sessionName: String,
        to newOrder: [String],
        rollbackOrder: [TabDragPayload]
    ) {
        guard let tabs = roomFileTabsStates[sessionName] else { return }
        guard let identity = tmuxService.panes.first(where: { $0.sessionName == sessionName })?.workspaceIdentity else {
            tabs.tabOrder = rollbackOrder
            tabs.isWindowReorderPending = false
            attachError = "The folder is still being discovered. Try reordering again."
            return
        }
        let fullOrder = tmuxService.windows.filter { $0.sessionName == sessionName }.map(\.stableId)
        guard let newOrder = TabDragPayload.mergingWindowOrder(newOrder, into: fullOrder) else {
            tabs.tabOrder = rollbackOrder
            tabs.isWindowReorderPending = false
            return
        }
        let selectedStableId = selectedWindow?.stableId
        Task {
            defer { tabs.isWindowReorderPending = false }
            do {
                let targetMapping = try await tmuxService.moveWindows(in: sessionName, to: newOrder, expectedWorkspacePane: identity)
                guard tmuxService.panes.contains(where: { $0.sessionName == sessionName && $0.workspaceIdentity?.isSameSession(as: identity) == true }) else { return }
                tabs.remapWindowIDs(targetMapping)
                fileBrowserActiveWindowIds = Set(fileBrowserActiveWindowIds.map { targetMapping[$0] ?? $0 })

                let newPanes = await tmuxService.refreshPanes()
                windowManager.updatePaneStates(from: newPanes)
                guard newPanes.contains(where: { $0.sessionName == sessionName && $0.workspaceIdentity?.isSameSession(as: identity) == true }) else { return }
                if
                    let selectedStableId,
                    let refreshed = tmuxService.windows.first(where: {
                        $0.sessionName == sessionName && $0.stableId == selectedStableId
                    }) {
                    selectedWindow = refreshed
                }
                await coordinator.connectedViewerManager?.pushSessionStateToAll()
            } catch {
                guard tmuxService.panes.contains(where: { $0.sessionName == sessionName && $0.workspaceIdentity?.isSameSession(as: identity) == true }) else {
                    attachError = error.localizedDescription
                    return
                }
                tabs.tabOrder = TabDragPayload.restoringWindowOrder(
                    from: rollbackOrder,
                    in: tabs.tabOrder
                )
                _ = await tmuxService.refreshPanes()
                guard tmuxService.panes.contains(where: { $0.sessionName == sessionName && $0.workspaceIdentity?.isSameSession(as: identity) == true }) else { return }
                if
                    let selectedStableId,
                    let restored = tmuxService.windows.first(where: {
                        $0.sessionName == sessionName && $0.stableId == selectedStableId
                    }) {
                    selectedWindow = restored
                }
                attachError = "Failed to reorder windows: \(error.localizedDescription)"
            }
        }
    }

    /// Reorders the open file tabs in `sessionName` to match `newOrder`.
    private func reorderFileTabs(in sessionName: String, to newOrder: [UUID]) {
        guard let tabs = roomFileTabsStates[sessionName] else { return }
        let indexed = Dictionary(uniqueKeysWithValues: tabs.openFileTabs.map { ($0.id, $0) })
        let reordered: [OpenFileTab] = newOrder.compactMap { indexed[$0] }
        guard reordered.count == tabs.openFileTabs.count else { return }
        tabs.openFileTabs = reordered
    }

    /// Reorders the open browser tabs in `sessionName` to match `newOrder`.
    private func reorderBrowserTabs(in sessionName: String, to newOrder: [UUID]) {
        guard let tabs = roomFileTabsStates[sessionName] else { return }
        let indexed = Dictionary(uniqueKeysWithValues: tabs.openBrowserTabs.map { ($0.id, $0) })
        let reordered: [BrowserTab] = newOrder.compactMap { indexed[$0] }
        guard reordered.count == tabs.openBrowserTabs.count else { return }
        tabs.openBrowserTabs = reordered
    }

    /// Updates the cached page title for a browser tab so the tab strip
    /// re-renders with the new label.
    private func updateBrowserTabTitle(tabId: UUID, sessionName: String, title: String?) {
        guard
            let tabs = roomFileTabsStates[sessionName],
            let index = tabs.openBrowserTabs.firstIndex(where: { $0.id == tabId })
        else { return }
        if tabs.openBrowserTabs[index].displayTitle != title {
            tabs.openBrowserTabs[index].displayTitle = title
        }
    }

    /// Updates the recorded URL for a browser tab as the user navigates so
    /// re-opening the same URL later picks the existing tab.
    private func updateBrowserTabURL(tabId: UUID, sessionName: String, url: URL) {
        guard
            let tabs = roomFileTabsStates[sessionName],
            let index = tabs.openBrowserTabs.firstIndex(where: { $0.id == tabId }),
            tabs.openBrowserTabs[index].url != url
        else { return }
        tabs.openBrowserTabs[index].url = url
        if !tabs.openBrowserTabs[index].isTransient {
            rememberBrowserEdit(.navigate(url), id: tabId, sessionName: sessionName, tabs: tabs, owners: tabs.tabFolders[.browser(tabId)])
        }
    }

    /// Removes a browser tab and its live web view. If the closed tab was
    /// selected and originated from a terminal click, the original tmux window
    /// becomes selected again — mirroring the file-tab close flow. If the
    /// closed tab was spawned from another browser tab (`target="_blank"` /
    /// `window.open()`), the parent tab is selected first instead.
    private func closeBrowserTab(_ tabId: UUID, sessionName: String) {
        guard let tabs = roomFileTabsStates[sessionName] else { return }
        guard let closedIndex = tabs.openBrowserTabs.firstIndex(where: { $0.id == tabId }) else { return }
        let closedTab = tabs.openBrowserTabs[closedIndex]
        let payload = TabDragPayload.browser(tabId)
        let wasSelectedRight = tabs.selectedRight == payload
        let folders = tabs.tabFolders[payload]
        defer {
            reconcileRightPaneSelection(sessionName: sessionName, syncCollapse: true, recordRightSelection: wasSelectedRight)
            if !closedTab.isTransient {
                rememberBrowserEdit(.close, id: tabId, sessionName: sessionName, tabs: tabs, owners: folders)
            }
        }
        let wasOnRight = tabs.rightSide.contains(payload)
        tabs.tabFolders.removeValue(forKey: payload)
        let wasSelectedLeft = tabs.selectedBrowserTabId == tabId
        defer {
            if wasSelectedLeft, selectedRemoteRoom == nil, selectedWindow?.sessionName == sessionName {
                requestAutomaticTabFit()
            }
        }
        tabs.openBrowserTabs.remove(at: closedIndex)
        tabs.tabOrder.removeAll { $0 == .browser(tabId) }
        // Cancel in-flight downloads before dropping the state — a
        // deallocated `BrowserTabState` can't clean up its partial files.
        tabs.browserStates[tabId]?.cancelActiveDownloads()
        tabs.browserStates.removeValue(forKey: tabId)
        if let state = tabs.agentBrowserStates.removeValue(forKey: tabId) {
            state.service.close(state)
        }
        if let state = tabs.simulatorStates.removeValue(forKey: tabId) {
            state.service.close(state)
        }
        tabs.rightSide.remove(payload)
        if tabs.selectedRight == payload {
            tabs.selectedRight = nil
        }
        // Even if the closed tab wasn't the left selection, it may still have
        // been the user's "current view" on the right pane — prefer the
        // parent-tab return for those too so a popup closed from the right
        // pane lands back on its opener.
        if
            let parentTabId = closedTab.parentTabId,
            tabs.openBrowserTabs.contains(where: { $0.id == parentTabId }) {
            if tabs.rightSide.contains(.browser(parentTabId)) {
                tabs.selectedRight = .browser(parentTabId)
            } else {
                tabs.selectedBrowserTabId = parentTabId
                tabs.selectedFileTabId = nil
            }
            return
        }
        guard wasSelectedLeft else { return }
        tabs.selectedBrowserTabId = nil
        // Right-side tabs were opened explicitly by the user; we don't bounce
        // them back to a terminal window on close. Only the left-side close
        // path preserves the original "return to origin terminal" behaviour.
        guard !wasOnRight else { return }

        guard
            let originWindowId = closedTab.originWindowId,
            let originWindow = tmuxService.windows.first(where: { $0.id == originWindowId }),
            ownsTerminal(hostID: nil, windowID: originWindow.stableId),
            !tabs.rightSide.contains(.window(originWindow.stableId))
        else { return }
        if selectedWindow?.id != originWindow.id {
            selectedRemoteRoom = nil
            selectedRemoteWindowId = nil
            selectedWindow = originWindow
            Task {
                try? await tmuxService.selectWindow(originWindow.id, expectedWorkspacePane: originWindow.panes.first?.workspaceIdentity)
            }
        }
    }

    // MARK: - Linked Tab Source Actions

    private func linkedTabActions(hostID: String?, sessionName: String) -> LinkedTabSourceActions {
        let client = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient }
        let isConnected = hostID == nil || client?.isHostConnected == true
        let canPresentSimulator = detachedWorkspace == nil

        return LinkedTabSourceActions(
            canOpenFiles: isConnected && (hostID == nil || client?.hostSupportsPaneFiles == true),
            canOpenBrowser: isConnected && (hostID == nil || client?.hostSupportsPaneBrowser == true),
            canOpenSimulator: canPresentSimulator && isConnected && (hostID == nil || client?.hostSupportsPaneSimulator == true),
            onRevealSource: { paneID in
                revealLinkedSource(paneID: paneID, hostID: hostID, sessionName: sessionName)
            },
            onOpenFiles: { paneID in
                openLinkedFiles(paneID: paneID, hostID: hostID, sessionName: sessionName)
            },
            onOpenBrowser: { paneID in
                openPaneBrowser(hostID: hostID, sessionName: sessionName, paneID: paneID)
            },
            onOpenSimulator: { paneID in
                openLinkedSimulator(paneID: paneID, hostID: hostID, sessionName: sessionName)
            }
        )
    }

    private func revealLinkedSource(paneID: String, hostID: String?, sessionName: String) {
        let pane: PaneState?
        if let hostID {
            pane = remoteRoomWindows(hostId: hostID, sessionName: sessionName)
                .lazy
                .flatMap(\.panes)
                .first { $0.paneId == paneID && $0.sessionName == sessionName }
        } else {
            let windowExists = tmuxService.windows.contains { window in
                window.sessionName == sessionName && window.panes.contains { $0.paneId == paneID }
            }
            pane = windowExists ? windowManager.paneStates[paneID] : nil
        }

        guard let pane, pane.sessionName == sessionName else {
            attachError = "This tab's source terminal is no longer available."
            return
        }
        showSourcePane(pane, hostID: hostID)
    }

    private func hasIndependentResources(hostID: String?, sessionName: String) -> Bool {
        if let hostID, let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient {
            return client.fileTabs.contains { $0.sessionName == sessionName && $0.resourceSessionID != nil }
                || client.browserTabs.contains { $0.sessionName == sessionName && $0.resourceSessionID != nil }
                || client.simulatorTabs.contains { $0.sessionName == sessionName && $0.resourceSessionID != nil }
        }
        let catalog = coordinator.independentResourceCatalog
        return catalog.files.contains { $0.sessionName == sessionName }
            || catalog.browsers.contains { $0.sessionName == sessionName }
            || catalog.simulators.contains { $0.sessionName == sessionName }
    }

    private func supportsIndependentResources(hostID: String?) -> Bool {
        hostID == nil || hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.hostSupportsIndependentResources } == true
    }

    private func requestIndependentResource(
        _ kind: ResourceTabKind,
        hostID: String?,
        sessionName: String,
        location: String? = nil,
        expectedSessionID: UUID? = nil,
        sourceRoomID: UUID? = nil
    ) async throws -> ResourceTabResponse {
        if let hostID {
            guard
                let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient,
                let session = client.resourceRooms.first(where: { $0.name == sessionName }) else {
                throw FileBrowserError.message("Refresh the Host room list before opening a tab.")
            }
            guard expectedSessionID == nil || session.id == expectedSessionID else { throw FileBrowserError.message("The folder changed. Reopen its terminal menu.") }
            return try await ResourceTabClient.request(
                .init(sessionID: session.id, operation: .open(kind: kind, location: location), sourceRoomID: sourceRoomID),
                client: client
            )
        }
        guard let session = coordinator.resourceRooms.sessions.first(where: { $0.name == sessionName }) else {
            throw FileBrowserError.message("The room is still being discovered. Try again shortly.")
        }
        guard expectedSessionID == nil || session.id == expectedSessionID else { throw FileBrowserError.message("The folder changed. Reopen its terminal menu.") }
        return try await coordinator.handleResourceTab(
            .init(sessionID: session.id, operation: .open(kind: kind, location: location), sourceRoomID: sourceRoomID)
        )
    }

    private func openIndependentResource(
        _ kind: ResourceTabKind,
        hostID: String?,
        sessionName: String,
        location: String? = nil,
        selectedFile: String? = nil,
        focusSearch: Bool = false,
        expectedSessionID: UUID? = nil,
        sourceRoomID: UUID? = nil,
        onOpened: ((UUID, UUID?) -> Void)? = nil
    ) {
        let target = ManualBrowserTarget(hostID: hostID, sessionName: sessionName)
        let selection = browserOpenSelection(for: target)
        let roomSelection = sourceRoomID.map(workspaceRoomSelectionSnapshot(for:))
        Task {
            do {
                let result = try await requestIndependentResource(
                    kind,
                    hostID: hostID,
                    sessionName: sessionName,
                    location: location,
                    expectedSessionID: expectedSessionID,
                    sourceRoomID: sourceRoomID
                )
                if let file = result.file {
                    let claimedTab = try claimHostFileTab(file, hostID: hostID)
                    claimedTab.selectedFile = selectedFile
                    if let onOpened {
                        if roomSelection == nil || sourceRoomID.map(workspaceRoomSelectionSnapshot(for:)) == roomSelection {
                            onOpened(file.id, file.resourceSessionID)
                        }
                        return
                    }
                    guard browserOpenSelection(for: target) == selection else { return }
                    let tab = try presentHostFileTab(file, hostID: hostID, windowID: nil, placeAtFront: true)
                    tab.selectedFile = selectedFile
                    if focusSearch {
                        tab.searchMode = .content
                        tab.searchFocusRequest += 1
                    }
                }
                if let id = result.browser?.id ?? result.simulator?.id {
                    let returnedSessionID = result.browser?.resourceSessionID ?? result.simulator?.resourceSessionID
                    var tab = BrowserTab(
                        id: id,
                        url: result.browser.flatMap { URL(string: $0.url) } ?? URL(staticString: "about:blank"),
                        displayTitle: result.browser?.title ?? result.simulator?.title,
                        sourceRoomID: result.browser?.sourceRoomID ?? result.simulator?.sourceRoomID ?? sourceRoomID
                    )
                    tab.isAgentBrowser = result.browser != nil
                    tab.isSimulator = result.simulator != nil
                    guard
                        coordinator.detachedWindows.claimOpenedBrowser(
                            tab, hostID: hostID, session: sessionName, workspaceID: detachedWorkspace?.id, resolveSession: terminalSession
                        ) else { return }
                    if let hostID, let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient {
                        syncHostBrowserTabs(hostId: hostID, sessionName: sessionName, client: client)
                        if let onOpened {
                            if roomSelection == nil || sourceRoomID.map(workspaceRoomSelectionSnapshot(for:)) == roomSelection {
                                onOpened(id, returnedSessionID)
                            }
                            return
                        }
                        guard browserOpenSelection(for: target) == selection else { return }
                        selectRemoteBrowserTab(id, hostId: hostID, sessionName: sessionName)
                    } else {
                        coordinator.agentBrowser.register(agentBrowserWorkspace)
                        coordinator.agentSimulator.register(simulatorWorkspace)
                        if let onOpened {
                            if roomSelection == nil || sourceRoomID.map(workspaceRoomSelectionSnapshot(for:)) == roomSelection {
                                onOpened(id, returnedSessionID)
                            }
                            return
                        }
                        guard browserOpenSelection(for: target) == selection else { return }
                        if location == nil {
                            manualBrowserTabs(for: target)?.agentBrowserStates[id]?.requestsInitialAddressFocus = true
                        }
                        selectBrowserTab(id, sessionName: sessionName, windowId: nil)
                    }
                }
            } catch is CancellationError { }
            catch { attachError = error.localizedDescription }
        }
    }

    private func openLinkedFiles(paneID: String, hostID: String?, sessionName: String) {
        let windowID: String?
        if let hostID {
            windowID = remoteRoomWindows(hostId: hostID, sessionName: sessionName)
                .first { window in
                    window.panes.contains { $0.paneId == paneID && $0.sessionName == sessionName }
                }?.id
        } else {
            windowID = tmuxService.windows
                .first { window in
                    window.sessionName == sessionName && window.panes.contains { $0.paneId == paneID }
                }?.id
        }

        guard let windowID else {
            attachError = "This tab's source terminal is no longer available."
            return
        }
        openDirectoryTab(
            sessionName: sessionName,
            windowID: windowID,
            hostID: hostID,
            paneIDs: [paneID],
            fallbackPaneID: paneID
        )
    }

    private func openLinkedSimulator(paneID: String, hostID: String?, sessionName: String) {
        if supportsIndependentResources(hostID: hostID) {
            openIndependentResource(.simulator, hostID: hostID, sessionName: sessionName)
            return
        }
        guard detachedWorkspace == nil else {
            attachError = "Open iOS Simulator from the main CtrlX window."
            return
        }
        if let hostID {
            openRemoteLinkedSimulator(paneID: paneID, hostID: hostID, sessionName: sessionName)
        } else {
            openLocalLinkedSimulator(paneID: paneID, sessionName: sessionName)
        }
    }

    private func openLocalLinkedSimulator(paneID: String, sessionName: String) {
        guard
            selectedRemoteRoom == nil,
            let pane = windowManager.paneStates[paneID],
            pane.sessionName == sessionName,
            tmuxService.windows.contains(where: {
                $0.sessionName == sessionName && $0.panes.contains { $0.paneId == paneID }
            }) else {
            attachError = "This tab's source terminal is no longer available."
            return
        }
        guard let identity = pane.workspaceIdentity else {
            attachError = "The source terminal is still being recovered. Try again in a moment."
            return
        }

        Task { @MainActor in
            do {
                let tab = try await coordinator.agentSimulator.openPaneSimulator(
                    OpenPaneSimulator(sessionName: sessionName, sourcePaneID: paneID),
                    expectedWorkspacePane: identity
                )
                guard
                    selectedRemoteRoom == nil,
                    currentLocalRoom()?.sessionName == sessionName,
                    roomFileTabsStates[sessionName]?.simulatorStates[tab.id] != nil else { return }
                selectBrowserTab(tab.id, sessionName: sessionName, windowId: pane.windowId)
            } catch is CancellationError {
                return
            } catch {
                guard selectedRemoteRoom == nil, currentLocalRoom()?.sessionName == sessionName else { return }
                attachError = "Cannot open iOS Simulator: \(error.localizedDescription)"
            }
        }
    }

    private func openRemoteLinkedSimulator(paneID: String, hostID: String, sessionName: String) {
        guard
            let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient,
            client.isHostConnected,
            client.hostSupportsPaneSimulator else {
            attachError = "Connect and update the Host Mac to open this pane's iOS Simulator."
            return
        }
        guard
            let sourceWindow = remoteRoomWindows(hostId: hostID, sessionName: sessionName)
                .first(where: { $0.panes.contains { $0.paneId == paneID } }) else {
            attachError = "This tab's source terminal is no longer available."
            return
        }
        let inputBinding = client.workspaceInputState.binding(paneID: paneID)
        let key = remoteTabsKey(hostId: hostID, sessionName: sessionName)
        let knownSimulatorIDs = RoomFileTabsState.simulatorIDsBeforeOpening(
            current: remoteRoomTabsStates[key],
            hostSimulators: client.simulatorTabs,
            sessionName: sessionName
        )

        Task { @MainActor in
            do {
                let tab = try await RemoteSimulatorSession.open(
                    sessionName: sessionName,
                    sourcePaneID: paneID,
                    client: client,
                    inputBinding: inputBinding
                )
                guard
                    selectedRemoteRoom?.hostId == hostID,
                    selectedRemoteRoom?.sessionName == sessionName else { return }
                let tabs = remoteRoomTabsStates[key]
                let isNewTab = !knownSimulatorIDs.contains(tab.id)
                syncHostBrowserTabs(hostId: hostID, sessionName: sessionName, client: client)
                tabs?.placeNewLinkedBrowserTab(tab.id, sourceWindowID: sourceWindow.stableId, isNew: isNewTab)
                selectRemoteBrowserTab(tab.id, hostId: hostID, sessionName: sessionName)
            } catch is CancellationError {
                return
            } catch {
                guard
                    selectedRemoteRoom?.hostId == hostID,
                    selectedRemoteRoom?.sessionName == sessionName else { return }
                attachError = "Cannot open iOS Simulator: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Embedded Agent Browser

    private func openPaneBrowser(
        hostID: String?,
        sessionName: String,
        paneID: String?,
        url: URL? = nil,
        expectedSessionID: UUID? = nil,
        sourceRoomID: UUID? = nil,
        onOpened: ((UUID, UUID?) -> Void)? = nil
    ) {
        if supportsIndependentResources(hostID: hostID) {
            openIndependentResource(
                .browser,
                hostID: hostID,
                sessionName: sessionName,
                location: url?.absoluteString,
                expectedSessionID: expectedSessionID,
                sourceRoomID: sourceRoomID,
                onOpened: onOpened
            )
            return
        }
        guard let paneID else {
            attachError = "This window no longer has a source pane."
            return
        }
        let opensLinkedPage = url != nil
        let destination = url ?? BrowserWebURL.homepage
        let target = ManualBrowserTarget(hostID: hostID, sessionName: sessionName)
        let tabs = manualBrowserTabs(for: target)
        let existingIDs = Set(tabs?.openBrowserTabs.map(\.id) ?? [])
        let selection = browserOpenSelection(for: target)
        let roomSelection = sourceRoomID.map(workspaceRoomSelectionSnapshot(for:))
        let isCurrent = { browserOpenSelection(for: target) == selection }
        let openInSplit = opensLinkedPage && settings.alwaysOpenLinksInSplit
        browserOpenTask?.cancel()
        browserOpenTask = Task {
            do {
                if let hostID {
                    guard
                        let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient,
                        client.isHostConnected, client.hostSupportsPaneBrowser else {
                        throw RemoteBrowserError.message("Connect and update the Host Mac to open this pane's browser.")
                    }
                    let tab = try await RemoteBrowserSession.open(sessionName: sessionName, sourcePaneID: paneID, url: destination, client: client)
                    try Task.checkCancellation()
                    claimBrowser(tab.id, hostID: hostID, session: sessionName, windowID: tab.windowID)
                    syncHostBrowserTabs(hostId: hostID, sessionName: sessionName, client: client)
                    if let onOpened {
                        if roomSelection == nil || sourceRoomID.map(workspaceRoomSelectionSnapshot(for:)) == roomSelection {
                            onOpened(tab.id, tab.resourceSessionID)
                        }
                        return
                    }
                    guard isCurrent() else { return }
                    let sourceWindow = remoteRoomWindows(hostId: hostID, sessionName: sessionName)
                        .first { $0.panes.contains { $0.paneId == paneID } }
                    let sourceOnRight = sourceWindow.map {
                        manualBrowserTabs(for: target)?.rightSide.contains(.window($0.stableId)) == true
                    } == true
                    if !existingIDs.contains(tab.id), openInSplit || sourceOnRight {
                        manualBrowserTabs(for: target)?.rightSide.insert(.browser(tab.id))
                    }
                    selectRemoteBrowserTab(tab.id, hostId: hostID, sessionName: sessionName)
                } else {
                    let tab = try await coordinator.agentBrowser.openPaneBrowser(sessionName: sessionName, paneID: paneID, url: destination)
                    try Task.checkCancellation()
                    claimBrowser(
                        tab.id,
                        hostID: nil,
                        session: sessionName,
                        windowID: tmuxService.windows.first { $0.panes.contains { $0.paneId == paneID } }?.stableId
                    )
                    if let onOpened {
                        if roomSelection == nil || sourceRoomID.map(workspaceRoomSelectionSnapshot(for:)) == roomSelection {
                            onOpened(tab.id, tab.resourceSessionID)
                        }
                        return
                    }
                    guard isCurrent() else { return }
                    if openInSplit, !existingIDs.contains(tab.id) {
                        manualBrowserTabs(for: target)?.rightSide.insert(.browser(tab.id))
                    }
                    selectManualBrowserTab(tab, target: target)
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled, isCurrent() {
                    attachError = "Cannot open Host browser: \(error.localizedDescription)"
                }
            }
        }
    }

    private func browserOpenSelection(for target: ManualBrowserTarget) -> BrowserOpenSelection {
        BrowserOpenSelection(
            localWindowID: selectedWindow?.id,
            remoteSession: selectedRemoteRoom,
            remoteWindowID: selectedRemoteWindowId,
            tabs: manualBrowserTabs(for: target),
            fileBrowserActiveWindowIDs: fileBrowserActiveWindowIds
        )
    }

    private func manualBrowserTabs(for target: ManualBrowserTarget) -> RoomFileTabsState? {
        if let hostID = target.hostID {
            return remoteRoomTabsStates[remoteTabsKey(hostId: hostID, sessionName: target.sessionName)]
        }
        return roomFileTabsStates[target.sessionName]
    }

    private func selectManualBrowserTab(_ state: AgentBrowserTabState, target: ManualBrowserTarget) {
        guard manualBrowserTabs(for: target)?.agentBrowserStates[state.id] === state else { return }
        if let hostID = target.hostID {
            tabStore.userDidSelectTab(hostID: hostID, session: target.sessionName)
            guard let host = settings.pairedHosts.first(where: { $0.id == hostID }) else { return }
            if selectedRemoteRoom?.hostId != hostID || selectedRemoteRoom?.sessionName != target.sessionName {
                selectedRemoteWindowId = nil
            }
            selectedWindow = nil
            selectRemoteRoom(.init(
                hostId: hostID, hostName: host.displayName, sessionName: target.sessionName
            ))
            selectRemoteBrowserTab(state.id, hostId: hostID, sessionName: target.sessionName)
        } else {
            let window = tmuxService.windows.first(where: { $0.sessionName == target.sessionName })
            selectedLocalRoomName = target.sessionName
            selectedRemoteRoom = nil
            selectedRemoteWindowId = nil
            if selectedWindow?.sessionName != target.sessionName {
                selectedWindow = window
            }
            selectBrowserTab(state.id, sessionName: target.sessionName, windowId: selectedWindow?.id ?? window?.id)
        }
        agentBrowserWorkspace.window?.makeKeyAndOrderFront(nil)
    }

    private func registerAgentBrowserWorkspace() {
        agentBrowserWorkspace.acceptsSession = { session in detachedWorkspace == nil && tmuxService.sessions.contains { $0.sessionName == session } }
        agentBrowserWorkspace.acceptsTab = { tab in
            coordinator.detachedWindows.browserOwner(
                hostID: nil,
                session: tab.sessionName,
                id: tab.id,
                windowID: tmuxService.windows.first { $0.panes.contains { $0.paneId == tab.paneID } }?.stableId
            ) == detachedWorkspace?.id
        }
        agentBrowserWorkspace.acceptsPane = { pane in
            tmuxService.windows.contains {
                $0.id == pane.windowId && ownsTerminal(hostID: nil, windowID: $0.stableId)
            }
        }
        agentBrowserWorkspace.onCreate = { state, parent in
            if let target = state.manualTarget {
                if target.hostID == nil, roomFileTabsStates[target.sessionName] == nil {
                    roomFileTabsStates[target.sessionName] = RoomFileTabsState()
                }
                guard let tabs = manualBrowserTabs(for: target) else { return }
                tabs.agentBrowserStates[state.id] = state
                guard !tabs.openBrowserTabs.contains(where: { $0.id == state.id }) else { return }
                var tab = BrowserTab(
                    id: state.id,
                    url: URL(staticString: "about:blank"),
                    originWindowId: state.windowID,
                    parentTabId: parent
                )
                // All native Chromium pages are transient; never restore them as
                // WebKit or implicitly give a future agent control of a page.
                tab.isAgentBrowser = true
                tabs.openBrowserTabs.append(tab)
                state.requestsInitialAddressFocus = parent == nil
                let sourceWindow = tmuxService.windows.first { $0.panes.contains { $0.paneId == state.paneID } }
                if
                    parent.map({ tabs.rightSide.contains(.browser($0)) }) == true
                    || sourceWindow.map({ tabs.rightSide.contains(.window($0.stableId)) }) == true {
                    tabs.rightSide.insert(.browser(state.id))
                }
                return
            }
            guard let window = tmuxService.windows.first(where: { $0.panes.contains { $0.paneId == state.paneID } }) else {
                state.service.close(state)
                return
            }
            let tabs = roomFileTabsStates[window.sessionName] ?? RoomFileTabsState()
            roomFileTabsStates[window.sessionName] = tabs
            guard !tabs.openBrowserTabs.contains(where: { $0.id == state.id }) else { return }
            var tab = BrowserTab(
                id: state.id,
                url: URL(staticString: "about:blank"),
                originWindowId: window.id,
                parentTabId: parent
            )
            tab.isAgentBrowser = true
            tabs.openBrowserTabs.append(tab)
            tabs.agentBrowserStates[state.id] = state
            // Follow the source terminal's side, not the currently focused tab.
            if tabs.rightSide.contains(.window(window.id)) || parent.map({ tabs.rightSide.contains(.browser($0)) }) == true {
                tabs.rightSide.insert(.browser(state.id))
            }
        }
        agentBrowserWorkspace.onChange = { state in
            if let target = state.manualTarget {
                guard
                    let tabs = manualBrowserTabs(for: target),
                    let index = tabs.openBrowserTabs.firstIndex(where: { $0.id == state.id }) else { return }
                if tabs.openBrowserTabs[index].displayTitle != state.title {
                    tabs.openBrowserTabs[index].displayTitle = state.title
                }
                if let url = URL(string: state.url), tabs.openBrowserTabs[index].url != url {
                    tabs.openBrowserTabs[index].url = url
                }
                if tabs.openBrowserTabs[index].originWindowId != state.windowID {
                    tabs.openBrowserTabs[index].originWindowId = state.windowID
                }
                return
            }
            guard let (session, _) = roomFileTabsStates.first(where: { $0.value.agentBrowserStates[state.id] != nil }) else { return }
            updateBrowserTabTitle(tabId: state.id, sessionName: session, title: state.title)
            if let url = URL(string: state.url) {
                updateBrowserTabURL(tabId: state.id, sessionName: session, url: url)
            }
        }
        agentBrowserWorkspace.onSelect = { state in
            if let target = state.manualTarget {
                selectManualBrowserTab(state, target: target)
                return
            }
            guard
                let (session, tabs) = roomFileTabsStates.first(where: { $0.value.agentBrowserStates[state.id] != nil }),
                let window = tmuxService.windows.first(where: { $0.sessionName == session && $0.panes.contains { $0.paneId == state.paneID } })
                ?? tmuxService.windows.first(where: { $0.sessionName == session }) else { return }
            selectedRemoteRoom = nil
            selectedRemoteWindowId = nil
            // A browser selection does not move terminal windows between sides.
            // When coming from another session, select a LEFT-side terminal as
            // the session anchor even if this agent is in the right-side one.
            if selectedWindow?.sessionName != session {
                selectedWindow = tmuxService.windows.first {
                    $0.sessionName == session && !tabs.rightSide.contains(.window($0.id))
                } ?? window
            }
            selectBrowserTab(state.id, sessionName: session, windowId: window.id)
            agentBrowserWorkspace.window?.makeKeyAndOrderFront(nil)
        }
        agentBrowserWorkspace.onClose = { state in
            if let target = state.manualTarget {
                if let hostID = target.hostID {
                    closeRemoteBrowserTab(state.id, hostId: hostID, sessionName: target.sessionName)
                } else {
                    closeBrowserTab(state.id, sessionName: target.sessionName)
                }
                return
            }
            guard let (session, _) = roomFileTabsStates.first(where: { $0.value.agentBrowserStates[state.id] != nil }) else { return }
            closeBrowserTab(state.id, sessionName: session)
        }
        agentBrowserWorkspace.onDetach = agentBrowserWorkspace.onClose
        coordinator.agentBrowser.register(agentBrowserWorkspace)
    }

    private func registerSimulatorWorkspace() {
        simulatorWorkspace.selectedLocalRoom = { currentLocalRoomName }
        simulatorWorkspace.acceptsSession = { session in detachedWorkspace == nil && tmuxService.sessions.contains { $0.sessionName == session } }
        simulatorWorkspace.acceptsPane = { pane in
            tmuxService.windows.contains { $0.stableId == pane.stableWindowId && ownsTerminal(hostID: nil, windowID: $0.stableId) }
        }
        simulatorWorkspace.acceptsTab = { state in
            coordinator.detachedWindows.browserOwner(
                hostID: nil, session: state.sessionName, id: state.id, windowID: state.sourcePane?.stableWindowId
            ) == detachedWorkspace?.id
        }
        simulatorWorkspace.onCreate = { state in
            let tabs = roomFileTabsStates[state.sessionName] ?? RoomFileTabsState()
            roomFileTabsStates[state.sessionName] = tabs
            tabs.attachSimulator(state)
        }
        simulatorWorkspace.onSelect = { state, split in
            guard let (session, tabs) = roomFileTabsStates.first(where: { $0.value.simulatorStates[state.id] != nil }) else { return }
            if split, !tabs.rightSide.contains(.browser(state.id)) {
                toggleSplit(.browser(state.id), sessionName: session, windowId: state.sourcePane?.windowId)
            }
            selectBrowserTab(state.id, sessionName: session, windowId: state.sourcePane?.windowId)
        }
        simulatorWorkspace.onClose = { state in
            guard let (session, _) = roomFileTabsStates.first(where: { $0.value.simulatorStates[state.id] != nil }) else { return }
            closeBrowserTab(state.id, sessionName: session)
        }
        simulatorWorkspace.onDetach = { state in
            guard let (session, tabs) = roomFileTabsStates.first(where: { $0.value.simulatorStates[state.id] != nil }) else { return }
            tabs.simulatorStates.removeValue(forKey: state.id)
            closeBrowserTab(state.id, sessionName: session)
        }
        coordinator.agentSimulator.register(simulatorWorkspace)
    }

    // MARK: - Remote Browser Tab Helpers

    /// Looks up the windows for a remote `(hostId, sessionName)` via the
    /// session store, sorted by `windowIndex`. Used as a window-list parameter
    /// for the right-pane reconciler so background sessions get reconciled
    /// against their own window list instead of the currently-selected one.
    private func remoteRoomWindows(hostId: String, sessionName: String) -> [TmuxWindow] {
        guard
            let roomStore = coordinator.remoteRoomStore,
            coordinator.viewerWorkspaceRecovery.allowsRendering(hostID: hostId, session: sessionName, store: tabStore) else { return [] }
        let all = roomStore.windows(for: hostId)
            .filter { $0.sessionName == sessionName }
            .sorted { $0.windowIndex < $1.windowIndex }
        guard
            detachedWorkspace == nil,
            !claimedWorkspaceAgentIDs.isEmpty,
            let hostUUID = roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID else {
            return all
        }
        return all.compactMap { $0.excludingClaimedPanes(hostID: hostUUID, claimedAgentIDs: claimedWorkspaceAgentIDs) }
    }

    private func selectRemoteRoom(_ selection: RemoteRoomSelection) {
        if detachedWorkspace == nil {
            coordinator.activeWorkspaceMode = .directorySession
        }
        if selectedRemoteRoom != selection {
            noteQuickForkUserNavigation()
        }
        sidebarCycleSession = nil
        settings.recordRoomVisit(host: .remote(hostID: selection.hostId), sessionName: selection.sessionName)
        sidebarClockNow = Date()
        coordinator.viewerWorkspaceRecovery.selectSession(hostID: selection.hostId, session: selection.sessionName, store: tabStore)
        selectedRemoteRoom = selection
    }

    /// Composite key into `remoteRoomTabsStates` for `(hostId, sessionName)`.
    /// Two paired hosts can have a session with the same name, so the hostId
    /// has to participate in the key — keying on `sessionName` alone would
    /// collide their tab strips. A typed struct (rather than a `String` like
    /// `"\(hostId):\(sessionName)"`) keeps the two components separate so a
    /// session name that happens to contain `:` can't collide with another
    /// host/session pair.
    private func remoteTabsKey(hostId: String, sessionName: String) -> RemoteRoomTabsKey {
        RemoteRoomTabsKey(hostId: hostId, sessionName: sessionName)
    }

    /// Opens (or re-selects) a browser tab inside a remote session's tab
    /// strip. Mirrors `openBrowserTab` for local sessions but reads/writes
    /// `remoteRoomTabsStates`.
    private func openRemoteBrowserTab(
        url: URL,
        hostId: String,
        sessionName: String,
        originWindowId: String? = nil,
        parentTabId: UUID? = nil,
        sourceRoomID: UUID? = nil
    ) {
        tabStore.userDidSelectTab(hostID: hostId, session: sessionName)
        let key = remoteTabsKey(hostId: hostId, sessionName: sessionName)
        let tabs: RoomFileTabsState
        if let existing = remoteRoomTabsStates[key] {
            tabs = existing
        } else {
            tabs = RoomFileTabsState()
            remoteRoomTabsStates[key] = tabs
        }
        // De-dup on the live `currentURL` from the WKWebView, not the value
        // stored on `BrowserTab`. After the user navigates the tab away from
        // its opening URL, `BrowserTab.url` advances with them; matching on
        // it would let a re-click of the original URL spawn a duplicate tab.
        let sourcePaneID = parentTabId.flatMap { tabs.sourcePaneID(for: .browser($0)) }
            ?? browserSourcePane(sessionName: sessionName, hostID: hostId, windowID: originWindowId)
        let resolvedSourceRoomID = parentTabId.flatMap { parent in
            tabs.openBrowserTabs.first(where: { $0.id == parent })?.sourceRoomID
        } ?? sourceRoomID
        let existingIndex = tabs.openBrowserTabs.firstIndex { tab in
            tabs.browserStates[tab.id]?.currentURL == url
                && tab.sourcePaneID == sourcePaneID
                && tab.sourceRoomID == resolvedSourceRoomID
        }
        if let existingIndex {
            if let originWindowId {
                tabs.openBrowserTabs[existingIndex].originWindowId = originWindowId
            }
            tabs.selectedBrowserTabId = tabs.openBrowserTabs[existingIndex].id
        } else {
            let newTab = BrowserTab(
                url: url,
                originWindowId: originWindowId,
                sourcePaneID: sourcePaneID,
                parentTabId: parentTabId,
                sourceRoomID: resolvedSourceRoomID
            )
            tabs.openBrowserTabs.append(newTab)
            tabs.browserStates[newTab.id] = BrowserTabState(initialURL: url)
            tabs.browserStates[newTab.id]?.sourceAgent = parentTabId.flatMap { tabs.browserStates[$0]?.sourceAgent }
                ?? browserSourceAgent(sessionName: sessionName, hostID: hostId, windowID: originWindowId)
            tabs.selectedBrowserTabId = newTab.id
        }
        tabs.selectedFileTabId = nil
    }

    /// Selects an existing browser tab in a remote session's tab strip.
    /// Mirrors `selectBrowserTab` for local sessions: when the tab is pinned
    /// to the right pane, route the click to `selectedRight` so the left
    /// pane keeps its current content instead of also rendering the browser.
    private func selectRemoteBrowserTab(
        _ tabId: UUID,
        hostId: String,
        sessionName: String
    ) {
        let key = remoteTabsKey(hostId: hostId, sessionName: sessionName)
        guard let tabs = remoteRoomTabsStates[key] else { return }
        noteQuickForkUserNavigation()
        tabStore.userDidSelectTab(hostID: hostId, session: sessionName)
        _ = tabs.selectLinkedBrowserTab(tabId)
    }

    /// Caches a remote browser tab's latest page title so the tab strip can
    /// re-render with the new label.
    private func updateRemoteBrowserTabTitle(
        tabId: UUID,
        hostId: String,
        sessionName: String,
        title: String?
    ) {
        let key = remoteTabsKey(hostId: hostId, sessionName: sessionName)
        guard
            let tabs = remoteRoomTabsStates[key],
            let index = tabs.openBrowserTabs.firstIndex(where: { $0.id == tabId })
        else { return }
        if tabs.openBrowserTabs[index].displayTitle != title {
            tabs.openBrowserTabs[index].displayTitle = title
        }
    }

    /// Records a remote browser tab's current URL as the user navigates so
    /// re-clicking the original URL re-focuses the existing tab.
    private func updateRemoteBrowserTabURL(
        tabId: UUID,
        hostId: String,
        sessionName: String,
        url: URL
    ) {
        let key = remoteTabsKey(hostId: hostId, sessionName: sessionName)
        guard
            let tabs = remoteRoomTabsStates[key],
            let index = tabs.openBrowserTabs.firstIndex(where: { $0.id == tabId })
        else { return }
        if tabs.openBrowserTabs[index].url != url {
            tabs.openBrowserTabs[index].url = url
        }
    }

    /// Removes a remote browser tab and its live web view. When the closed
    /// tab was selected and originated from a remote terminal click, the
    /// originating tmux window becomes selected again — same return-to-origin
    /// behaviour as `closeBrowserTab` for local tabs. If the closed tab was
    /// spawned from another browser tab (`target="_blank"` / `window.open()`),
    /// the parent tab is selected first instead.
    private func closeRemoteBrowserTab(
        _ tabId: UUID,
        hostId: String,
        sessionName: String
    ) {
        let key = remoteTabsKey(hostId: hostId, sessionName: sessionName)
        guard let tabs = remoteRoomTabsStates[key] else { return }
        guard tabs.remoteSimulatorTabs[tabId] == nil else { return }
        if
            let tab = tabs.remoteBrowserTabs[tabId],
            let client = coordinator.viewerConnectionManager?.connection(for: hostId)?.relayClient {
            if selectedRemoteRoom?.hostId == hostId, selectedRemoteRoom?.sessionName == sessionName {
                tabs.beginClosingHostBrowserTab(tabId)
            }
            Task {
                do { try await RemoteBrowserSession.close(tab: tab, client: client) }
                catch {
                    tabs.cancelClosingHostBrowserTab(tabId)
                    attachError = error.localizedDescription
                }
            }
            return
        }
        guard let closedIndex = tabs.openBrowserTabs.firstIndex(where: { $0.id == tabId }) else { return }
        let wasSelectedRight = tabs.selectedRight == .browser(tabId)
        defer {
            reconcileRemoteRightPaneSelection(
                hostId: hostId,
                sessionName: sessionName,
                sessionWindows: remoteRoomWindows(hostId: hostId, sessionName: sessionName),
                userInitiated: true, recordRightSelection: wasSelectedRight
            )
        }
        let closedTab = tabs.openBrowserTabs[closedIndex]
        let payload = TabDragPayload.browser(tabId)
        let wasOnRight = tabs.rightSide.contains(payload)
        let wasSelectedLeft = tabs.selectedBrowserTabId == tabId
        defer {
            if
                wasSelectedLeft, selectedRemoteRoom?.hostId == hostId,
                selectedRemoteRoom?.sessionName == sessionName {
                requestAutomaticTabFit()
            }
        }
        tabs.openBrowserTabs.remove(at: closedIndex)
        tabs.tabOrder.removeAll { $0 == .browser(tabId) }
        // Cancel in-flight downloads before dropping the state — a
        // deallocated `BrowserTabState` can't clean up its partial files.
        tabs.browserStates[tabId]?.cancelActiveDownloads()
        tabs.browserStates.removeValue(forKey: tabId)
        if let state = tabs.agentBrowserStates.removeValue(forKey: tabId) {
            state.service.close(state)
        }
        tabs.rightSide.remove(payload)
        if tabs.selectedRight == payload {
            tabs.selectedRight = nil
        }
        // Prefer parent-tab return whether the popup was on the left or the
        // right pane, so closing it always lands back on its opener.
        if
            let parentTabId = closedTab.parentTabId,
            tabs.openBrowserTabs.contains(where: { $0.id == parentTabId }) {
            if tabs.rightSide.contains(.browser(parentTabId)) {
                tabs.selectedRight = .browser(parentTabId)
            } else {
                tabs.selectedBrowserTabId = parentTabId
                tabs.selectedFileTabId = nil
            }
            return
        }
        guard wasSelectedLeft else { return }
        tabs.selectedBrowserTabId = nil
        // Right-side tabs were opened explicitly by the user; we don't bounce
        // them back to a terminal window on close. Only the left-side close
        // path preserves the original "return to origin terminal" behaviour.
        guard !wasOnRight else { return }
        guard
            let originWindowId = closedTab.originWindowId,
            let roomStore = coordinator.remoteRoomStore
        else { return }
        let remoteWindows = roomStore.windows(for: hostId)
            .filter { $0.sessionName == sessionName }
        if remoteWindows.contains(where: { $0.id == originWindowId }) {
            selectedRemoteWindowId = originWindowId
        } else {
            // Origin window no longer exists (e.g., closed on the host).
            // Drop the stale selection so the UI lands on a clean
            // "no window selected" state instead of a phantom id.
            selectedRemoteWindowId = nil
        }
    }

    private var remoteBrowserCatalogs: [String: [RemoteBrowserTab]] {
        guard let manager = coordinator.viewerConnectionManager else { return [:] }
        return Dictionary(uniqueKeysWithValues: manager.managedHostIDs.compactMap { hostID in
            manager.connection(for: hostID).map { (hostID, $0.relayClient.browserTabs) }
        })
    }

    private func syncRemoteBrowserCatalogs() {
        var keys = Set(remoteRoomTabsStates.keys)
        if let remote = selectedRemoteRoom {
            keys.insert(remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName))
        }
        for key in keys {
            guard let client = coordinator.viewerConnectionManager?.connection(for: key.hostId)?.relayClient else { continue }
            syncHostBrowserTabs(hostId: key.hostId, sessionName: key.sessionName, client: client)
        }
    }

    private var remoteSimulatorCatalogs: [String: [RemoteSimulatorTab]] {
        guard let manager = coordinator.viewerConnectionManager else { return [:] }
        return Dictionary(uniqueKeysWithValues: manager.managedHostIDs.compactMap { hostID in
            manager.connection(for: hostID).map { (hostID, $0.relayClient.simulatorTabs) }
        })
    }

    private func syncHostBrowserTabs(hostId: String, sessionName: String, client: ViewerRelayClient) {
        guard
            let store = coordinator.remoteRoomStore,
            RemoteRoomStructure(panes: store.paneStates).canSyncBrowserCatalog(client.browserTabs, simulators: client.simulatorTabs, hostID: hostId, sessionName: sessionName) else { return }
        let key = remoteTabsKey(hostId: hostId, sessionName: sessionName)
        let tabs = remoteRoomTabsStates[key] ?? RoomFileTabsState()
        remoteRoomTabsStates[key] = tabs
        let values = client.browserTabs.filter {
            $0.sessionName == sessionName && coordinator.detachedWindows.browserOwner(hostID: hostId, session: sessionName, id: $0.id, windowID: $0.windowID) == detachedWorkspace?.id
        }
        let sessionWindows = remoteRoomWindows(hostId: hostId, sessionName: sessionName)
        let windows = sessionWindows.filter { ownsTerminal(hostID: hostId, windowID: $0.stableId) }
        if detachedWorkspace == nil, let layout = store.sharedTerminalLayout(for: hostId, sessionName: sessionName), tabs.appliedSharedTerminalLayout != layout {
            tabs.projectRemoteTerminalLayout(layout, liveWindowIDs: Set(windows.map(\.stableId)), sessionWindowIDs: Set(sessionWindows.map(\.stableId)))
        }
        let update = tabs.syncHostBrowserTabs(values, sessionWindowIDs: windows.map(\.stableId)) { wasSelectedRight in
            reconcileRemoteRightPaneSelection(
                hostId: hostId, sessionName: sessionName,
                sessionWindows: remoteRoomWindows(hostId: hostId, sessionName: sessionName),
                userInitiated: true, recordRightSelection: wasSelectedRight
            )
        }
        let simulatorsCollapsed = tabs.syncHostSimulatorTabs(
            coordinator.detachedWindows.simulatorTabs(client.simulatorTabs, hostID: hostId, session: sessionName, workspaceID: detachedWorkspace?.id),
            sessionWindowIDs: windows.map(\.stableId)
        )
        if update.restoreLeftWindow || simulatorsCollapsed {
            restoreRemoteLeftWindowSelection(hostId: hostId, sessionName: sessionName, sessionWindows: windows)
        }
        guard
            selectedRemoteRoom?.hostId == hostId,
            selectedRemoteRoom?.sessionName == sessionName, client.isHostConnected else { return }
        switch update.automaticFit {
        case .left:
            requestAutomaticTabFit()
        case let .right(windowID):
            requestAutomaticTabFit(windowID: windowID)
        case nil:
            break
        }
    }

    /// Toggles which side of the split a remote tab strip entry lives on.
    /// Mirrors `toggleSplit` for local sessions but operates on remote state.
    /// Supports terminal, browser and Files tabs owned by this workbench.
    private func toggleRemoteSplit(_ payload: TabDragPayload, hostId: String, sessionName: String) {
        let key = remoteTabsKey(hostId: hostId, sessionName: sessionName)
        let tabs: RoomFileTabsState
        if let existing = remoteRoomTabsStates[key] {
            tabs = existing
        } else {
            tabs = RoomFileTabsState()
            remoteRoomTabsStates[key] = tabs
        }
        // Reject payloads whose underlying data has gone away between the
        // last reconcile and the click — otherwise a stale `.window` would
        // get inserted into `tabs.rightSide` and the right pane would show
        // "No Tab Selected" until the next prune fires.
        switch payload {
        case let .browser(id) where !tabs.openBrowserTabs.contains(where: { $0.id == id }): return
        case let .window(id) where !ownsTerminal(hostID: hostId, windowID: id): return
        case let .window(id) where !selectedRemoteRoomWindows.contains(where: { $0.stableId == id }): return
        case let .file(id) where !tabs.openFileTabs.contains(where: { $0.id == id }): return
        case .fileExplorer,
             .git: return
        default: break
        }

        noteQuickForkUserNavigation()
        let movesRight = !tabs.rightSide.contains(payload)
        let wasSelectedRight = tabs.selectedRight == payload
        if !movesRight {
            // Moving back to the left side — receiving side becomes this entry.
            tabs.rightSide.remove(payload)
            if tabs.selectedRight == payload {
                tabs.selectedRight = nil
            }
            switch payload {
            case let .window(id):
                if let window = selectedRemoteRoomWindows.first(where: { $0.stableId == id }) {
                    selectedRemoteWindowId = window.id
                }
                tabs.selectedFileTabId = nil
                tabs.selectedBrowserTabId = nil
            case let .browser(id):
                tabs.selectedBrowserTabId = id
                tabs.selectedFileTabId = nil
            case let .file(id):
                tabs.selectedFileTabId = id
                tabs.selectedBrowserTabId = nil
            case .fileExplorer,
                 .git:
                break
            }
        } else {
            // Moving to the right side — becomes the right pane's selection.
            tabs.rightSide.insert(payload)
            tabs.selectedRight = payload
            switch payload {
            case let .window(id):
                // If the moved window was the left-pane selection, pick a
                // different left-side window so both panes show distinct
                // content.
                if selectedRemoteWindow?.stableId == id {
                    let leftSessionWindows = selectedRemoteRoomWindows
                        .filter { ownsTerminal(hostID: hostId, windowID: $0.stableId) && !tabs.rightSide.contains(.window($0.stableId)) }
                    selectedRemoteWindowId = (leftSessionWindows.first(where: \.isWindowActive) ?? leftSessionWindows.first)?.id
                }
            case let .browser(id):
                if tabs.selectedBrowserTabId == id {
                    tabs.selectedBrowserTabId = nil
                }
            case let .file(id):
                if tabs.selectedFileTabId == id {
                    tabs.selectedFileTabId = nil
                }
            case .fileExplorer,
                 .git:
                break
            }
        }
        if let id = payload.windowId {
            tabs.placeRemoteTerminal(id, onRight: movesRight, sessionWindowIDs: selectedRemoteRoomWindows.map(\.stableId))
        }
        reconcileRemoteRightPaneSelection(
            hostId: hostId,
            sessionName: sessionName,
            sessionWindows: remoteRoomWindows(hostId: hostId, sessionName: sessionName),
            userInitiated: true, recordRightSelection: !movesRight && wasSelectedRight
        )
    }

    /// Forget seed/persist bookkeeping — and the live tab state — for remote
    /// sessions killed on a host that is *currently reporting* (connected and
    /// syncing). The analogue of the local
    /// `seededFolders` cleanup: without
    /// it a stale `(hostId, sessionName)` key makes `seedRemoteLayoutIfNeeded`
    /// short-circuit, so a recreated same-named session never re-seeds from the
    /// persisted folder layout, and the dead session's `BrowserTabState`
    /// (`WKWebView`s) leaks (issue #608).
    ///
    /// Gated on `hasRooms(for:)`: a host clears its pane state on *disconnect*
    /// too (`AppCoordinator.onHostDisconnected` → `clearRooms`), which is
    /// indistinguishable here from a kill — so a host that currently reports
    /// nothing is treated as disconnected and its bookkeeping is retained for
    /// reconnect, matching `remoteRoomTabsStates` (only fully cleared on
    /// unpair). Residual gap: a host whose *only* session is recycled under the
    /// same name on a *different* folder won't re-seed until reconnect;
    /// same-folder recycles are unaffected (the retained state already equals
    /// that folder's record).
    private func pruneStaleRemoteRoomBookkeeping() {
        guard let roomStore = coordinator.remoteRoomStore else { return }

        // Live keys for hosts that currently report sessions. Hosts reporting
        // nothing (disconnected, or briefly between a kill and a recreate) are
        // absent, so none of their keys are treated as stale below.
        var liveKeys: Set<RemoteRoomTabsKey> = []
        var reportingHosts: Set<String> = []
        for host in settings.pairedHosts where roomStore.hasRooms(for: host.id) {
            reportingHosts.insert(host.id)
            if coordinator.viewerConnectionManager?.connection(for: host.id)?.relayClient.workspaceInputState.agentTabMoves != nil {
                coordinator.detachedWindows.releaseMovedWindows(hostID: host.id, session: terminalSession)
            }
            for session in roomStore.rooms(for: host.id) {
                liveKeys.insert(RemoteRoomTabsKey(hostId: host.id, sessionName: session.sessionName))
            }
        }
        guard !reportingHosts.isEmpty else { return }

        func isStale(_ key: RemoteRoomTabsKey) -> Bool {
            reportingHosts.contains(key.hostId) && !liveKeys.contains(key)
        }

        if
            let selected = selectedRemoteRoom,
            isStale(remoteTabsKey(hostId: selected.hostId, sessionName: selected.sessionName)),
            coordinator.viewerConnectionManager?.connection(for: selected.hostId)?.relayClient.workspaceInputState.agentTabMoves != nil {
            selectedRemoteWindowId = nil
            selectedRemoteRoom = nil
            selectedLocalRoomName = nil
            selectedWindow = nil
        }

        for key in seededRemoteSessions where isStale(key) {
            seededRemoteSessions.remove(key)
        }
        for key in seedingRemoteSessions.keys where isStale(key) {
            seedingRemoteSessions.removeValue(forKey: key)
        }
        for key in lastPersistedRemoteLayouts.keys where isStale(key) {
            lastPersistedRemoteLayouts.removeValue(forKey: key)
        }
        // Save-chain task isn't cancelled — let a final write for the just-killed
        // session land before forgetting it (matches the unpair path).
        for key in pendingRemoteLayoutSaves.keys where isStale(key) {
            pendingRemoteLayoutSaves.removeValue(forKey: key)
        }
        // Release the dead session's live tab state (browser `WKWebView`s) so a
        // recreate starts clean — the analogue of the local
        // `roomFileTabsStates` removal.
        for key in remoteRoomTabsStates.keys where isStale(key) {
            remoteRoomTabsStates[key]?.cancelActiveBrowserDownloads()
            remoteRoomTabsStates.removeValue(forKey: key)
        }
    }

    /// Prune any right-side window entries that point at remote terminals
    /// the host has just removed (a window was closed remotely). Without
    /// this, `isSplit` stays true and the right pane shows "No Tab Selected"
    /// forever even though the referenced window is gone.
    private func pruneStaleRemoteRightSideEntries() {
        guard coordinator.remoteRoomStore != nil else { return }
        // GC bookkeeping + tab state for sessions killed on a still-connected
        // host before reconciling the survivors' right-side entries (issue #608).
        pruneStaleRemoteRoomBookkeeping()
        for (key, tabs) in remoteRoomTabsStates {
            let liveWindows = remoteRoomWindows(hostId: key.hostId, sessionName: key.sessionName)
            let liveIds = Set(liveWindows.map(\.stableId))
            let stale = tabs.rightSide.filter {
                if case let .window(id) = $0 {
                    !liveIds.contains(id)
                } else {
                    false
                }
            }
            tabs.rightSide.subtract(stale)
            if let sel = tabs.selectedRight, stale.contains(sel) {
                tabs.selectedRight = nil
            }
            reconcileRemoteRightPaneSelection(
                hostId: key.hostId,
                sessionName: key.sessionName,
                sessionWindows: liveWindows
            )
        }
    }

    /// Keeps the remote right pane's selection coherent with the tabs still
    /// on that side. Mirrors `reconcileRightPaneSelection` for local sessions,
    /// including directory tabs. Auto-collapses the split when every
    /// remaining tab lives on the right pane and the left
    /// section is effectively empty.
    ///
    /// `sessionWindows` is taken as a parameter (rather than read from the
    /// `selectedRemoteRoomWindows` computed property) because the prune
    /// path calls this for every cached session — including background ones —
    /// and the computed property always returns the currently-selected
    /// session's windows.
    private func reconcileRemoteRightPaneSelection(
        hostId: String,
        sessionName: String,
        sessionWindows: [TmuxWindow],
        preferredLeftWindowID: String? = nil,
        userInitiated: Bool = false,
        recordRightSelection: Bool = false
    ) {
        guard coordinator.remoteRoomStore?.hasReceivedState(for: hostId) == true else { return }
        let key = remoteTabsKey(hostId: hostId, sessionName: sessionName)
        guard let tabs = remoteRoomTabsStates[key] else { return }
        let owned = sessionWindows.filter { ownsTerminal(hostID: hostId, windowID: $0.stableId) }
        let ownedIDs = Set(owned.map(\.stableId))
        let shared = coordinator.remoteRoomStore?.sharedTerminalLayout(for: hostId, sessionName: sessionName)
        var restoredLeftWindowID: String?
        if detachedWorkspace == nil, let shared {
            restoredLeftWindowID = tabs.reconcileRemoteRightPaneSelection(
                sharedLayout: shared, sessionWindowIDs: sessionWindows.map(\.stableId), visibleWindowIDs: owned.map(\.stableId),
                userInitiated: userInitiated, recordSelection: recordRightSelection
            )
        } else {
            tabs.rightSide = tabs.rightSide.filter { $0.windowId.map(ownedIDs.contains) ?? true }
            tabs.reconcileRemoteRightPaneSelection(sessionWindowIDs: owned.map(\.stableId), recordSelection: recordRightSelection)
        }
        restoreRemoteLeftWindowSelection(
            hostId: hostId, sessionName: sessionName, sessionWindows: owned, preferredWindowID: preferredLeftWindowID ?? restoredLeftWindowID
        )
        if
            userInitiated, detachedWorkspace == nil,
            let binding = coordinator.viewerConnectionManager?.connection(for: hostId)?
                .relayClient.workspaceInputState.sessionBinding(name: sessionName) {
            let remote = selectedRemoteRoom.flatMap {
                $0.hostId == hostId && $0.sessionName == sessionName ? $0 : nil
            }
                ?? RemoteRoomSelection(hostId: hostId, hostName: hostId, sessionName: sessionName)
            syncRemoteTerminalLayout(remote: remote, inputBinding: binding)
        }
    }

    private func restoreRemoteLeftWindowSelection(
        hostId: String, sessionName: String, sessionWindows: [TmuxWindow], preferredWindowID: String? = nil
    ) {
        // A background session's auto-collapse must not change the visible session's focus.
        if
            let remote = selectedRemoteRoom,
            remote.hostId == hostId, remote.sessionName == sessionName {
            let tabs = remoteRoomTabsStates[remoteTabsKey(hostId: hostId, sessionName: sessionName)]
            let preferred = sessionWindows.first { $0.stableId == preferredWindowID && tabs?.rightSideWindowIds.contains($0.stableId) != true }
            selectedRemoteWindowId = preferred?.id ?? selectedRemoteWindow?.id
            tabs?.repairLeftContent(hasTerminal: selectedRemoteWindow != nil)
        }
    }

    /// Pushes the new window order to the remote host via `MoveTmuxWindows`.
    /// The host swaps stable window identities into the requested order and
    /// pushes a refreshed session state on success.
    private func reorderRemoteWindows(
        hostId: String,
        sessionName: String,
        to newOrder: [String],
        rollbackOrder: [TabDragPayload],
        connection: ViewerConnection
    ) {
        let key = remoteTabsKey(hostId: hostId, sessionName: sessionName)
        guard let tabs = remoteRoomTabsStates[key] else { return }
        let currentWindows = remoteRoomWindows(hostId: hostId, sessionName: sessionName)
        guard let newOrder = TabDragPayload.mergingWindowOrder(newOrder, into: currentWindows.map(\.stableId)) else {
            tabs.tabOrder = rollbackOrder
            tabs.isWindowReorderPending = false
            return
        }
        guard
            newOrder.count == currentWindows.count,
            Set(newOrder).count == newOrder.count,
            Set(newOrder) == Set(currentWindows.map(\.stableId))
        else {
            tabs.tabOrder = rollbackOrder
            tabs.isWindowReorderPending = false
            attachError = "Failed to reorder remote windows: the host window set changed during the drag."
            return
        }
        let selectedStableId = selectedRemoteWindow?.stableId
        let oldSelectedId = selectedRemoteWindowId
        let targetIndices = currentWindows.map(\.windowIndex).sorted()
        let newIndexByStableId = Dictionary(uniqueKeysWithValues: zip(newOrder, targetIndices))
        let targetMapping: [String: String] = Dictionary(uniqueKeysWithValues: currentWindows.compactMap { window -> (String, String)? in
            guard let newIndex = newIndexByStableId[window.stableId] else { return nil }
            return (window.id, "\(sessionName):\(newIndex)")
        })
        let binding = connection.relayClient.workspaceInputState.sessionBinding(name: sessionName)

        Task {
            defer { tabs.isWindowReorderPending = false }
            let result = await connection.relayClient.sendCommand(
                MoveTmuxWindows(sessionName: sessionName, windowIds: newOrder),
                paneId: "",
                inputBinding: binding
            )
            do {
                _ = try binding.expectedPane(current: connection.relayClient.workspaceInputState.sessionBinding(name: sessionName))
            } catch {
                attachError = error.localizedDescription
                return
            }
            if case .success = result {
                tabs.remapWindowIDs(targetMapping)
                guard let selectedStableId else { return }
                // The refreshed session state arrives asynchronously via the
                // WebSocket push, so `selectedRemoteRoomWindows` may still
                // be the pre-move list right after `sendCommand` returns.
                for _ in 0..<20 {
                    guard selectedRemoteRoom?.hostId == hostId, selectedRemoteRoom?.sessionName == sessionName else { return }
                    do {
                        _ = try binding.expectedPane(current: connection.relayClient.workspaceInputState.sessionBinding(name: sessionName))
                    } catch { return }
                    if
                        let refreshed = selectedRemoteRoomWindows.first(where: {
                            $0.sessionName == sessionName && $0.stableId == selectedStableId
                        }) {
                        selectedRemoteWindowId = refreshed.id
                        return
                    }
                    do {
                        try await Task.sleep(for: .milliseconds(100))
                    } catch {
                        return
                    }
                }
                attachError = "Window reordered, but the refreshed host state did not arrive in time."
            } else {
                tabs.tabOrder = TabDragPayload.restoringWindowOrder(
                    from: rollbackOrder,
                    in: tabs.tabOrder
                )
                selectedRemoteWindowId = oldSelectedId
                if case let .failure(error) = result {
                    attachError = "Failed to reorder remote windows: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Reorders the open browser tabs for a remote session.
    private func reorderRemoteBrowserTabs(
        hostId: String,
        sessionName: String,
        to newOrder: [UUID]
    ) {
        let key = remoteTabsKey(hostId: hostId, sessionName: sessionName)
        guard let tabs = remoteRoomTabsStates[key] else { return }
        let indexed = Dictionary(uniqueKeysWithValues: tabs.openBrowserTabs.map { ($0.id, $0) })
        let reordered: [BrowserTab] = newOrder.compactMap { indexed[$0] }
        guard reordered.count == tabs.openBrowserTabs.count else { return }
        tabs.openBrowserTabs = reordered
    }

    /// Resolves the user's choice from the link confirmation dialog: opens the
    /// URL via the chosen path and — depending on `rememberScope` — either
    /// updates the global `settings.browserLinkBehavior` or adds a per-domain
    /// rule via `settings.setBrowserBehavior(_:for:)` so subsequent clicks
    /// skip the prompt for matching URLs.
    private func resolveBrowserURLPrompt(
        _ prompt: PendingBrowserURLPrompt,
        choice: BrowserPromptChoice,
        rememberScope: BrowserPromptRememberScope
    ) {
        let resolved: BrowserLinkBehavior
        switch choice {
        case .inApp:
            let onOpened: ((UUID, UUID?) -> Void)? = prompt.sourceRoomID.map { roomID in
                { openedID, returnedSessionID in
                    let resolvedHostID: UUID? = if let hostID = prompt.sourceHostID {
                        hostID
                    } else if let pairID = prompt.hostId {
                        coordinator.remoteRoomStore?.workspaceCatalogsByHost[pairID]?.scope.hostID
                    } else {
                        coordinator.workspaceRecovery?.hostID
                    }
                    let resolvedSessionID: UUID? = if let sessionID = returnedSessionID ?? prompt.sourceSessionID {
                        sessionID
                    } else if let pairID = prompt.hostId {
                        coordinator.remoteRoomStore?.resourceRoomsByHost[pairID]?.first(where: { $0.name == prompt.sessionName })?.id
                    } else {
                        coordinator.resourceRooms.sessions.first(where: { $0.name == prompt.sessionName })?.id
                    }
                    guard let resolvedHostID, let resolvedSessionID else { return }
                    roomWorkbenchRegistry.state(for: roomID).selectTab(
                        .resource(.init(hostID: resolvedHostID, sessionID: resolvedSessionID, kind: .browser, tabID: openedID))
                    )
                }
            }
            openPaneBrowser(
                hostID: prompt.hostId,
                sessionName: prompt.sessionName,
                paneID: prompt.paneID,
                url: prompt.url,
                expectedSessionID: prompt.sourceSessionID,
                sourceRoomID: prompt.sourceRoomID,
                onOpened: onOpened
            )
            resolved = .alwaysInApp
        case .defaultBrowser:
            @Dependency(URLOpener.self) var urlOpener
            urlOpener.openInDefaultBrowser(prompt.url)
            resolved = .alwaysInDefaultBrowser
        }

        switch rememberScope {
        case .none:
            break
        case .global:
            settings.browserLinkBehavior = resolved
        case let .domain(host):
            settings.setBrowserBehavior(resolved, for: host)
        }
    }

    /// Removes a file tab. If the closed tab was selected, clears the selection.
    ///
    /// When the tab carries an `originWindowId` (set when opened from a
    /// terminal click), the originating terminal is reselected and its file
    /// browser is hidden so the user deterministically lands back on the
    /// terminal rather than the file tree. If the origin window is gone we
    /// still drop the file-browser membership for that id so the content area
    /// doesn't fall back to the tree — the user simply stays on whichever
    /// window is currently selected (or the empty state if none).
    ///
    /// Tabs without an origin (opened from the file browser tree, markdown
    /// suggestions, etc.) keep the legacy fallback so the file tree remains
    /// visible underneath.
    ///
    /// Host catalog removal and private closes share `removeFileTab`; only an
    /// explicit close runs the origin/Fit completion in the requesting scene.
    private func closeOpenFileTab(_ tabId: UUID, sessionName: String) {
        guard let tabs = roomFileTabsStates[sessionName] else { return }
        if tabs.directoryTabs[tabId]?.hostTab != nil {
            guard
                tabs.beginClosingHostFileTab(tabId, onClose: { result in
                    finishLocalFileTabClose(result, sessionName: sessionName)
                }) else { return }
            coordinator.hostFileTabs.close(tabId)
            syncHostFiles(hostID: nil, descriptors: coordinator.hostFileTabs.tabs)
            return
        }
        let folder = resolveFolder(forSession: sessionName)
        let folders = tabs.tabFolders[.file(tabId)]
        let editorKey = tabs.openFileTabs.first { $0.id == tabId && !$0.isDirectory }
            .map(LayoutSnapshotMapper.FileAttributionKey.init)
        if let result = tabs.removeFileTab(tabId) {
            finishLocalFileTabClose(result, sessionName: sessionName)
            if let folder, folders?.contains(folder) != false {
                markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
            }
            if let editorKey {
                for owner in folders ?? Set([folder].compactMap { $0 })
                    where !coordinator.detachedWindows.hasOpenEditor(matching: editorKey, session: sessionName, folder: owner) {
                    mainTabStore.closedEditorPaths[sessionName, default: [:]][owner, default: []].insert(editorKey)
                    if pendingFolderLayouts[sessionName]?[owner] == nil {
                        pendingFolderLayouts[sessionName, default: [:]][owner] = .init(snapshot: .init(), needsSavedLayout: true)
                    }
                }
            }
        }
    }

    private func finishLocalFileTabClose(_ result: RoomFileTabsState.FileTabCloseResult, sessionName: String) {
        defer { reconcileRightPaneSelection(sessionName: sessionName, syncCollapse: true, recordRightSelection: result.wasSelectedRight) }
        guard
            result.wasSelectedLeft, selectedRemoteRoom == nil, currentLocalRoom()?.sessionName == sessionName,
            let tabs = roomFileTabsStates[sessionName] else { return }
        switch result.origin {
        case nil: break
        case let .terminalWindow(windowId):
            restoreFileTabOrigin(windowId: windowId, showGit: false)
        case let .gitTab(windowId):
            restoreFileTabOrigin(windowId: windowId, showGit: true)
        }
        if tabs.selectedFileTabId == nil, tabs.selectedBrowserTabId == nil, !tabs.isGitSelected {
            requestAutomaticTabFit()
        }
    }

    /// On closing the left-pane file tab, returns the left pane to where the tab
    /// was opened from: the origin window's terminal, or — when `showGit` — its
    /// Git tab. Opening a file tab forces file-browser mode, so this undoes that
    /// and reselects the origin window if focus drifted.
    @MainActor
    private func restoreFileTabOrigin(windowId: String, showGit: Bool) {
        // Drop membership unconditionally so the content area falls off the
        // tree even when the origin window is gone (closed/renamed). The
        // entry is otherwise only cleaned up by the panes-change observer,
        // which would briefly keep the tree visible.
        fileBrowserActiveWindowIds.remove(windowId)

        guard
            let originWindow = tmuxService.windows.first(where: { $0.id == windowId }),
            ownsTerminal(hostID: nil, windowID: originWindow.stableId),
            roomFileTabsStates[originWindow.sessionName]?.rightSide.contains(.window(originWindow.stableId)) != true else {
            return
        }
        // Only restore the Git tab for a live window; a gone window falls back
        // to the terminal/default like the terminal-origin case.
        if showGit, roomFileTabsStates[originWindow.sessionName]?.isGitOpen == true {
            roomFileTabsStates[originWindow.sessionName]?.selectLeftGit()
        }
        if selectedWindow?.id != originWindow.id {
            selectedRemoteRoom = nil
            selectedRemoteWindowId = nil
            selectedWindow = originWindow
            Task {
                try? await tmuxService.selectWindow(originWindow.id, expectedWorkspacePane: originWindow.panes.first?.workspaceIdentity)
            }
        }
    }

    // MARK: - Remote Close

    private func requestCloseRemoteWindow(
        _ window: TmuxWindow,
        hostId: String,
        skipArchive: Bool = false,
        archiveNote: String? = nil,
        expectedSourceToken: WorkspaceRoomSourceToken? = nil
    ) {
        let liveSourceToken = coordinator.workspaceRoomStore.captureSourceToken()
        if
            let sourceError = WorkspaceRoomCloseGuard.validateSourceToken(
                expected: expectedSourceToken,
                current: liveSourceToken
            ) {
            attachError = sourceError
            return
        }
        let sourceToken = expectedSourceToken ?? liveSourceToken
        guard ownsTerminal(hostID: hostId, windowID: window.stableId) else { return }
        guard let manager = coordinator.viewerConnectionManager else { return }
        let effectiveWindow: TmuxWindow
        if detachedWorkspace == nil {
            guard
                let visible = remoteRoomWindows(hostId: hostId, sessionName: window.sessionName).first(where: { $0.stableId == window.stableId }),
                !visible.panes.isEmpty else {
                attachError = "This Agent now belongs to a Room and cannot be closed from this folder."
                return
            }
            effectiveWindow = visible
        } else {
            effectiveWindow = window
        }
        let unfilteredWindows = coordinator.remoteRoomStore?.windows(for: hostId).filter { $0.sessionName == effectiveWindow.sessionName } ?? []
        let physicalWindow = unfilteredWindows.first { $0.stableId == effectiveWindow.stableId }
        let sharesWindowWithOtherPanes = (physicalWindow?.panes.count ?? effectiveWindow.panes.count) > effectiveWindow.panes.count
            || physicalWindowHasClaimedPanes(hostID: hostId, sessionName: effectiveWindow.sessionName, windowStableID: effectiveWindow.stableId)
        if sharesWindowWithOtherPanes {
            guard
                effectiveWindow.panes.count == 1,
                let onlyPane = effectiveWindow.panes.first,
                !isPaneClaimedByWorkspaceRoom(hostID: hostId, paneID: onlyPane.workspaceIdentity?.paneID),
                let client = manager.connection(for: hostId)?.relayClient,
                client.hostSupportsWorkspaceRooms else {
                attachError = "This window is shared with an Agent in another Room and cannot be closed as a whole."
                return
            }
            let paneBinding = client.workspaceInputState.binding(paneID: onlyPane.paneId)
            guard case .pane = paneBinding else {
                attachError = "Cannot verify this Agent's pane identity yet. Refresh and try again."
                return
            }
            let target = CloseConfirmation.Target.remotePane(paneID: onlyPane.paneId, window: effectiveWindow, hostId: hostId, binding: paneBinding)
            Task {
                let spec = CheckRunningProcesses(target: .window(effectiveWindow.stableId))
                let result = await manager.sendCommand(spec, paneId: "", hostId: hostId, inputBinding: client.workspaceInputState.windowBinding(target: effectiveWindow.stableId))
                guard coordinator.workspaceRoomStore.captureSourceToken() == sourceToken else {
                    attachError = "Active Room storage changed while closing. Verify Room membership and try again."
                    return
                }
                guard ownsTerminal(hostID: hostId, windowID: effectiveWindow.stableId) else { return }
                guard !isPaneClaimedByWorkspaceRoom(hostID: hostId, paneID: onlyPane.workspaceIdentity?.paneID) else {
                    attachError = "This Agent now belongs to a Room and cannot be closed from this folder."
                    return
                }
                switch result {
                case let .success(response):
                    let processes = (response.runningProcesses ?? []).filter { $0.paneIndex == onlyPane.paneIndex }
                    if processes.isEmpty {
                        performClose(target, skipArchive: skipArchive, archiveNote: archiveNote, expectedSourceToken: sourceToken)
                    } else {
                        closeConfirmation = CloseConfirmation(
                            target: target,
                            runningProcesses: processes,
                            closesLastWindow: false,
                            skipArchive: skipArchive,
                            archiveNote: archiveNote,
                            sourceToken: sourceToken
                        )
                    }
                case let .failure(error):
                    attachError = error.localizedDescription
                }
            }
            return
        }
        let binding = manager.connection(for: hostId)?.relayClient.workspaceInputState.windowBinding(target: window.stableId) ?? .unavailable
        let sessionBinding = manager.connection(for: hostId)?.relayClient.workspaceInputState.sessionBinding(name: window.sessionName) ?? .unavailable
        let target = CloseConfirmation.Target.remoteWindow(window, hostId: hostId, binding: binding)
        Task {
            let spec = CheckRunningProcesses(target: .window(window.stableId))
            let result = await manager.sendCommand(spec, paneId: "", hostId: hostId, inputBinding: binding)
            guard coordinator.workspaceRoomStore.captureSourceToken() == sourceToken else {
                attachError = "Active Room storage changed while closing. Verify Room membership and try again."
                return
            }
            guard ownsTerminal(hostID: hostId, windowID: window.stableId) else { return }
            switch result {
            case let .success(response):
                let processes = response.runningProcesses ?? []
                let liveUnfiltered = coordinator.remoteRoomStore?.windows(for: hostId).filter { $0.sessionName == window.sessionName } ?? []
                let closesSession = liveUnfiltered.count == 1
                    && liveUnfiltered.first?.stableId == window.stableId
                    && !sessionHasClaimedPanes(hostID: hostId, sessionName: window.sessionName)
                    && !hasIndependentResources(hostID: hostId, sessionName: window.sessionName)
                if processes.isEmpty, !closesSession {
                    performClose(target, skipArchive: skipArchive, archiveNote: archiveNote, expectedSourceToken: sourceToken)
                } else {
                    let frozenRemotePaneIDs = Array(Set(window.panes.map(\.paneId))).sorted()
                    closeConfirmation = CloseConfirmation(
                        target: closesSession
                            ? .remoteSession(
                                sessionName: window.sessionName,
                                hostId: hostId,
                                binding: sessionBinding,
                                confirmedPaneIDs: frozenRemotePaneIDs
                            )
                            : target,
                        runningProcesses: processes,
                        closesLastWindow: closesSession,
                        skipArchive: skipArchive,
                        archiveNote: archiveNote,
                        sourceToken: sourceToken
                    )
                }
            case let .failure(error):
                attachError = error.localizedDescription
            }
        }
    }

    private func requestCloseRemoteRoom(_ sessionName: String, hostId: String) {
        let sourceToken = coordinator.workspaceRoomStore.captureSourceToken()
        let binding = coordinator.viewerConnectionManager?.connection(for: hostId)?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
        let resolvedResource = coordinator.viewerConnectionManager?.connection(for: hostId)?.relayClient.resourceRooms.first(where: { $0.name == sessionName })
        let resolvedSessionID = resolvedResource?.id ?? binding.workspaceIdentity?.sessionID
        if sessionHasClaimedPanes(hostID: hostId, sessionID: resolvedSessionID, sessionName: sessionName) {
            attachError = "This folder still contains Agents belonging to a Room and cannot be closed as a whole. Close individual unassigned tabs instead."
            return
        }
        let confirmedPaneIDs: [String] = {
            let panes = coordinator.remoteRoomStore?.panes(for: hostId) ?? []
            let matched: [PaneState] = if let resolvedSessionID {
                panes.filter { $0.workspaceIdentity?.sessionID == resolvedSessionID }
            } else {
                panes.filter { $0.sessionName == sessionName }
            }
            return Array(Set(matched.map(\.paneId))).sorted()
        }()
        if let session = resolvedResource {
            closeConfirmation = .init(
                target: .resourceRoom(session, hostID: hostId, confirmedPaneIDs: confirmedPaneIDs),
                runningProcesses: [],
                sourceToken: sourceToken
            )
            return
        }
        guard let manager = coordinator.viewerConnectionManager else { return }
        let target = CloseConfirmation.Target.remoteSession(
            sessionName: sessionName,
            hostId: hostId,
            binding: binding,
            confirmedPaneIDs: confirmedPaneIDs
        )
        Task {
            let spec = CheckRunningProcesses(target: .session(sessionName))
            let result = await manager.sendCommand(spec, paneId: "", hostId: hostId, inputBinding: binding)
            guard coordinator.workspaceRoomStore.captureSourceToken() == sourceToken else {
                attachError = "Active Room storage changed while closing. Verify Room membership and try again."
                return
            }
            guard !sessionHasClaimedPanes(hostID: hostId, sessionID: binding.workspaceIdentity?.sessionID, sessionName: sessionName) else {
                attachError = "This folder now contains Agents belonging to a Room and cannot be closed as a whole."
                return
            }
            switch result {
            case let .success(response):
                let processes = response.runningProcesses ?? []
                if processes.isEmpty {
                    performClose(target, expectedSourceToken: sourceToken)
                } else {
                    closeConfirmation = CloseConfirmation(
                        target: target,
                        runningProcesses: processes,
                        sourceToken: sourceToken
                    )
                }
            case let .failure(error):
                attachError = error.localizedDescription
            }
        }
    }

    private func performClose(
        _ target: CloseConfirmation.Target,
        skipArchive: Bool = false,
        archiveNote: String? = nil,
        expectedSourceToken: WorkspaceRoomSourceToken? = nil
    ) {
        let frozenSourceToken = expectedSourceToken ?? coordinator.workspaceRoomStore.captureSourceToken()
        Task {
            do {
                if let expectedSourceToken, coordinator.workspaceRoomStore.captureSourceToken() != expectedSourceToken {
                    attachError = "Active Room storage changed while closing. Verify Room membership and try again."
                    return
                }
                let callerSourceKey = frozenSourceToken.sourceKey
                switch target {
                case let .resourceRoom(session, hostID, confirmedPaneIDs):
                    guard !sessionHasClaimedPanes(hostID: hostID, sessionID: session.id, sessionName: session.name) else {
                        attachError = "This folder contains Agents belonging to a Room and cannot be closed as a whole."
                        return
                    }
                    if let hostID, let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient {
                        let supportsArchive = hostSupportsArchivedAgents(hostID: hostID)
                        _ = try await ResourceTabClient.request(
                            .init(
                                sessionID: session.id,
                                operation: .closeSession,
                                skipArchive: (supportsArchive && skipArchive) ? true : nil,
                                expectedPaneIDs: confirmedPaneIDs,
                                workspaceSourceKey: callerSourceKey
                            ),
                            client: client
                        )
                        await client.requestSessionState()
                    } else if hostID == nil {
                        try await coordinator.closeResourceRoom(
                            session,
                            skipArchive: skipArchive,
                            expectedPaneIDs: confirmedPaneIDs,
                            workspaceSourceKey: callerSourceKey,
                            expectedSourceToken: frozenSourceToken
                        )
                    }
                case let .session(sessionName, identity, confirmedPaneIDs):
                    guard !sessionHasClaimedPanes(hostID: nil, sessionID: identity.sessionID, sessionName: sessionName) else {
                        attachError = "This folder contains Agents belonging to a Room and cannot be closed as a whole."
                        return
                    }
                    let guards = coordinator.makeCloseMembershipGuards(
                        callerSourceKey: callerSourceKey,
                        expectedSourceToken: frozenSourceToken
                    ) { [coordinator] authority, snapshot in
                        try coordinator.verifyLocalSessionUnclaimedForClose(
                            sessionID: identity.sessionID,
                            sessionName: sessionName,
                            authority: authority,
                            snapshot: snapshot
                        )
                    }
                    try await guards.refresh()
                    try guards.check()
                    try await tmuxService.killSession(
                        sessionName,
                        expectedWorkspacePane: identity,
                        skipArchive: skipArchive,
                        archiveNote: archiveNote,
                        expectedPaneIDs: confirmedPaneIDs.isEmpty ? nil : confirmedPaneIDs,
                        refreshBeforePhysicalCloseCheck: guards.refresh,
                        beforePhysicalCloseCheck: guards.check
                    )
                    if selectedRemoteRoom == nil, selectedLocalRoomName == sessionName {
                        selectedWindow = nil
                        selectedLocalRoomName = nil
                    }
                case let .window(window, identity):
                    guard ownsTerminal(hostID: nil, windowID: window.stableId) else { return }
                    let liveWindow = tmuxService.windows.first { candidate in
                        if candidate.panes.contains(where: { $0.workspaceIdentity?.windowID == identity.windowID }) {
                            return true
                        }
                        return candidate.sessionName == window.sessionName && candidate.stableId == window.stableId
                    }
                    guard
                        !physicalWindowHasClaimedPanes(
                            hostID: nil,
                            sessionName: window.sessionName,
                            windowStableID: window.stableId,
                            windowID: identity.windowID
                        ),
                        liveWindow.map({ Set($0.panes.map(\.paneId)) == Set(window.panes.map(\.paneId)) }) ?? false else {
                        attachError = "This window changed while closing and cannot be closed as a whole. Reopen the close menu and try again."
                        return
                    }
                    let confirmedWindowPaneIDs = Array(Set(window.panes.map(\.paneId))).sorted()
                    let guards = coordinator.makeCloseMembershipGuards(
                        callerSourceKey: callerSourceKey,
                        expectedSourceToken: frozenSourceToken
                    ) { [coordinator] authority, snapshot in
                        try coordinator.verifyLocalWindowUnclaimedForClose(
                            windowID: identity.windowID,
                            windowTarget: window.stableId,
                            sessionName: window.sessionName,
                            authority: authority,
                            snapshot: snapshot
                        )
                    }
                    try await guards.refresh()
                    try guards.check()
                    try await tmuxService.killWindow(
                        window.stableId,
                        expectedWorkspacePane: identity,
                        skipArchive: skipArchive,
                        archiveNote: archiveNote,
                        expectedPaneCount: window.panes.count,
                        expectedPaneIDs: confirmedWindowPaneIDs,
                        refreshBeforePhysicalCloseCheck: guards.refresh,
                        beforePhysicalCloseCheck: guards.check
                    )
                    // If the closed window was selected, select another window in the session
                    if selectedWindow?.stableId == window.stableId {
                        repairLocalLeftSelection(sessionName: window.sessionName)
                    }
                case let .pane(paneID, window, identity, workspaceRoomID):
                    if let workspaceRoomID {
                        guard
                            let localHostID = coordinator.workspaceRecovery?.hostID,
                            coordinator.workspaceRoomStore.room(id: workspaceRoomID)?.contains(hostID: localHostID, paneID: identity.paneID) == true else {
                            attachError = "This Agent is no longer a member of this Room."
                            return
                        }
                    } else {
                        guard ownsTerminal(hostID: nil, windowID: window.stableId) else { return }
                        guard !isPaneClaimedByWorkspaceRoom(hostID: nil, paneID: identity.paneID) else {
                            attachError = "This Agent now belongs to a Room and cannot be closed from this folder."
                            repairLocalLeftSelection(sessionName: window.sessionName)
                            return
                        }
                    }
                    let guards = coordinator.makeCloseMembershipGuards(
                        callerSourceKey: callerSourceKey,
                        expectedSourceToken: frozenSourceToken
                    ) { [coordinator] authority, snapshot in
                        try coordinator.verifyLocalPaneMembershipForClose(
                            paneID: paneID,
                            paneUUID: identity.paneID,
                            expectedWorkspaceRoomID: workspaceRoomID,
                            requireUnclaimedMembership: workspaceRoomID == nil,
                            authority: authority,
                            snapshot: snapshot
                        )
                    }
                    try await guards.refresh()
                    try guards.check()
                    try await tmuxService.killPane(
                        paneID,
                        expectedWorkspacePane: identity,
                        skipArchive: skipArchive,
                        archiveNote: archiveNote,
                        refreshBeforePhysicalCloseCheck: guards.refresh,
                        beforePhysicalCloseCheck: guards.check
                    )
                    if selectedWindow?.stableId == window.stableId {
                        repairLocalLeftSelection(sessionName: window.sessionName)
                    }
                case let .remoteWindow(window, hostId, binding):
                    guard ownsTerminal(hostID: hostId, windowID: window.stableId) else { return }
                    let liveRemoteWindow = coordinator.remoteRoomStore?.windows(for: hostId).first { candidate in
                        if
                            let windowID = binding.workspaceIdentity?.windowID,
                            candidate.panes.contains(where: { $0.workspaceIdentity?.windowID == windowID }) {
                            return true
                        }
                        return candidate.sessionName == window.sessionName && candidate.stableId == window.stableId
                    }
                    guard
                        !physicalWindowHasClaimedPanes(
                            hostID: hostId,
                            sessionName: window.sessionName,
                            windowStableID: window.stableId,
                            windowID: binding.workspaceIdentity?.windowID
                        ),
                        liveRemoteWindow.map({ Set($0.panes.map(\.paneId)) == Set(window.panes.map(\.paneId)) }) ?? false else {
                        attachError = "This window changed while closing and cannot be closed as a whole. Reopen the close menu and try again."
                        return
                    }
                    guard let manager = coordinator.viewerConnectionManager else { return }
                    let supportsArchive = hostSupportsArchivedAgents(hostID: hostId)
                    let confirmedRemotePaneIDs = Array(Set(window.panes.map(\.paneId))).sorted()
                    let result = await manager.sendCommand(
                        KillTmuxWindow(
                            windowId: window.stableId,
                            skipArchive: (supportsArchive && skipArchive) ? true : nil,
                            archiveNote: supportsArchive ? archiveNote : nil,
                            expectedPaneCount: window.panes.count,
                            expectedPaneIDs: confirmedRemotePaneIDs,
                            workspaceSourceKey: callerSourceKey
                        ),
                        paneId: "",
                        hostId: hostId,
                        inputBinding: binding
                    )
                    if case .success = result {
                        // Select another window if the closed one was selected
                        if selectedRemoteRoom?.hostId == hostId, selectedRemoteWindow?.stableId == window.stableId {
                            let rightIDs = remoteRoomTabsStates[remoteTabsKey(hostId: hostId, sessionName: window.sessionName)]?.rightSideWindowIds ?? []
                            let remaining = selectedRemoteRoomWindows.filter {
                                $0.stableId != window.stableId && ownsTerminal(hostID: hostId, windowID: $0.stableId) && !rightIDs.contains($0.stableId)
                            }
                            selectedRemoteWindowId = remaining.first?.id
                        }
                    } else if case let .failure(error) = result {
                        if !skipArchive, Self.isArchivePersistenceError(error) {
                            pendingArchiveCloseFailure = PendingArchiveCloseFailure(
                                message: error.localizedDescription,
                                target: target,
                                sourceToken: frozenSourceToken
                            )
                        } else {
                            attachError = error.localizedDescription
                        }
                    }
                case let .remotePane(paneID, window, hostId, binding, workspaceRoomID):
                    if let workspaceRoomID {
                        guard
                            let remoteHostID = coordinator.remoteRoomStore?.workspaceCatalogsByHost[hostId]?.scope.hostID,
                            case let .pane(_, _, identity) = binding,
                            coordinator.workspaceRoomStore.room(id: workspaceRoomID)?.contains(hostID: remoteHostID, paneID: identity.paneID) == true else {
                            attachError = "This Agent is no longer a member of this Room."
                            return
                        }
                    } else {
                        guard ownsTerminal(hostID: hostId, windowID: window.stableId) else { return }
                        if case let .pane(_, _, identity) = binding, isPaneClaimedByWorkspaceRoom(hostID: hostId, paneID: identity.paneID) {
                            attachError = "This Agent now belongs to a Room and cannot be closed from this folder."
                            return
                        }
                    }
                    guard let manager = coordinator.viewerConnectionManager else { return }
                    let supportsArchive = hostSupportsArchivedAgents(hostID: hostId)
                    let result = await manager.sendCommand(
                        CloseTerminalTab(
                            sessionName: window.sessionName,
                            windowID: window.stableId,
                            scope: .pane,
                            paneID: paneID,
                            expectedWorkspaceRoomID: workspaceRoomID,
                            requireUnclaimedMembership: workspaceRoomID == nil ? true : nil,
                            workspaceSourceKey: callerSourceKey,
                            skipArchive: (supportsArchive && skipArchive) ? true : nil,
                            archiveNote: supportsArchive ? archiveNote : nil
                        ),
                        paneId: paneID,
                        hostId: hostId,
                        inputBinding: binding
                    )
                    if case .success = result {
                        if selectedRemoteRoom?.hostId == hostId, selectedRemoteWindow?.stableId == window.stableId {
                            let rightIDs = remoteRoomTabsStates[remoteTabsKey(hostId: hostId, sessionName: window.sessionName)]?.rightSideWindowIds ?? []
                            let remaining = selectedRemoteRoomWindows.filter {
                                $0.stableId != window.stableId && ownsTerminal(hostID: hostId, windowID: $0.stableId) && !rightIDs.contains($0.stableId)
                            }
                            selectedRemoteWindowId = remaining.first?.id
                        }
                    } else if case let .failure(error) = result {
                        if !skipArchive, Self.isArchivePersistenceError(error) {
                            pendingArchiveCloseFailure = PendingArchiveCloseFailure(
                                message: error.localizedDescription,
                                target: target,
                                sourceToken: frozenSourceToken
                            )
                        } else {
                            attachError = error.localizedDescription
                        }
                    }
                case let .remoteSession(sessionName, hostId, binding, confirmedPaneIDs):
                    guard !sessionHasClaimedPanes(hostID: hostId, sessionID: binding.workspaceIdentity?.sessionID, sessionName: sessionName) else {
                        attachError = "This folder contains Agents belonging to a Room and cannot be closed as a whole."
                        return
                    }
                    guard let manager = coordinator.viewerConnectionManager else { return }
                    let supportsArchive = hostSupportsArchivedAgents(hostID: hostId)
                    let result = await manager.sendCommand(
                        KillTmuxSession(
                            sessionName: sessionName,
                            skipArchive: (supportsArchive && skipArchive) ? true : nil,
                            archiveNote: supportsArchive ? archiveNote : nil,
                            expectedPaneIDs: confirmedPaneIDs.isEmpty ? nil : confirmedPaneIDs,
                            workspaceSourceKey: callerSourceKey
                        ),
                        paneId: "",
                        hostId: hostId,
                        inputBinding: binding
                    )
                    if case let .failure(error) = result {
                        if !skipArchive, Self.isArchivePersistenceError(error) {
                            pendingArchiveCloseFailure = PendingArchiveCloseFailure(
                                message: error.localizedDescription,
                                target: target,
                                sourceToken: frozenSourceToken
                            )
                        } else {
                            attachError = error.localizedDescription
                        }
                    } else if selectedRemoteRoom?.hostId == hostId, selectedRemoteRoom?.sessionName == sessionName {
                        selectedRemoteWindowId = nil
                        selectedRemoteRoom = nil
                    }
                }
            } catch {
                if !skipArchive, Self.isArchivePersistenceError(error) {
                    pendingArchiveCloseFailure = PendingArchiveCloseFailure(
                        message: error.localizedDescription,
                        target: target,
                        sourceToken: frozenSourceToken
                    )
                } else {
                    attachError = error.localizedDescription
                }
            }
        }
    }

    private static func isArchivePersistenceError(_ error: Error) -> Bool {
        if error is ArchivedAgentStore.StoreError {
            return true
        }
        return ArchivedAgentsWire.isSkippableArchiveCloseError(message: error.localizedDescription)
    }

    private func openSettingsToRemoteAccess() {
        // Set the tab to Remote Access before opening settings
        settings.selectedSettingsTab = .remoteAccess
        NSApp.setActivationPolicy(.regular)
        openSettings()
        MenuBarExtraView.bringAppToFront()
    }

    // MARK: - New Session

    private var localNewRoomPopover: some View {
        NewRoomContent(
            title: "Start in Folder",
            projects: projects,
            isLoadingProjects: isLoadingProjects,
            creatingSelection: creatingSelection,
            onCreate: { request in
                createNewRoom(request: request)
            },
            launchAgents: localLaunchAgents,
            directorySource: localDirectorySource,
            pluginShortName: { coordinator.pluginRegistry?.manifest($0)?.shortName ?? $0 }
        )
    }

    // MARK: - New Session Actions

    private var localDirectorySource: RoomDirectorySource {
        RoomDirectorySource(id: "local", create: { request in
            @Dependency(RoomDirectoryClient.self) var client
            return try await client.create(request)
        }, prepareWorktree: { path in
            try await RoomLaunchPreparation.inspectWorktree(path: path)
        }) { request in
            @Dependency(RoomDirectoryClient.self) var client
            return try await client.list(request)
        }
    }

    private var localLaunchAgents: [RoomLaunchAgent] {
        coordinator.localAgentLaunchAgents()
    }

    private func agentTabConfiguration(
        sessionName: String, hostID: String?, fallbackDirectory: String?, sourcePaneID: String? = nil
    ) -> NewAgentTabConfiguration {
        let store = coordinator.remoteRoomStore
        let connection = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0) }
        let source: RoomDirectorySource
        let agents: [RoomLaunchAgent]
        let reason: String?
        if let hostID {
            agents = store?.launchAgents(for: hostID) ?? []
            source = .remote(
                hostID: hostID,
                connection: connection,
                supportsBrowsing: store?.hostsSupportingDirectoryBrowsing.contains(hostID) == true,
                supportsCreation: store?.hostsSupportingDirectoryCreation.contains(hostID) == true
            )
            reason = agentTabUnavailableReason(hostID: hostID)
        } else {
            agents = localLaunchAgents
            source = localDirectorySource
            reason = nil
        }

        // A right-hand tab or non-active pane may own native keyboard focus.
        // Scope that focus to this Host/session before inheriting its cwd.
        var directory = fallbackDirectory
        if sourcePaneID == nil, let focused = terminalQuickActions.active, focused.isAvailable, focused.hostID == hostID {
            if
                let hostID,
                let pane = store?.paneStates[PaneKey(pairId: hostID, paneId: focused.paneID)],
                pane.sessionName == sessionName {
                directory = pane.currentPath
            } else if
                hostID == nil,
                let pane = tmuxService.panes.first(where: { $0.paneId == focused.paneID && $0.sessionName == sessionName }) {
                directory = pane.currentPath
            }
        }
        let initialDirectory = directory.flatMap { RoomDirectoryPath.isValid($0) ? $0 : nil } ?? "~/"
        let localIdentity = tmuxService.panes.first { $0.sessionName == sessionName && (sourcePaneID == nil || $0.paneId == sourcePaneID) }?.workspaceIdentity
        let remoteBinding = connection?.relayClient.workspaceInputState.sessionBinding(name: sessionName) ?? .unavailable
        return NewAgentTabConfiguration(
            id: .init(hostID: hostID, sessionName: sessionName),
            initialDirectory: initialDirectory,
            agents: agents,
            directorySource: source,
            unavailableReason: reason,
            start: { request in try await createAgentTab(request, hostID: hostID, localIdentity: localIdentity, remoteBinding: remoteBinding) }
        )
    }

    private func agentTabUnavailableReason(hostID: String) -> String? {
        guard let store = coordinator.remoteRoomStore else {
            return "Host is offline. Reconnect before starting an agent."
        }
        return store.agentWindowLaunchUnavailableReason(
            hostID: hostID,
            isConnected: coordinator.viewerConnectionManager?.connection(for: hostID)?.isHostConnected == true
        )
    }

    private func trustAgentHooks(_ pane: PaneState, hostID: String?) {
        guard AgentHookTrustMenu.isReady(pane), let identity = pane.workspaceIdentity else { return }
        let key = "\(hostID ?? "local"):\(pane.paneId)"
        guard approvingHookPanes.insert(key).inserted else { return }
        Task {
            defer { approvingHookPanes.remove(key) }
            do {
                let request = TrustAgentHooks(workspacePane: identity)
                let result: AgentHookTrustResult?
                let refreshed: Bool
                if let hostID {
                    guard let client = coordinator.viewerConnectionManager?.connection(for: hostID)?.relayClient else {
                        throw AgentHookTrustError("Reconnect to the Host to approve hooks.")
                    }
                    let response = try await client.sendCommand(request, paneId: pane.paneId, timeout: 60).get()
                    guard response.success else { throw AgentHookTrustError(response.error ?? "Hook approval failed. Check the terminal before trying again.") }
                    result = response.agentHookTrust
                    refreshed = response.agentHooksRefreshed == true
                } else {
                    result = try await coordinator.handleTrustAgentHooks(request, paneID: pane.paneId)
                    refreshed = request.refreshIfTrusted == true && result == .alreadyTrusted
                }
                hookTrustMessage = "\(pane.sessionName) / \(pane.windowName) · \(pane.paneId)\n\n" + AgentHookTrustMenu.feedbackMessage(for: result, refreshed: refreshed)
            } catch { attachError = error.localizedDescription }
        }
    }

    private func restartingAgentPaneIDs(hostID: String?) -> Set<String> {
        Set(restartingAgents.filter { $0.pairId == (hostID ?? "local") }.map(\.paneId))
    }

    private func agentRestartUnavailableReason(hostID: String, logoutBeforeResume: Bool = false) -> String? {
        let connected = coordinator.viewerConnectionManager?.connection(for: hostID)?.isHostConnected == true
        guard let store = coordinator.remoteRoomStore else {
            return connected ? "Update this Host to exit and resume Agent conversations." : "Host is offline."
        }
        return store.agentRestartUnavailableReason(hostID: hostID, isConnected: connected, logoutBeforeResume: logoutBeforeResume)
    }

    private func restartAgent(_ request: RestartAgentSession, hostID: String?) {
        if request.logoutBeforeResume {
            logoutConfirmation = AgentLogoutConfirmation(request: request) {
                performAgentRestart(request, hostID: hostID)
            }
        } else {
            performAgentRestart(request, hostID: hostID)
        }
    }

    private func performAgentRestart(_ request: RestartAgentSession, hostID: String?) {
        let source = request.source
        let key = PaneKey(pairId: hostID ?? "local", paneId: source.paneID)
        guard restartingAgents.insert(key).inserted else { return }
        let connection = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0) }
        let binding = connection?.relayClient.workspaceInputState.binding(paneID: source.paneID)
        Task {
            defer { restartingAgents.remove(key) }
            do {
                if let hostID {
                    if let reason = agentRestartUnavailableReason(hostID: hostID, logoutBeforeResume: request.logoutBeforeResume) {
                        throw AgentRestartError(reason)
                    }
                    guard let connection else { throw AgentRestartError("Viewer connection is unavailable.") }
                    _ = try await connection.sendCommand(request, paneId: "", timeout: 45, inputBinding: binding ?? .unavailable).get()
                    await connection.relayClient.requestSessionState()
                } else {
                    try await coordinator.restartAgentSession(request)
                }
            } catch { attachError = error.localizedDescription }
        }
    }

    private func hostSupportsAgentHandoff(hostID: String?) -> Bool {
        guard let hostID else { return true }
        return coordinator.remoteRoomStore?.hostsSupportingAgentHandoff.contains(hostID) == true
    }

    private func agentForkUnavailableReason(
        hostID: String,
        requiresDirectory: Bool = false,
        requiresHandoff: Bool = false,
        requiresModelCustomization: Bool = false,
        pluginID: String? = nil
    ) -> String? {
        let isConnected = coordinator.viewerConnectionManager?.connection(for: hostID)?.isHostConnected == true
        guard isConnected else {
            return "Host is offline. Reconnect before forking an Agent."
        }
        guard let store = coordinator.remoteRoomStore else {
            return "Update this Host to fork Agent conversations."
        }
        return store.agentForkUnavailableReason(
            hostID: hostID,
            isConnected: isConnected,
            requiresDirectory: requiresDirectory,
            requiresHandoff: requiresHandoff,
            requiresModelCustomization: requiresModelCustomization,
            pluginID: pluginID
        )
    }

    private func agentForkConfiguration(
        panes: [PaneState],
        hostID: String?,
        focusedPaneID: String? = nil,
        bindToWorkspaceRoomID: UUID? = nil
    ) -> AgentForkConfiguration {
        let resolvedWorkspaceRoomID = bindToWorkspaceRoomID ?? activeWorkspaceRoomID
        let supportsHandoff = hostSupportsAgentHandoff(hostID: hostID)
        let focused = focusedPaneID ?? terminalQuickActions.active.flatMap { $0.hostID == hostID ? $0.paneID : nil }
        let sources = AgentForkConfiguration.orderedSources(
            panes: panes,
            focusedPaneID: focused,
            hostSupportsHandoff: supportsHandoff
        )
        let inputState = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.workspaceInputState }
        let store = coordinator.remoteRoomStore
        let directorySource: RoomDirectorySource? = if let hostID {
            store?.hostsSupportingAgentForkDirectory.contains(hostID) == true ? .remote(
                hostID: hostID,
                connection: coordinator.viewerConnectionManager?.connection(for: hostID),
                supportsBrowsing: store?.hostsSupportingDirectoryBrowsing.contains(hostID) == true,
                supportsCreation: store?.hostsSupportingDirectoryCreation.contains(hostID) == true
            ) : nil
        } else {
            localDirectorySource
        }
        return AgentForkConfiguration(
            sources: sources,
            directorySource: directorySource,
            hostSupportsHandoff: supportsHandoff,
            hostSupportsSameAgentContextFork: hostID.map { store?.hostsSupportingSameAgentContextFork.contains($0) == true } ?? true,
            hostSupportsForkModelCustomization: hostID.map { store?.hostsSupportingAgentForkModelCustomization.contains($0) == true } ?? true,
            hostForkModelCustomizationPluginIDs: hostID.map { store?.forkModelCustomizationPluginIDs(for: $0) ?? [] } ?? ["codex", "claude-code", "antigravity"],
            prepare: { source in
                let includePreview = !source.supportsFork
                if let hostID {
                    if let reason = agentForkUnavailableReason(hostID: hostID) {
                        throw AgentForkError(reason)
                    }
                    guard let connection = coordinator.viewerConnectionManager?.connection(for: hostID) else {
                        throw AgentForkError("Viewer connection is unavailable.")
                    }
                    let response = try await connection.sendCommand(
                        PrepareAgentFork(source: source, includeHandoffPreview: includePreview, awaitModelCatalog: false),
                        paneId: "",
                        timeout: PrepareAgentFork.commandTimeout,
                        inputBinding: inputState?.binding(paneID: source.paneID) ?? .unavailable
                    ).get()
                    guard let preparation = response.forkPreparation else { throw AgentForkError("Host returned no Fork preparation.") }
                    return preparation
                }
                return try await coordinator.prepareAgentFork(source, includeHandoffPreview: includePreview, awaitModelCatalog: false)
            },
            prepareHandoffPreview: { source in
                if let hostID {
                    if let reason = agentForkUnavailableReason(hostID: hostID) {
                        throw AgentForkError(reason)
                    }
                    guard let connection = coordinator.viewerConnectionManager?.connection(for: hostID) else {
                        throw AgentForkError("Viewer connection is unavailable.")
                    }
                    let response = try await connection.sendCommand(
                        PrepareAgentFork(source: source, includeHandoffPreview: true, awaitModelCatalog: false),
                        paneId: "",
                        timeout: PrepareAgentFork.commandTimeout,
                        inputBinding: inputState?.binding(paneID: source.paneID) ?? .unavailable
                    ).get()
                    guard let preparation = response.forkPreparation else { throw AgentForkError("Host returned no Fork preparation.") }
                    return preparation
                }
                return try await coordinator.prepareAgentFork(source, includeHandoffPreview: true, awaitModelCatalog: false)
            },
            prepareSourceModelCatalog: { source in
                if let hostID {
                    if let reason = agentForkUnavailableReason(hostID: hostID) {
                        throw AgentForkError(reason)
                    }
                    guard let connection = coordinator.viewerConnectionManager?.connection(for: hostID) else {
                        throw AgentForkError("Viewer connection is unavailable.")
                    }
                    let response = try await connection.sendCommand(
                        PrepareAgentFork(source: source, includeHandoffPreview: false, awaitModelCatalog: true),
                        paneId: "",
                        timeout: PrepareAgentFork.commandTimeout,
                        inputBinding: inputState?.binding(paneID: source.paneID) ?? .unavailable
                    ).get()
                    guard let preparation = response.forkPreparation else { throw AgentForkError("Host returned no Fork preparation.") }
                    return preparation
                }
                return try await coordinator.prepareAgentFork(source, includeHandoffPreview: false, awaitModelCatalog: true)
            },
            fork: { request in _ = try await createAgentFork(request, hostID: hostID, inputState: inputState, bindToWorkspaceRoomID: resolvedWorkspaceRoomID) }
        )
    }

    @discardableResult
    private func createAgentFork(
        _ request: ForkAgentSession,
        hostID: String?,
        inputState: ViewerWorkspaceInputState?,
        besideSource: Bool = false,
        quickForkOrigin: QuickForkOrigin? = nil,
        quickForkRequestID: UUID? = nil,
        bindToWorkspaceRoomID: UUID? = nil
    ) async throws -> AgentForkPresentationOutcome {
        guard !isCreatingAgentTab else { throw AgentForkError("An Agent tab is already being created. Please wait.") }
        if quickForkOrigin == nil {
            recordUserTabSelection()
        }
        isCreatingAgentTab = true
        defer { isCreatingAgentTab = false }
        let isReturningToExistingHandoff = request.returnToHandoffID != nil
        let initialNavigationRevision = quickForkUserNavigationRevision
        let initialRoomSelection: (left: AgentID?, right: AgentID?, focused: WorkspaceRoomWorkbenchState.SplitSide)? = bindToWorkspaceRoomID.map { rid in
            let state = roomWorkbenchRegistry.state(for: rid)
            return (state.selectedLeftAgentID, state.selectedRightAgentID, state.focusedSide)
        }
        func shouldPreserveQuickForkFocus(roomID: UUID, navigatedBeforeBind: Bool) -> Bool {
            guard quickForkOrigin != nil else { return false }
            if navigatedBeforeBind || coordinator.activeWorkspaceMode != .room(roomID) {
                return true
            }
            if quickForkUserNavigationRevision != initialNavigationRevision {
                return true
            }
            if let initial = initialRoomSelection {
                let state = roomWorkbenchRegistry.state(for: roomID)
                if state.selectedLeftAgentID != initial.left || state.selectedRightAgentID != initial.right || state.focusedSide != initial.focused {
                    return true
                }
            }
            if let quickForkRequestID, quickForkTracking?.requestID == quickForkRequestID {
                quickForkTracking?.observe(currentQuickForkInteractionSnapshot())
                return quickForkTracking?.didUserInterrupt == true
            }
            return false
        }
        func presentExistingHandoffReturn(paneID: String, hostID: String?) -> AgentForkPresentationOutcome {
            let pane = hostID.flatMap { coordinator.remoteRoomStore?.paneState(for: paneID, hostId: $0) }
                ?? (hostID == nil ? windowManager.paneStates[paneID] : nil)
            if
                let pane,
                let paneUUID = pane.workspaceIdentity?.paneID {
                let hostUUID: UUID? = if let hostID {
                    coordinator.remoteRoomStore?.workspaceCatalogsByHost[hostID]?.scope.hostID
                } else {
                    coordinator.workspaceRecovery?.hostID
                }
                if let hostUUID, let ownerRoom = coordinator.workspaceRoomStore.room(containing: AgentID(hostID: hostUUID, paneID: paneUUID)) {
                    let state = roomWorkbenchRegistry.state(for: ownerRoom.id)
                    state.select(AgentID(hostID: hostUUID, paneID: paneUUID), on: nil)
                    coordinator.activeWorkspaceMode = .room(ownerRoom.id)
                    return .presentedForeground
                }
                showSourcePane(pane, hostID: hostID)
            }
            return .presentedForeground
        }
        let paneID: String
        if let hostID {
            if
                let reason = agentForkUnavailableReason(
                    hostID: hostID,
                    requiresDirectory: request.workingDirectory != nil,
                    requiresHandoff: request.isCrossAgentHandoff,
                    requiresModelCustomization: request.usesForkModelCustomization,
                    pluginID: request.source.pluginID
                ) {
                throw AgentForkError(reason)
            }
            guard let connection = coordinator.viewerConnectionManager?.connection(for: hostID) else {
                throw AgentForkError("Viewer connection is unavailable.")
            }
            let sessionBinding = inputState?.sessionBinding(name: request.source.sessionName) ?? .unavailable
            let response = try await connection.sendCommand(request, paneId: "", timeout: ForkAgentSession.commandTimeout, inputBinding: inputState?.binding(paneID: request.source.paneID) ?? .unavailable).get()
            guard let newPane = response.paneId else { throw AgentForkError("Host returned no new pane. Check its tabs before retrying.") }
            paneID = newPane
            if isReturningToExistingHandoff {
                await connection.relayClient.requestSessionState()
                return presentExistingHandoffReturn(paneID: paneID, hostID: hostID)
            }
            if quickForkOrigin != nil {
                let scope = quickForkScope(hostID: hostID, source: request.source)
                coordinator.detachedWindows.quickForkWindowGuard.recordCreatedPane(
                    hostID: scope.hostID,
                    sessionName: scope.sessionName,
                    serverID: scope.serverID,
                    sessionID: scope.sessionID,
                    paneID: paneID
                )
            }
            let actualSessionName = response.sessionName ?? request.source.sessionName
            let routedToDirectorySession = actualSessionName != request.source.sessionName
                || request.worktree != nil
                || request.workingDirectory != nil
            await connection.relayClient.requestSessionState()
            var disconnectedDuringRoomBind = false
            for _ in 0..<PaneSurfaceRetry.attempts {
                if bindToWorkspaceRoomID != nil, !connection.isHostConnected {
                    disconnectedDuringRoomBind = true
                    break
                }
                if !routedToDirectorySession {
                    _ = try sessionBinding.expectedPane(current: connection.relayClient.workspaceInputState.sessionBinding(name: request.source.sessionName))
                }
                if
                    let window = coordinator.remoteRoomStore?.windows(for: hostID).first(where: {
                        (response.sessionName != nil ? $0.sessionName == actualSessionName : (routedToDirectorySession || $0.sessionName == request.source.sessionName))
                            && $0.panes.contains(where: { $0.paneId == paneID })
                    }) {
                    if let bindToWorkspaceRoomID {
                        if
                            let hostUUID = coordinator.remoteRoomStore?.workspaceCatalogsByHost[hostID]?.scope.hostID
                            ?? response.createdPaneScope?.hostID,
                            let paneState = window.panes.first(where: { $0.paneId == paneID }),
                            let identity = paneState.workspaceIdentity,
                            {
                                if routedToDirectorySession {
                                    let expectedServer = response.createdPaneScope?.serverID ?? request.source.workspaceIdentity?.serverID
                                    let serverMatches = expectedServer.map { identity.serverID == $0 } ?? true
                                    let distinctPane = request.source.workspaceIdentity.map { identity.paneID != $0.paneID } ?? true
                                    let sessionMatches = response.sessionName.map { paneState.sessionName == $0 } ?? true
                                    return serverMatches && distinctPane && sessionMatches
                                }
                                return request.source.workspaceIdentity.map { identity.isSameSession(as: $0) && identity.paneID != $0.paneID } ?? true
                            }() {
                            let displayName = paneState.windowName.isEmpty ? paneState.sessionName : paneState.windowName
                            let navigatedBeforeBind = quickForkOrigin != nil && coordinator.activeWorkspaceMode != .room(bindToWorkspaceRoomID)
                            let didPreserveFocus = await bindCreatedAgentToWorkspaceRoom(
                                hostID: hostUUID,
                                paneID: identity.paneID,
                                displayName: displayName,
                                roomID: bindToWorkspaceRoomID,
                                openInRightSplit: besideSource || (quickForkOrigin != nil && settings.openQuickForkInSplit),
                                shouldPreserveUserFocus: {
                                    shouldPreserveQuickForkFocus(roomID: bindToWorkspaceRoomID, navigatedBeforeBind: navigatedBeforeBind)
                                }
                            )
                            return didPreserveFocus ? .createdInBackground : .presentedForeground
                        }
                        await connection.relayClient.requestSessionState()
                        try await Task.sleep(for: PaneSurfaceRetry.delay)
                        continue
                    }
                    let existingPaneForPresentation: String? = if window.sessionName != request.source.sessionName {
                        paneID
                    } else {
                        nil
                    }
                    return presentAgentFork(
                        windowID: window.stableId,
                        source: request.source,
                        hostID: hostID,
                        besideSource: besideSource,
                        quickForkOrigin: quickForkOrigin,
                        quickForkRequestID: quickForkRequestID,
                        existingPaneID: existingPaneForPresentation
                    )
                }
                try await Task.sleep(for: PaneSurfaceRetry.delay)
            }
            if disconnectedDuringRoomBind {
                attachError = "Fork created on its Host, but connection was interrupted before its pane identity was received. Reconnect and move it into this Room."
                return .notVisibleYet
            }
        } else {
            let (createdPaneID, forkReceipt) = try await coordinator.forkAgentSessionResult(request)
            paneID = createdPaneID
            if isReturningToExistingHandoff {
                return presentExistingHandoffReturn(paneID: paneID, hostID: nil)
            }
            if quickForkOrigin != nil {
                let scope = quickForkScope(hostID: nil, source: request.source)
                coordinator.detachedWindows.quickForkWindowGuard.recordCreatedPane(
                    hostID: scope.hostID,
                    sessionName: forkReceipt?.sessionName ?? scope.sessionName,
                    serverID: forkReceipt?.serverID ?? scope.serverID,
                    sessionID: scope.sessionID,
                    paneID: paneID
                )
            }
            guard let identity = request.source.workspaceIdentity else {
                throw AgentForkError("The folder changed while creating the Fork. Select the restored folder.")
            }
            let routedToDirectorySession = forkReceipt?.routedToDirectorySession == true
                || (forkReceipt != nil && forkReceipt?.sessionName != request.source.sessionName)
            let identityOutcome = await PaneSurfaceRetry.localPaneIdentity(
                for: paneID,
                serverID: forkReceipt?.serverID ?? identity.serverID,
                expectedSession: routedToDirectorySession ? nil : identity,
                expectedSessionName: routedToDirectorySession ? forkReceipt?.sessionName : nil,
                excludedPaneID: identity.paneID,
                windows: { tmuxService.windows },
                paneIdentity: { window, targetPaneID in
                    window.panes.first(where: { $0.paneId == targetPaneID })?.workspaceIdentity
                        ?? windowManager.paneStates[targetPaneID]?.workspaceIdentity
                },
                refresh: { _ = await tmuxService.refreshPanes() }
            )
            switch identityOutcome {
            case let .resolved(window, resolvedIdentity):
                if let bindToWorkspaceRoomID {
                    guard let hostUUID = coordinator.workspaceRecovery?.hostID else {
                        attachError = "Fork created on this Mac, but its pane identity was not received in time. Move it into this Room."
                        return .notVisibleYet
                    }
                    let paneState = windowManager.paneStates[paneID]
                    let displayName = (paneState?.windowName.isEmpty == false ? paneState?.windowName : nil)
                        ?? (window.windowName.isEmpty ? window.sessionName : window.windowName)
                    let navigatedBeforeBind = quickForkOrigin != nil && coordinator.activeWorkspaceMode != .room(bindToWorkspaceRoomID)
                    let didPreserveFocus = await bindCreatedAgentToWorkspaceRoom(
                        hostID: hostUUID,
                        paneID: resolvedIdentity.paneID,
                        displayName: displayName,
                        roomID: bindToWorkspaceRoomID,
                        openInRightSplit: besideSource || (quickForkOrigin != nil && settings.openQuickForkInSplit),
                        shouldPreserveUserFocus: {
                            shouldPreserveQuickForkFocus(roomID: bindToWorkspaceRoomID, navigatedBeforeBind: navigatedBeforeBind)
                        }
                    )
                    return didPreserveFocus ? .createdInBackground : .presentedForeground
                }
                let existingPaneForPresentation: String? = if window.sessionName != request.source.sessionName {
                    paneID
                } else {
                    nil
                }
                return presentAgentFork(
                    windowID: window.stableId,
                    source: request.source,
                    hostID: nil,
                    besideSource: besideSource,
                    quickForkOrigin: quickForkOrigin,
                    quickForkRequestID: quickForkRequestID,
                    existingPaneID: existingPaneForPresentation
                )
            case .sessionChanged:
                throw AgentForkError("The folder changed while creating the Fork. Select the restored folder.")
            case .identityMissing:
                if bindToWorkspaceRoomID != nil {
                    attachError = "Fork created on this Mac, but its pane identity was not received in time. Move it into this Room."
                    return .notVisibleYet
                }
                throw AgentForkError("The folder changed while creating the Fork. Select the restored folder.")
            case .windowNotFound:
                break
            }
        }
        if bindToWorkspaceRoomID != nil {
            attachError = "Fork created, but its pane identity was not received in time. Move it into this Room."
        } else {
            attachError = "Fork created but not visible yet. Select its tab when it appears; do not create another Fork."
        }
        return .notVisibleYet
    }

    @discardableResult
    private func presentAgentFork(
        windowID: String,
        source: AgentForkSource,
        hostID: String?,
        besideSource: Bool,
        quickForkOrigin: QuickForkOrigin? = nil,
        quickForkRequestID: UUID? = nil,
        existingPaneID: String? = nil
    ) -> AgentForkPresentationOutcome {
        if let existingPaneID {
            let pane = hostID.flatMap { coordinator.remoteRoomStore?.paneState(for: existingPaneID, hostId: $0) }
                ?? (hostID == nil ? windowManager.paneStates[existingPaneID] : nil)
            if let pane {
                showSourcePane(pane, hostID: hostID)
            }
            return .presentedForeground
        }

        if let origin = quickForkOrigin {
            recordRecentQuickForkWindow(hostID: hostID, source: source, windowID: windowID, requestID: quickForkRequestID)
            let snapshot = currentQuickForkInteractionSnapshot()
            if let quickForkRequestID, quickForkTracking?.requestID == quickForkRequestID {
                quickForkTracking?.observe(snapshot)
            }
            let didUserInterrupt = quickForkRequestID.flatMap {
                quickForkTracking?.requestID == $0 ? quickForkTracking?.didUserInterrupt : nil
            } ?? false
            if let quickForkRequestID, quickForkTracking?.requestID == quickForkRequestID {
                quickForkTracking?.isInFlight = false
            }
            let live = currentQuickForkLiveState(for: origin, snapshot: snapshot)
            let createdOwnerID = coordinator.detachedWindows.owner(hostID: hostID, windowID: windowID)
            let returnedToMain = coordinator.detachedWindows.quickForkWindowGuard.wasExplicitlyReturnedToMain(
                requestID: quickForkRequestID,
                hostID: hostID,
                windowID: windowID
            )
            let resolution = origin.resolveOwnership(
                currentWorkspaceID: detachedWorkspace?.id,
                createdWindowOwnerID: createdOwnerID,
                wasExplicitlyReturnedToMain: returnedToMain,
                live: live,
                didUserInterrupt: didUserInterrupt
            )
            switch resolution {
            case .claimedElsewhere:
                return .createdInBackground
            case let .proceed(decision, needsAdoption):
                if needsAdoption {
                    let adopted = adoptCreatedWindow(
                        hostID: hostID,
                        windowID: windowID,
                        select: decision.selectsDetachedWindow,
                        onlyIfUnowned: true
                    )
                    guard adopted else { return .createdInBackground }
                } else if
                    let detachedWorkspace,
                    decision.selectsDetachedWindow,
                    let target = DetachedTerminalTarget(hostID: hostID, windowID: windowID) {
                    detachedWorkspace.select(target)
                }
                switch decision {
                case .background:
                    return .createdInBackground
                case .foregroundLeftTab:
                    selectTerminalWindow(stableId: windowID)
                    return .presentedForeground
                case .foregroundRightTab:
                    let tabs = tabStore.tabs(hostID: hostID, session: source.sessionName)
                    if detachedWorkspace == nil {
                        if let hostID {
                            let members = remoteRoomWindows(hostId: hostID, sessionName: source.sessionName).map(\.stableId)
                            tabs.placeRemoteTerminal(windowID, onRight: true, sessionWindowIDs: members)
                            tabs.selectRemoteRightTerminal(windowID)
                        } else {
                            recordUserTabSelection(onRight: true)
                            placeLocalTerminal(windowID, onRight: true, sessionName: source.sessionName, tabs: tabs)
                        }
                    }
                    tabs.showForkOnRight(forkWindowID: windowID)
                    focusRightTerminal(windowID)
                    return .presentedForeground
                case .foregroundSplitBesideSource:
                    presentForkSplitBesideSource(windowID: windowID, source: source, hostID: hostID)
                    return .presentedForeground
                }
            }
        }

        // A whole-window selection callback would replace the split's left source.
        adoptCreatedWindow(hostID: hostID, windowID: windowID, select: !besideSource)
        guard
            selectedRemoteRoom?.hostId == hostID,
            (selectedRemoteRoom?.sessionName ?? currentLocalRoomName) == source.sessionName else {
            return .createdInBackground
        }
        guard besideSource else {
            selectTerminalWindow(stableId: windowID)
            return .presentedForeground
        }
        guard ownsTerminal(hostID: hostID, windowID: source.windowID) else {
            return .createdInBackground
        }
        presentForkSplitBesideSource(windowID: windowID, source: source, hostID: hostID)
        return .presentedForeground
    }

    private func presentForkSplitBesideSource(windowID: String, source: AgentForkSource, hostID: String?) {
        let tabs = tabStore.tabs(hostID: hostID, session: source.sessionName)
        if detachedWorkspace == nil {
            if let hostID {
                let members = remoteRoomWindows(hostId: hostID, sessionName: source.sessionName).map(\.stableId)
                tabs.placeRemoteTerminal(source.windowID, onRight: false, sessionWindowIDs: members)
                tabs.placeRemoteTerminal(windowID, onRight: true, sessionWindowIDs: members)
            } else {
                recordUserTabSelection(onRight: false)
                placeLocalTerminal(source.windowID, onRight: false, sessionName: source.sessionName, tabs: tabs)
                recordUserTabSelection(onRight: true)
                placeLocalTerminal(windowID, onRight: true, sessionName: source.sessionName, tabs: tabs)
            }
        }
        tabs.showForkSplit(sourceWindowID: source.windowID, forkWindowID: windowID)
        selectTerminalWindow(stableId: source.windowID)
        tabs.isRightPaneFocused = true
        if hostID != nil, detachedWorkspace == nil {
            tabs.recordRemoteSplitRatio(0.5)
        }
        focusRightTerminal(windowID)
    }

    private func createAgentTab(_ request: CreateTmuxWindow, hostID: String?, localIdentity: WorkspacePaneIdentity?, remoteBinding: ViewerWorkspaceInputBinding) async throws {
        let resourceID = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0)?.relayClient.resourceRooms.first { $0.name == request.sessionName }?.id }
            ?? (hostID == nil ? coordinator.resourceRooms.sessions.first { $0.name == request.sessionName }?.id : nil)
        let request = request.inResourceSession(resourceID)
        guard !isCreatingAgentTab else {
            throw NewAgentTabConfiguration.LaunchError("An Agent tab is already being created. Please wait.")
        }
        guard let pluginID = request.pluginID else {
            throw NewAgentTabConfiguration.LaunchError("Choose an Agent before starting.")
        }
        recordUserTabSelection()
        isCreatingAgentTab = true
        defer { isCreatingAgentTab = false }

        if let hostID {
            // Recheck after the popover opened: a disconnect/downgrade must not
            // turn the optional plugin field into an ordinary shell request.
            if let reason = agentTabUnavailableReason(hostID: hostID) {
                throw NewAgentTabConfiguration.LaunchError(reason)
            }
            guard let connection = coordinator.viewerConnectionManager?.connection(for: hostID) else {
                throw NewAgentTabConfiguration.LaunchError("Viewer connection is unavailable.")
            }
            let response = try await connection.sendCommand(request, paneId: "", inputBinding: remoteBinding).get()
            guard let paneID = response.paneId else {
                throw NewAgentTabConfiguration.LaunchError("Host returned no new pane. Check its tabs before retrying.")
            }
            if let initialization = response.agentModelShortcuts {
                coordinator.agentModelPreferences.initialize(initialization, hostID: hostID)
            }
            await connection.relayClient.requestSessionState()
            let targetSessionName = response.sessionName ?? request.sessionName
            let routedToDirectorySession = targetSessionName != request.sessionName
            for _ in 0..<PaneSurfaceRetry.attempts {
                if resourceID == nil && !routedToDirectorySession {
                    _ = try remoteBinding.expectedPane(current: connection.relayClient.workspaceInputState.sessionBinding(name: request.sessionName))
                }
                let windows = coordinator.remoteRoomStore?.windows(for: hostID) ?? []
                if let window = windows.first(where: { $0.sessionName == targetSessionName && $0.panes.contains(where: { $0.paneId == paneID }) }) {
                    adoptCreatedWindow(hostID: hostID, windowID: window.stableId)
                    if routedToDirectorySession {
                        let hostName = settings.pairedHosts.first(where: { $0.id == hostID })?.displayName ?? hostID
                        selectRemoteRoom(.init(hostId: hostID, hostName: hostName, sessionName: targetSessionName))
                        selectTerminalWindow(stableId: window.stableId)
                    } else if selectedRemoteRoom?.hostId == hostID && selectedRemoteRoom?.sessionName == request.sessionName {
                        selectTerminalWindow(stableId: window.stableId)
                    }
                    return
                }
                try await Task.sleep(for: PaneSurfaceRetry.delay)
            }
        } else {
            guard localIdentity != nil || resourceID != nil else { throw NewAgentTabConfiguration.LaunchError("Room identity is not available yet. Reopen this dialog after discovery.") }
            let created = try await TmuxWindowCreation.createWithResolvedProvider(
                request, core: coordinator.pluginRegistry?.core(pluginID), tmux: tmuxService, expectedWorkspacePane: localIdentity
            )
            let paneID = created.paneID
            let shortcutDefaults = coordinator.newAgentModelShortcuts(
                pluginID: pluginID,
                providerID: created.resolvedProviderID,
                workingDirectory: request.workingDirectory
            )
            let captured = try? await tmuxService.captureWorkspacePane(target: paneID)
            if let captured {
                coordinator.agentModelPreferences.initialize(.init(pane: captured.identity, defaults: shortcutDefaults), hostID: "local")
                await coordinator.connectedViewerManager?.pushSessionStateToAll()
            }
            let window = await PaneSurfaceRetry.localWindow(
                containing: paneID,
                windows: { tmuxService.windows },
                refresh: { _ = await tmuxService.refreshPanes() }
            )
            if let window {
                let routedToDirectorySession = window.sessionName != request.sessionName
                if !routedToDirectorySession {
                    guard
                        window.panes.contains(where: { pane in
                            if let localIdentity {
                                return pane.workspaceIdentity?.isSameSession(as: localIdentity) == true
                            }
                            return pane.workspaceIdentity?.sessionID == resourceID
                        }) else {
                        throw NewAgentTabConfiguration.LaunchError("The folder changed while creating the Agent. Select the restored folder.")
                    }
                }
                adoptCreatedWindow(hostID: nil, windowID: window.stableId)
                coordinator.recordRoomUserInteraction(
                    paneID: paneID,
                    sessionName: window.sessionName,
                    sessionID: captured?.identity.sessionID ?? localIdentity?.sessionID ?? resourceID
                )
                if routedToDirectorySession, let targetRoom = tmuxService.sessions.first(where: { $0.sessionName == window.sessionName }) {
                    selectLocalRoom(targetRoom)
                    selectTerminalWindow(stableId: window.stableId)
                } else if currentLocalRoom()?.sessionName == request.sessionName {
                    selectTerminalWindow(stableId: window.stableId)
                }
                return
            }
        }
        // Creation already succeeded. Dismiss rather than offering a retry that
        // would launch a second agent just because the state push was delayed.
        attachError = "Agent tab created but not visible yet. Select it from the tab bar when it appears; do not launch it again."
    }

    private func loadProjects(showLoadingIndicator: Bool = true) async {
        if showLoadingIndicator {
            isLoadingProjects = true
        }
        projects = await coordinator.scanProjects()
        if showLoadingIndicator {
            isLoadingProjects = false
        }
    }

    /// Calculates optimal terminal dimensions based on available detail pane space.
    ///
    /// Uses the current font settings to determine character cell size and calculates
    /// how many columns and rows fit in the available space, accounting for UI padding.
    ///
    /// When the detail area is split between a left and right pane (issue #498),
    /// callers pass the rendered width of the specific pane via `widthOverride`
    /// so the terminal is resized to fit its half — not the full detail width.
    ///
    /// - Parameter widthOverride: Effective rendered width to use instead of
    ///   the full `detailPaneSize.width`. Pass `nil` for the unsplit layout.
    /// - Returns: A tuple of (columns, rows) for the terminal dimensions
    private func calculateOptimalTerminalDimensions(widthOverride: CGFloat? = nil) -> (columns: Int, rows: Int) {
        let effectiveWidth = widthOverride ?? detailPaneSize.width

        // Guard against uninitialized or invalid size
        guard effectiveWidth >= 100, detailPaneSize.height >= 100 else {
            return (columns: 120, rows: 40)
        }

        // Calculate cell size using current font settings
        let cellSize = FontMetrics.calculateCellSize(
            fontName: settings.fontName,
            fontSize: CGFloat(settings.fontSize)
        )

        // Horizontal padding: SwiftTerm scroller buffer
        let horizontalPadding = FontMetrics.horizontalBuffer

        // Vertical padding: window tab bar (~30px) + status bar (~28px) + some buffer for spacing
        let verticalPadding: CGFloat = 30 + (settings.showStatusBar ? 40 : 10)

        // Calculate available content area
        let availableWidth = max(0, effectiveWidth - horizontalPadding)
        let availableHeight = max(0, detailPaneSize.height - verticalPadding)

        // Apply reasonable bounds
        // Minimum: 80x24 (standard terminal size)
        // Maximum: 300x100 (prevent unreasonably large terminals)
        let columns = max(80, min(300, Int(availableWidth / cellSize.width)))
        let rows = max(24, min(100, Int(availableHeight / cellSize.height)))

        return (columns, rows)
    }

    /// Returns the rendered width for a visible terminal in the current CtrlX
    /// layout. `nil` means the terminal owns the full detail width.
    private func effectiveTerminalWidth(
        tabs: RoomFileTabsState?,
        windowId: String
    ) -> CGFloat? {
        guard let tabs, tabs.isSplit else { return nil }
        let isOnRight = tabs.rightSide.contains(.window(windowId))
        let ratio = isOnRight ? (1 - tabs.splitRatio) : tabs.splitRatio
        return max(0, detailPaneSize.width * ratio - SplitLayout.dividerWidth / 2)
    }

    /// Equatable snapshot of the currently selected session's split layout,
    /// used as the source for `.onChange(of:)` so shared layout publication
    /// fires for every split membership/selection change.
    /// Returns `nil` when nothing is selected so `.onChange` still fires on
    /// the first non-nil transition.
    private var currentSessionSplitSignal: SplitSignal? {
        if
            let sessionName = currentLocalRoomName,
            let tabs = roomFileTabsStates[sessionName] {
            return splitSignal(from: tabs)
        }
        if let remote = selectedRemoteRoom {
            let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
            guard let tabs = remoteRoomTabsStates[key] else { return nil }
            return splitSignal(from: tabs)
        }
        return nil
    }

    private func splitSignal(from tabs: RoomFileTabsState) -> SplitSignal {
        let rightWindowId: String? = {
            if case let .window(id) = tabs.selectedRight {
                return id
            }
            return nil
        }()
        return SplitSignal(
            isSplit: tabs.isSplit,
            splitRatio: tabs.splitRatio,
            rightWindowIds: tabs.rightSideWindowIds.sorted(),
            selectedRightWindowId: rightWindowId,
            remoteTerminalPlacements: tabs.remoteTerminalPlacements,
            pendingRemoteTerminalOrder: tabs.pendingRemoteTerminalOrder,
            explicitRemoteLeftTerminalID: tabs.explicitRemoteLeftTerminalID,
            explicitRemoteRightTerminalID: tabs.explicitRemoteRightTerminalID
        )
    }

    /// Equatable bundle of split-view state used to drive `.onChange(of:)`.
    private struct SplitSignal: Equatable {
        let isSplit: Bool
        let splitRatio: CGFloat
        /// Stable ordering avoids Set iteration noise while still observing a
        /// non-selected terminal moving across the divider.
        let rightWindowIds: [String]
        let selectedRightWindowId: String?
        let remoteTerminalPlacements: [String: Bool]
        let pendingRemoteTerminalOrder: [String]?
        let explicitRemoteLeftTerminalID: String?
        let explicitRemoteRightTerminalID: String?
    }

    // MARK: - Shared Terminal Layout

    private var selectedLocalSharedTerminalLayout: SharedTerminalLayout? {
        guard
            let sessionName = currentLocalRoomName,
            !windowManager.sharedLayoutsAwaitingFolder.contains(sessionName) else { return nil }
        return windowManager.sharedTerminalLayouts[sessionName]
    }

    private var selectedRemoteSharedTerminalLayout: SharedTerminalLayout? {
        guard let remote = selectedRemoteRoom else { return nil }
        return coordinator.remoteRoomStore?.sharedTerminalLayout(
            for: remote.hostId,
            sessionName: remote.sessionName
        )
    }

    private enum SharedLayoutSyncTarget {
        case local(SetSharedTerminalLayout)
        case remote(hostId: String, request: SetSharedTerminalLayout)
    }

    private var currentLocalLayoutIdentity: WorkspacePaneIdentity? {
        currentLocalRoom()?.windows.lazy.compactMap { $0.panes.first?.workspaceIdentity }.first
    }

    /// Coalesces divider drag updates into one logical layout publication.
    /// Host updates go straight into the canonical store; Viewer updates are
    /// requests that the Host validates and republishes with a new revision.
    private func scheduleSharedTerminalLayoutSync() {
        guard detachedWorkspace == nil else { return }
        sharedLayoutSyncTask?.cancel()
        let originalRemote = selectedRemoteRoom
        let originalLocalIdentity = currentLocalLayoutIdentity
        let originalRemoteBinding = originalRemote.flatMap { remote in
            coordinator.viewerConnectionManager?.connection(for: remote.hostId)?
                .relayClient.workspaceInputState.sessionBinding(name: remote.sessionName)
        }

        sharedLayoutSyncTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }

            // Resolve the target after the debounce. Applying an incoming Host
            // layout can change both the split and the selected-left window in
            // one SwiftUI update; capturing either value before that update
            // settles can echo a stale layout back over the canonical one.
            let target: SharedLayoutSyncTarget?
            if selectedRemoteRoom == nil, let request = currentLocalTerminalLayoutRequest() {
                target = .local(request)
            } else if
                let remote = selectedRemoteRoom,
                coordinator.remoteRoomStore?.hasAuthoritativeSharedTerminalLayout(
                    for: remote.hostId,
                    sessionName: remote.sessionName
                ) == true,
                let request = currentRemoteTerminalLayoutRequest(remote: remote) {
                target = .remote(hostId: remote.hostId, request: request)
            } else {
                target = nil
            }
            guard let target else { return }

            switch target {
            case let .local(request):
                guard
                    originalRemote == nil,
                    let originalLocalIdentity,
                    currentLocalLayoutIdentity?.isSameSession(as: originalLocalIdentity) == true
                else { return }
                if updateLocalTerminalLayout(request) {
                    await coordinator.connectedViewerManager?.pushSessionStateToAll()
                }

            case let .remote(hostId, request):
                guard
                    let originalRemote,
                    originalRemote.hostId == hostId,
                    originalRemote.sessionName == request.sessionName,
                    let originalRemoteBinding
                else { return }
                syncRemoteTerminalLayout(remote: originalRemote, inputBinding: originalRemoteBinding)
            }
        }
    }

    private func syncRemoteTerminalLayout(remote: RemoteRoomSelection, inputBinding: ViewerWorkspaceInputBinding) {
        guard
            detachedWorkspace == nil,
            coordinator.remoteRoomStore?.hasAuthoritativeSharedTerminalLayout(for: remote.hostId, sessionName: remote.sessionName) == true,
            let tabs = remoteRoomTabsStates[remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)],
            tabs.remoteTerminalLayoutInFlight == nil,
            let request = currentRemoteTerminalLayoutRequest(remote: remote) else { return }
        if
            let current = coordinator.remoteRoomStore?.sharedTerminalLayout(for: remote.hostId, sessionName: remote.sessionName),
            terminalLayout(current, matches: request) {
            tabs.clearMatchingRemoteTerminalEdits(current)
            return
        }
        // Session-scoped edits must survive navigation and cancellation of the visible debounce.
        Task {
            await sendRemoteTerminalLayout(request, remote: remote, tabs: tabs, inputBinding: inputBinding)
        }
    }

    private func sendRemoteTerminalLayout(
        _ initial: SetSharedTerminalLayout, remote: RemoteRoomSelection,
        tabs: RoomFileTabsState, inputBinding: ViewerWorkspaceInputBinding
    ) async {
        guard let manager = coordinator.viewerConnectionManager else { return }
        let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
        var request = initial
        while
            remoteRoomTabsStates[key] === tabs, tabs.remoteTerminalLayoutInFlight == nil,
            let baseline = coordinator.remoteRoomStore?.sharedTerminalLayout(for: remote.hostId, sessionName: remote.sessionName) {
            tabs.remoteTerminalLayoutInFlight = .init(baseline: baseline, request: request)
            var submission = request
            if case .session = inputBinding {
                submission.includeCommittedLayout = true
            }
            let result = await manager.sendCommand(submission, paneId: "", hostId: remote.hostId, inputBinding: inputBinding)
            guard remoteRoomTabsStates[key] === tabs else {
                tabs.remoteTerminalLayoutInFlight = nil
                return
            }
            if case let .success(response) = result, response.success, let layout = response.sharedTerminalLayout {
                coordinator.remoteRoomStore?.acceptSharedTerminalLayout(layout, sessionName: remote.sessionName, binding: inputBinding)
            }
            let current = coordinator.remoteRoomStore?.sharedTerminalLayout(for: remote.hostId, sessionName: remote.sessionName)
            if let current, current != tabs.appliedSharedTerminalLayout {
                if selectedRemoteRoom == remote {
                    applySelectedRemoteSharedTerminalLayout()
                } else {
                    let members = Set(remoteRoomWindows(hostId: remote.hostId, sessionName: remote.sessionName).map(\.stableId))
                    let visible = members.filter { ownsTerminal(hostID: remote.hostId, windowID: $0) }
                    tabs.applySharedTerminalLayout(current, liveWindowIds: visible, sessionWindowIds: members)
                    reconcileRemoteRightPaneSelection(
                        hostId: remote.hostId, sessionName: remote.sessionName,
                        sessionWindows: remoteRoomWindows(hostId: remote.hostId, sessionName: remote.sessionName)
                    )
                }
            }
            tabs.remoteTerminalLayoutInFlight = nil
            let latest = currentRemoteTerminalLayoutRequest(remote: remote)
            if case .failure = result, latest == nil || latest == request {
                if selectedRemoteRoom == remote, let message = Self.sharedTerminalLayoutSyncError(result) {
                    attachError = message
                }
                return
            }
            guard let latest else { return }
            if
                let current, terminalLayout(current, matches: latest),
                current.revision > baseline.revision || terminalLayout(current, matches: request) {
                tabs.clearMatchingRemoteTerminalEdits(current)
                return
            }
            if latest == request {
                return
            }
            request = latest
        }
    }

    private func updateLocalTerminalLayout(_ request: SetSharedTerminalLayout) -> Bool {
        windowManager.setSharedTerminalLayout(
            sessionName: request.sessionName,
            leftWindowId: request.leftWindowId,
            rightWindowIds: request.rightWindowIds,
            selectedRightWindowId: request.selectedRightWindowId,
            splitRatio: request.splitRatio
        )
    }

    static func sharedTerminalLayoutSyncError(_ result: Result<CommandResponseMessage, Error>) -> String? {
        // Selection changes can cancel a task while it awaits a remote reply.
        // Its late result must not surface an error in the newly selected window.
        guard
            !Task.isCancelled,
            case let .failure(error) = result,
            !(error is CancellationError) else { return nil }
        return "Failed to update shared layout: \(error.localizedDescription)"
    }

    private func terminalLayout(_ layout: SharedTerminalLayout, matches request: SetSharedTerminalLayout) -> Bool {
        layout.leftWindowId == request.leftWindowId
            && layout.rightWindowIds == request.rightWindowIds
            && layout.selectedRightWindowId == request.selectedRightWindowId
            && layout.splitRatio == min(max(request.splitRatio, 0.15), 0.85)
    }

    private func currentLocalTerminalLayoutRequest() -> SetSharedTerminalLayout? {
        guard
            let sessionName = currentLocalRoomName,
            let layout = windowManager.sharedTerminalLayouts[sessionName],
            isLocalSplitLayoutReady(sessionName),
            let tabs = roomFileTabsStates[sessionName], !hasPendingLocalTerminalEdits(tabs),
            tabs.appliedSharedTerminalLayout == layout else { return nil }
        let windows = windows(forSession: sessionName)
        projectLocalSharedTerminalVisibility(sessionName: sessionName, tabs: tabs, windows: windows)
        let visible = Set(windows.map(\.stableId))
        var visibleRight = Set(layout.rightWindowIds.filter { visible.contains($0) && ownsTerminal(hostID: nil, windowID: $0) })
        if let extra = tabs.locallySplitTerminalID, visible.contains(extra), ownsTerminal(hostID: nil, windowID: extra) {
            visibleRight.insert(extra)
        }
        guard tabs.rightSideWindowIds == visibleRight else { return nil }
        var leftID = layout.leftWindowId
        if
            visible.contains(leftID),
            let selected = selectedWindow?.stableId, ownsTerminal(hostID: nil, windowID: selected),
            !layout.rightWindowIds.contains(selected), ownsTerminal(hostID: nil, windowID: leftID) {
            leftID = selected
        }
        return SetSharedTerminalLayout(
            sessionName: sessionName,
            leftWindowId: leftID,
            rightWindowIds: layout.rightWindowIds,
            selectedRightWindowId: layout.selectedRightWindowId,
            splitRatio: visibleRight.isEmpty && !layout.rightWindowIds.isEmpty ? layout.splitRatio : Double(tabs.splitRatio)
        )
    }

    private func currentRemoteTerminalLayoutRequest(
        remote: RemoteRoomSelection
    ) -> SetSharedTerminalLayout? {
        let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
        guard
            let tabs = remoteRoomTabsStates[key],
            let shared = coordinator.remoteRoomStore?.sharedTerminalLayout(for: remote.hostId, sessionName: remote.sessionName)
        else { return nil }
        let sessionWindowIDs = remoteRoomWindows(hostId: remote.hostId, sessionName: remote.sessionName).map(\.stableId)
        let visible = sessionWindowIDs.filter { ownsTerminal(hostID: remote.hostId, windowID: $0) }
        return tabs.remoteTerminalLayoutRequest(
            sessionName: remote.sessionName, sessionWindowIDs: sessionWindowIDs, visibleWindowIDs: visible,
            selectedLeftWindowID: selectedRemoteRoom == remote ? selectedRemoteWindow?.stableId : nil, shared: shared
        )
    }

    private func applySelectedLocalSharedTerminalLayout() {
        guard detachedWorkspace == nil else { return }
        guard
            selectedRemoteRoom == nil,
            let sessionName = currentLocalRoomName,
            let layout = windowManager.sharedTerminalLayouts[sessionName],
            !windowManager.sharedLayoutsAwaitingFolder.contains(sessionName)
        else { return }

        let windows = windows(forSession: sessionName).filter { ownsTerminal(hostID: nil, windowID: $0.stableId) }
        let liveIds = Set(windows.map(\.stableId))
        let tabs = roomFileTabsStates[sessionName] ?? {
            let tabs = RoomFileTabsState()
            roomFileTabsStates[sessionName] = tabs
            return tabs
        }()
        let hadLayout = tabs.appliedSharedTerminalLayout
        tabs.applySharedTerminalLayout(
            layout, liveWindowIds: liveIds,
            sessionWindowIds: Set(windowManager.layoutWindows(forSession: sessionName).map(\.stableId))
        )
        if let left = windows.first(where: { $0.stableId == layout.leftWindowId }) {
            selectedWindow = left
        }
        reconcileRightPaneSelection(sessionName: sessionName)
        if
            hadLayout != nil, hadLayout != layout, let folder = resolveFolder(forSession: sessionName),
            windowManager.sharedTerminalLayoutFolders[sessionName] == folder {
            markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
            pendingFolderLayouts[sessionName]?[folder]?.updatesTerminalPlacement = true
            pendingFolderLayouts[sessionName]?[folder]?.splitRatio = CGFloat(layout.splitRatio)
        }
    }

    private func projectLocalSharedTerminalVisibility(sessionName: String, tabs: RoomFileTabsState, windows: [LocalTmuxWindow]) {
        guard
            detachedWorkspace == nil, !hasPendingLocalTerminalEdits(tabs),
            let layout = windowManager.sharedTerminalLayouts[sessionName] else { return }
        let owned = windows.filter { ownsTerminal(hostID: nil, windowID: $0.stableId) }
        let ownedIDs = owned.map(\.stableId)
        let visible = Set(ownedIDs)
        let members = Set(windowManager.layoutWindows(forSession: sessionName).map(\.stableId))
        guard tabs.needsSharedTerminalVisibilityProjection(layout, liveWindowIDs: visible, sessionWindowIDs: members) else { return }
        let left = tabs.projectSharedTerminalVisibility(layout, liveWindowIDs: visible, sessionWindowIDs: members)
        tabs.reconcileRightPaneSelection(sessionWindowIDs: ownedIDs, includeLocalTabs: true)
        if selectedRemoteRoom == nil, currentLocalRoomName == sessionName {
            if let left, !tabs.rightSideWindowIds.contains(left) {
                selectedWindow = owned.first { $0.stableId == left }
            }
            repairLocalLeftSelection(sessionName: sessionName)
        }
    }

    private func isLocalSplitLayoutReady(_ sessionName: String) -> Bool {
        if detachedWorkspace != nil {
            return true
        }
        return windowManager.sharedTerminalLayouts[sessionName] != nil
            && !windowManager.sharedLayoutsAwaitingFolder.contains(sessionName)
            && (seededFolders[sessionName] != nil || tabStore.restoredLocalSessions.contains(sessionName))
    }

    private func commitLocalTerminalSelection(_ id: String, onRight: Bool, sessionName: String, tabs: RoomFileTabsState) {
        guard detachedWorkspace == nil else { return }
        let deferred = !isLocalSplitLayoutReady(sessionName)
        tabs.pendingTerminalSelections[id] = .init(
            windowID: id, onRight: onRight, selectionRevision: tabs.tabSelectionRevision(onRight: onRight),
            deferred: deferred, folderAtEdit: deferred ? resolveFolder(forSession: sessionName) : nil
        )
        applyPendingLocalSplits(sessionName: sessionName)
    }

    private func selectLocalRightTerminal(_ id: String, sessionName: String, tabs: RoomFileTabsState) {
        tabStore.userDidSelectTab(hostID: nil, session: sessionName, onRight: true)
        tabs.selectedRight = .window(id)
        commitLocalTerminalSelection(id, onRight: true, sessionName: sessionName, tabs: tabs)
    }

    private func placeLocalTerminal(_ id: String, onRight: Bool, activate: Bool = false, sessionName: String, tabs: RoomFileTabsState) {
        let deferred = !isLocalSplitLayoutReady(sessionName)
        let folder = deferred ? resolveFolder(forSession: sessionName) : nil
        tabs.pendingTerminalSplits.append(.init(
            windowID: id, onRight: onRight, selectionRevision: tabs.tabSelectionRevision(onRight: onRight),
            activate: activate, deferred: deferred, folderAtEdit: folder
        ))
        if deferred, folder == nil {
            // Show a local preview while retaining the edit for the folder's saved layout.
            let windows = windows(forSession: sessionName).filter { ownsTerminal(hostID: nil, windowID: $0.stableId) }
            let left = tabs.placeTerminal(
                id, onRight: onRight, currentLeftWindowID: selectedWindow?.stableId,
                sessionWindowIDs: windows.map(\.stableId), activeWindowID: windows.first(where: \.isWindowActive)?.stableId
            )
            if currentLocalRoomName == sessionName {
                selectedWindow = windows.first { $0.stableId == left }
                tabs.repairLeftContent(hasTerminal: selectedWindow != nil)
            }
            return
        }
        applyPendingLocalSplits(sessionName: sessionName)
    }

    private var readyPendingLocalSplitSessions: Set<String> {
        Set(roomFileTabsStates.compactMap { sessionName, tabs in
            hasPendingLocalTerminalEdits(tabs) && isLocalSplitLayoutReady(sessionName)
                ? sessionName : nil
        })
    }

    private func hasPendingLocalTerminalEdits(_ tabs: RoomFileTabsState) -> Bool {
        !tabs.pendingTerminalSplits.isEmpty || !tabs.pendingTerminalSelections.isEmpty
    }

    private func applyPendingLocalSplits(sessionName: String) {
        guard
            let tabs = roomFileTabsStates[sessionName], hasPendingLocalTerminalEdits(tabs),
            isLocalSplitLayoutReady(sessionName) else { return }
        let allWindows = windows(forSession: sessionName)
        let owned = allWindows.filter { ownsTerminal(hostID: nil, windowID: $0.stableId) }
        let ownedIDs = owned.map(\.stableId)
        let folder = resolveFolder(forSession: sessionName)
        func matchesFolder(_ edit: RoomFileTabsState.TerminalPlacement) -> Bool {
            detachedWorkspace != nil || edit.folderAtEdit == nil || edit.folderAtEdit == folder
        }
        let placements = tabs.pendingTerminalSplits.filter { ownedIDs.contains($0.windowID) && matchesFolder($0) }
        // Selecting a window can itself change the session's active directory.
        let queuedSelections = tabs.pendingTerminalSelections.values.filter { ownedIDs.contains($0.windowID) }
        tabs.pendingTerminalSplits.removeAll()
        tabs.pendingTerminalSelections.removeAll()
        guard !placements.isEmpty || !queuedSelections.isEmpty else { return }

        let isSelected = currentLocalRoomName == sessionName
        let previousRightWindows = tabs.rightSideWindowIds
        let previousRightSelection = tabs.selectedRight
        var leftID = isSelected ? selectedWindow?.stableId ?? detachedWorkspace?.selection.windowId : nil
        var selections: [Bool: RoomFileTabsState.TerminalPlacement] = [:]
        if detachedWorkspace != nil {
            for placement in placements {
                leftID = tabs.placeTerminal(
                    placement.windowID, onRight: placement.onRight,
                    select: tabs.isLatestTerminalPlacement(placement),
                    currentLeftWindowID: leftID, sessionWindowIDs: ownedIDs, activeWindowID: owned.first(where: \.isWindowActive)?.stableId
                )
            }
        } else if let layout = windowManager.sharedTerminalLayouts[sessionName] {
            if tabs.restoresAllTerminalsOnRight {
                tabs.applySharedTerminalLayout(
                    layout, liveWindowIds: Set(ownedIDs),
                    sessionWindowIds: Set(windowManager.layoutWindows(forSession: sessionName).map(\.stableId))
                )
            }
            let ratio = tabs.appliedSharedTerminalLayout == layout && tabs.isSplit
                ? Double(tabs.splitRatio) : layout.splitRatio
            var request = SetSharedTerminalLayout(
                sessionName: sessionName, leftWindowId: layout.leftWindowId, rightWindowIds: layout.rightWindowIds,
                selectedRightWindowId: layout.selectedRightWindowId, splitRatio: ratio
            )
            let layoutWindows = windowManager.layoutWindows(forSession: sessionName)
            let windowIDs = layoutWindows.map(\.stableId)
            let activeID = layoutWindows.first(where: \.isWindowActive)?.stableId
            let keepLocalSplit = tabs.hasLeftResourceTab
            if !keepLocalSplit {
                tabs.locallySplitTerminalID = nil
            }
            for placement in placements {
                request = WorkspaceTerminalSelection.splitRequest(
                    request, windowID: placement.windowID, onRight: placement.onRight,
                    select: tabs.isLatestTerminalPlacement(placement), windowIDs: windowIDs, activeWindowID: activeID,
                    keepLocalSplit: keepLocalSplit
                )
                if keepLocalSplit, placement.onRight, !request.rightWindowIds.contains(placement.windowID) {
                    // The shared protocol needs a left terminal even when the Mac shows a file there.
                    tabs.locallySplitTerminalID = placement.windowID
                } else if tabs.locallySplitTerminalID == placement.windowID {
                    tabs.locallySplitTerminalID = nil
                }
                if let localRight = tabs.locallySplitTerminalID, localRight != placement.windowID, windowIDs.contains(localRight) {
                    request = WorkspaceTerminalSelection.splitRequest(
                        request, windowID: localRight, onRight: true, select: false,
                        windowIDs: windowIDs, activeWindowID: activeID, keepLocalSplit: true
                    )
                }
            }
            var localRight = Set(request.rightWindowIds)
            if let extra = tabs.locallySplitTerminalID {
                localRight.insert(extra)
            }
            selections = tabs.latestTerminalSelections(queuedSelections, rightWindowIDs: localRight)
            guard !placements.isEmpty || !selections.isEmpty else { return }
            for (onRight, selection) in selections where selection.windowID != tabs.locallySplitTerminalID {
                request = WorkspaceTerminalSelection.splitRequest(
                    request, windowID: selection.windowID, onRight: onRight,
                    select: true, windowIDs: windowIDs, activeWindowID: activeID
                )
            }
            let changed = updateLocalTerminalLayout(request)
            let published = windowManager.sharedTerminalLayouts[sessionName] ?? layout
            tabs.applySharedTerminalLayout(published, liveWindowIds: Set(ownedIDs), sessionWindowIds: Set(windowIDs))
            leftID = published.leftWindowId

            for onRight in [false, true] {
                let focus = selections[onRight] ?? placements.last { $0.onRight == onRight && tabs.isLatestTerminalPlacement($0) }
                guard let focus, tabs.rightSide.contains(.window(focus.windowID)) == onRight else { continue }
                if onRight {
                    tabs.selectedRight = .window(focus.windowID)
                } else if tabs.selectLeftTerminalWindow(focus.windowID) {
                    leftID = focus.windowID
                }
            }
            if changed {
                Task { await coordinator.connectedViewerManager?.pushSessionStateToAll() }
            }
        }
        tabs.reconcileRightPaneSelection(sessionWindowIDs: ownedIDs, includeLocalTabs: true)
        if isSelected {
            let validLeft = WorkspaceTerminalSelection.leftWindowID(
                current: leftID, orderedIDs: ownedIDs, activeID: owned.first(where: \.isWindowActive)?.stableId,
                rightSide: tabs.rightSideWindowIds, owns: { _ in true }
            )
            selectedWindow = owned.first { $0.stableId == validLeft }
            tabs.repairLeftContent(hasTerminal: selectedWindow != nil)
            if
                let placement = placements.last(where: { !$0.onRight && tabs.isLatestTerminalPlacement($0) }),
                placement.activate, selectedWindow?.stableId == placement.windowID {
                selectTerminalWindow(stableId: placement.windowID, synchronizeLayout: false)
            }
        }
        if detachedWorkspace == nil, let folder {
            let movedTerminal = !placements.isEmpty && tabs.rightSideWindowIds != previousRightWindows
            let selectedRightTerminal = (!placements.isEmpty || selections[true] != nil) && tabs.selectedRight != previousRightSelection
            let terminalSelectionSides = Set(selections.keys)
            if movedTerminal || selectedRightTerminal || !terminalSelectionSides.isEmpty || pendingFolderLayouts[sessionName]?[folder] != nil {
                markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
                pendingFolderLayouts[sessionName]?[folder]?.terminalSelectionSides.formUnion(terminalSelectionSides)
                if movedTerminal || selectedRightTerminal {
                    pendingFolderLayouts[sessionName]?[folder]?.updatesTerminalPlacement = true
                }
            }
            if placements.contains(where: \.deferred) || selections.values.contains(where: { $0.deferred && matchesFolder($0) }) {
                persistChangedLayout(sessionName: sessionName, tabs: tabs, sessionWindows: allWindows, folder: folder, replayingEdit: true)
            }
        }
    }

    private func applySelectedRemoteSharedTerminalLayout() {
        guard detachedWorkspace == nil else { return }
        guard
            let remote = selectedRemoteRoom,
            let layout = coordinator.remoteRoomStore?.sharedTerminalLayout(
                for: remote.hostId,
                sessionName: remote.sessionName
            )
        else { return }

        let windows = selectedRemoteRoomWindows.filter { ownsTerminal(hostID: remote.hostId, windowID: $0.stableId) }
        let liveIds = Set(windows.map(\.stableId))
        let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
        let tabs = remoteRoomTabsStates[key] ?? {
            let tabs = RoomFileTabsState()
            remoteRoomTabsStates[key] = tabs
            return tabs
        }()
        tabs.applySharedTerminalLayout(
            layout, liveWindowIds: liveIds, sessionWindowIds: Set(selectedRemoteRoomWindows.map(\.stableId))
        )
        reconcileRemoteRightPaneSelection(
            hostId: remote.hostId,
            sessionName: remote.sessionName,
            sessionWindows: selectedRemoteRoomWindows,
            preferredLeftWindowID: tabs.explicitRemoteLeftTerminalID ?? layout.leftWindowId
        )
    }

    private func createNewRoom(request: RoomLaunchRequest, bindToWorkspaceRoomID: UUID? = nil) {
        let project = request.project
        guard creatingSelection == nil else { return }
        tabStore.userDidSelectRoom()
        creatingSelection = project.map { .project($0.id) } ?? .newTerminal

        Task {
            // Always clear the in-flight guard on any exit (including an early
            // return when the task is cancelled mid-retry), so a later create
            // isn't blocked by `guard creatingSelection == nil`.
            defer { creatingSelection = nil }
            var preparation: RoomLaunchPreparation?
            do {
                // Determine session name and working directory
                let sessionName = project?.name ?? "terminal"

                // Resolve the launch command from the project's owning plugin core
                // (`commandForLaunch`, gated on the plugin's auto-run setting). A
                // nil runCommand means "open in a bare shell".
                let launch = if let project {
                    try await coordinator.resolveLaunch(
                        forPluginID: project.pluginID,
                        projectPath: project.path,
                        requireAgentLaunch: request.requiresAgentLaunch,
                        worktree: request.worktree,
                        providerID: request.providerID
                    )
                } else {
                    RoomLaunchPreparation(workingDirectory: nil, launch: nil)
                }
                preparation = launch
                let shortcutDefaults = project.map {
                    coordinator.newAgentModelShortcuts(
                        pluginID: $0.pluginID,
                        providerID: request.providerID,
                        workingDirectory: launch.workingDirectory ?? $0.path,
                        prepared: launch
                    )
                }
                #if os(macOS)
                    let vaultLaunch = try await tmuxService.prepareVaultLaunch(launch)
                    let agentLaunch = vaultLaunch.agentLaunch
                #else
                    let agentLaunch = try tmuxService.agentLaunch(launch)
                #endif
                let workingDirectory = launch.workingDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path()

                var extraEnvironment: [String] = []
                if let configDir = project?.configDir {
                    extraEnvironment.append("CLAUDE_CONFIG_DIR=\(configDir)")
                }
                // Calculate optimal dimensions based on available space
                let dimensions = calculateOptimalTerminalDimensions()

                // Create the session with calculated dimensions; name the first
                // window after the unwrapped launch command's binary (or "terminal 1"
                // for a bare shell), preserving explicit worktree titles and
                // custom executable auto-follow ownership (D2, R4).
                let initialTitle = AgentTabAutoTitle.resolvedInitialWindowTitle(
                    explicitName: nil,
                    worktreeName: request.worktree?.name,
                    hasWorktree: request.worktree != nil,
                    launch: launch.launch,
                    fallbackName: "terminal 1",
                    extraPluginNames: coordinator.autoTitlePluginPlaceholderNames()
                )
                let promptLaunch: TmuxService.AgentPromptLaunchContext? = if
                    let pluginID = project?.pluginID,
                    launch.launch != nil,
                    agentLaunch != nil {
                    .init(pluginID: pluginID, mode: .fresh, directory: workingDirectory)
                } else {
                    nil
                }
                let created: TmuxService.CreatedRoom
                do {
                    created = try await tmuxService.createOrReuseDirectoryPane(
                        workingDirectory: workingDirectory,
                        preferredBaseName: sessionName,
                        width: dimensions.columns,
                        height: dimensions.rows,
                        runCommand: agentLaunch?.command,
                        extraEnvironment: extraEnvironment,
                        launchPayload: agentLaunch?.payload,
                        firstWindowName: initialTitle.name ?? "terminal 1",
                        firstWindowTitleOrigin: initialTitle.origin,
                        promptLaunch: promptLaunch
                    )
                    #if os(macOS)
                        try await vaultLaunch.awaitReady()
                    #endif
                } catch {
                    #if os(macOS)
                        vaultLaunch.cleanup()
                    #endif
                    throw error
                }
                if
                    launch.launch != nil, let shortcutDefaults,
                    let captured = try? await tmuxService.captureWorkspacePane(target: created.paneId),
                    captured.identity.serverID == created.serverID {
                    coordinator.agentModelPreferences.initialize(.init(pane: captured.identity, defaults: shortcutDefaults), hostID: "local")
                    await coordinator.connectedViewerManager?.pushSessionStateToAll()
                }

                // Find the window containing the new pane and select it.
                //
                // The cached window list can momentarily lag tmux:
                // `createSession`'s own `refreshPanes()` early-returns the stale
                // cached list when a periodic refresh is already in flight (more
                // likely on a slow machine), so the just-created pane can be
                // missing on the first lookup, leaving the new session never
                // selected ("Select a Window"). The pane definitely exists — we
                // hold its id — so retry the refresh until its window shows up.
                // Mirrors the same retry in AppCoordinator's split-window path.
                //
                // Clearing the remote selection mirrors createRemoteRoom's
                // own "clear the other side" step — without it, the sidebar's
                // local-row highlight stays suppressed (see the listRowBackground
                // check in roomButton) whenever a remote session was the
                // last thing the user interacted with, even after that remote
                // session was closed.
                if let bindToWorkspaceRoomID {
                    let identityOutcome = await PaneSurfaceRetry.localPaneIdentity(
                        for: created.paneId,
                        serverID: created.serverID,
                        windows: { tmuxService.windows },
                        paneIdentity: { window, targetPaneID in
                            windowManager.paneStates[targetPaneID]?.workspaceIdentity
                                ?? window.panes.first(where: { $0.paneId == targetPaneID })?.workspaceIdentity
                        },
                        refresh: { _ = await tmuxService.refreshPanes() }
                    )
                    guard !Task.isCancelled else { return }
                    switch identityOutcome {
                    case let .resolved(newWindow, resolvedIdentity):
                        selectedRemoteRoom = nil
                        selectedRemoteWindowId = nil
                        selectedWindow = newWindow
                        settings.recordRoomVisit(host: .local, sessionName: newWindow.sessionName)
                        coordinator.recordRoomUserInteraction(paneID: created.paneId, sessionName: newWindow.sessionName)
                        if let hostID = coordinator.workspaceRecovery?.hostID {
                            await bindCreatedAgentToWorkspaceRoom(
                                hostID: hostID,
                                paneID: resolvedIdentity.paneID,
                                displayName: newWindow.windowName.isEmpty ? newWindow.sessionName : newWindow.windowName,
                                roomID: bindToWorkspaceRoomID
                            )
                        } else {
                            attachError = "Agent created on this Mac, but its pane identity was not received in time. Move it into this Room."
                        }
                    case let .identityMissing(newWindow),
                         let .sessionChanged(newWindow):
                        selectedRemoteRoom = nil
                        selectedRemoteWindowId = nil
                        selectedWindow = newWindow
                        settings.recordRoomVisit(host: .local, sessionName: newWindow.sessionName)
                        coordinator.recordRoomUserInteraction(paneID: created.paneId, sessionName: newWindow.sessionName)
                        attachError = "Agent created on this Mac, but its pane identity was not received in time. Move it into this Room."
                    case .windowNotFound:
                        attachError = "Agent created but its window didn't appear in time. Try selecting it from the sidebar."
                    }
                } else {
                    let newWindow = await PaneSurfaceRetry.localWindow(
                        containing: created.paneId,
                        serverID: created.serverID,
                        windows: { tmuxService.windows },
                        refresh: { _ = await tmuxService.refreshPanes() }
                    )
                    guard !Task.isCancelled else { return }
                    if let newWindow {
                        selectedRemoteRoom = nil
                        selectedRemoteWindowId = nil
                        selectedWindow = newWindow
                        settings.recordRoomVisit(host: .local, sessionName: newWindow.sessionName)
                        coordinator.recordRoomUserInteraction(paneID: created.paneId, sessionName: newWindow.sessionName)
                    } else {
                        // The pane never surfaced within the retry budget — surface it
                        // rather than leaving the user on a silent "Select a Window".
                        attachError = "Folder opened, but its window didn't appear in time. Try selecting it from the sidebar."
                    }
                }
            } catch {
                attachError = "Failed to open folder: \(preparation?.failureDescription(error) ?? error.localizedDescription)"
            }
        }
    }

    // MARK: - Remote Session Rename / Creation

    private func renameRemoteRoom(on host: PairedHost, from sessionName: String, to newName: String, inputBinding: ViewerWorkspaceInputBinding) {
        Task {
            guard let manager = coordinator.viewerConnectionManager else {
                attachError = "Viewer connection not available"
                return
            }

            let result = await manager.sendCommand(
                RenameTmuxSession(sessionName: sessionName, newName: newName),
                paneId: "",
                hostId: host.id,
                inputBinding: inputBinding
            )
            switch result {
            case .success:
                settings.replaceRemoteRoomName(sessionName, with: newName, for: host.id)
                // Every scene migrates from the authoritative snapshot, including
                // renames initiated on another Viewer or directly on the Host.
                await manager.requestSessionState(for: host.id)
            case let .failure(error):
                attachError = "Failed to rename folder label on \(host.displayName): \(error.localizedDescription)"
            }
        }
    }

    private func migrateRemoteSessionState(
        hostId: String,
        from oldName: String,
        to newName: String,
        windowIDs: [String: String]
    ) {
        coordinator.detachedWindows.renameSession(hostID: hostId, from: oldName, to: newName, windowIDs: windowIDs)
        let oldKey = remoteTabsKey(hostId: hostId, sessionName: oldName)
        let newKey = remoteTabsKey(hostId: hostId, sessionName: newName)
        coordinator.agentBrowser.renameManualTabs(
            in: agentBrowserWorkspace,
            from: ManualBrowserTarget(hostID: hostId, sessionName: oldName),
            to: ManualBrowserTarget(hostID: hostId, sessionName: newName)
        )

        if seededRemoteSessions.remove(oldKey) != nil {
            seededRemoteSessions.insert(newKey)
        }
        // Let the renamed session start a fresh read. The old in-flight task
        // validates its original session after awaiting and exits harmlessly.
        seedingRemoteSessions.removeValue(forKey: oldKey)
        if let layout = lastPersistedRemoteLayouts.removeValue(forKey: oldKey) {
            lastPersistedRemoteLayouts[newKey] = layout
        }
        if let save = pendingRemoteLayoutSaves.removeValue(forKey: oldKey) {
            pendingRemoteLayoutSaves[newKey] = save
        }

        guard
            let selected = selectedRemoteRoom,
            selected.hostId == hostId,
            selected.sessionName == oldName
        else { return }

        selectedRemoteRoom = RemoteRoomSelection(
            hostId: hostId,
            hostName: selected.hostName,
            sessionName: newName
        )
        if let selectedRemoteWindowId {
            self.selectedRemoteWindowId = windowIDs[selectedRemoteWindowId] ?? selectedRemoteWindowId
        }
    }

    private func createRemoteRoom(on host: PairedHost, request: RoomLaunchRequest, bindToWorkspaceRoomID: UUID? = nil) async {
        guard creatingSelection == nil else { return }
        tabStore.userDidSelectRoom()

        let project = request.project

        creatingSelection = project.map { .project($0.id) } ?? .newTerminal
        defer { creatingSelection = nil }

        let sessionName = project?.name ?? "terminal"
        let dimensions = calculateOptimalTerminalDimensions()

        let command = CreateTmuxSession(
            sessionName: sessionName,
            width: dimensions.columns,
            height: dimensions.rows,
            workingDirectory: project?.path,
            configDir: project?.configDir,
            pluginID: project?.pluginID ?? AgentLaunchDefaults.pluginID,
            requireAgentLaunch: request.requiresAgentLaunch,
            worktree: request.worktree,
            providerID: request.providerID,
            reuseDirectorySession: true
        )

        guard let manager = coordinator.viewerConnectionManager else {
            attachError = "Viewer connection not available"
            return
        }

        let result = await manager.sendCommand(command, paneId: "", hostId: host.id, timeout: request.worktree == nil ? 15 : 180)

        switch result {
        case let .success(response):
            // Request a refresh to update the remote session list
            if let initialization = response.agentModelShortcuts {
                coordinator.agentModelPreferences.initialize(initialization, hostID: host.id)
            }
            await manager.requestSessionState(for: host.id)

            guard let paneId = response.paneId else { return }
            var didSelectWindow = false
            var disconnectedDuringPoll = false
            for attempt in 0..<PaneSurfaceRetry.attempts {
                guard !Task.isCancelled else { return }
                guard manager.connection(for: host.id)?.isHostConnected == true else {
                    disconnectedDuringPoll = true
                    break
                }
                if
                    let paneState = coordinator.remoteRoomStore?.paneState(for: paneId, hostId: host.id),
                    manager.connection(for: host.id)?.relayClient.workspaceInputState.createdSessionBinding(
                        pane: paneState, scope: response.createdPaneScope
                    ) != nil {
                    if !didSelectWindow {
                        selectRemoteRoom(.init(
                            hostId: host.id,
                            hostName: host.displayName,
                            sessionName: paneState.sessionName
                        ))
                        selectedRemoteWindowId = paneState.windowId
                        selectedWindow = nil
                        didSelectWindow = true
                    }
                    if let bindToWorkspaceRoomID {
                        if
                            let hostUUID = coordinator.remoteRoomStore?.workspaceCatalogsByHost[host.id]?.scope.hostID
                            ?? response.createdPaneScope?.hostID,
                            let paneUUID = paneState.workspaceIdentity?.paneID {
                            await bindCreatedAgentToWorkspaceRoom(
                                hostID: hostUUID,
                                paneID: paneUUID,
                                displayName: paneState.windowName.isEmpty ? paneState.sessionName : paneState.windowName,
                                roomID: bindToWorkspaceRoomID
                            )
                            return
                        }
                        await manager.requestSessionState(for: host.id)
                    } else {
                        return
                    }
                }
                guard attempt + 1 < PaneSurfaceRetry.attempts else { break }
                try? await Task.sleep(for: PaneSurfaceRetry.delay)
            }
            if bindToWorkspaceRoomID != nil {
                if disconnectedDuringPoll {
                    attachError = "Agent created on \(host.displayName), but connection was interrupted before its pane identity was received. Reconnect and move it into this Room."
                } else {
                    attachError = "Agent created on \(host.displayName), but its pane identity was not received in time. Move it into this Room."
                }
            } else {
                attachError = "Folder opened, but its current window is unavailable. Select it from the sidebar after reconnecting."
            }
        case let .failure(error):
            let projectContext = project?.name ?? "terminal"
            attachError = "Failed to create \(projectContext) on \(host.displayName): \(error.localizedDescription)"
        }
    }
}

/// Typed dictionary key for `remoteRoomTabsStates`. Stores the host id and
/// session name as separate fields so a session name that contains a colon
/// can't collide with another `(hostId, sessionName)` pair (tmux allows
/// colons in session names).
struct RemoteRoomTabsKey: Hashable {
    let hostId: String
    let sessionName: String
}

// MARK: - Folder layout persistence

/// Seeding and auto-save glue for per-folder workbench persistence. Kept in this
/// file so it can read `MainView`'s private session-tab `@State`. See
/// `docs/folder-layout-persistence-plan.md`.
private extension MainView {
    /// Host identifier for **locally-managed** sessions — a constant, since a
    /// host only ever owns one set of local sessions. Remote/viewer sessions are
    /// persisted too (issue #608) but key their records by the host's `pairId`
    /// (passed directly in the remote seed/persist paths), never this constant,
    /// so local and remote records on the same path can't collide. The pairId is
    /// a UUID-shaped string, so it never equals `"local"`.
    var layoutHost: String {
        SavedFolderRecord.localHost
    }

    /// Windows belonging to `sessionName`, in tmux order (excluding panes claimed by unified Rooms).
    func windows(forSession sessionName: String) -> [LocalTmuxWindow] {
        visibleLocalRoomWindows(sessionName: sessionName)
    }

    /// Canonical project folder for a session: the active pane's detected
    /// project path when known, else its working directory. `nil` until a pane
    /// (and thus a path) is available.
    func resolveFolder(forSession sessionName: String) -> String? {
        windowManager.layoutFolder(forSession: sessionName)
    }

    /// Restore the selected session's workbench from the folder's persisted
    /// layout — once, and only while it's still empty so user-opened tabs are
    /// never clobbered. Layout is keyed by folder, so a new session inherits the
    /// folder's current layout and a recycled session name no longer resurrects a
    /// stale per-session record (plan §4.3).
    func seedLayoutIfNeeded() {
        guard detachedWorkspace == nil else { return }
        guard isLayoutStoreReady, coordinator.workspaceRecoveryReady else { return }
        if let sessionName = currentLocalRoomName {
            seedLocalLayoutIfNeeded(sessionName: sessionName)
        }
        for (sessionName, tabs) in roomFileTabsStates where hasPendingLocalTerminalEdits(tabs) {
            seedLocalLayoutIfNeeded(sessionName: sessionName)
        }
    }

    func rememberStartupFolder(for tab: TabDragPayload, sessionName: String, tabs: RoomFileTabsState) {
        guard
            seededFolders[sessionName] == nil, !tabStore.restoredLocalSessions.contains(sessionName),
            let folder = resolveFolder(forSession: sessionName) else { return }
        tabs.tabFolders[tab, default: []].insert(folder)
        markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
    }

    private func rememberFolderForOpenFile(_ tab: TabDragPayload, sessionName: String, tabs: RoomFileTabsState, layoutChanged: Bool = false) {
        guard let folder = resolveFolder(forSession: sessionName), layoutChanged || tabs.tabFolders[tab] != nil else { return }
        let addedFolder = tabs.tabFolders[tab, default: []].insert(folder).inserted
        guard addedFolder || layoutChanged else { return }
        markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
    }

    private func rememberLocalSplitRatio(sessionName: String, tabs: RoomFileTabsState) {
        guard let folder = resolveFolder(forSession: sessionName) else { return }
        markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
        if detachedWorkspace == nil {
            pendingFolderLayouts[sessionName]?[folder]?.splitRatio = tabs.splitRatio
        }
    }

    private func rememberBrowserPlacement(_ id: UUID, sessionName: String, tabs: RoomFileTabsState, updatesTabOrder: Bool = false) {
        guard
            detachedWorkspace == nil, tabs.openBrowserTabs.contains(where: { $0.id == id && !$0.isTransient }),
            let folder = resolveFolder(forSession: sessionName) else { return }
        for owner in tabs.tabFolders[.browser(id)] ?? [folder] {
            if owner == folder {
                markFolderLayoutPending(sessionName: sessionName, folder: owner, tabs: tabs)
                if updatesTabOrder {
                    pendingFolderLayouts[sessionName]?[owner]?.updatesTabOrder = true
                    pendingFolderLayouts[sessionName]?[owner]?.privateTabOrder = nil
                }
            } else if updatesTabOrder {
                var pending = pendingFolderLayouts[sessionName]?[owner] ?? .init(snapshot: .init(), needsSavedLayout: true)
                let owned = Set(tabs.tabFolders.compactMap { $0.value.contains(owner) ? $0.key : nil })
                let windows = windowManager.layoutWindows(forSession: sessionName)
                pending.privateTabOrder = LayoutSnapshotMapper.privateTabAdditions(owned, from: tabs) { id in
                    windows.first { $0.stableId == id }?.windowIndex
                }
                pendingFolderLayouts[sessionName, default: [:]][owner] = pending
            } else {
                markBrowserTabPending(id, sessionName: sessionName, folder: owner, tabs: tabs, includeSelection: true)
            }
        }
    }

    private func markBrowserTabPending(
        _ id: UUID, sessionName: String, folder: String, tabs: RoomFileTabsState, includeSelection: Bool = false
    ) {
        let addition = LayoutSnapshotMapper.privateTabAdditions([.browser(id)], from: tabs, includeSelection: includeSelection)
        var pending = pendingFolderLayouts[sessionName]?[folder] ?? .init(snapshot: .init(), needsSavedLayout: true)
        pending.snapshot = LayoutSnapshotMapper.addingEarlyTabs(from: addition, to: pending.snapshot)
        pendingFolderLayouts[sessionName, default: [:]][folder] = pending
    }

    private func rememberBrowserEdit(
        _ edit: LayoutSnapshotMapper.BrowserEdit, id: UUID, sessionName: String, tabs: RoomFileTabsState, owners: Set<String>?
    ) {
        let currentFolder = resolveFolder(forSession: sessionName)
        for folder in owners ?? Set([currentFolder].compactMap { $0 }) {
            if folder == currentFolder, detachedWorkspace == nil {
                markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
            }
            var pending = pendingFolderLayouts[sessionName]?[folder] ?? .init(snapshot: .init(), needsSavedLayout: true)
            pending.browserEdits[id] = edit
            pendingFolderLayouts[sessionName, default: [:]][folder] = pending
        }
    }

    private func markFolderLayoutPending(sessionName: String, folder: String, tabs: RoomFileTabsState) {
        guard detachedWorkspace == nil else { return }
        let sessionWindows = windows(forSession: sessionName)
        let snapshot = localFolderSnapshot(
            tabs, sessionName: sessionName, windows: sessionWindows, excluding: tabs.tabsOutsideFolder(folder)
        )
        var pending = pendingFolderLayouts[sessionName]?[folder] ?? .init(snapshot: snapshot, needsSavedLayout: true)
        pending.snapshot = snapshot
        pending.appliedTerminalRevision = tabs.appliedSharedTerminalLayout?.revision
        pending.needsSavedLayout = seededFolders[sessionName] != folder
        pending.waitsForDetachedTabs = hasDetachedTabs(hostID: nil, session: sessionName)
        if
            pending.waitsForDetachedTabs, windowManager.sharedTerminalLayoutFolders[sessionName] == folder,
            let shared = windowManager.sharedTerminalLayouts[sessionName] {
            let detached = shared.rightWindowIds.filter { !ownsTerminal(hostID: nil, windowID: $0) }
            pending.detachedRightTerminals = (detached, shared.selectedRightWindowId.flatMap { detached.contains($0) ? $0 : nil })
        } else if !pending.waitsForDetachedTabs {
            pending.detachedRightTerminals = ([], nil)
        }
        pendingFolderLayouts[sessionName, default: [:]][folder] = pending
    }

    private func saveLocalFolderLayout(_ pending: PendingFolderLayout, sessionName: String, folder: String) {
        pendingFolderLayouts[sessionName]?[folder] = nil
        let closedEditorPaths = mainTabStore.closedEditorPaths[sessionName]?.removeValue(forKey: folder) ?? []
        var layout = pending.snapshot
        if pending.waitsForDetachedTabs, let tabs = roomFileTabsStates[sessionName] {
            // Use the returned tabs' ownership without taking the active folder's split or selection.
            let captured = Set(layout.fileTabs.map { TabDragPayload.file($0.id) } + layout.browserTabs.map { .browser($0.id) })
            let live = Set(tabs.openFileTabs.map { TabDragPayload.file($0.id) } + tabs.openBrowserTabs.map { .browser($0.id) })
            let returned = live.subtracting(captured).filter { tabs.tabFolders[$0]?.contains(folder) == true }
            if !returned.isEmpty {
                let additions = LayoutSnapshotMapper.privateTabAdditions(returned, from: tabs)
                layout = LayoutSnapshotMapper.addingEarlyTabs(from: additions, to: layout)
            }
            let windowIndices = Dictionary(uniqueKeysWithValues: windows(forSession: sessionName).map { ($0.stableId, $0.windowIndex) })
            let returnedRight = pending.detachedRightTerminals.ids.compactMap { windowIndices[$0].map(SavedTabRef.window(index:)) }
            layout.rightSide += returnedRight.filter { !layout.rightSide.contains($0) }
            if
                layout.selectedRight?.isWindow != false, let selected = pending.detachedRightTerminals.selected,
                let index = windowIndices[selected] {
                layout.selectedRight = .window(index: index)
            }
        }
        let key = SavedFolderRecord.Key(host: layoutHost, folder: folder)
        let previousSave = pendingLayoutSaves[sessionName]
        let draft = layout
        let windowIndices = Dictionary(grouping: windowManager.layoutWindows(forSession: sessionName), by: \.stableId).mapValues { $0.map(\.windowIndex) }
        pendingLayoutSaves[sessionName] = Task {
            await previousSave?.value
            let newerTerminalLayout = windowManager.viewerTerminalLayout(after: pending.appliedTerminalRevision, sessionName: sessionName, folder: folder)
            await layoutStore.updateLayout(key) { saved in
                let draft = saved.map { LayoutSnapshotMapper.preservingAliasedWindowIndices(in: draft, from: $0, windowIndices: windowIndices) } ?? draft
                var snapshot = draft
                snapshot.splitRatio = pending.splitRatio ?? snapshot.splitRatio
                if pending.needsSavedLayout, let saved {
                    snapshot = LayoutSnapshotMapper.mergingFolderEdit(
                        draft, into: saved, updatesTerminalPlacement: pending.updatesTerminalPlacement, splitRatio: pending.splitRatio,
                        updatesTabOrder: pending.updatesTabOrder, terminalSelectionSides: pending.terminalSelectionSides
                    )
                }
                snapshot = LayoutSnapshotMapper.excludingEditors(matching: closedEditorPaths, from: snapshot)
                snapshot = LayoutSnapshotMapper.applyingBrowserEdits(pending.browserEdits, to: snapshot)
                if let order = pending.privateTabOrder {
                    let matchingOrder = LayoutSnapshotMapper.preservingAliasedWindowIndices(in: order, from: snapshot, windowIndices: windowIndices)
                    snapshot = LayoutSnapshotMapper.applyingPrivateTabOrder(from: matchingOrder, to: snapshot)
                }
                let writesTerminalLayout = saved == nil || !pending.needsSavedLayout || pending.updatesTerminalPlacement
                    || pending.splitRatio != nil || pending.terminalSelectionSides.contains(true)
                if writesTerminalLayout, let newerTerminalLayout {
                    snapshot = newerTerminalLayout.applying(to: snapshot)
                }
                snapshot = LayoutSnapshotMapper.excluding([], from: snapshot, windowIndexForId: { _ in nil })
                return saved?.isSameWorkbench(as: snapshot) == true ? nil : snapshot
            }
        }
    }

    func finishSeedingLocalLayout(sessionName: String, folder: String, tabs: RoomFileTabsState) {
        seededFolders[sessionName] = folder
        if currentLocalRoomName == sessionName, tabs.appliedSharedTerminalLayout != windowManager.sharedTerminalLayouts[sessionName] {
            applySelectedLocalSharedTerminalLayout()
        }
        if lastObservedLayouts[sessionName] == nil {
            // Capture the initial layout against this folder before auto-save can see another one.
            persistChangedLayout(sessionName: sessionName, tabs: tabs, sessionWindows: windows(forSession: sessionName), folder: folder)
        }
        applyPendingLocalSplits(sessionName: sessionName)
        if currentLocalRoomName == sessionName {
            scheduleSharedTerminalLayoutSync()
        }
    }

    func seedLocalLayoutIfNeeded(sessionName: String) {
        guard !tabStore.restoredLocalSessions.contains(sessionName) else { return }

        // A selected session always owns tab-strip state, even when it only
        // contains terminals. Window drag/reorder mutates this model; treating
        // it as optional made a pure-terminal drop look successful while the
        // tmux reorder callback silently returned.
        let tabs: RoomFileTabsState
        if let existing = roomFileTabsStates[sessionName] {
            tabs = existing
        } else {
            tabs = RoomFileTabsState()
            roomFileTabsStates[sessionName] = tabs
        }

        guard
            seededFolders[sessionName] == nil,
            !seedingSessions.contains(sessionName),
            windowManager.sharedTerminalLayouts[sessionName] != nil,
            !windowManager.sharedLayoutsAwaitingFolder.contains(sessionName)
        else { return }

        guard let folder = resolveFolder(forSession: sessionName) else {
            // Folder not resolvable yet — leave unmarked so a later change retries.
            return
        }
        // A tab opened in another folder cannot stand in for this folder's saved workbench.
        if
            !tabs.isPrivateWorkbenchEmpty, tabs.tabsOutsideFolder(folder).isEmpty,
            pendingFolderLayouts[sessionName]?[folder]?.needsSavedLayout != true,
            mainTabStore.closedEditorPaths[sessionName]?[folder]?.isEmpty != false,
            (windowManager.sharedTerminalLayoutFolders[sessionName] ?? folder) == folder {
            finishSeedingLocalLayout(sessionName: sessionName, folder: folder, tabs: tabs)
            return
        }
        seedingSessions.insert(sessionName)

        let key = SavedFolderRecord.Key(host: layoutHost, folder: folder)
        let startingTerminalLayout = windowManager.sharedTerminalLayouts[sessionName]
        Task {
            let chosen = await layoutStore.record(key)?.layout

            // The store await may have suspended across a cleanup pass that tore
            // this session down. Don't resurrect a dead session's tabs state.
            guard
                tmuxService.sessions.contains(where: { $0.sessionName == sessionName }),
                roomFileTabsStates[sessionName] === tabs,
                windowManager.sharedTerminalLayouts[sessionName] != nil,
                !windowManager.sharedLayoutsAwaitingFolder.contains(sessionName) else {
                seedingSessions.remove(sessionName)
                return
            }

            // A cwd change while reading must never transplant the old folder's layout.
            guard resolveFolder(forSession: sessionName) == folder else {
                seedingSessions.remove(sessionName)
                seedLocalLayoutIfNeeded(sessionName: sessionName)
                return
            }
            let updatedTerminalLayout = windowManager.sharedTerminalLayoutFolders[sessionName] == folder
                ? windowManager.sharedTerminalLayouts[sessionName].flatMap { $0 != startingTerminalLayout ? $0 : nil }
                : nil
            defer {
                if let layout = updatedTerminalLayout {
                    markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
                    pendingFolderLayouts[sessionName]?[folder]?.updatesTerminalPlacement = true
                    pendingFolderLayouts[sessionName]?[folder]?.splitRatio = CGFloat(layout.splitRatio)
                }
                seedingSessions.remove(sessionName)
                finishSeedingLocalLayout(sessionName: sessionName, folder: folder, tabs: tabs)
            }

            let sessionWindows = windows(forSession: sessionName)
            let layoutWindows = windowManager.layoutWindows(forSession: sessionName)
            if
                let restoredFolder = windowManager.sharedTerminalLayoutFolders[sessionName], restoredFolder != folder,
                let request = LayoutSnapshotMapper.sharedTerminalLayoutRequest(
                    from: chosen, sessionName: sessionName,
                    windows: windowManager.layoutWindows(forSession: sessionName).map {
                        .init(index: $0.windowIndex, stableId: $0.stableId, isActive: $0.isWindowActive)
                    }
                ),
                updateLocalTerminalLayout(request) {
                Task { await coordinator.connectedViewerManager?.pushSessionStateToAll() }
            }

            let foreignTabs = tabs.tabsOutsideFolder(folder)
            let closedEditorPaths = mainTabStore.closedEditorPaths[sessionName]?[folder] ?? []
            let hasEarlyEdits = pendingFolderLayouts[sessionName]?[folder]?.needsSavedLayout == true || !closedEditorPaths.isEmpty
            guard let chosen, !chosen.isEmpty, tabs.isPrivateWorkbenchEmpty || !foreignTabs.isEmpty || hasEarlyEdits else { return }
            let unavailableKeys = detachedEditorKeys(sessionName: sessionName).union(closedEditorPaths)
            let browserEdits = pendingFolderLayouts[sessionName]?[folder]?.browserEdits ?? [:]
            LayoutSnapshotMapper.apply(
                LayoutSnapshotMapper.excludingEditors(matching: unavailableKeys, from: LayoutSnapshotMapper.applyingBrowserEdits(browserEdits, to: chosen)),
                to: tabs,
                fileBrowser: fileBrowserStates[sessionName],
                includeGit: false,
                restoringFolder: folder,
                windowIdForIndex: { index in layoutWindows.first { $0.windowIndex == index }?.stableId },
                makeBrowserState: { BrowserTabState(initialURL: $0.url) }
            )
            tabs.migrateLegacyExplorer(directory: folder)
            tabs.restoreLocalOnlySplit(windowIDs: layoutWindows.map(\.stableId), savedLocalRightTerminalID: tabs.locallySplitTerminalID)
            if let shared = windowManager.sharedTerminalLayouts[sessionName], !windowManager.sharedLayoutsAwaitingFolder.contains(sessionName) {
                tabs.applySharedTerminalLayout(
                    shared,
                    liveWindowIds: Set(sessionWindows.filter { ownsTerminal(hostID: nil, windowID: $0.stableId) }.map(\.stableId)),
                    sessionWindowIds: Set(layoutWindows.map(\.stableId))
                )
            }
            // Restoring establishes the save baseline. Pending edits run after it.
            let indexForWindow: (String) -> Int? = { id in layoutWindows.first { $0.stableId == id }?.windowIndex }
            let restoredLayout = localFolderSnapshot(tabs, sessionName: sessionName, windows: sessionWindows)
            lastObservedLayouts[sessionName] = (folder, restoredLayout, tabs.tabFolders)
            if pendingFolderLayouts[sessionName]?[folder] != nil || !closedEditorPaths.isEmpty {
                let snapshot = LayoutSnapshotMapper.excluding(
                    tabs.tabsOutsideFolder(folder), from: restoredLayout, windowIndexForId: indexForWindow
                )
                var pending = pendingFolderLayouts[sessionName]?[folder] ?? .init(snapshot: snapshot, needsSavedLayout: false)
                pending.snapshot = snapshot
                pending.appliedTerminalRevision = tabs.appliedSharedTerminalLayout?.revision
                pending.needsSavedLayout = false
                pendingFolderLayouts[sessionName]?[folder] = pending
            }
        }
    }

    private func detachedEditorKeys(sessionName: String) -> Set<LayoutSnapshotMapper.FileAttributionKey> {
        Set(coordinator.detachedWindows.workspaces.values.flatMap { workspace in
            workspace.tabs.local[sessionName]?.openFileTabs
                .filter { !$0.isDirectory && !$0.isDeleted }
                .map(LayoutSnapshotMapper.FileAttributionKey.init) ?? []
        })
    }

    /// Periodically save live changes and edits left pending in an earlier folder.
    func persistChangedLayouts() {
        guard detachedWorkspace == nil, isLayoutStoreReady else { return }
        // Group the window list once instead of filtering per session below.
        let windowsBySession = Dictionary(grouping: tmuxService.windows, by: \.sessionName)
        var sharedLayouts: [UUID: RoomTabLayout]?
        for (sessionName, tabs) in roomFileTabsStates {
            // Seeding owns the first store access. Persisting shared terminal
            // placement before it completes can destroy a saved private layout.
            guard
                seededFolders[sessionName] != nil || tabStore.restoredLocalSessions.contains(sessionName),
                !hasPendingLocalTerminalEdits(tabs),
                let sessionWindows = windowsBySession[sessionName]
            else { continue }
            projectLocalSharedTerminalVisibility(sessionName: sessionName, tabs: tabs, windows: sessionWindows)
            let folder = resolveFolder(forSession: sessionName)
            let hasDetached = hasDetachedTabs(hostID: nil, session: sessionName)
            for (editedFolder, pending) in pendingFolderLayouts[sessionName] ?? [:] {
                if hasDetached {
                    // A tab edit can update the saved record without snapshotting a partial workbench.
                    guard pending.needsSavedLayout, pending.snapshot.isEmpty, !pending.waitsForDetachedTabs else { continue }
                } else {
                    guard editedFolder != folder else { continue }
                }
                saveLocalFolderLayout(pending, sessionName: sessionName, folder: editedFolder)
            }
            guard let folder else { continue }
            if sharedLayouts == nil {
                sharedLayouts = coordinator.sharedSessionTabLayouts
            }
            persistChangedLayout(sessionName: sessionName, tabs: tabs, sessionWindows: sessionWindows, folder: folder, sharedLayouts: sharedLayouts)
        }
    }

    private func localLayoutTabOrder(
        _ tabs: RoomFileTabsState, sessionName: String, windows: [LocalTmuxWindow], sharedLayouts: [UUID: RoomTabLayout]? = nil
    ) -> [TabDragPayload] {
        let panes = tabs.localTabPanes(sessionName: sessionName, windows: windows, paneStates: windowManager.paneStates)
        let localSnapshot = (layouts: sharedLayouts ?? coordinator.sharedSessionTabLayouts, windows: windows)
        let order = tabs.localPresentedTabOrder(
            windows: windows, panes: panes, layout: sharedTabLayout(hostID: nil, session: sessionName, localSnapshot: localSnapshot)?.snapshot
        )
        return tabs.tabOrderKeepingHiddenLinks(order)
    }

    private func localFolderSnapshot(
        _ tabs: RoomFileTabsState, sessionName: String, windows: [LocalTmuxWindow],
        excluding excludedTabs: Set<TabDragPayload> = [], sharedLayouts: [UUID: RoomTabLayout]? = nil
    ) -> SavedFolderLayout {
        let routes = windowManager.layoutWindows(forSession: sessionName)
        // Native-window visibility may temporarily collapse the UI without changing session placement.
        let hiddenRight = tabs.appliedSharedTerminalLayout?.rightWindowIds ?? []
        return LayoutSnapshotMapper.snapshot(
            from: tabs, fileBrowser: fileBrowserStates[sessionName], excluding: excludedTabs,
            tabOrder: localLayoutTabOrder(tabs, sessionName: sessionName, windows: windows, sharedLayouts: sharedLayouts),
            hiddenRightWindowIDs: hiddenRight,
            windowIndexForId: { id in routes.first { $0.stableId == id }?.windowIndex ?? windows.first { $0.stableId == id }?.windowIndex }
        )
    }

    func persistChangedLayout(
        sessionName: String, tabs: RoomFileTabsState, sessionWindows: [LocalTmuxWindow], folder: String, replayingEdit: Bool = false,
        sharedLayouts: [UUID: RoomTabLayout]? = nil
    ) {
        let canSave = !hasDetachedTabs(hostID: nil, session: sessionName)
        let previous = lastObservedLayouts[sessionName]
        guard canSave || previous == nil else { return }
        let indexForWindow: (String) -> Int? = { id in sessionWindows.first { $0.stableId == id }?.windowIndex }
        let liveLayout = localFolderSnapshot(tabs, sessionName: sessionName, windows: sessionWindows, sharedLayouts: sharedLayouts)
        let snapshot = LayoutSnapshotMapper.excluding(
            tabs.tabsOutsideFolder(folder), from: liveLayout, windowIndexForId: indexForWindow
        )
        let pending = pendingFolderLayouts[sessionName]?[folder]
        if previous == nil, pending == nil, !replayingEdit, seededFolders[sessionName] == nil {
            lastObservedLayouts[sessionName] = (folder, liveLayout, tabs.tabFolders)
            return
        }
        if let previous, previous.folder != folder, pending == nil, !replayingEdit {
            lastObservedLayouts[sessionName] = (folder, liveLayout, tabs.tabFolders)
            return
        }
        if
            let previous, !replayingEdit || previous.folder == folder,
            pending == nil {
            // Use the ownership at capture time, including tabs that have since closed or moved to this folder.
            let previouslyExcluded = Set(previous.tabFolders.compactMap { $0.value.contains(folder) ? nil : $0.key })
            let previousSnapshot = LayoutSnapshotMapper.excluding(
                previouslyExcluded, from: previous.liveLayout, windowIndexForId: indexForWindow
            )
            if previousSnapshot.isSameWorkbench(as: snapshot) {
                return
            }
        }
        let shouldSave = canSave && (pending != nil || !snapshot.isEmpty)
        if shouldSave || previous == nil {
            lastObservedLayouts[sessionName] = (folder, liveLayout, tabs.tabFolders)
        }
        guard shouldSave else {
            if !canSave, pending == nil, !snapshot.isEmpty {
                markFolderLayoutPending(sessionName: sessionName, folder: folder, tabs: tabs)
            }
            return
        }
        let updatesTabOrder = previous?.folder == folder
            && (previous?.liveLayout.tabOrder != liveLayout.tabOrder || previous?.liveLayout.linkedTabOrder != liveLayout.linkedTabOrder)
        if var pending {
            pending.updatesTabOrder = pending.updatesTabOrder || updatesTabOrder
            if !pending.needsSavedLayout, windowManager.sharedTerminalLayoutFolders[sessionName].map({ $0 != folder }) != true {
                pending.snapshot = snapshot
                pending.appliedTerminalRevision = tabs.appliedSharedTerminalLayout?.revision
            }
            saveLocalFolderLayout(pending, sessionName: sessionName, folder: folder)
        } else {
            let needsSavedLayout = seededFolders[sessionName] != folder
            saveLocalFolderLayout(
                .init(
                    snapshot: snapshot, needsSavedLayout: needsSavedLayout,
                    appliedTerminalRevision: tabs.appliedSharedTerminalLayout?.revision, updatesTabOrder: updatesTabOrder
                ),
                sessionName: sessionName, folder: folder
            )
        }
    }

    // MARK: - Remote (viewer) sessions — issue #608

    /// Canonical project folder for a remote session, read from the viewer's
    /// synced `RoomStore`. Mirrors `resolveFolder(forSession:)` but uses
    /// **string-only** normalization: a remote path lives on the host's disk, so
    /// it must never be expanded/symlink-resolved against the viewer's. `nil`
    /// until a pane (and thus a path) for the session has synced.
    func resolveRemoteFolder(hostId: String, sessionName: String) -> String? {
        guard let roomStore = coordinator.remoteRoomStore else { return nil }
        let sessionWindows = roomStore.windows(for: hostId)
            .filter { $0.sessionName == sessionName }
        return resolveRemoteFolder(in: sessionWindows)
    }

    /// Same as `resolveRemoteFolder(hostId:sessionName:)` but off a precomputed
    /// window list, so the persist loop can group a host's windows once.
    func resolveRemoteFolder(in sessionWindows: [TmuxWindow]) -> String? {
        guard
            let active = sessionWindows.first(where: \.isWindowActive) ?? sessionWindows.first,
            let pane = active.activePane
        else { return nil }
        let raw = pane.agentSession?.detectedProjectPath ?? pane.currentPath
        return LayoutFolderKey.canonicalizeRemote(raw)
    }

    /// Remote counterpart of `seedLayoutIfNeeded`: restore the selected remote
    /// session's workbench from the folder's persisted record — once, and only
    /// while still empty. Records are keyed by `(pairId, folder)`, so a viewer
    /// restores its own arrangement for that remote folder and never collides
    /// with local (`layoutHost`) records.
    ///
    /// Directory and web tabs are private. Terminal placement still comes from
    /// the Host's shared layout; remote Files never use the local legacy tree.
    func seedRemoteLayoutIfNeeded() {
        guard detachedWorkspace == nil else { return }
        guard isLayoutStoreReady, let remote = selectedRemoteRoom else { return }
        let key = remoteTabsKey(hostId: remote.hostId, sessionName: remote.sessionName)
        guard !tabStore.restoredRemoteSessions.contains(key) else { return }

        let tabs = remoteRoomTabsStates[key] ?? {
            let new = RoomFileTabsState()
            remoteRoomTabsStates[key] = new
            return new
        }()
        guard
            !seededRemoteSessions.contains(key),
            seedingRemoteSessions[key] == nil
        else { return }

        // Don't seed a session the user has already populated.
        if !tabs.isPrivateWorkbenchEmpty {
            seededRemoteSessions.insert(key)
            return
        }
        guard let folder = resolveRemoteFolder(hostId: remote.hostId, sessionName: remote.sessionName) else {
            // Folder not synced yet — leave unmarked so a later change retries.
            return
        }
        let attempt = UUID()
        seedingRemoteSessions[key] = attempt

        let recordKey = SavedFolderRecord.Key(host: remote.hostId, folder: folder)
        Task {
            defer {
                if seedingRemoteSessions[key] == attempt {
                    seedingRemoteSessions.removeValue(forKey: key)
                }
            }
            let stored = await layoutStore.record(recordKey)?.layout

            // The store await may have suspended across a disconnect/unpair that
            // cleared this host's sessions. Don't resurrect a gone session.
            guard
                seedingRemoteSessions[key] == attempt, remoteRoomTabsStates[key] === tabs,
                let roomStore = coordinator.remoteRoomStore,
                roomStore.rooms(for: remote.hostId).contains(where: { $0.sessionName == remote.sessionName })
            else { return }

            guard resolveRemoteFolder(hostId: remote.hostId, sessionName: remote.sessionName) == folder else {
                seedingRemoteSessions.removeValue(forKey: key)
                seedRemoteLayoutIfNeeded()
                return
            }

            let sessionWindows = remoteRoomWindows(hostId: remote.hostId, sessionName: remote.sessionName)
            let chosen = stored.map(LayoutSnapshotMapper.viewerPrivateLayout(from:))
            if let chosen, !chosen.isEmpty, tabs.isPrivateWorkbenchEmpty {
                LayoutSnapshotMapper.apply(
                    chosen,
                    to: tabs,
                    fileBrowser: nil,
                    windowIdForIndex: { _ in nil },
                    makeBrowserState: { BrowserTabState(initialURL: $0.url) }
                )
            }
            if
                let shared = coordinator.remoteRoomStore?.sharedTerminalLayout(
                    for: remote.hostId,
                    sessionName: remote.sessionName
                ) {
                tabs.applySharedTerminalLayout(
                    shared,
                    liveWindowIds: Set(sessionWindows.map(\.stableId).filter { ownsTerminal(hostID: remote.hostId, windowID: $0) })
                )
            }
            // Baseline the change-gate from the *applied* state (apply clamps the
            // split ratio and resolves window refs) so seeding doesn't trigger an
            // immediate redundant re-save.
            lastPersistedRemoteLayouts[key] = LayoutSnapshotMapper.viewerPrivateLayout(
                from: LayoutSnapshotMapper.snapshot(
                    from: tabs,
                    fileBrowser: nil,
                    windowIndexForId: { id in sessionWindows.first { $0.stableId == id }?.windowIndex }
                )
            )
            // Upgrade the old record after applying the checked layout so this
            // write cannot suspend restoration between validation and use.
            if let chosen, chosen != stored {
                if chosen.isEmpty {
                    await layoutStore.remove(recordKey)
                } else {
                    await layoutStore.save(SavedFolderRecord(
                        host: remote.hostId,
                        folder: folder,
                        lastActive: Date(),
                        layout: chosen
                    ))
                }
            }
            if seedingRemoteSessions[key] == attempt, remoteRoomTabsStates[key] === tabs {
                seededRemoteSessions.insert(key)
            }
        }
    }

    /// Remote counterpart of `persistChangedLayouts`: persist every remote
    /// session whose private browser-tab layout changed since its last write,
    /// keyed by `(pairId, folder)`. `fileTabs` come out empty (remote file
    /// browsing doesn't exist). Sessions whose folder no longer resolves (host
    /// disconnected, panes cleared) are skipped, so a vanished session never
    /// writes a stale record.
    func persistChangedRemoteLayouts() {
        guard detachedWorkspace == nil else { return }
        guard let roomStore = coordinator.remoteRoomStore else { return }
        // Fetch each host's windows once (groups all panes) instead of
        // re-deriving them per session below.
        let hostIds = Set(remoteRoomTabsStates.keys.map(\.hostId))
        let windowsByHost = Dictionary(
            uniqueKeysWithValues: hostIds.map { ($0, roomStore.windows(for: $0)) }
        )
        for (key, tabs) in remoteRoomTabsStates {
            // The restore read owns the first store access. Never persist the
            // terminal-only state that exists while that read is in flight.
            guard seededRemoteSessions.contains(key) else { continue }
            guard !hasDetachedTabs(hostID: key.hostId, session: key.sessionName) else { continue }
            let sessionWindows = (windowsByHost[key.hostId] ?? [])
                .filter { $0.sessionName == key.sessionName }
            guard let folder = resolveRemoteFolder(in: sessionWindows) else { continue }
            let snapshot = LayoutSnapshotMapper.viewerPrivateLayout(
                from: LayoutSnapshotMapper.snapshot(
                    from: tabs,
                    fileBrowser: nil,
                    windowIndexForId: { id in sessionWindows.first { $0.stableId == id }?.windowIndex }
                )
            )
            guard lastPersistedRemoteLayouts[key] != snapshot else { continue }
            lastPersistedRemoteLayouts[key] = snapshot

            let recordKey = SavedFolderRecord.Key(host: key.hostId, folder: folder)
            let record = SavedFolderRecord(
                host: key.hostId,
                folder: folder,
                lastActive: Date(),
                layout: snapshot
            )
            // Chain on the session's prior save so writes land in order.
            let previous = pendingRemoteLayoutSaves[key]
            pendingRemoteLayoutSaves[key] = Task {
                await previous?.value
                if snapshot.isEmpty {
                    await layoutStore.remove(recordKey)
                } else {
                    await layoutStore.save(record)
                }
            }
        }
    }
}
