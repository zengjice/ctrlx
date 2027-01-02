#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import SwiftUI

    /// Renders a multi-pane tmux window on iOS.
    ///
    /// Parses the window's layout string using `TmuxLayoutParser` to arrange
    /// `LiveTerminalView` instances in the correct split arrangement,
    /// matching the macOS `WindowPaneLayoutView`.
    struct WindowLayoutView: View {
        let sessionName: String
        let hostId: String
        let relayClient: ViewerRelayClient
        let settings: IOSSettings
        let fileWorkspace: IOSFileBrowserWorkspace
        @Binding var initialSessionFit: NewRoomSizing.InitialFit?
        let automaticallyFitOnEntry: Bool
        let restoresSelection: Bool
        let onMoveAgentTab: ((MoveAgentTab) -> Void)?
        let onOpenRoom: ((RoomNavigation) -> Void)?
        let onAgentForked: ((CreatedWorkspacePaneReceipt) -> Void)?
        let onWindowCreated: ((CreatedWorkspacePaneReceipt) -> Void)?
        let scopedPaneID: String?
        let scopedWorkspaceRoomID: UUID?
        let scopedAgentID: AgentID?
        let unifiedNotesOverride: UnifiedRoomNotesOverride?
        let onOpenRoomTabs: (() -> Void)?
        let onSelectUnifiedResource: ((WorkspaceRoomResourceTabID) -> Void)?
        let unifiedTabsOverride: UnifiedRoomTabsOverride?
        let roomTabSwipe: WorkspaceRoomTabSwipeBridge?
        @Binding private var initialPaneSelection: InitialPaneSelection

        @Environment(RoomStore.self) private var roomStore
        @Environment(IOSFileBrowserWorkspaceStore.self) private var fileWorkspaces
        @Environment(ViewerConnectionManager.self) private var connectionManager
        @Environment(WorkspaceRoomStore.self) private var workspaceRoomStore: WorkspaceRoomStore?
        @Environment(\.dismiss) private var dismiss
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorSchemeContrast) private var colorSchemeContrast
        @Environment(\.agentWorkflowNavigation) private var workflowNavigation
        @Environment(\.openAgentWorkflowsSheet) private var openAgentWorkflowsSheet
        @Environment(\.roomNotesSheetPresenter) private var notesSheetPresenter
        @Environment(\.iosRoomNavigationEpoch) private var roomNavigationEpoch

        /// The currently selected window within the session
        @State private var selectedWindowId: String?
        @State private var didPrepareEntrySelection = false
        @State private var pendingFileLink: TerminalFileLinkRequest?
        private struct ArchivedAgentsPresentation: Identifiable {
            let id: UUID
            let title: String
        }

        private struct PendingArchiveNoteWindow: Identifiable {
            let id = UUID()
            let window: TmuxWindow
            let sourceToken: WorkspaceRoomSourceToken?
        }

        private struct PendingArchiveCloseRecovery: Identifiable {
            let id = UUID()
            let message: String
            let window: TmuxWindow
            let inputBinding: ViewerWorkspaceInputBinding
            let closesSession: Bool
            let confirmedPaneIDs: Set<String>
            let expectedSharedPaneClose: Bool
            let scopedWorkspaceRoomID: UUID?
            let expectedAgentID: AgentID?
            let sourceToken: WorkspaceRoomSourceToken?
        }

        @State private var fallbackNotesPresentation: RoomNotesSheetPresenter.Presentation?
        @State private var archivedAgentsPresentation: ArchivedAgentsPresentation?
        @State private var pendingArchivedRoomNavigation: RoomNavigation?
        @State private var pendingArchivedLaunchTarget: PendingArchivedLaunchTarget?
        @State private var pendingArchiveNoteWindow: PendingArchiveNoteWindow?
        @State private var pendingArchiveCloseRecovery: PendingArchiveCloseRecovery?
        @State private var artifactPreview: TerminalArtifactPreview?
        @State private var artifactPreviewIsPresented = false
        @State private var previewFilesLink: TerminalFileLinkRequest?
        @State private var previewKeyboardRestore = ArtifactPreviewKeyboardRestore()
        private struct FilesOpenRequest: Equatable {
            let paneID: String
            let new: Bool
            let inputBinding: ViewerWorkspaceInputBinding
        }

        private struct SimulatorOpenRequest: Equatable {
            let paneID: String
            let createsNew: Bool
            let inputBinding: ViewerWorkspaceInputBinding
        }

        private struct ResourceOpenRequest: Equatable {
            let request: ResourceTabRequest
            let returnPane: WorkspacePaneIdentity?
        }

        private enum WindowShortcutScope {
            case terminal
            case linkedTab(sourcePaneID: String?)

            var sourcePaneID: String? {
                guard case let .linkedTab(sourcePaneID) = self else { return nil }
                return sourcePaneID
            }

            var includesFork: Bool {
                guard case .terminal = self else { return false }
                return true
            }
        }

        @State private var pendingSimulatorRequest: SimulatorOpenRequest?
        @State private var pendingFilesRequest: FilesOpenRequest?
        @State private var pendingBrowserDownload: String?
        @State private var pendingResourceRequest: ResourceOpenRequest?
        @State private var pendingFilesClose: PendingHostFilesClose?
        @State private var pendingBrowserLink: TerminalBrowserLinkRequest?
        @State private var browserSelection = IOSHostTabSelection()
        @State private var simulatorSelection = IOSHostTabSelection()
        @State private var annotationHandoff = AnnotationTerminalHandoff()
        @State private var isResourceAnnotating = false
        @State private var resourceNavigationFeedback = 0
        @State private var windowSwitchFeedback = 0
        @State private var edgeBounceFeedback = 0
        @State private var swipePreview = FluidSwipePreview.idle
        @State private var activeRoomSwipeSession: IOSWorkspaceRoomTabNavigation.SwipeSession?
        @State private var barSwipeOffset: CGFloat = 0
        @State private var showsWindowTabs = false
        @State private var windowTabsArePresented = false
        @State private var pendingWindowTabAction: WindowTabAction?
        @State private var pendingRoomAgentSelection: AgentID?
        @State private var terminalContentHeight: CGFloat?
        @State private var terminalHeightWhileShowingTabPanel: CGFloat?

        /// The currently selected pane (receives keyboard input)
        @State private var activePaneId: String?
        @State private var mouseReportingPaneIDs: Set<String> = []

        /// Whether the software keyboard is requested for the selected pane.
        /// Terminal shortcuts remain available when this is false.
        @State private var isKeyboardActive: Bool

        /// Ordered sender shared by non-key toolbar actions (voice, phrases, agent commands, custom buttons).
        @State private var externalInputSenders: [String: @MainActor ([TmuxKey], Bool) -> Bool] = [:]
        /// Dedicated sender for explicit single-key buttons on `TerminalKeyboardBar`.
        @State private var toolbarKeySenders: [String: @MainActor (TmuxKey, UUID?) -> InteractiveTerminalView.ToolbarKeyResolution?] = [:]
        @State private var toolbarInputTokens: [String: @MainActor () -> UUID?] = [:]
        @State private var voiceInputContextProviders: [String: TerminalVoiceInputContextProvider] = [:]
        @State private var cursorNavigationCancellations: [String: @MainActor () -> Void] = [:]
        @State private var terminalInputReadiness: [String: @MainActor () -> Bool] = [:]
        @State private var keyboardDismissalInputs = TerminalKeyboardDismissalInputs()
        @State private var terminalCopyActions: [String: @MainActor () -> Void] = [:]
        @State private var copySnapshotPaneID: String?
        @State private var terminalLinkOrAlertPaneIDs: Set<String> = []
        // The attachment toolbar keeps this state while the full-screen camera covers the page.
        @State private var attachmentPresentationIsActive = false
        @State private var terminalInputRevision: UInt64 = 0
        @State private var voiceSession = TerminalVoiceInputSession()
        @State private var quickActionPresentation = TerminalQuickActionPresentation()

        /// Service for the active pane's Claude session (nil if no session)
        @State private var activeService: SessionDetailService?
        @State private var isViewVisible = false
        @State private var noteTerminalWorkspaceLifetime = IOSRoomNoteWorkspaceLifetime()

        @State private var roomInfoSource: RoomInfoSource?
        @State private var isApprovingHooks = false

        private struct RoomInfoSource: Identifiable {
            let pane: PaneState
            let service: SessionDetailService

            var id: String {
                pane.paneId
            }
        }

        @State private var isResizing = false
        @State private var viewportGrids: [String: TerminalViewportSizing.Grid] = [:]
        @State private var automaticTabFit = TerminalTabFit()
        @State private var wasBackgrounded = false

        @State private var newAgentConfiguration: NewAgentTabConfiguration?
        @State private var agentForkConfiguration: AgentForkConfiguration?
        @State private var creationSheetIsPresented = false
        @State private var isCreatingWindow = false
        @State private var restartingAgentPaneIDs: Set<String> = []
        @State private var chatPaneIDs: Set<String> = []
        @State private var isChatResourceExpanded = false
        @State private var chatPresentation = AgentChatPresentation()
        /// Follow and fit the returned pane independently of snapshot arrival order.
        @State private var windowCreation = NewRoomCreation()

        /// Width of the navigation bar (measured from the full-width content
        /// area). Used to cap the centered title so it doesn't bleed behind the
        /// bar buttons — see `principalTitleMaxWidth`.
        @State private var barWidth: CGFloat = 0

        /// Terminal titles detected via OSC escape sequences, keyed by pane ID
        @State private var terminalTitles: [String: String] = [:]

        /// Latest clipboard content from each pane, keyed by pane ID
        @State private var clipboardContents: [String: String] = [:]
        @State private var clipboardImagePaste: TerminalImagePasteRequest?

        /// The last value this view wrote to the system pasteboard.
        ///
        /// Used to dedupe redundant writes when `clipboardContents` republishes
        /// the same value. Reading the clipboard back to compare would trigger
        /// iOS's paste-permission prompt whenever a different process owns the
        /// pasteboard, so we track the last write locally instead.
        @State private var lastWrittenClipboardContent: String?

        /// Tracks app foreground state for clipboard sync
        @Environment(\.scenePhase) private var scenePhase

        @Dependency(ClipboardClient.self) private var clipboard

        /// Close confirmation state for showing alert with running processes
        @State private var closeConfirmation: TerminalCloseConfirmation<TmuxWindow>?
        @State private var logoutConfirmation: AgentLogoutConfirmation?

        /// Error message from failed window commands
        @State private var commandError: String?
        @State private var hookTrustMessage: String?

        /// Rename-window alert state: the window being renamed (if any).
        @State private var renamingWindow: TmuxWindow?
        @State private var renamingWindowBinding = ViewerWorkspaceInputBinding.unavailable
        @State private var renamingAgentTarget: AgentSessionControlTarget?

        /// Text bound to the rename-window alert field.
        @State private var renameWindowText = ""
        /// Non-blocking banner for secondary Agent session title sync feedback.
        @State private var renameSyncNotice: AgentSessionRenameNotice?
        @State private var retryingRenameSync = false

        init(
            sessionName: String,
            hostId: String,
            relayClient: ViewerRelayClient,
            settings: IOSSettings,
            fileWorkspace: IOSFileBrowserWorkspace,
            initialSessionFit: Binding<NewRoomSizing.InitialFit?>,
            automaticallyFitOnEntry: Bool = true,
            restoresSelection: Bool = false,
            initialPaneSelection: Binding<InitialPaneSelection> = .constant(.init(paneID: nil)),
            onMoveAgentTab: ((MoveAgentTab) -> Void)? = nil,
            onOpenRoom: ((RoomNavigation) -> Void)? = nil,
            onAgentForked: ((CreatedWorkspacePaneReceipt) -> Void)? = nil,
            onWindowCreated: ((CreatedWorkspacePaneReceipt) -> Void)? = nil,
            scopedPaneID: String? = nil,
            scopedWorkspaceRoomID: UUID? = nil,
            scopedAgentID: AgentID? = nil,
            unifiedNotesOverride: UnifiedRoomNotesOverride? = nil,
            onOpenRoomTabs: (() -> Void)? = nil,
            onSelectUnifiedResource: ((WorkspaceRoomResourceTabID) -> Void)? = nil,
            unifiedTabsOverride: UnifiedRoomTabsOverride? = nil,
            roomTabSwipe: WorkspaceRoomTabSwipeBridge? = nil
        ) {
            self.sessionName = sessionName
            self.hostId = hostId
            self.relayClient = relayClient
            self.settings = settings
            self.fileWorkspace = fileWorkspace
            let restoresTerminal = !initialPaneSelection.wrappedValue.isPending && restoresSelection
            self._selectedWindowId = State(initialValue: restoresTerminal ? fileWorkspace.restoredWindowID : nil)
            self._activePaneId = State(initialValue: restoresTerminal ? fileWorkspace.restoredPaneID : nil)
            self._initialSessionFit = initialSessionFit
            self.automaticallyFitOnEntry = automaticallyFitOnEntry
            self.restoresSelection = restoresSelection
            self.onMoveAgentTab = onMoveAgentTab
            self.onOpenRoom = onOpenRoom
            self.onAgentForked = onAgentForked
            self.onWindowCreated = onWindowCreated
            self.scopedPaneID = scopedPaneID
            self.scopedWorkspaceRoomID = scopedWorkspaceRoomID
            self.scopedAgentID = scopedAgentID
            self.unifiedNotesOverride = unifiedNotesOverride
            self.onOpenRoomTabs = onOpenRoomTabs
            self.onSelectUnifiedResource = onSelectUnifiedResource
            self.unifiedTabsOverride = unifiedTabsOverride
            self.roomTabSwipe = roomTabSwipe
            self._initialPaneSelection = initialPaneSelection
            self._isKeyboardActive = State(initialValue: settings.showTerminalKeyboardOnEntry)
        }

        /// Unfiltered physical windows in this tmux session (used for accurate close-scope checks).
        private var unfilteredSessionWindows: [TmuxWindow] {
            roomStore.windows(for: hostId)
                .filter { $0.sessionName == sessionName }
                .sorted { $0.windowIndex < $1.windowIndex }
        }

        /// Visible windows in this view: pane-isolated when `scopedPaneID` is set inside a unified
        /// Room, or excluding panes claimed by unified Rooms when viewing an unassigned fallback directory.
        private var sessionWindows: [TmuxWindow] {
            let all = unfilteredSessionWindows
            if let scopedPaneID {
                return all.compactMap { $0.scopedToPane(paneID: scopedPaneID) }
            }
            let claimed = workspaceRoomStore?.claimedAgentIDs(forRemotePairID: hostId) ?? []
            guard
                !claimed.isEmpty,
                let hostUUID = roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID else {
                return all
            }
            return all.compactMap { $0.excludingClaimedPanes(hostID: hostUUID, claimedAgentIDs: claimed) }
        }

        private var sharedTabSessionID: UUID? {
            relayClient.resourceRooms.first(where: { $0.name == sessionName })?.id
                ?? sessionWindows.first?.panes.first?.workspaceIdentity?.sessionID
        }

        private var sharedTabLayout: RoomTabLayout? {
            guard let id = sharedTabSessionID, let layouts = roomStore.roomTabLayoutsByHost[hostId] else { return nil }
            if let layout = layouts[id], layout.revision > 0 {
                return layout
            }
            return .init(
                order: linkedTabs.initialSharedOrder(topLevelOrder: fileWorkspace.topLevelTabOrder),
                supportsGroupReordering: layouts[id]?.supportsGroupReordering,
                supportsResourceKindGroups: layouts[id]?.supportsResourceKindGroups
            )
        }

        private var windowSelectionCandidates: [WindowSelectionCandidate] {
            sessionWindows.map { window in
                WindowSelectionCandidate(
                    windowId: window.id,
                    paneId: window.activePane?.paneId ?? window.panes.first?.paneId,
                    isActive: window.isWindowActive,
                    paneIDs: window.panes.map(\.paneId),
                    stableWindowId: window.stableId
                )
            }
        }

        /// The current window data from the session store
        private var window: TmuxWindow? {
            guard !initialPaneSelection.isPending, !fileWorkspace.hasPendingTerminalSelection else { return nil }
            // Window indexes change during reordering; the focused pane does not.
            if let activePaneId, let owner = sessionWindows.first(where: { $0.panes.contains { $0.paneId == activePaneId } }) {
                return owner
            }
            if let selectedWindowId {
                return sessionWindows.first { $0.id == selectedWindowId }
            }
            // Default to the active window in the session
            return sessionWindows.first(where: \.isWindowActive) ?? sessionWindows.first
        }

        /// Use the displayed window's name, matching the window switcher.
        /// Keep the session name only while window data is unavailable.
        private var navigationTitle: String {
            if let tab = selectedSimulator {
                return tab.title
            }
            if let tab = selectedBrowser {
                return tab.title.isEmpty ? "Browser" : tab.title
            }
            if let tab = selectedFile {
                return tab.title
            }
            guard let window else { return sessionName }
            return windowTabLabel(for: window)
        }

        /// Upper bound for the centered title in the navigation bar.
        ///
        /// SwiftUI sizes a `.principal` toolbar item to its intrinsic width and
        /// centers it, so a long title must be explicitly capped or it draws
        /// behind the leading back button and the trailing toolbar buttons
        /// (#600). Reserve room on each side for the circular bar buttons (and
        /// their insets); the title then truncates with a trailing ellipsis.
        /// Returns `nil` until the width is measured, leaving the title uncapped
        /// for that first layout pass.
        private var principalTitleMaxWidth: CGFloat? {
            guard barWidth > 0 else { return nil }
            // ~44pt circular bar button hit area + ~28pt inset on each side.
            // May need tuning if button sizes change or on iPad slide-over.
            let reservedPerSide: CGFloat = 72
            return max(120, barWidth - reservedPerSide * 2)
        }

        private var roomFiles: [FileBrowserTab] {
            guard let scopedWorkspaceRoomID else { return fileWorkspace.tabs }
            return fileWorkspace.tabs.filter { tab in
                tab.sourceRoomID == scopedWorkspaceRoomID
                    || (tab.sourceRoomID == nil && scopedPaneID != nil && tab.sourcePaneID == scopedPaneID)
            }
        }

        private var selectedFile: FileBrowserTab? {
            guard onSelectUnifiedResource == nil else { return nil }
            guard let selected = fileWorkspace.selected else { return nil }
            return roomFiles.contains(where: { $0.id == selected.id }) ? selected : nil
        }

        private var linkedTabs: IOSPaneLinkedTabs {
            IOSPaneLinkedTabs(
                files: roomFiles,
                browsers: roomBrowsers,
                simulators: roomSimulators,
                windows: sessionWindows,
                storedOrder: fileWorkspace.linkedTabOrder,
                ordersGroups: fileWorkspace.ordersTabGroups
            )
        }

        private var selectedLinkedTab: PaneLinkedTabID? {
            if let tab = selectedSimulator {
                return .simulator(tab.id)
            }
            if let tab = selectedBrowser {
                return .browser(tab.id)
            }
            return selectedFile.map { .file($0.id) }
        }

        private var selectedRoomTab: RoomTabID? {
            selectedLinkedTab?.roomTabID ?? window?.roomTabID
        }

        private var selectedGroupTab: RoomTabGroupSelection<RoomTabID>? {
            linkedTabs.groupSelection(selectedRoomTab, layout: sharedTabLayout, topLevelOrder: fileWorkspace.topLevelTabOrder)
        }

        private var selectedLinkedTabShortcuts: (window: TmuxWindow?, scope: WindowShortcutScope)? {
            guard let selectedLinkedTab else { return nil }
            let source = linkedTabs.returnTarget(for: selectedLinkedTab, openedFrom: nil)
            return (source?.window, .linkedTab(sourcePaneID: source?.paneID))
        }

        private func resourceReturnTarget(_ tab: PaneLinkedTabID) -> (paneID: String, window: TmuxWindow)? {
            linkedTabs.returnTarget(for: tab, openedFrom: fileWorkspace.resourceReturnPanes[tab])
        }

        private func returnToLinkedTabSource(_ tab: PaneLinkedTabID) {
            guard selectedLinkedTab == tab, let source = resourceReturnTarget(tab) else { return }
            selectTerminalWindow(source.window, preferredPaneID: source.paneID)
        }

        private func hasAdjacentLinkedTab(_ source: PaneLinkedTabID, direction: Int) -> Bool {
            if sharedTabLayout?.groups[source.roomTabID] != nil {
                return adjacentTopLevelTarget(from: .resource(source), direction: direction) != nil
            }
            switch linkedTabs.adjacentLinkedTab(
                source,
                direction: direction,
                layout: sharedTabLayout,
                topLevelOrder: fileWorkspace.topLevelTabOrder
            ) {
            case .tab:
                return true
            case let .sourcePane(id):
                return sessionWindows.contains { $0.panes.contains { $0.paneId == id } }
            case nil:
                return false
            }
        }

        private func selectAdjacentLinkedTab(_ source: PaneLinkedTabID, direction: Int) {
            guard !showsTabPanel, !creationSheetIsPresented, !quickActionPresentation.suspendsTerminalInput else { return }
            if sharedTabLayout?.groups[source.roomTabID] != nil {
                selectAdjacentTopLevel(.resource(source), direction: direction)
                return
            }
            switch linkedTabs.adjacentLinkedTab(
                source,
                direction: direction,
                layout: sharedTabLayout,
                topLevelOrder: fileWorkspace.topLevelTabOrder
            ) {
            case let .tab(item):
                initialPaneSelection.cancel()
                _ = PushNotificationService.shared.consumePendingDeepLink()
                fileWorkspace.selectedID = nil
                browserSelection.selectedID = nil
                simulatorSelection.selectedID = nil
                switch item {
                case let .file(id): fileWorkspace.selectedID = id
                case let .browser(id): browserSelection.selectedID = id
                case let .simulator(id): simulatorSelection.selectedID = id
                }
            case let .sourcePane(id):
                guard let target = sessionWindows.first(where: { $0.panes.contains { $0.paneId == id } }) else { return }
                selectTerminalWindow(target, preferredPaneID: id)
                if relayClient.isHostConnected {
                    let binding = relayClient.workspaceInputState.binding(paneID: id)
                    Task { await sendCommand(.selectTmuxPane, paneId: id, inputBinding: binding) }
                }
            case nil: break
            }
        }

        private func adjacentTopLevelTarget(from source: IOSTopLevelTabID, direction: Int) -> (target: IOSTopLevelTabID, title: String)? {
            if let layout = sharedTabLayout, let id = source.roomTabID {
                let tabs = linkedTabs.sharedEntries(layout, topLevelOrder: fileWorkspace.topLevelTabOrder).flatMap { entry in
                    if case let .group(group, _) = entry, group.isAutomatic {
                        return [RoomTabID]()
                    }
                    return entry.tabs
                }
                guard let index = tabs.firstIndex(of: id), tabs.indices.contains(index + direction) else { return nil }
                let next = tabs[index + direction]
                if let window = sessionWindows.first(where: { $0.roomTabID == next }) {
                    return (IOSTopLevelTabID(window: window), windowTabLabel(for: window))
                }
                if let resource = linkedTabs.items.first(where: { $0.roomTabID == next }) {
                    return (.resource(resource), topLevelTabTitle(for: .resource(resource)))
                }
                return nil
            }
            let items = linkedTabs.topLevel(stored: fileWorkspace.topLevelTabOrder)
            guard let index = items.firstIndex(of: source), items.indices.contains(index + direction) else { return nil }
            let next = items[index + direction]
            return (next, topLevelTabTitle(for: next))
        }

        private func topLevelTabTitle(for item: IOSTopLevelTabID) -> String {
            switch item {
            case let .resource(resource):
                switch resource {
                case let .file(id):
                    return fileWorkspace.tabs.first(where: { $0.id == id })?.title ?? "Files"
                case let .browser(id):
                    return roomBrowsers.first(where: { $0.id == id }).map { $0.title.isEmpty ? "Browser" : $0.title } ?? "Browser"
                case let .simulator(id):
                    return roomSimulators.first(where: { $0.id == id })?.title ?? "Simulator"
                }
            default:
                if let target = sessionWindows.first(where: { IOSTopLevelTabID(window: $0) == item }) {
                    return windowTabLabel(for: target)
                }
                return "Tab"
            }
        }

        private func selectAdjacentTopLevel(_ source: IOSTopLevelTabID, direction: Int) {
            guard let resolved = adjacentTopLevelTarget(from: source, direction: direction) else { return }
            selectTopLevel(resolved.target)
        }

        private func selectTopLevel(_ item: IOSTopLevelTabID) {
            switch item {
            case let .resource(resource):
                switch resource {
                case let .file(id): performWindowTabAction(.selectFiles(id))
                case let .browser(id): performWindowTabAction(.selectBrowser(id))
                case let .simulator(id): performWindowTabAction(.selectSimulator(id))
                }
            default:
                if let target = sessionWindows.first(where: { IOSTopLevelTabID(window: $0) == item }) {
                    selectTerminalWindow(target)
                }
            }
        }

        private var terminalIsVisible: Bool {
            selectedBrowser == nil && selectedSimulator == nil && selectedFile == nil
        }

        private var visibleTerminalWindow: TmuxWindow? {
            terminalIsVisible ? window : nil
        }

        private func containsVisiblePane(_ pane: PaneState) -> Bool {
            guard let current = visibleTerminalWindow?.panes.first(where: { $0.paneId == pane.paneId }) else { return false }
            return pane.workspaceIdentity?.isSamePane(as: current.workspaceIdentity) ?? true
        }

        private var isSessionInfoSourceVisible: Bool {
            roomInfoSource.map { containsVisiblePane($0.pane) } == true
        }

        private var isNotesSheetPresented: Bool {
            fallbackNotesPresentation != nil || notesSheetPresenter?.isPresented == true
        }

        private var terminalInputSuspension: TerminalInputSuspension {
            .init(
                external: !terminalIsVisible || artifactPreview != nil || isNotesSheetPresented || archivedAgentsPresentation != nil || pendingArchiveNoteWindow != nil,
                quickActionEditor: quickActionPresentation.suspendsTerminalInput
            )
        }

        private var showsTabPanel: Bool {
            windowTabsArePresented
        }

        private var canFitAfterKeyboardDismissal: Bool {
            guard
                isViewVisible, terminalIsVisible, scenePhase == .active,
                !isKeyboardActive, !terminalInputSuspension.suspendsInput,
                !showsTabPanel, !creationSheetIsPresented,
                let activePaneId else { return false }
            return keyboardDismissalInputs.allowsFit(paneID: activePaneId)
        }

        private var canAcknowledgeCompletion: Bool {
            isViewVisible && visibleTerminalWindow != nil && scenePhase == .active
                && !showsTabPanel && copySnapshotPaneID == nil && !creationSheetIsPresented && roomInfoSource == nil
                && !isNotesSheetPresented && archivedAgentsPresentation == nil && pendingArchiveNoteWindow == nil && pendingArchiveCloseRecovery == nil && !artifactPreviewIsPresented && pendingFileLink == nil && renamingWindow == nil
                && closeConfirmation == nil && logoutConfirmation == nil && commandError == nil && hookTrustMessage == nil
                && terminalLinkOrAlertPaneIDs.isEmpty && !attachmentPresentationIsActive && pendingBrowserLink == nil
        }

        private var annotationSource: AnnotationTerminalHandoff.Source? {
            if let tab = selectedSimulator {
                return .simulator(tab.id)
            }
            if let tab = selectedBrowser {
                return .browser(tab.id)
            }
            if let tab = selectedFile {
                return .file(tab.id)
            }
            return nil
        }

        private var displayedTerminalWindow: TmuxWindow? {
            if let request = annotationHandoff.request, annotationSource == request.source {
                return sessionWindows.first { $0.id == request.windowID }
            }
            return terminalIsVisible ? window : nil
        }

        private var browserContent: some View {
            ZStack {
                // The destination retains this exact identity when the browser
                // overlay disappears; no second subscription/bootstrap is needed.
                if let terminalWindow = displayedTerminalWindow {
                    windowContent(terminalWindow)
                        .id(terminalWindow.id)
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                            terminalContentHeight = height > 0 ? height : nil
                        }
                        .frame(maxHeight: terminalHeightWhileShowingTabPanel)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .allowsHitTesting(terminalIsVisible)
                        .accessibilityHidden(!terminalIsVisible)
                }
                if let tab = selectedSimulator {
                    RemoteSimulatorView(tab: tab, client: relayClient)
                        .environment(\.browserAnnotationContext, BrowserAnnotationContext.remote(
                            targets: sessionWindows.flatMap(\.panes).compactMap(AgentImageTarget.init(pane:)), client: relayClient,
                            didSend: { target in try await revealAnnotationTarget(target, source: .simulator(tab.id)) }
                        ))
                        .background(Color(.systemBackground))
                        .id(tab.id)
                } else if let tab = selectedBrowser {
                    RemoteBrowserView(tab: tab, client: relayClient, onOpenFile: { pendingBrowserDownload = $0 }) { opened in
                        cancelCreationFollowUp()
                        isKeyboardActive = false
                        quickActionPresentation.dismiss()
                        selectOpenedResource(kind: .browser, tabID: opened.id, resourceSessionID: opened.resourceSessionID)
                    }
                    .environment(\.browserAnnotationContext, BrowserAnnotationContext.remote(
                        targets: sessionWindows.flatMap(\.panes).compactMap(AgentImageTarget.init(pane:)), client: relayClient,
                        didSend: { target in try await revealAnnotationTarget(target, source: .browser(tab.id)) }
                    ))
                    .background(Color(.systemBackground))
                    .id(tab.id)
                } else if let tab = selectedFile, fileWorkspace.unavailableFileSources.contains(tab.id) {
                    ContentUnavailableView(
                        "Files Source Unavailable",
                        symbol: .exclamationmarkTriangle,
                        description: "The saved Files tab will reconnect when its original terminal is available."
                    )
                } else if let tab = selectedFile {
                    WorkspaceFileBrowserView(tab: tab, source: .remote(
                        hostID: hostId,
                        paneID: tab.sourcePaneID,
                        resourceSessionID: tab.hostTab?.resourceSessionID,
                        connection: connectionManager.connection(for: hostId)
                    ))
                    .safeAreaInset(edge: .top, spacing: 0) {
                        SharedFilesImportBar(tab: tab, source: .remote(
                            hostID: hostId, paneID: tab.sourcePaneID,
                            resourceSessionID: tab.hostTab?.resourceSessionID,
                            connection: connectionManager.connection(for: hostId)
                        ))
                    }
                    .environment(\.browserAnnotationContext, BrowserAnnotationContext.remote(
                        targets: sessionWindows.flatMap(\.panes).compactMap(AgentImageTarget.init(pane:)), client: relayClient,
                        didSend: { target in try await revealAnnotationTarget(target, source: .file(tab.id)) }
                    ))
                    .background(Color(.systemBackground))
                    .id(tab.id)
                } else if displayedTerminalWindow == nil {
                    if sharedTabSessionID != nil, relayClient.isHostConnected {
                        VStack(spacing: 16) {
                            Symbols.noteText.image
                                .font(.system(size: 40, weight: .light))
                                .foregroundStyle(.secondary)
                            Text(scopedWorkspaceRoomID == nil ? "Folder Notes" : "Room Notes")
                                .font(.headline)
                            Text(
                                scopedWorkspaceRoomID == nil
                                    ? "This folder currently has no open terminal or resource tabs."
                                    : "This Room currently has no open terminal or resource tabs."
                            )
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            HStack(spacing: 12) {
                                let canUseEmptyNotes = unifiedNotesOverride?.isEnabled ?? relayClient.hostSupportsRoomNotes
                                Button { showRoomNotes(newNote: false) } label: {
                                    Label("Show Notes", symbol: .noteText)
                                }
                                .buttonStyle(.bordered)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                                .disabled(!canUseEmptyNotes)
                                .accessibilityIdentifier("note-only-room-show-notes")
                                Button { showRoomNotes(newNote: true) } label: {
                                    Label("New Note", symbol: .noteTextBadgePlus)
                                }
                                .buttonStyle(.borderedProminent)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                                .disabled(!canUseEmptyNotes)
                                .accessibilityIdentifier("note-only-room-new-note")
                            }
                        }
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView(
                            "Window Not Found",
                            symbol: .exclamationmarkTriangle,
                            description: "This window may have been closed."
                        )
                    }
                }
            }
            .defersSystemGestures(on: AgentInputPresentation.defersHomeGesture(
                isViewVisible: isViewVisible, visibleWindow: visibleTerminalWindow,
                activePaneID: activePaneId, chatPaneIDs: chatPaneIDs
            ) ? .bottom : [])
            // Measure the full-width content area to learn the navigation bar's
            // width, which `principalTitleMaxWidth` uses to keep a long title
            // from overflowing behind the bar buttons.
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                barWidth = newWidth
            }
            .modifier(TerminalQuickActionOverlay(
                presentation: $quickActionPresentation,
                store: settings.quickPhrases,
                customButtonStore: settings.customButtons,
                phraseContext: activePhraseContext,
                sendPhrase: sendPhrase,
                commandContext: activeAgentCommandContext,
                sendCommand: sendAgentCommand,
                modelPane: terminalIsVisible ? activeModelPane : nil,
                modelPluginID: activeAgentPluginID,
                modelShortcuts: activeModelPane.flatMap { roomStore.agentModelShortcutsByHost[hostId]?[$0.windowID]?.hidden } ?? .init(),
                modelUnavailableReason: modelUnavailableReason,
                modelNeedsHumanResponse: activePane?.agentSession?.needsHumanResponse == true,
                modelIsActiveWorking: activePane?.agentSession?.state.isActiveWorking == true,
                requestModels: requestAgentModels
            ))
            .overlay(alignment: .top) {
                Group {
                    if let notice = renameSyncNotice {
                        AgentSessionRenameBannerView(
                            notice: notice,
                            retrying: retryingRenameSync,
                            onRetry: notice.retryRequest == nil ? nil : { retryRenameSync(notice) },
                            onDismiss: { renameSyncNotice = nil }
                        )
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                }
                .ctrlxAnimation(.snappy, value: renameSyncNotice?.id)
            }
            .overlay(alignment: .center) {
                FluidSwipePreviewPill(preview: swipePreview, reduceMotion: reduceMotion)
            }
            .sensoryFeedback(.selection, trigger: windowSwitchFeedback)
            .sensoryFeedback(.impact(weight: .light), trigger: edgeBounceFeedback)
            .modifier(TerminalVoiceInputOverlay(
                session: voiceSession, context: activePhraseContext,
                isSuspended: !terminalIsVisible || chatPaneIDs.contains(activePaneId ?? "") || artifactPreview != nil || isNotesSheetPresented || archivedAgentsPresentation != nil || pendingArchiveNoteWindow != nil || quickActionPresentation.isPresented,
                insert: insertVoiceTranscript
            ))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if terminalIsVisible, window != nil, !chatPaneIDs.contains(activePaneId ?? "") {
                    TerminalKeyboardBar(
                        voiceSession: voiceSession,
                        relayClient: relayClient,
                        clipboardPaste: $clipboardImagePaste,
                        isEnabled: relayClient.isHostConnected && activePaneId != nil && activeToolbarInputToken != nil,
                        activeStreamToken: activeToolbarInputToken,
                        contextProvider: activeVoiceInputContext,
                        sendKey: sendExplicitToolbarKey,
                        phraseContext: activePhraseContext,
                        quickActionPresentation: $quickActionPresentation,
                        customButtonStore: settings.customButtons,
                        sendCustomButton: sendCustomButton,
                        agentCommandContext: activeAgentCommandContext,
                        agentPluginID: activeAgentPluginID,
                        agentPane: activeModelPane,
                        onAttachmentPresentationChange: { attachmentPresentationIsActive = $0 }
                    )
                    .gesture(terminalBarSwipe)
                } else if let tab = selectedLinkedTab {
                    resourceNavigationBar(tab)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                SharedItemsNotice(
                    showsPhotosHint: !terminalIsVisible || activeAgentPluginID == nil,
                    showsFilesHint: selectedFile == nil
                )
            }
            .onPreferenceChange(BrowserAnnotationEditingPreference.self) { isResourceAnnotating = $0 }
            .onPreferenceChange(ChatResourcePresentationKey.self) { isChatResourceExpanded = $0 }
            .sensoryFeedback(.selection, trigger: resourceNavigationFeedback)
            .safeAreaInset(edge: .top, spacing: 0) {
                if terminalIsVisible, let window {
                    windowShortcutBar(window)
                } else if let shortcuts = selectedLinkedTabShortcuts {
                    windowShortcutBar(shortcuts.window, scope: shortcuts.scope)
                } else if sharedTabSessionID != nil {
                    windowShortcutBar(nil, scope: .linkedTab(sourcePaneID: nil))
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { windowToolbar }
            .environment(\.agentChatPresentation, chatPresentation)
            .environment(\.agentChatEnabled, settings.experimentalAgentChatEnabled)
            .onChange(of: settings.experimentalAgentChatEnabled) {
                if !settings.experimentalAgentChatEnabled {
                    chatPaneIDs.removeAll()
                }
            }
            .environment(\.agentChatQuickPhrases, settings.quickPhrases)
            .environment(\.agentChatVoiceCorrection, settings.voiceCorrection)
        }

        private var fileWorkspaceContext: IOSFileBrowserWorkspace.Context? {
            .init(hostID: hostId, windows: sessionWindows)
        }

        private var roomBrowsers: [RemoteBrowserTab] {
            let inSession = relayClient.browserTabs.filter { $0.sessionName == sessionName }
            guard let scopedWorkspaceRoomID else { return inSession }
            return inSession.filter { tab in
                tab.sourceRoomID == scopedWorkspaceRoomID
                    || (tab.sourceRoomID == nil && scopedPaneID != nil && tab.sourcePaneID == scopedPaneID)
            }
        }

        private var roomSimulators: [RemoteSimulatorTab] {
            let inSession = relayClient.simulatorTabs.filter { $0.sessionName == sessionName }
            guard let scopedWorkspaceRoomID else { return inSession }
            return inSession.filter { tab in
                tab.sourceRoomID == scopedWorkspaceRoomID
                    || (tab.sourceRoomID == nil && scopedPaneID != nil && tab.sourcePaneID == scopedPaneID)
            }
        }

        private var selectedSimulator: RemoteSimulatorTab? {
            guard onSelectUnifiedResource == nil else { return nil }
            return roomSimulators.first { $0.id == simulatorSelection.selectedID }
        }

        private var selectedBrowser: RemoteBrowserTab? {
            guard onSelectUnifiedResource == nil else { return nil }
            return roomBrowsers.first { $0.id == browserSelection.selectedID }
        }

        private func revealAnnotationTarget(_ target: AgentImageTarget, source: AnnotationTerminalHandoff.Source) async throws {
            guard
                annotationSource == source, scenePhase == .active, relayClient.isHostConnected,
                let destination = sessionWindows.first(where: { $0.stableId == target.windowID }),
                destination.panes.contains(where: target.matches) else {
                throw AgentImageError.message("The Agent or connection changed. Choose the recipient again.")
            }
            let id = try await annotationHandoff.prepare(
                source: source,
                windowID: destination.id,
                paneIDs: Set(destination.panes.map(\.paneId))
            )
            defer { annotationHandoff.cancel(id: id) }
            try Task.checkCancellation()
            guard
                annotationHandoff.isReady(id), annotationSource == source,
                scenePhase == .active, relayClient.isHostConnected,
                let current = sessionWindows.first(where: { $0.id == destination.id }),
                Set(current.panes.map(\.paneId)) == Set(destination.panes.map(\.paneId)),
                current.panes.contains(where: target.matches) else {
                throw AgentImageError.message("The Agent or connection changed. Try Open Agent again.")
            }
            selectTerminalWindow(current, preferredPaneID: target.paneID)
            annotationHandoff.finish(id)
        }

        private func saveFileWorkspace() {
            fileWorkspace.updateContext(fileWorkspaceContext)
            fileWorkspace.save()
        }

        private var activeTerminalAgentID: AgentID? {
            IOSFolderVisitRecordingPolicy.activeAgentID(
                scopedPaneID: scopedPaneID,
                terminalIsVisible: terminalIsVisible,
                hasPendingInitialPaneSelection: initialPaneSelection.isPending,
                activePaneID: activePaneId,
                hostUUID: roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID,
                windows: sessionWindows
            )
        }

        private struct HostFilesCloseSelectionState: Equatable {
            let selectedFileID: UUID?
            let hasOtherResourceOverlay: Bool
            let liveFileTabIDs: Set<UUID>
        }

        private var hostFilesCloseSelectionState: HostFilesCloseSelectionState {
            HostFilesCloseSelectionState(
                selectedFileID: fileWorkspace.selectedID,
                hasOtherResourceOverlay: browserSelection.selectedID != nil || simulatorSelection.selectedID != nil,
                liveFileTabIDs: Set(fileWorkspace.tabs.map(\.id))
            )
        }

        private func recordScopedAgentVisitOnResourceClose(
            wasSelectedBeforeClose: Bool,
            closeSucceeded: Bool
        ) {
            if
                let agentID = IOSScopedAgentResourceReturnPolicy.agentIDToRecordAfterUserResourceClose(
                    scopedAgentID: scopedAgentID,
                    wasSelectedBeforeClose: wasSelectedBeforeClose,
                    closeSucceeded: closeSucceeded,
                    terminalIsVisibleAfterClose: terminalIsVisible
                ) {
                settings.recordAgentVisit(agentID)
            }
        }

        private func saveRecoverySelection() {
            fileWorkspaces.recordSelection(workspace: fileWorkspace, window: window, paneID: activePaneId)
        }

        private var fileLinkContent: some View {
            WindowLayoutContent { browserContent }
                .safeAreaInset(edge: .bottom) {
                    if pendingSimulatorRequest != nil || pendingResourceRequest?.request.operation == .open(kind: .simulator, location: nil) {
                        HStack {
                            ProgressView()
                            Text("Opening iOS Simulator on Host…").font(.callout)
                            Spacer()
                            Button("Cancel") {
                                pendingSimulatorRequest = nil
                                pendingResourceRequest = nil
                            }
                        }
                        .padding()
                        .background(.regularMaterial)
                    }
                }
                .task(id: pendingSimulatorRequest) {
                    guard let request = pendingSimulatorRequest else { return }
                    do {
                        let tab = try await RemoteSimulatorSession.open(
                            sessionName: sessionName, sourcePaneID: request.paneID, createsNew: request.createsNew,
                            client: relayClient, inputBinding: request.inputBinding
                        )
                        try Task.checkCancellation()
                        guard pendingSimulatorRequest == request else { return }
                        selectOpenedResource(kind: .simulator, tabID: tab.id, resourceSessionID: tab.resourceSessionID)
                        pendingSimulatorRequest = nil
                    } catch is CancellationError { }
                    catch {
                        guard pendingSimulatorRequest == request else { return }
                        pendingSimulatorRequest = nil
                        commandError = error.localizedDescription
                    }
                }
                .task(id: pendingBrowserDownload) {
                    guard let path = pendingBrowserDownload else { return }
                    defer {
                        if pendingBrowserDownload == path {
                            pendingBrowserDownload = nil
                        }
                    }
                    guard let browser = selectedBrowser else { return }
                    do {
                        let request = try resourceRequest(.files, location: (path as NSString).deletingLastPathComponent)
                        let result = try await ResourceTabClient.request(request, client: relayClient)
                        try Task.checkCancellation()
                        guard pendingBrowserDownload == path, selectedBrowser?.id == browser.id, let file = result.file else { return }
                        let tab = fileWorkspace.adopt(file)
                        tab.selectedFile = path
                        tab.lastSelectedAt = Date()
                        cancelCreationFollowUp()
                        isKeyboardActive = false
                        quickActionPresentation.dismiss()
                        selectOpenedResource(kind: .files, tabID: tab.id, resourceSessionID: file.resourceSessionID)
                    } catch is CancellationError { }
                    catch { commandError = error.localizedDescription }
                }
                .task(id: pendingResourceRequest) {
                    guard let request = pendingResourceRequest else { return }
                    let origin = (window?.stableId, activePaneId, fileWorkspace.selectedID, browserSelection.selectedID, simulatorSelection.selectedID)
                    do {
                        let result = try await ResourceTabClient.request(request.request, client: relayClient)
                        try Task.checkCancellation()
                        guard
                            pendingResourceRequest == request,
                            origin == (window?.stableId, activePaneId, fileWorkspace.selectedID, browserSelection.selectedID, simulatorSelection.selectedID) else { return }
                        pendingResourceRequest = nil
                        if let file = result.file {
                            let tab = fileWorkspace.adopt(file)
                            tab.lastSelectedAt = Date()
                            fileWorkspace.resourceReturnPanes[.file(tab.id)] = request.returnPane
                            selectOpenedResource(kind: .files, tabID: tab.id, resourceSessionID: file.resourceSessionID)
                        }
                        if let browser = result.browser {
                            fileWorkspace.resourceReturnPanes[.browser(browser.id)] = request.returnPane
                            selectOpenedResource(kind: .browser, tabID: browser.id, resourceSessionID: browser.resourceSessionID)
                        }
                        if let simulator = result.simulator {
                            fileWorkspace.resourceReturnPanes[.simulator(simulator.id)] = request.returnPane
                            selectOpenedResource(kind: .simulator, tabID: simulator.id, resourceSessionID: simulator.resourceSessionID)
                        }
                    } catch is CancellationError { }
                    catch {
                        if pendingResourceRequest == request {
                            pendingResourceRequest = nil
                            commandError = error.localizedDescription
                        }
                    }
                }
                .task(id: pendingFilesRequest) {
                    guard let request = pendingFilesRequest else { return }
                    let paneID = request.paneID
                    do {
                        let descriptor = try await HostFileTabClient.open(connection: connectionManager.connection(for: hostId), sessionName: sessionName, paneID: paneID, new: request.new, inputBinding: request.inputBinding)
                        try Task.checkCancellation()
                        guard pendingFilesRequest == request, sessionWindows.contains(where: { $0.panes.contains { $0.paneId == paneID } }) else { return }
                        let tab = fileWorkspace.adopt(descriptor)
                        selectOpenedResource(kind: .files, tabID: tab.id, resourceSessionID: descriptor.resourceSessionID)
                        pendingFilesRequest = nil
                    } catch is CancellationError { }
                    catch { commandError = error.localizedDescription
                        pendingFilesRequest = nil
                    }
                }
                .task(id: pendingFilesClose?.tabID) {
                    guard let pending = pendingFilesClose else { return }
                    let id = pending.tabID
                    do {
                        try await HostFileTabClient.close(connection: connectionManager.connection(for: hostId), id: id)
                        try Task.checkCancellation()
                        fileWorkspace.close(id)
                        if
                            pendingFilesClose?.tabID == id,
                            let agentID = pendingFilesClose?.agentIDToRecordOnCloseSucceeded(
                                terminalIsVisible: terminalIsVisible
                            ) {
                            settings.recordAgentVisit(agentID)
                        }
                    } catch is CancellationError { }
                    catch { commandError = error.localizedDescription }
                    if pendingFilesClose?.tabID == id {
                        pendingFilesClose = nil
                    }
                }
                .environment(\.openTerminalBrowserLink) { request in pendingBrowserLink = request }
                .task(id: pendingBrowserLink) {
                    guard let request = pendingBrowserLink else { return }
                    await openTerminalBrowser(request)
                    if pendingBrowserLink == request {
                        pendingBrowserLink = nil
                    }
                }
                .environment(\.openTerminalFileLink) { request in pendingFileLink = request }
                .terminalFileLinkTask($pendingFileLink, perform: openTerminalFile)
                .onChange(of: window?.id) { pendingFileLink = nil
                    pendingFilesRequest = nil
                    pendingBrowserLink = nil
                    pendingSimulatorRequest = nil
                    pendingResourceRequest = nil
                }
                .onChange(of: activePaneId) { pendingResourceRequest = nil }
                .onChange(of: fileWorkspace.selectedID) { pendingFileLink = nil
                    pendingFilesRequest = nil
                    pendingBrowserLink = nil
                    pendingSimulatorRequest = nil
                    pendingResourceRequest = nil
                }
                .onChange(of: browserSelection.selectedID) { pendingFileLink = nil
                    pendingFilesRequest = nil
                    pendingBrowserLink = nil
                    pendingSimulatorRequest = nil
                    pendingResourceRequest = nil
                }
                .onChange(of: simulatorSelection.selectedID) { pendingFileLink = nil
                    pendingFilesRequest = nil
                    pendingBrowserLink = nil
                    pendingSimulatorRequest = nil
                    pendingResourceRequest = nil
                }
        }

        private var presentedContent: some View {
            WindowLayoutContent { fileLinkContent }
                .onChange(of: fileWorkspaceContext, initial: true) { _, context in
                    fileWorkspace.updateContext(context)
                }
                .onChange(of: fileWorkspace.recoverySnapshots) { _, _ in saveFileWorkspace() }
                .onChange(of: fileWorkspace.selectedID) { _, _ in saveFileWorkspace() }
                .onChange(of: roomFiles.map(\.id)) { _, _ in
                    reconcileResourceOnlySelection()
                }
                .onChange(of: hostFilesCloseSelectionState) { _, state in
                    pendingFilesClose?.observeSelection(
                        selectedFileID: state.selectedFileID,
                        hasOtherResourceOverlay: state.hasOtherResourceOverlay,
                        liveFileTabIDs: state.liveFileTabIDs
                    )
                }
                .onChange(of: selectedGroupTab, initial: true) { _, selection in
                    if let selection {
                        fileWorkspace.lastSelectedGroupTabs[selection.group] = selection.tab
                    }
                }
                .onChange(of: relayClient.simulatorTabs) { _, _ in
                    let shouldFit = simulatorSelection.syncTabs(Set(roomSimulators.map(\.id)))
                    reconcileResourceOnlySelection()
                    recordScopedAgentVisitOnResourceClose(
                        wasSelectedBeforeClose: shouldFit,
                        closeSucceeded: shouldFit
                    )
                    if shouldFit, terminalIsVisible, relayClient.isHostConnected, scenePhase == .active {
                        requestAutomaticTabFit()
                    }
                }
                .onChange(of: relayClient.browserTabs) { _, _ in
                    let shouldFit = browserSelection.syncTabs(Set(roomBrowsers.map(\.id)))
                    reconcileResourceOnlySelection()
                    recordScopedAgentVisitOnResourceClose(
                        wasSelectedBeforeClose: shouldFit,
                        closeSucceeded: shouldFit
                    )
                    if shouldFit, terminalIsVisible, relayClient.isHostConnected, scenePhase == .active {
                        requestAutomaticTabFit()
                    }
                }
                .onDisappear(perform: saveFileWorkspace)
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
                .sheet(item: $archivedAgentsPresentation, onDismiss: {
                    if let target = pendingArchivedRoomNavigation {
                        pendingArchivedRoomNavigation = nil
                        onOpenRoom?(target)
                    }
                }) { presentation in
                    ArchivedAgentsView(
                        access: relayClient.archivedAgentsAccess(roomID: presentation.id),
                        title: presentation.title,
                        onLaunched: { result in
                            handleArchivedAgentLaunched(result)
                        },
                        close: { archivedAgentsPresentation = nil }
                    )
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .presentationContentInteraction(.scrolls)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(item: $pendingArchiveNoteWindow) { request in
                    ArchiveWithNoteSheet(
                        title: request.window.windowName,
                        onConfirm: { note in
                            pendingArchiveNoteWindow = nil
                            requestCloseWindow(
                                request.window,
                                skipArchive: false,
                                archiveNote: note,
                                expectedSourceToken: request.sourceToken
                            )
                        },
                        onCancel: {
                            pendingArchiveNoteWindow = nil
                        }
                    )
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(item: $artifactPreview, onDismiss: artifactPreviewDidDismiss) { preview in
                    TerminalArtifactPreviewSheet(preview: preview) { request in
                        previewFilesLink = request
                        artifactPreview = nil
                    }
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(isPresented: $showsWindowTabs, onDismiss: windowTabsDidDismiss) {
                    WindowTabsPanel(
                        hostID: hostId,
                        windows: sessionWindows,
                        files: roomFiles,
                        browsers: roomBrowsers,
                        simulators: roomSimulators,
                        selectedWindowID: window?.stableId,
                        selectedFileID: fileWorkspace.selectedID,
                        selectedBrowserID: browserSelection.selectedID,
                        selectedSimulatorID: simulatorSelection.selectedID,
                        selectedRoomTab: selectedRoomTab,
                        lastSelectedGroupTabs: fileWorkspace.lastSelectedGroupTabs,
                        canCloseSimulator: relayClient.hostSupportsSimulatorClosing,
                        canCreateIndependentResources: relayClient.hostSupportsIndependentResources,
                        isConnected: relayClient.isHostConnected,
                        isCreatingWindow: isCreatingWindow,
                        onChoose: { action in
                            if pendingWindowTabAction == nil {
                                pendingWindowTabAction = action
                            }
                        },
                        onReorderWindows: reorderWindows,
                        topLevelTabOrder: fileWorkspace.topLevelTabOrder,
                        ordersTabGroups: fileWorkspace.ordersTabGroups,
                        onReorderGroups: { fileWorkspace.recordGroupOrder($0, replacing: $1) },
                        onReorderTopLevel: { fileWorkspace.topLevelTabOrder = $0
                            fileWorkspace.save()
                        },
                        linkedTabOrder: fileWorkspace.linkedTabOrder,
                        onReorderLinkedTabs: fileWorkspace.recordLinkedTabOrder,
                        sharedSessionID: sharedTabSessionID,
                        sharedTabLayout: sharedTabLayout,
                        onEditSharedTabs: editSharedTabs,
                        moveOptions: { window in
                            guard
                                onMoveAgentTab != nil, relayClient.isHostConnected, window.panes.count == 1,
                                let pane = window.panes.first else { return nil }
                            return relayClient.workspaceInputState.agentTabMoveOptions(for: pane)
                        },
                        resolvedHostUUID: roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID,
                        unifiedRoomTabs: unifiedTabsOverride,
                        onSelectRoomAgent: { agentID in
                            if pendingRoomAgentSelection == nil {
                                pendingRoomAgentSelection = agentID
                            }
                        }
                    )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(item: $newAgentConfiguration, onDismiss: creationSheetDidDismiss) { configuration in
                    NewAgentTabPanel(configuration: configuration)
                        .presentationDetents([.large])
                        .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(item: $agentForkConfiguration, onDismiss: creationSheetDidDismiss) { configuration in
                    AgentForkPanel(configuration: configuration)
                        .presentationDetents([.large])
                        .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .alert(item: $closeConfirmation) { confirmation in
                    Alert(
                        title: Text(confirmation.title),
                        message: Text(confirmation.message),
                        primaryButton: .destructive(Text(confirmation.actionTitle)) {
                            performCloseWindow(
                                confirmation.target,
                                inputBinding: confirmation.inputBinding,
                                closesSession: confirmation.closesSession,
                                skipArchive: confirmation.skipArchive,
                                archiveNote: confirmation.archiveNote,
                                confirmedPaneIDs: confirmation.confirmedPaneIDs,
                                expectedSharedPaneClose: confirmation.expectedSharedPaneClose,
                                expectedWorkspaceRoomID: confirmation.scopedWorkspaceRoomID,
                                expectedAgentID: confirmation.expectedAgentID,
                                expectedSourceToken: confirmation.sourceToken
                            )
                        },
                        secondaryButton: .cancel()
                    )
                }
                .alert(
                    "Could Not Archive Agent Tab",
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
                        performCloseWindow(
                            failure.window,
                            inputBinding: failure.inputBinding,
                            closesSession: failure.closesSession,
                            skipArchive: true,
                            archiveNote: nil,
                            confirmedPaneIDs: failure.confirmedPaneIDs,
                            expectedSharedPaneClose: failure.expectedSharedPaneClose,
                            expectedWorkspaceRoomID: failure.scopedWorkspaceRoomID,
                            expectedAgentID: failure.expectedAgentID,
                            expectedSourceToken: failure.sourceToken
                        )
                    }
                    Button("Keep Open", role: .cancel) {
                        pendingArchiveCloseRecovery = nil
                    }
                } message: { failure in
                    Text("\(failure.message)\n\nThe tab was kept open so no conversation is lost. You can close it without archiving.")
                }
                .agentLogoutConfirmation($logoutConfirmation)
                .alert("Error", isPresented: .init(
                    get: { commandError != nil },
                    set: {
                        if !$0 {
                            commandError = nil
                        }
                    }
                )) {
                    Button("OK") { commandError = nil }
                } message: {
                    if let error = commandError {
                        Text(error)
                    }
                }
                .alert("Hook Approval", isPresented: .init(
                    get: { hookTrustMessage != nil },
                    set: {
                        if !$0 {
                            hookTrustMessage = nil
                        }
                    }
                )) {
                    Button("OK") { hookTrustMessage = nil }
                } message: {
                    if let hookTrustMessage {
                        Text(hookTrustMessage)
                    }
                }
                // The tab list closes before this enclosing view presents rename.
                .alert("Rename Tab", isPresented: .init(
                    get: { renamingWindow != nil },
                    set: {
                        if !$0 {
                            renamingWindow = nil
                        }
                    }
                )) {
                    TextField("Tab Name", text: $renameWindowText)
                    Button("Save") {
                        let trimmed = renameWindowText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let target = renamingWindow, !trimmed.isEmpty {
                            let binding = renamingWindowBinding
                            let capturedTarget = renamingAgentTarget
                            Task {
                                let result = await relayClient.sendCommand(
                                    SetWindowName(windowId: target.stableId, name: trimmed, expectedAgentTarget: capturedTarget),
                                    paneId: "",
                                    timeout: SetWindowName.commandTimeout,
                                    inputBinding: binding
                                )
                                if case let .failure(error) = result {
                                    commandError = error.localizedDescription
                                }
                                if case let .success(response) = result {
                                    if !response.success {
                                        commandError = response.error
                                    } else {
                                        renameSyncNotice = AgentSessionRenameNotice.make(
                                            feedback: response.agentSessionRenameFeedback,
                                            legacyWarning: response.agentSessionRenameWarning,
                                            windowID: target.stableId,
                                            expectedTitle: trimmed,
                                            target: capturedTarget,
                                            hostID: hostId,
                                            windowBinding: binding
                                        )
                                    }
                                }
                            }
                        }
                        renamingWindow = nil
                        renamingAgentTarget = nil
                    }
                    Button("Cancel", role: .cancel) {
                        renamingWindow = nil
                        renamingAgentTarget = nil
                    }
                } message: {
                    Text("Enter a new name for this tab")
                }
        }

        private func editSharedTabs(_ edit: RoomTabLayout.Edit) async throws {
            guard let id = sharedTabSessionID, let layout = sharedTabLayout else {
                throw FileBrowserError.message("The Host's tab layout is unavailable.")
            }
            let initialOrder: [RoomTabID]?
            if case .moveGroup = edit, layout.ordersGroups != true {
                initialOrder = linkedTabs.sharedEntries(layout, topLevelOrder: fileWorkspace.topLevelTabOrder).flatMap(\.tabs).filter(linkedTabs.isShareable)
            } else {
                initialOrder = layout.revision == 0 ? layout.order : nil
            }
            let request = EditRoomTabLayout(sessionID: id, edit: edit, initialOrder: initialOrder, initialOrderRevision: initialOrder.map { _ in layout.revision })
            let response = try await relayClient.sendCommand(request, paneId: "").get()
            guard response.success else { throw FileBrowserError.message(response.error ?? "Could not update the tab layout.") }
        }

        private func selectOpenedResource(kind: ResourceTabKind, tabID: UUID, resourceSessionID: UUID?) {
            if
                let onSelectUnifiedResource,
                let hostUUID = scopedAgentID?.hostID ?? roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID,
                let sessionUUID = resourceSessionID ?? relayClient.resourceRooms.first(where: { $0.name == sessionName })?.id {
                onSelectUnifiedResource(.init(hostID: hostUUID, sessionID: sessionUUID, kind: kind, tabID: tabID))
                return
            }
            fileWorkspace.selectedID = nil
            browserSelection.selectedID = nil
            simulatorSelection.selectedID = nil
            switch kind {
            case .files:
                fileWorkspace.selectedID = tabID
            case .browser:
                browserSelection.selectedID = tabID
            case .simulator:
                simulatorSelection.selectedID = tabID
            }
        }

        private func resourceRequest(_ kind: ResourceTabKind, location: String? = nil) throws -> ResourceTabRequest {
            guard let session = relayClient.resourceRooms.first(where: { $0.name == sessionName }) else {
                throw FileBrowserError.message("Refresh the Host room list before opening a tab.")
            }
            return .init(sessionID: session.id, operation: .open(kind: kind, location: location), sourceRoomID: scopedWorkspaceRoomID)
        }

        private func openResource(_ kind: ResourceTabKind, returnPane: WorkspacePaneIdentity?) {
            do {
                let request = try resourceRequest(kind, location: kind == .files && newWindowDirectory.hasPrefix("/") ? newWindowDirectory : nil)
                initialPaneSelection.cancel()
                pendingFileLink = nil
                pendingBrowserLink = nil
                pendingFilesRequest = nil
                pendingSimulatorRequest = nil
                cancelCreationFollowUp()
                isKeyboardActive = false
                quickActionPresentation.dismiss()
                pendingResourceRequest = .init(request: request, returnPane: returnPane)
            } catch { commandError = error.localizedDescription }
        }

        private func fileTabForTerminalLink(paneID: String, new: Bool = false, inputBinding: ViewerWorkspaceInputBinding) async throws -> HostFileTab {
            if relayClient.hostSupportsIndependentResources {
                if !new, let reusable = fileWorkspace.tabs.filter({ $0.hostTab?.resourceSessionID != nil && $0.hostTab?.sourceRoomID == scopedWorkspaceRoomID }).max(by: { $0.lastSelectedAt < $1.lastSelectedAt })?.hostTab {
                    return reusable
                }
                let result = try await ResourceTabClient.request(resourceRequest(.files), client: relayClient)
                guard let file = result.file else { throw FileBrowserError.message("No Files tab was returned.") }
                return file
            }
            return try await HostFileTabClient.open(connection: connectionManager.connection(for: hostId), sessionName: sessionName, paneID: paneID, new: new, inputBinding: inputBinding)
        }

        private func openTerminalFile(_ request: TerminalFileLinkRequest) async {
            guard
                request.hostID == hostId, let origin = window,
                let pane = origin.panes.first(where: { $0.paneId == request.paneID }) else {
                restorePreviewKeyboard()
                return
            }
            let source = FileBrowserSource.remote(
                hostID: hostId,
                paneID: request.paneID,
                connection: connectionManager.connection(for: hostId)
            )
            let fileContext = RepositoryFileContext(pane: pane)
            let inputBinding = relayClient.workspaceInputState.binding(paneID: request.paneID)
            do {
                let destination = try await TerminalFileDestination.resolve(
                    path: request.path, context: fileContext, source: source
                )
                let shouldPreview = request.prefersPreview && TerminalArtifactPreview.supports(path: destination.file)
                let descriptor = shouldPreview ? nil : try await fileTabForTerminalLink(paneID: request.paneID, new: request.opensNewTab, inputBinding: inputBinding)
                try Task.checkCancellation()
                guard
                    pendingFileLink == request, window?.id == origin.id,
                    window?.panes.contains(where: { $0.paneId == request.paneID && RepositoryFileContext(pane: $0) == fileContext }) == true,
                    selectedFile == nil, selectedBrowser == nil && selectedSimulator == nil else {
                    restorePreviewKeyboard()
                    return
                }
                if shouldPreview, let path = destination.file, let fileContext {
                    if let activePaneId {
                        previewKeyboardRestore.captureIfNeeded(paneID: activePaneId, keyboardIsActive: isKeyboardActive)
                    }
                    artifactPreviewIsPresented = true
                    artifactPreview = .init(
                        link: request, context: fileContext, path: path,
                        inputBinding: inputBinding, initialConnectionID: source.connectionID
                    ) { [connectionManager, hostId] in
                        connectionManager.connection(for: hostId)
                    }
                } else if let descriptor {
                    previewKeyboardRestore.discard()
                    let tab = fileWorkspace.adopt(descriptor)
                    tab.lastSelectedAt = Date()
                    tab.openTerminalFile(destination, paneID: request.paneID)
                    if descriptor.resourceSessionID != nil {
                        fileWorkspace.resourceReturnPanes[.file(tab.id)] = pane.workspaceIdentity
                    }
                    initialPaneSelection.cancel()
                    selectOpenedResource(kind: .files, tabID: tab.id, resourceSessionID: descriptor.resourceSessionID)
                    cancelCreationFollowUp()
                } else {
                    restorePreviewKeyboard()
                }
                isKeyboardActive = false
                quickActionPresentation.dismiss()
            } catch is CancellationError {
                restorePreviewKeyboard()
            } catch {
                restorePreviewKeyboard()
                if pendingFileLink == request {
                    commandError = "Cannot open Host path: \(error.localizedDescription)"
                }
            }
        }

        private func artifactPreviewDidDismiss() {
            if let link = previewFilesLink {
                previewFilesLink = nil
                pendingFileLink = link
            } else {
                restorePreviewKeyboard()
            }
            // A nil sheet item can arrive before the dismissal finishes.
            artifactPreviewIsPresented = false
        }

        private func restorePreviewKeyboard() {
            guard
                let keyboardWasActive = previewKeyboardRestore.consume(
                    terminalIsVisible: terminalIsVisible, activePaneID: activePaneId
                ) else { return }
            isKeyboardActive = keyboardWasActive
        }

        private func openTerminalBrowser(_ request: TerminalBrowserLinkRequest) async {
            guard
                request.hostID == hostId,
                let pane = sessionWindows.lazy.flatMap(\.panes).first(where: { $0.paneId == request.paneID }) else { return }
            let originWindowID = window?.id
            do {
                let tab: RemoteBrowserTab
                if relayClient.hostSupportsIndependentResources {
                    let result = try await ResourceTabClient.request(resourceRequest(.browser, location: request.url?.absoluteString), client: relayClient)
                    guard let browser = result.browser else { throw FileBrowserError.message("No browser tab was returned.") }
                    tab = browser
                } else {
                    tab = try await RemoteBrowserSession.open(sessionName: sessionName, sourcePaneID: request.paneID, url: request.url, client: relayClient)
                }
                try Task.checkCancellation()
                guard pendingBrowserLink == request, window?.id == originWindowID else { return }
                if tab.resourceSessionID != nil {
                    fileWorkspace.resourceReturnPanes[.browser(tab.id)] = pane.workspaceIdentity
                }
                initialPaneSelection.cancel()
                selectOpenedResource(kind: .browser, tabID: tab.id, resourceSessionID: tab.resourceSessionID)
                cancelCreationFollowUp()
                isKeyboardActive = false
                quickActionPresentation.dismiss()
            } catch is CancellationError { }
            catch {
                if pendingBrowserLink == request, !Task.isCancelled {
                    commandError = "Cannot open Host browser: \(error.localizedDescription)"
                }
            }
        }

        private struct PendingArchivedLaunchObserver: Equatable {
            let targetID: UUID
            let unfilteredPaneIDs: [String]
            let unfilteredPaneUUIDs: [UUID?]
            let claimedAgentIDs: Set<AgentID>
            let allowsWorkspaceRoom: Bool
            let catalogHostID: UUID?
            let catalogRouteCount: Int
        }

        private var pendingArchivedLaunchObserver: PendingArchivedLaunchObserver? {
            guard let target = pendingArchivedLaunchTarget else { return nil }
            let panes = unfilteredSessionWindows.flatMap(\.panes)
            let catalog = roomStore.workspaceCatalogsByHost[hostId]
            return PendingArchivedLaunchObserver(
                targetID: target.id,
                unfilteredPaneIDs: panes.map(\.paneId),
                unfilteredPaneUUIDs: panes.map { $0.workspaceIdentity?.paneID },
                claimedAgentIDs: workspaceRoomStore?.claimedAgentIDs ?? [],
                allowsWorkspaceRoom: workspaceRoomStore?.allowsRemoteHost(pairID: hostId) != false,
                catalogHostID: catalog?.scope.hostID,
                catalogRouteCount: catalog?.routes.count ?? 0
            )
        }

        private var archivedLaunchLifecycleContent: some View {
            WindowLayoutContent { presentedContent }
                .task(id: pendingArchivedLaunchTarget?.id) {
                    guard let target = pendingArchivedLaunchTarget else { return }
                    if applyPendingArchivedLaunchFocus(target) {
                        return
                    }
                    await relayClient.requestSessionState()
                    if applyPendingArchivedLaunchFocus(target) {
                        return
                    }
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled else { return }
                    if pendingArchivedLaunchTarget?.id == target.id {
                        pendingArchivedLaunchTarget = nil
                    }
                }
                .onChange(of: pendingArchivedLaunchObserver) {
                    if let target = pendingArchivedLaunchTarget {
                        _ = applyPendingArchivedLaunchFocus(target)
                    }
                }
                .onChange(of: activeTerminalAgentID, initial: true) { _, newAgentID in
                    if let newAgentID {
                        settings.recordAgentVisit(newAgentID)
                    }
                }
        }

        private var terminalLifecycleContent: some View {
            archivedLaunchLifecycleContent
                .onAppear {
                    noteTerminalWorkspaceLifetime.activate()
                }
                .task {
                    guard !Task.isCancelled else { return }
                    isViewVisible = true
                    noteTerminalWorkspaceLifetime.activate()
                    reconcileWindowSelection(candidates: windowSelectionCandidates)
                    saveRecoverySelection()
                    fileWorkspaces.selectSession(fileWorkspace.recoveryReference)
                    if automaticallyFitOnEntry {
                        requestAutomaticTabFit()
                    }
                    updateActiveService()
                }
                .onChange(of: windowSelectionCandidates, initial: true) { previous, candidates in
                    mouseReportingPaneIDs.formIntersection(candidates.flatMap(\.paneIDs))
                    reconcileWindowSelection(candidates: candidates, previousCandidates: previous)
                    if
                        let request = annotationHandoff.request,
                        Set(sessionWindows.first(where: { $0.id == request.windowID })?.panes.map(\.paneId) ?? []) != request.paneIDs {
                        annotationHandoff.cancel(error: AgentImageError.message("The Agent window layout changed. Try Open Agent again."))
                    }
                }
                .onChange(of: fileWorkspace.isResourceOnlyRoom) {
                    reconcileWindowSelection(candidates: windowSelectionCandidates)
                }
                .onChange(of: linkedTabs.topLevel(stored: fileWorkspace.topLevelTabOrder)) {
                    reconcileWindowSelection(candidates: windowSelectionCandidates)
                }
                .onChange(of: viewportGrids) {
                    fitTerminalIfReady()
                }
                .onChange(of: canFitAfterKeyboardDismissal) {
                    if !canFitAfterKeyboardDismissal {
                        automaticTabFit.cancelKeyboardDismissal()
                    }
                }
                .onChange(of: window?.windowLayout, initial: true) {
                    fitTerminalIfReady()
                }
                .onChange(of: automaticTabFit) {
                    fitTerminalIfReady()
                }
                .onChange(of: terminalIsVisible) {
                    if !terminalIsVisible {
                        automaticTabFit.cancel()
                    }
                }
                .onChange(of: isSessionInfoSourceVisible) { _, isVisible in
                    if roomInfoSource != nil, !isVisible {
                        roomInfoSource = nil
                    }
                }
                .onChange(of: canAcknowledgeCompletion, initial: true) { _, canAcknowledge in
                    if canAcknowledge {
                        markVisibleTerminalHandled()
                    }
                }
                .onChange(of: isResizing) {
                    if !isResizing {
                        fitTerminalIfReady()
                    }
                }
                .onChange(of: relayClient.isHostConnected) {
                    if !relayClient.isHostConnected {
                        pendingResourceRequest = nil
                        pendingBrowserLink = nil
                        pendingFilesClose = nil
                        browserSelection.cancelPendingCloses()
                        simulatorSelection.cancelPendingCloses()
                        cancelCreationFollowUp()
                        annotationHandoff.cancel(error: AgentImageError.message("The Host disconnected. Reconnect and try Open Agent again."))
                    } else {
                        reconcileWindowSelection(candidates: windowSelectionCandidates)
                        fitTerminalIfReady()
                        markVisibleTerminalHandled()
                    }
                }
                .onChange(of: relayClient.hostSupportsTerminalFit) {
                    fitTerminalIfReady()
                }
        }

        var body: some View {
            WindowLayoutContent { terminalLifecycleContent }
                .environment(\.resourceTabActions, relayClient.hostSupportsIndependentResources ? ResourceTabActions { try await ResourceTabClient.request($0, client: relayClient) } : nil)
                .onChange(of: annotationSource) {
                    if let request = annotationHandoff.request, annotationSource != request.source {
                        annotationHandoff.cancel()
                    }
                }
                .onChange(of: scenePhase) {
                    if scenePhase == .background {
                        wasBackgrounded = true
                    }
                    if scenePhase != .active {
                        pendingResourceRequest = nil
                        pendingFilesClose = nil
                        browserSelection.cancelPendingCloses()
                        simulatorSelection.cancelPendingCloses()
                        annotationHandoff.cancel()
                        pendingBrowserLink = nil
                    } else {
                        if wasBackgrounded {
                            wasBackgrounded = false
                            if terminalIsVisible, automaticTabFit.target == nil {
                                requestAutomaticTabFit(windowID: window?.stableId)
                            }
                        }
                        fitTerminalIfReady()
                    }
                }
                .onDisappear {
                    isViewVisible = false
                    noteTerminalWorkspaceLifetime.deactivate()
                    // A delayed creation reply must not redirect a later visit.
                    cancelCreationFollowUp()
                    pendingFilesClose = nil
                    browserSelection.cancelPendingCloses()
                    simulatorSelection.cancelPendingCloses()
                    automaticTabFit.cancel()
                    wasBackgrounded = false
                    annotationHandoff.cancel()
                    pendingWindowTabAction = nil
                    pendingResourceRequest = nil
                    pendingBrowserLink = nil
                    pendingFileLink = nil
                    artifactPreview = nil
                    artifactPreviewIsPresented = false
                    previewFilesLink = nil
                    showsWindowTabs = false
                    windowTabsArePresented = false
                    copySnapshotPaneID = nil
                    terminalLinkOrAlertPaneIDs.removeAll()
                    roomInfoSource = nil
                    terminalHeightWhileShowingTabPanel = nil
                    activeRoomSwipeSession = nil
                    swipePreview = .idle
                }
                .onChange(of: activeService?.session?.state) {
                    if activeRoomHasBlockingForm {
                        isKeyboardActive = false
                    }
                    markVisibleTerminalHandled()
                }
                .onChange(of: clipboardContents) {
                    guard
                        let activePaneId,
                        let content = clipboardContents[activePaneId],
                        scenePhase == .active,
                        terminalIsVisible,
                        content != lastWrittenClipboardContent
                    else { return }
                    clipboard.setString(content)
                    lastWrittenClipboardContent = content
                }
                .onChange(of: activePaneId) { oldValue, newValue in
                    saveRecoverySelection()
                    terminalInputRevision &+= 1
                    updateActiveService()
                    markVisibleTerminalHandled()
                    // Sync pane selection to the tmux session on the host.
                    // When oldValue is nil, it's the initial assignment from onAppear
                    // — skip it to avoid redirecting the host's tmux focus on load.
                    guard oldValue != nil, let newValue else { return }
                    let binding = relayClient.workspaceInputState.binding(paneID: newValue)
                    Task {
                        await sendCommand(.selectTmuxPane, paneId: newValue, inputBinding: binding)
                    }
                }
                .onChange(of: relayClient.workspaceInputState.sessionBinding(name: sessionName)) { _, current in
                    if !windowCreation.validateSessionBinding(current) {
                        initialSessionFit?.cancel(hostID: hostId, sessionName: sessionName)
                    }
                }
                .onChange(of: selectedWindowId) { saveRecoverySelection() }
        }

        @ToolbarContentBuilder private var windowToolbar: some ToolbarContent {
            // Title opens the tab picker; actions belong to the displayed window.
            ToolbarItem(placement: .principal) {
                Button(action: openWindowTabs) {
                    HStack(spacing: 4) {
                        Text(navigationTitle)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let attention = visibleTerminalWindow?.attention {
                            attention.symbol.image
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                        }
                        Symbols.chevronDown.image
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    // Cap the centered title so a long one truncates instead
                    // of bleeding behind the bar buttons (#600).
                    .frame(maxWidth: principalTitleMaxWidth, minHeight: 44)
                }
                .contextMenu {
                    Button(action: openWindowTabs) {
                        Label("Show Tabs", symbol: .rectangleStack)
                    }
                    if terminalIsVisible, relayClient.isHostConnected, let visibleTerminalWindow {
                        Button {
                            performWindowTabAction(.window(stableID: visibleTerminalWindow.stableId, operation: .rename))
                        } label: {
                            Label("Rename Tab…", symbol: .pencil)
                        }
                    }
                }
                .modifier(PaneLinkedTabTitleSwipe(
                    selected: selectedLinkedTab,
                    hasTarget: hasAdjacentLinkedTab,
                    onSwitch: selectAdjacentLinkedTab
                ))
                .accessibilityLabel("Tabs: \(navigationTitle)")
                .accessibilityValue(visibleTerminalWindow?.attention?.accessibilityLabel ?? "")
                .accessibilityIdentifier("window-tabs-picker")
                .accessibilityAction(named: Text("Rename Tab")) {
                    if terminalIsVisible, relayClient.isHostConnected, let visibleTerminalWindow {
                        performWindowTabAction(.window(stableID: visibleTerminalWindow.stableId, operation: .rename))
                    }
                }
            }
            if terminalIsVisible, let window {
                if
                    let pane = window.panes.first(where: { $0.paneId == activePaneId }) ?? window.activePane,
                    pane.agentSession != nil, let identity = pane.workspaceIdentity,
                    let host = settings.pairedHosts.first(where: { $0.id == hostId }) {
                    ToolbarItem(placement: .topBarTrailing) {
                        let openWorkflows: (() -> Void)? = if let openAgentWorkflowsSheet {
                            {
                                openAgentWorkflowsSheet(host.id, identity)
                                isKeyboardActive = false
                            }
                        } else {
                            workflowNavigation.map { navigation in
                                {
                                    navigation.open(for: identity, route: host.id, autoOpenActiveRun: true)
                                    isKeyboardActive = false
                                }
                            }
                        }
                        AgentWorkflowControlButton(endpoint: .remote(host, manager: connectionManager), pane: identity, openWorkflows: openWorkflows)
                            .id("\(hostId):\(identity.paneID)")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        windowActionsMenu(window)
                    } label: {
                        Label("More", symbol: .ellipsis)
                    }
                    .accessibilityIdentifier("window-actions-\(window.stableId)")
                    .tint(activeService?.isYoloModeEnabled == true ? .red : nil)
                    .popover(item: $roomInfoSource) { source in
                        roomInfoPopover(source.service)
                    }
                }
            }
        }

        private func windowActionsMenu(_ window: TmuxWindow) -> some View {
            let sourcePane = window.panes.first(where: { $0.paneId == activePaneId }) ?? window.activePane
            let choose: @MainActor (@escaping @MainActor () -> Void) -> Void = { action in
                guard
                    visibleTerminalWindow?.stableId == window.stableId,
                    let current = visibleTerminalWindow?.panes.first(where: { $0.paneId == activePaneId }) ?? visibleTerminalWindow?.activePane,
                    WindowTabMenuState.matchesSelection(source: sourcePane, current: current) else { return }
                action()
            }
            var actions = windowActions(window, includesWindowManagement: true, choose: { action in
                let returnPane = activeResourceReturnPane
                choose { performWindowTabAction(action, closeSource: window, returnPane: returnPane) }
            })
            actions.showsExistingResources = false
            let pane = window.panes.first(where: { $0.paneId == activePaneId }) ?? window.activePane
            let service = activeService.flatMap { $0.paneId == pane?.paneId ? $0 : nil }
            var state = actions.menuState(hostID: hostId)
            state.showsHookTrust = relayClient.hostSupportsAgentHookTrust && pane?.agentSession?.pluginID == "codex"
            state.canTrustHooks = !isApprovingHooks && relayClient.isHostConnected && pane.map(AgentHookTrustMenu.isReady) == true
            state.isChat = chatPaneIDs.contains(sourcePane?.paneId ?? "")
            state.canFit = relayClient.isHostConnected && !isResizing && resizeToFitRequest != nil
            state.canCopy = pane.map { terminalCopyActions[$0.paneId] != nil } == true
            state.sendsMouseEvents = activePaneId.map(mouseReportingPaneIDs.contains) == true
            state.hasActiveSession = service?.session != nil
            state.isYoloModeEnabled = service?.isYoloModeEnabled == true
            return WindowActionsMenu(
                state: state,
                windowActions: actions,
                trustHooks: {
                    if let pane {
                        trustAgentHooks(pane)
                    }
                },
                copyText: {
                    guard let pane, containsVisiblePane(pane) else { return }
                    terminalCopyActions[pane.paneId]?()
                },
                setMouseReporting: { enabled in
                    guard let paneID = state.focusedPaneID else { return }
                    if enabled {
                        mouseReportingPaneIDs.insert(paneID)
                    } else {
                        mouseReportingPaneIDs.remove(paneID)
                    }
                },
                setYoloMode: { enabled in
                    guard let service else { return }
                    Task {
                        guard service.session != nil else { return }
                        await service.sendCommand(.setYoloMode(enabled: enabled))
                    }
                },
                showSessionInfo: {
                    guard let pane, let service, containsVisiblePane(pane) else { return }
                    roomInfoSource = RoomInfoSource(pane: pane, service: service)
                },
                choose: choose,
                fit: resizeWindowToFit
            )
            .equatable()
        }

        private func closeLinkedTabButton(_ tab: PaneLinkedTabID) -> some View {
            Button(role: .destructive) {
                switch tab {
                case let .file(id): performWindowTabAction(.closeFiles(id))
                case let .browser(id): performWindowTabAction(.closeBrowser(id))
                case let .simulator(id): performWindowTabAction(.closeSimulator(id))
                }
            } label: {
                Label("Close Tab", symbol: .xmark)
            }
            .disabled(!canCloseLinkedTab(tab))
            .accessibilityIdentifier("linked-tab-close")
        }

        private func canCloseLinkedTab(_ tab: PaneLinkedTabID) -> Bool {
            switch tab {
            case let .file(id):
                guard let file = fileWorkspace.tabs.first(where: { $0.id == id }) else { return false }
                return pendingFilesClose == nil && (file.hostTab == nil || relayClient.isHostConnected)
            case let .browser(id):
                return relayClient.isHostConnected && !browserSelection.isClosing(id)
            case let .simulator(id):
                return relayClient.isHostConnected && relayClient.hostSupportsSimulatorClosing && !simulatorSelection.isClosing(id)
            }
        }

        private func windowShortcutBar(_ window: TmuxWindow?, scope: WindowShortcutScope = .terminal) -> some View {
            windowShortcutButtons(window, scope: scope)
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity)
                .ctrlxSurface(.chromeBar)
        }

        @ViewBuilder
        private func windowShortcutButtons(_ window: TmuxWindow?, scope: WindowShortcutScope) -> some View {
            if case .terminal = scope, let window {
                HStack(spacing: 8) {
                    ScrollView(.horizontal) {
                        legacyWindowShortcutButtons(window, scope: scope)
                            .padding(.trailing, 8)
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
                    .mask(
                        HStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 12)
                        }
                    )
                    if
                        settings.experimentalAgentChatEnabled, window.isSinglePane, let pane = window.activePane,
                        let connection = connectionManager.connection(for: hostId),
                        let endpoint = AgentChatEndpoint.remote(pane: pane, connection: connection), endpoint.isSupported {
                        AgentChatDisplayModePicker(endpoint: endpoint, presentation: chatPresentation)
                            .fixedSize()
                    }
                }
                .frame(minHeight: 44)
                .padding(.horizontal, 8)
            } else {
                ScrollView(.horizontal) {
                    legacyWindowShortcutButtons(window, scope: scope)
                        .padding(.horizontal, 8)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .frame(minHeight: 44)
            }
        }

        private var roomNotesBadge: RoomNotesBadge? {
            if let unifiedNotesOverride {
                return unifiedNotesOverride.badge
            }
            guard let roomID = sharedTabSessionID else { return nil }
            return relayClient.cachedRoomNotesBadge(roomID: roomID)
        }

        private var archivedAgentsCount: Int? {
            guard let roomID = sharedTabSessionID, relayClient.hostSupportsArchivedAgents else { return nil }
            return relayClient.archivedAgentsCache.peekCount(roomID: roomID, revision: relayClient.archivedAgentsRevision)
        }

        private func roomNoteTerminalSender(for roomID: UUID) -> RoomNoteTerminalSender {
            let workspaceLifetime = noteTerminalWorkspaceLifetime
            let navigationEpochRef = roomNavigationEpoch
            return IOSRoomNoteTerminalGuard.makeSender(
                roomID: roomID,
                workspace: workspaceLifetime,
                navigationEpoch: { navigationEpochRef?.value ?? 0 },
                canSendImages: { connectionManager.connection(for: hostId)?.relayClient.hostSupportsRoomNoteImages == true },
                currentSnapshot: { currentRoomNoteTerminalSnapshot(for: roomID) },
                paste: { content, locked, validateTarget in
                    try await relayClient.pasteRoomNote(
                        content,
                        paneID: locked.paneID,
                        binding: locked.binding,
                        expectedEpoch: locked.epoch,
                        validateTarget: validateTarget
                    )
                }
            )
        }

        private func currentRoomNoteTerminalSnapshot(for roomID: UUID) -> IOSRoomNoteTerminalGuard.Snapshot? {
            guard
                sharedTabSessionID == roomID,
                connectionManager.connection(for: hostId)?.relayClient === relayClient,
                relayClient.isHostConnected,
                relayClient.hostSupportsTerminalPaste,
                relayClient.workspaceInputState.supportsIdentity,
                terminalIsVisible,
                let paneID = activePaneId ?? visibleTerminalWindow?.activePane?.paneId else { return nil }
            let binding = relayClient.workspaceInputState.binding(paneID: paneID)
            guard case let .pane(_, _, identity) = binding, identity.sessionID == roomID else { return nil }
            return IOSRoomNoteTerminalGuard.Snapshot(
                roomID: roomID,
                paneID: paneID,
                binding: binding,
                epoch: relayClient.hostConnectionEpoch,
                canSendImages: relayClient.hostSupportsRoomNoteImages
            )
        }

        private func legacyWindowShortcutButtons(_ window: TmuxWindow?, scope: WindowShortcutScope) -> some View {
            let notesEnabled = unifiedNotesOverride?.isEnabled
                ?? (sharedTabSessionID != nil && relayClient.isHostConnected && relayClient.hostSupportsRoomNotes)
            let archivedEnabled = sharedTabSessionID != nil && relayClient.isHostConnected && relayClient.hostSupportsArchivedAgents
            return HStack(spacing: 8) {
                Group {
                    if case .linkedTab = scope, let selectedLinkedTab, let source = resourceReturnTarget(selectedLinkedTab) {
                        LinkedTabSourceButton(isAgentSource: roomStore.paneState(for: source.paneID, hostId: hostId)?.agentSession != nil) {
                            returnToLinkedTabSource(selectedLinkedTab)
                        }
                        .disabled(!resourceNavigationEnabled)
                    }
                    RoomNotesButton(badge: roomNotesBadge) { showRoomNotes(newNote: false) }
                        .disabled(!notesEnabled)
                        .accessibilityIdentifier("agent-notes-open")
                    NewRoomNoteButton { showRoomNotes(newNote: true) }
                        .disabled(!notesEnabled)
                        .accessibilityIdentifier("agent-notes-new")
                    ArchivedAgentsButton(count: archivedAgentsCount) { showArchivedAgents() }
                        .disabled(!archivedEnabled)
                        .accessibilityIdentifier("archived-agents-open")
                    if window != nil || relayClient.hostSupportsIndependentResources {
                        windowActions(window, scope: scope)
                    }
                    if case .terminal = scope {
                        Button(action: resizeWindowToFit) {
                            Label("Fit Terminal to Screen", symbol: .arrowUpLeftAndArrowDownRight)
                        }
                        .disabled(!relayClient.isHostConnected || isResizing || resizeToFitRequest == nil)
                        .accessibilityHint("Changes the window size on the Host and all Viewers")
                        .accessibilityIdentifier("terminal-fit-to-screen")
                        if let window {
                            Button(role: .destructive) {
                                performWindowTabAction(.window(stableID: window.stableId, operation: .close))
                            } label: {
                                Label("Close Tab", symbol: .xmark)
                            }
                            .disabled(!relayClient.isHostConnected)
                            .accessibilityIdentifier("terminal-tab-close")
                        }
                    } else if let selectedLinkedTab {
                        closeLinkedTabButton(selectedLinkedTab)
                    }
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
        }

        private func windowActions(
            _ window: TmuxWindow?,
            includesWindowManagement: Bool = false,
            scope: WindowShortcutScope = .terminal,
            choose: ((WindowTabAction) -> Void)? = nil
        ) -> WindowTabActions {
            WindowTabActions(
                window: window,
                focusedPaneID: scope.sourcePaneID ?? activePaneId,
                files: fileWorkspace.tabs,
                browsers: roomBrowsers,
                simulators: roomSimulators,
                isConnected: relayClient.isHostConnected,
                canOpenFiles: relayClient.hostSupportsPaneFiles,
                canOpenBrowser: relayClient.hostSupportsPaneBrowser,
                canOpenSimulator: relayClient.hostSupportsSimulatorViewing,
                canCreateSimulator: relayClient.hostSupportsPaneSimulator,
                canCreateNewSimulator: relayClient.hostSupportsPaneSimulatorCreation,
                canCreateIndependentResources: relayClient.hostSupportsIndependentResources,
                isCreatingWindow: isCreatingWindow,
                forkUnavailableReason: agentForkUnavailableReason(),
                hostSupportsAgentHandoff: roomStore.hostsSupportingAgentHandoff.contains(hostId),
                hostSupportsArchivedAgents: relayClient.hostSupportsArchivedAgents,
                onNewNote: (unifiedNotesOverride?.isEnabled ?? (sharedTabSessionID != nil && relayClient.isHostConnected && relayClient.hostSupportsRoomNotes))
                    ? { showRoomNotes(newNote: true) }
                    : nil,
                includesWindowManagement: includesWindowManagement,
                includesFork: scope.includesFork,
                restartUnavailableReason: roomStore.agentRestartUnavailableReason(hostID: hostId, isConnected: relayClient.isHostConnected),
                logoutUnavailableReason: roomStore.agentRestartUnavailableReason(hostID: hostId, isConnected: relayClient.isHostConnected, logoutBeforeResume: true),
                restartingAgentPaneIDs: restartingAgentPaneIDs,
                choose: choose ?? { action in
                    let returnPane: WorkspacePaneIdentity? = switch scope {
                    case .terminal: activeResourceReturnPane
                    case .linkedTab: nil
                    }
                    performWindowTabAction(action, preferredPaneID: scope.sourcePaneID, returnPane: returnPane)
                }
            )
        }

        private func showRoomNotes(newNote: Bool) {
            if let unifiedNotesOverride {
                unifiedNotesOverride.openNotes(newNote)
                return
            }
            guard let id = sharedTabSessionID, relayClient.isHostConnected, relayClient.hostSupportsRoomNotes else { return }
            let presentation = RoomNotesSheetPresenter.Presentation(
                access: connectionManager.liveRoomNotesAccess(hostID: hostId, roomID: id),
                title: sessionName,
                newNote: newNote,
                terminalSender: roomNoteTerminalSender(for: id)
            )
            if let notesSheetPresenter {
                notesSheetPresenter.present(presentation)
            } else {
                fallbackNotesPresentation = presentation
            }
        }

        private func showArchivedAgents() {
            guard let id = sharedTabSessionID, relayClient.isHostConnected, relayClient.hostSupportsArchivedAgents else { return }
            archivedAgentsPresentation = .init(id: id, title: sessionName)
        }

        private func handleArchivedAgentLaunched(_ result: ArchivedAgentLaunchResult) {
            let catalog = fileWorkspaces.catalogs[hostId]
                ?? relayClient.workspaceInputState.catalog
                ?? roomStore.workspaceCatalogsByHost[hostId]
            let navigation = RoomNavigation.archivedAgentLaunch(
                result: result,
                hostID: hostId,
                catalog: catalog,
                panes: roomStore.panes(for: hostId)
            )
            let routesViaNavigation = RoomNavigation.shouldRouteArchivedLaunchViaNavigation(
                result: result,
                navigation: navigation,
                currentSessionName: sessionName,
                currentSessionID: sharedTabSessionID,
                scopedPaneID: scopedPaneID,
                scopedAgentID: scopedAgentID,
                allowsWorkspaceRoom: workspaceRoomStore?.allowsRemoteHost(pairID: hostId) != false,
                rooms: workspaceRoomStore?.rooms ?? []
            )
            if routesViaNavigation {
                if onOpenRoom != nil {
                    pendingArchivedRoomNavigation = navigation
                } else {
                    commandError = "This Agent conversation is already open in room \"\(result.roomName)\"."
                }
                return
            }
            let target = PendingArchivedLaunchTarget(
                hostID: hostId,
                roomID: result.roomID,
                roomName: result.roomName,
                windowID: result.windowID,
                paneID: result.paneID,
                hostConnectionEpoch: relayClient.hostConnectionEpoch
            )
            if let window = sessionWindows.first(where: { target.matches(window: $0, hostID: hostId) }) {
                pendingArchivedLaunchTarget = nil
                selectTerminalWindow(window, preferredPaneID: result.paneID)
                return
            }
            pendingArchivedLaunchTarget = target
        }

        private func applyPendingArchivedLaunchFocus(_ target: PendingArchivedLaunchTarget) -> Bool {
            guard
                pendingArchivedLaunchTarget?.id == target.id,
                relayClient.isHostConnected,
                relayClient.hostConnectionEpoch == target.hostConnectionEpoch else {
                return false
            }
            let catalog = fileWorkspaces.catalogs[hostId]
                ?? relayClient.workspaceInputState.catalog
                ?? roomStore.workspaceCatalogsByHost[hostId]
            switch PendingArchivedLaunchResolution.resolve(
                target: target,
                hostID: hostId,
                visibleWindows: sessionWindows,
                unfilteredWindows: unfilteredSessionWindows,
                catalog: catalog,
                panes: roomStore.panes(for: hostId),
                scopedPaneID: scopedPaneID,
                allowsWorkspaceRoom: workspaceRoomStore?.allowsRemoteHost(pairID: hostId) != false,
                rooms: workspaceRoomStore?.rooms ?? []
            ) {
            case .waiting:
                return false
            case let .selectInPlace(windowID, paneID):
                guard let window = sessionWindows.first(where: { $0.id == windowID }) else { return false }
                pendingArchivedLaunchTarget = nil
                selectTerminalWindow(window, preferredPaneID: paneID)
                return true
            case let .openRoomNavigation(navigation):
                pendingArchivedLaunchTarget = nil
                if archivedAgentsPresentation != nil {
                    pendingArchivedRoomNavigation = navigation
                } else if let onOpenRoom {
                    onOpenRoom(navigation)
                } else {
                    commandError = "This Agent conversation is already open in room \"\(navigation.sessionName)\"."
                }
                return true
            }
        }

        private func openWindowTabs() {
            if let onOpenRoomTabs {
                onOpenRoomTabs()
                return
            }
            guard !showsTabPanel else { return }
            pendingWindowTabAction = nil
            pendingRoomAgentSelection = nil
            // The sheet can hide the keyboard. Keep that space from shifting the bottom-aligned terminal behind it.
            terminalHeightWhileShowingTabPanel = terminalIsVisible ? terminalContentHeight : nil
            windowTabsArePresented = true
            showsWindowTabs = true
        }

        private var resourceNavigationEnabled: Bool {
            scenePhase == .active && !isResourceAnnotating && !showsTabPanel && !creationSheetIsPresented
                && !quickActionPresentation.suspendsTerminalInput && !voiceSession.isPresented
        }

        private func resourceNavigationBar(_ tab: PaneLinkedTabID) -> some View {
            let source = resourceReturnTarget(tab)
            return ResourceTabNavigationBar(
                sourceName: source.map { linkedTabs.title(for: $0.paneID) },
                isAgentSource: source.map { roomStore.paneState(for: $0.paneID, hostId: hostId)?.agentSession != nil } ?? false,
                navigatesWithinGroup: sharedTabLayout?.groups[tab.roomTabID] == nil,
                canNavigatePrevious: hasAdjacentLinkedTab(tab, direction: -1),
                canNavigateNext: hasAdjacentLinkedTab(tab, direction: 1),
                isEnabled: resourceNavigationEnabled
            ) { action in
                guard resourceNavigationEnabled, selectedLinkedTab == tab else { return }
                switch action {
                case .source: returnToLinkedTabSource(tab)
                case .previous,
                     .next:
                    selectAdjacentLinkedTab(tab, direction: action == .next ? 1 : -1)
                case .tabs: openWindowTabs()
                }
                if selectedLinkedTab != tab || showsWindowTabs {
                    resourceNavigationFeedback += 1
                }
            }
            .id(tab)
        }

        private var terminalBarSwipe: TerminalBarSwipeGesture {
            TerminalBarSwipeGesture(
                isEnabled: terminalIsVisible && !showsTabPanel && !creationSheetIsPresented
                    && !quickActionPresentation.isPresented && !voiceSession.isPresented,
                onProgress: { deltaY, velocityY in
                    if deltaY == 0 {
                        let remaining = max(24, abs(barSwipeOffset))
                        CtrlxMotion.withMomentumAnimation(
                            gestureVelocity: -velocityY,
                            remainingDistance: remaining,
                            reduceMotion: reduceMotion
                        ) {
                            barSwipeOffset = 0
                        }
                    } else {
                        let hasTarget = deltaY < 0 || isKeyboardActive
                        barSwipeOffset = FluidPhysics.previewOffset(
                            translation: deltaY,
                            hasTargetInDirection: hasTarget,
                            dimension: 80,
                            maxFreeShift: 18
                        )
                    }
                }
            ) { direction in
                switch direction {
                case .up:
                    windowSwitchFeedback &+= 1
                    openWindowTabs()
                case .down:
                    isKeyboardActive = false
                }
            }
        }

        private func releaseTabPanelViewport() {
            guard terminalHeightWhileShowingTabPanel != nil else { return }
            // Resume Fit with the grids measured after the height limit is removed.
            viewportGrids.removeAll()
            terminalHeightWhileShowingTabPanel = nil
        }

        private func windowTabsDidDismiss() {
            releaseTabPanelViewport()
            let action = pendingWindowTabAction
            pendingWindowTabAction = nil
            let selectedRoomAgent = pendingRoomAgentSelection
            pendingRoomAgentSelection = nil
            if let selectedRoomAgent {
                unifiedTabsOverride?.onSelectAgent(selectedRoomAgent)
            } else if let action {
                performWindowTabAction(action)
            }
            // Keep the previous terminal covered until the selected tab takes over.
            windowTabsArePresented = false
            if action == nil, selectedRoomAgent == nil {
                fitTerminalIfReady()
            }
        }

        private var activeResourceReturnPane: WorkspacePaneIdentity? {
            guard terminalIsVisible, let window, let paneID = actionPaneID(in: window, preferredPaneID: nil) else { return nil }
            return window.panes.first { $0.paneId == paneID }?.workspaceIdentity
        }

        private func performWindowTabAction(
            _ action: WindowTabAction, preferredPaneID: String? = nil, closeSource: TmuxWindow? = nil,
            returnPane: WorkspacePaneIdentity? = nil
        ) {
            pendingSimulatorRequest = nil
            pendingResourceRequest = nil
            switch action {
            case let .newResource(kind):
                openResource(kind, returnPane: returnPane)
            case let .moveAgentTab(request):
                onMoveAgentTab?(request)
            case let .restartAgent(source):
                restartAgent(source)
            case let .window(_, operation):
                guard let target = action.targetWindow(in: sessionWindows) else {
                    commandError = "This window has been closed. Reopen the tab list."
                    return
                }
                if operation != .select, !relayClient.isHostConnected {
                    commandError = "Host is offline. Reconnect before operating on this window."
                    return
                }
                switch operation {
                case .select:
                    selectTerminalWindow(target)
                case .openFiles,
                     .openAnotherFiles:
                    if relayClient.hostSupportsIndependentResources {
                        openResource(.files, returnPane: returnPane)
                        return
                    }
                    guard
                        relayClient.hostSupportsPaneFiles,
                        let paneID = actionPaneID(in: target, preferredPaneID: preferredPaneID) else {
                        commandError = "Files is unavailable for this window. Check the Host and tab limit."
                        return
                    }
                    initialPaneSelection.cancel()
                    cancelCreationFollowUp()
                    isKeyboardActive = false
                    quickActionPresentation.dismiss()
                    pendingFilesRequest = .init(paneID: paneID, new: operation == .openAnotherFiles, inputBinding: relayClient.workspaceInputState.binding(paneID: paneID))
                case .openSimulator,
                     .openNewSimulator:
                    if relayClient.hostSupportsIndependentResources {
                        openResource(.simulator, returnPane: returnPane)
                        return
                    }
                    guard
                        relayClient.hostSupportsPaneSimulator,
                        let paneID = actionPaneID(in: target, preferredPaneID: preferredPaneID) else {
                        commandError = "Update the Host to open iOS Simulator for this window."
                        return
                    }
                    if operation == .openNewSimulator, !relayClient.hostSupportsPaneSimulatorCreation {
                        commandError = "Update the Host Mac to create another iOS simulator."
                        return
                    }
                    initialPaneSelection.cancel()
                    cancelCreationFollowUp()
                    isKeyboardActive = false
                    quickActionPresentation.dismiss()
                    pendingFileLink = nil
                    pendingFilesRequest = nil
                    pendingBrowserLink = nil
                    pendingSimulatorRequest = .init(
                        paneID: paneID,
                        createsNew: operation == .openNewSimulator,
                        inputBinding: relayClient.workspaceInputState.binding(paneID: paneID)
                    )
                case .openBrowser:
                    if relayClient.hostSupportsIndependentResources {
                        openResource(.browser, returnPane: returnPane)
                        return
                    }
                    guard let paneID = actionPaneID(in: target, preferredPaneID: preferredPaneID) else {
                        commandError = "This window no longer has a source pane."
                        return
                    }
                    initialPaneSelection.cancel()
                    pendingBrowserLink = .init(paneID: paneID, hostID: hostId)
                case .fork:
                    guard !isCreatingWindow else { return }
                    if let reason = agentForkUnavailableReason() {
                        commandError = reason
                        return
                    }
                    creationSheetIsPresented = true
                    agentForkConfiguration = forkConfiguration(window: target)
                case .rename:
                    guard relayClient.workspaceInputState.supportsGuardedAgentControl else {
                        commandError = "Update the Host Mac to rename tabs from this device."
                        return
                    }
                    renameWindowText = target.windowName
                    renamingWindowBinding = relayClient.workspaceInputState.windowBinding(target: target.stableId)
                    let activeTargetPane = target.panes.first(where: \.isActive) ?? target.panes.first
                    renamingAgentTarget = activeTargetPane?.agentControlTarget
                    renamingWindow = target
                case .archiveWithNote:
                    pendingArchiveNoteWindow = PendingArchiveNoteWindow(
                        window: closeSource ?? target,
                        sourceToken: workspaceRoomStore?.captureSourceToken()
                    )
                case .closeWithoutArchiving:
                    requestCloseWindow(closeSource ?? target, skipArchive: true)
                case .close:
                    requestCloseWindow(closeSource ?? target)
                }
            case let .selectFiles(id):
                browserSelection.selectedID = nil
                simulatorSelection.selectedID = nil
                guard fileWorkspace.tabs.contains(where: { $0.id == id }) else { return }
                initialPaneSelection.cancel()
                _ = PushNotificationService.shared.consumePendingDeepLink()
                cancelCreationFollowUp()
                isKeyboardActive = false
                quickActionPresentation.dismiss()
                fileWorkspace.tabs.first { $0.id == id }?.lastSelectedAt = Date()
                fileWorkspace.selectedID = id
            case let .closeFiles(id):
                guard canCloseLinkedTab(.file(id)) else { return }
                let wasSelected = fileWorkspace.selectedID == id && !terminalIsVisible
                let isHostTab = fileWorkspace.tabs.first(where: { $0.id == id })?.hostTab != nil
                if isHostTab {
                    if
                        scopedPaneID == nil,
                        id == fileWorkspace.selectedID,
                        let sourcePaneID = fileWorkspace.selected?.sourcePaneID,
                        let sourceWindow = sessionWindows.first(where: { $0.panes.contains { $0.paneId == sourcePaneID } }) {
                        selectTerminalWindow(sourceWindow, preferredPaneID: sourcePaneID)
                    }
                    pendingFilesClose = PendingHostFilesClose(
                        tabID: id,
                        scopedAgentID: scopedAgentID,
                        wasSelectedWhenInitiated: wasSelected
                    )
                } else {
                    if
                        id == fileWorkspace.selectedID,
                        let sourcePaneID = fileWorkspace.selected?.sourcePaneID,
                        let sourceWindow = sessionWindows.first(where: { $0.panes.contains { $0.paneId == sourcePaneID } }) {
                        selectTerminalWindow(sourceWindow, preferredPaneID: sourcePaneID)
                    }
                    let stillSelected = fileWorkspace.selectedID == id && !terminalIsVisible
                    fileWorkspace.close(id)
                    recordScopedAgentVisitOnResourceClose(
                        wasSelectedBeforeClose: stillSelected,
                        closeSucceeded: true
                    )
                }
            case .newTerminal:
                browserSelection.selectedID = nil
                simulatorSelection.selectedID = nil
                guard relayClient.isHostConnected, !isCreatingWindow else { return }
                fileWorkspace.selectedID = nil
                createTerminalWindow()
            case .newAgent:
                browserSelection.selectedID = nil
                simulatorSelection.selectedID = nil
                guard relayClient.isHostConnected, !isCreatingWindow else { return }
                fileWorkspace.selectedID = nil
                creationSheetIsPresented = true
                newAgentConfiguration = agentTabConfiguration()
            case let .selectSimulator(id):
                guard roomSimulators.contains(where: { $0.id == id }) else { return }
                initialPaneSelection.cancel()
                _ = PushNotificationService.shared.consumePendingDeepLink()
                cancelCreationFollowUp()
                isKeyboardActive = false
                quickActionPresentation.dismiss()
                fileWorkspace.selectedID = nil
                browserSelection.selectedID = nil
                simulatorSelection.selectedID = id
            case let .selectBrowser(id):
                guard roomBrowsers.contains(where: { $0.id == id }) else { return }
                initialPaneSelection.cancel()
                _ = PushNotificationService.shared.consumePendingDeepLink()
                cancelCreationFollowUp()
                isKeyboardActive = false
                quickActionPresentation.dismiss()
                fileWorkspace.selectedID = nil
                browserSelection.selectedID = id
                simulatorSelection.selectedID = nil
            case let .closeSimulator(id):
                guard canCloseLinkedTab(.simulator(id)), let tab = roomSimulators.first(where: { $0.id == id }) else { return }
                simulatorSelection.beginClosing(id)
                Task {
                    do {
                        try await RemoteSimulatorSession.close(tab: tab, client: relayClient)
                        fileWorkspace.resourceReturnPanes.removeValue(forKey: .simulator(id))
                    } catch {
                        simulatorSelection.cancelClosing(id)
                        commandError = error.localizedDescription
                    }
                }
            case let .closeBrowser(id):
                guard canCloseLinkedTab(.browser(id)), let tab = roomBrowsers.first(where: { $0.id == id }) else { return }
                browserSelection.beginClosing(id)
                Task {
                    do {
                        try await RemoteBrowserSession.close(tab: tab, client: relayClient)
                        fileWorkspace.resourceReturnPanes.removeValue(forKey: .browser(id))
                    } catch {
                        browserSelection.cancelClosing(id)
                        commandError = error.localizedDescription
                    }
                }
            }
        }

        private func actionPaneID(in window: TmuxWindow, preferredPaneID: String?) -> String? {
            FileBrowserTab.sourcePaneID(
                in: window.panes.map(\.paneId),
                focusedPaneID: preferredPaneID ?? activePaneId,
                activePaneID: window.activePane?.paneId
            )
        }

        private func reorderWindows(_ ids: [String]) async throws {
            guard relayClient.isHostConnected else {
                throw NSError(domain: "WindowTabs", code: 1, userInfo: [NSLocalizedDescriptionKey: "Host is offline. Reconnect before reordering tabs."])
            }
            guard ids.count == sessionWindows.count, Set(ids) == Set(sessionWindows.map(\.stableId)) else {
                throw NSError(domain: "WindowTabs", code: 2, userInfo: [NSLocalizedDescriptionKey: "The tabs changed during the drag. Try again."])
            }
            let binding = relayClient.workspaceInputState.sessionBinding(name: sessionName)
            let response = try await relayClient.sendCommand(
                MoveTmuxWindows(sessionName: sessionName, windowIds: ids), paneId: "", inputBinding: binding
            ).get()
            guard response.success else {
                throw NSError(domain: "WindowTabs", code: 3, userInfo: [NSLocalizedDescriptionKey: response.error ?? "The Host could not reorder the tabs."])
            }
            // The acknowledgement and refreshed snapshot may arrive in either order.
            for _ in 0..<20 {
                try Task.checkCancellation()
                _ = try binding.expectedPane(current: relayClient.workspaceInputState.sessionBinding(name: sessionName))
                if sessionWindows.map(\.stableId) == ids {
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw NSError(domain: "WindowTabs", code: 4, userInfo: [NSLocalizedDescriptionKey: "The Host reordered the tabs, but its refreshed state has not arrived yet."])
        }

        private func selectTerminalWindow(_ target: TmuxWindow, preferredPaneID: String? = nil) {
            let wasShowingResourceOverlay = !terminalIsVisible
            initialPaneSelection.cancel()
            _ = PushNotificationService.shared.consumePendingDeepLink()
            pendingSimulatorRequest = nil
            pendingResourceRequest = nil
            fileWorkspace.hasPendingTerminalSelection = false
            browserSelection.selectedID = nil
            simulatorSelection.selectedID = nil
            fileWorkspace.selectedID = nil
            cancelCreationFollowUp()
            selectedWindowId = target.id
            activePaneId = FileBrowserTab.sourcePaneID(
                in: target.panes.map(\.paneId), focusedPaneID: preferredPaneID, activePaneID: target.activePane?.paneId
            )
            requestAutomaticTabFit(windowID: target.stableId)
            if scopedPaneID != nil {
                // Inside a unified Room, `sessionWindows` isolates a single Agent pane
                // that may share its physical tmux window (`@1`) with another member.
                // Returning from a resource overlay must not emit a window-wide
                // `.selectTmuxWindow` command; record this scoped Agent's visit directly.
                if wasShowingResourceOverlay, let scopedAgentID {
                    settings.recordAgentVisit(scopedAgentID)
                }
                return
            }
            if relayClient.isHostConnected {
                let binding = relayClient.workspaceInputState.windowBinding(target: target.stableId)
                Task { await sendCommand(.selectTmuxWindow, paneId: target.stableId, inputBinding: binding) }
            }
        }

        private func selectAdjacentWindow(
            from sourceWindowID: String,
            direction: TerminalWindowSwipePolicy.Direction,
            startBridge: WorkspaceRoomTabSwipeBridge? = nil
        ) {
            guard
                let window, window.id == sourceWindowID, terminalIsVisible,
                !showsTabPanel, !creationSheetIsPresented, !quickActionPresentation.suspendsTerminalInput else { return }
            if let startBridge {
                let locked = activeRoomSwipeSession?.direction == direction ? activeRoomSwipeSession : nil
                guard let session = locked ?? startBridge.beginSession(direction: direction) else { return }
                switch startBridge.commitLive(session) {
                case .switchTo:
                    // Haptic feedback and tab selection are handled once by the persistent Room container.
                    return
                case .boundary,
                     .cancelled:
                    return
                case .fallbackToFolderResources:
                    break
                }
            }
            let step = direction == .next ? 1 : -1
            guard let resolved = adjacentTopLevelTarget(from: IOSTopLevelTabID(window: window), direction: step) else { return }
            windowSwitchFeedback &+= 1
            selectTopLevel(resolved.target)
        }

        private func updateWindowSwipePreview(
            translationX: CGFloat,
            direction: TerminalWindowSwipePolicy.Direction?,
            velocityX: CGFloat = 0,
            startBridge: WorkspaceRoomTabSwipeBridge? = nil
        ) {
            guard let direction else {
                activeRoomSwipeSession = nil
                if swipePreview != .idle {
                    let remaining = max(24, abs(swipePreview.offset))
                    CtrlxMotion.withMomentumAnimation(
                        gestureVelocity: -velocityX,
                        remainingDistance: remaining,
                        reduceMotion: reduceMotion
                    ) {
                        swipePreview = .idle
                    }
                }
                return
            }
            if let startBridge, activeRoomSwipeSession == nil || activeRoomSwipeSession?.direction != direction {
                activeRoomSwipeSession = startBridge.beginSession(direction: direction)
            }
            guard abs(translationX) > 6 else {
                if swipePreview != .idle {
                    let remaining = max(24, abs(swipePreview.offset))
                    CtrlxMotion.withMomentumAnimation(
                        gestureVelocity: -velocityX,
                        remainingDistance: remaining,
                        reduceMotion: reduceMotion
                    ) {
                        swipePreview = .idle
                    }
                }
                return
            }
            let step = direction == .next ? 1 : -1
            let hasTarget: Bool
            let targetTitle: String
            if let bridge = roomTabSwipe ?? startBridge {
                guard let session = activeRoomSwipeSession else {
                    if swipePreview != .idle {
                        swipePreview = .idle
                    }
                    return
                }
                switch bridge.resolveLive(session) {
                case let .switchTo(route):
                    hasTarget = true
                    targetTitle = route.title
                case .boundary:
                    hasTarget = false
                    targetTitle = step > 0 ? "Last Tab" : "First Tab"
                case .cancelled:
                    if swipePreview != .idle {
                        swipePreview = .idle
                    }
                    return
                case .fallbackToFolderResources:
                    let resolvedTarget = window.flatMap { adjacentTopLevelTarget(from: IOSTopLevelTabID(window: $0), direction: step) }
                    hasTarget = resolvedTarget != nil
                    targetTitle = resolvedTarget?.title ?? (step > 0 ? "Last Tab" : "First Tab")
                }
            } else {
                let resolvedTarget = window.flatMap { adjacentTopLevelTarget(from: IOSTopLevelTabID(window: $0), direction: step) }
                hasTarget = resolvedTarget != nil
                targetTitle = resolvedTarget?.title ?? (step > 0 ? "Last Tab" : "First Tab")
            }
            if !hasTarget, !swipePreview.isRubberBanding {
                edgeBounceFeedback &+= 1
            }
            let shifted = FluidPhysics.previewOffset(
                translation: translationX,
                hasTargetInDirection: hasTarget,
                dimension: 240,
                maxFreeShift: 48
            )
            swipePreview = FluidSwipePreview(
                offset: shifted,
                direction: step,
                targetTitle: targetTitle,
                isRubberBanding: !hasTarget,
                isReadyToCommit: hasTarget && abs(translationX) >= TerminalWindowSwipePolicy.commitDistance
            )
        }

        /// Inherit the pane the iPhone is actually controlling, which may not
        /// yet match the Host's active-pane flag during a state round trip.
        private var newWindowDirectory: String {
            let pane = window?.panes.first(where: { $0.paneId == activePaneId }) ?? window?.activePane
            return pane?.currentPath.flatMap { RoomDirectoryPath.isValid($0) ? $0 : nil } ?? relayClient.resourceRooms.first(where: { $0.name == sessionName })?.directory ?? "~/"
        }

        private func agentTabConfiguration() -> NewAgentTabConfiguration {
            let binding = relayClient.workspaceInputState.sessionBinding(name: sessionName)
            return NewAgentTabConfiguration(
                id: .init(hostID: hostId, sessionName: sessionName),
                initialDirectory: newWindowDirectory,
                agents: roomStore.launchAgents(for: hostId),
                directorySource: .remote(
                    hostID: hostId, connection: connectionManager.connection(for: hostId),
                    supportsBrowsing: roomStore.hostsSupportingDirectoryBrowsing.contains(hostId),
                    supportsCreation: roomStore.hostsSupportingDirectoryCreation.contains(hostId)
                ),
                unavailableReason: roomStore.agentWindowLaunchUnavailableReason(
                    hostID: hostId, isConnected: relayClient.isHostConnected
                ),
                start: { request in try await createWindow(request, binding: binding) }
            )
        }

        private func createTerminalWindow() {
            let request = CreateTmuxWindow(sessionName: sessionName, workingDirectory: newWindowDirectory)
            let binding = relayClient.workspaceInputState.sessionBinding(name: sessionName)
            Task {
                do {
                    try await createWindow(request, binding: binding)
                } catch {
                    commandError = error.localizedDescription
                }
            }
        }

        private func trustAgentHooks(_ pane: PaneState) {
            guard !isApprovingHooks, AgentHookTrustMenu.isReady(pane), let identity = pane.workspaceIdentity else { return }
            isApprovingHooks = true
            Task {
                defer { isApprovingHooks = false }
                do {
                    let response = try await relayClient.sendCommand(TrustAgentHooks(workspacePane: identity), paneId: pane.paneId, timeout: 60).get()
                    if response.success {
                        hookTrustMessage = "\(pane.sessionName) / \(pane.windowName) · \(pane.paneId)\n\n" + AgentHookTrustMenu.feedbackMessage(for: response.agentHookTrust, refreshed: response.agentHooksRefreshed == true)
                    } else {
                        commandError = response.error ?? "Hook approval failed. Check the terminal before trying again."
                    }
                } catch { commandError = error.localizedDescription }
            }
        }

        private func restartAgent(_ request: RestartAgentSession) {
            if request.logoutBeforeResume {
                logoutConfirmation = AgentLogoutConfirmation(request: request) {
                    performAgentRestart(request)
                }
            } else {
                performAgentRestart(request)
            }
        }

        private func performAgentRestart(_ request: RestartAgentSession) {
            let source = request.source
            guard restartingAgentPaneIDs.insert(source.paneID).inserted else { return }
            let binding = relayClient.workspaceInputState.binding(paneID: source.paneID)
            Task {
                defer { restartingAgentPaneIDs.remove(source.paneID) }
                do {
                    if let reason = roomStore.agentRestartUnavailableReason(hostID: hostId, isConnected: relayClient.isHostConnected, logoutBeforeResume: request.logoutBeforeResume) {
                        throw AgentRestartError(reason)
                    }
                    _ = try await connectionManager.sendCommand(request, paneId: "", hostId: hostId, timeout: 45, inputBinding: binding).get()
                    await connectionManager.requestSessionState(for: hostId)
                } catch { commandError = error.localizedDescription }
            }
        }

        private func agentForkUnavailableReason(
            requiresDirectory: Bool = false,
            requiresHandoff: Bool = false,
            requiresModelCustomization: Bool = false,
            pluginID: String? = nil
        ) -> String? {
            roomStore.agentForkUnavailableReason(
                hostID: hostId,
                isConnected: relayClient.isHostConnected,
                requiresDirectory: requiresDirectory,
                requiresHandoff: requiresHandoff,
                requiresModelCustomization: requiresModelCustomization,
                pluginID: pluginID
            )
        }

        private func forkConfiguration(window: TmuxWindow) -> AgentForkConfiguration {
            let supportsHandoff = roomStore.hostsSupportingAgentHandoff.contains(hostId)
            let inputState = relayClient.workspaceInputState
            let candidatePanes = scopedPaneID.map { id in
                window.panes.filter { $0.paneId == id }
            } ?? window.panes
            let directorySource: RoomDirectorySource? = roomStore.hostsSupportingAgentForkDirectory.contains(hostId) ? .remote(
                hostID: hostId, connection: connectionManager.connection(for: hostId),
                supportsBrowsing: roomStore.hostsSupportingDirectoryBrowsing.contains(hostId),
                supportsCreation: roomStore.hostsSupportingDirectoryCreation.contains(hostId)
            ) : nil
            return AgentForkConfiguration(
                sources: AgentForkConfiguration.orderedSources(
                    panes: candidatePanes,
                    focusedPaneID: scopedPaneID ?? activePaneId,
                    hostSupportsHandoff: supportsHandoff
                ),
                directorySource: directorySource,
                hostSupportsHandoff: supportsHandoff,
                hostSupportsSameAgentContextFork: roomStore.hostsSupportingSameAgentContextFork.contains(hostId),
                hostSupportsForkModelCustomization: roomStore.hostsSupportingAgentForkModelCustomization.contains(hostId),
                hostForkModelCustomizationPluginIDs: roomStore.forkModelCustomizationPluginIDs(for: hostId),
                prepare: { source in
                    if let reason = agentForkUnavailableReason() {
                        throw AgentForkError(reason)
                    }
                    let response = try await connectionManager.sendCommand(
                        PrepareAgentFork(source: source, includeHandoffPreview: !source.supportsFork, awaitModelCatalog: false),
                        paneId: "",
                        hostId: hostId,
                        timeout: PrepareAgentFork.commandTimeout,
                        inputBinding: inputState.binding(paneID: source.paneID)
                    ).get()
                    guard let preparation = response.forkPreparation else {
                        throw AgentForkError("Host returned no Fork preparation.")
                    }
                    return preparation
                },
                prepareHandoffPreview: { source in
                    if let reason = agentForkUnavailableReason() {
                        throw AgentForkError(reason)
                    }
                    let response = try await connectionManager.sendCommand(
                        PrepareAgentFork(source: source, includeHandoffPreview: true, awaitModelCatalog: false),
                        paneId: "",
                        hostId: hostId,
                        timeout: PrepareAgentFork.commandTimeout,
                        inputBinding: inputState.binding(paneID: source.paneID)
                    ).get()
                    guard let preparation = response.forkPreparation else {
                        throw AgentForkError("Host returned no Fork preparation.")
                    }
                    return preparation
                },
                prepareSourceModelCatalog: { source in
                    if let reason = agentForkUnavailableReason() {
                        throw AgentForkError(reason)
                    }
                    let response = try await connectionManager.sendCommand(
                        PrepareAgentFork(source: source, includeHandoffPreview: false, awaitModelCatalog: true),
                        paneId: "",
                        hostId: hostId,
                        timeout: PrepareAgentFork.commandTimeout,
                        inputBinding: inputState.binding(paneID: source.paneID)
                    ).get()
                    guard let preparation = response.forkPreparation else {
                        throw AgentForkError("Host returned no Fork preparation.")
                    }
                    return preparation
                },
                fork: { request in try await createAgentFork(request, inputState: inputState) }
            )
        }

        private func createAgentFork(_ request: ForkAgentSession, inputState: ViewerWorkspaceInputState) async throws {
            guard !isCreatingWindow else { throw AgentForkError("A window is already being created. Please wait.") }
            if
                let reason = agentForkUnavailableReason(
                    requiresDirectory: request.workingDirectory != nil,
                    requiresHandoff: request.isCrossAgentHandoff,
                    requiresModelCustomization: request.usesForkModelCustomization,
                    pluginID: request.source.pluginID
                ) {
                throw AgentForkError(reason)
            }
            guard request.source.sessionName == sessionName else { throw AgentForkError("Reopen Fork in the source room.") }
            initialPaneSelection.cancel()
            _ = PushNotificationService.shared.consumePendingDeepLink()
            isCreatingWindow = true
            automaticTabFit.cancel()
            initialSessionFit?.cancel(hostID: hostId, sessionName: sessionName)
            let sessionBinding = inputState.sessionBinding(name: sessionName)
            let revision = windowCreation.begin(hostID: hostId, automaticFit: request.returnToHandoffID == nil && settings.newSessionAutoFit, sessionBinding: sessionBinding)
            defer {
                if windowCreation.finishAttempt(revision: revision, isCreatingWindow: &isCreatingWindow) {
                    reconcileResourceOnlySelection()
                }
            }
            let response = try await connectionManager.sendCommand(request, paneId: "", hostId: hostId, timeout: ForkAgentSession.commandTimeout, inputBinding: inputState.binding(paneID: request.source.paneID)).get()
            let isReturningToExistingHandoff = request.returnToHandoffID != nil
            let actualSessionName = response.sessionName ?? request.source.sessionName
            let routedToDirectorySession = !isReturningToExistingHandoff
                && (actualSessionName != request.source.sessionName
                    || request.worktree != nil
                    || request.workingDirectory != nil)
            if !isReturningToExistingHandoff, !routedToDirectorySession {
                _ = try sessionBinding.expectedPane(current: relayClient.workspaceInputState.sessionBinding(name: sessionName))
            }
            guard let paneId = response.paneId else {
                throw AgentForkError("Host returned no target pane. Check its windows before retrying.")
            }
            if !isReturningToExistingHandoff, onAgentForked == nil, !routedToDirectorySession, windowCreation.receivePaneID(paneId, revision: revision) {
                fileWorkspace.selectedID = nil
                reconcileWindowSelection(candidates: windowSelectionCandidates)
            }
            await connectionManager.requestSessionState(for: hostId)
            if isReturningToExistingHandoff {
                // Continuing an existing Handoff conversation returns an already-running Agent;
                // never steal or reassign its Room membership via `onAgentForked` (#12b/#14a).
                let returnedAgentID: AgentID? = {
                    guard
                        let hostUUID = roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID,
                        let paneUUID = roomStore.panes(for: hostId)
                            .first(where: { $0.paneId == paneId })?.workspaceIdentity?.paneID else {
                        return nil
                    }
                    return AgentID(hostID: hostUUID, paneID: paneUUID)
                }()
                let effectiveRooms = (workspaceRoomStore?.allowsRemoteHost(pairID: hostId) != false)
                    ? (workspaceRoomStore?.rooms ?? [])
                    : []
                if
                    WorkspaceRoomHandoffReturnTarget.shouldStayInFallbackSession(
                        scopedPaneID: scopedPaneID,
                        currentSessionName: sessionName,
                        actualSessionName: actualSessionName,
                        targetAgentID: returnedAgentID,
                        rooms: effectiveRooms
                    ) {
                    if windowCreation.receivePaneID(paneId, revision: revision) {
                        fileWorkspace.selectedID = nil
                        reconcileWindowSelection(candidates: windowSelectionCandidates)
                    }
                } else if let onOpenRoom {
                    let ref = fileWorkspaces.catalogs[hostId]?.reference(sessionName: actualSessionName)
                    onOpenRoom(RoomNavigation(
                        sessionName: actualSessionName,
                        hostId: hostId,
                        reference: ref,
                        paneSelection: .init(paneID: paneId),
                        targetAgentID: returnedAgentID
                    ))
                }
            } else if let onAgentForked {
                onAgentForked(CreatedWorkspacePaneReceipt(
                    paneID: paneId,
                    sessionName: actualSessionName,
                    routedToDirectorySession: routedToDirectorySession,
                    createdPaneScope: response.createdPaneScope,
                    expectedSourceSession: routedToDirectorySession ? nil : request.source.workspaceIdentity,
                    excludedSourcePaneID: request.source.workspaceIdentity?.paneID
                ))
            } else if routedToDirectorySession, let onOpenRoom {
                let ref = fileWorkspaces.catalogs[hostId]?.reference(sessionName: actualSessionName)
                onOpenRoom(RoomNavigation(
                    sessionName: actualSessionName,
                    hostId: hostId,
                    reference: ref,
                    paneSelection: .init(paneID: paneId)
                ))
            }
        }

        private func createWindow(_ request: CreateTmuxWindow, binding: ViewerWorkspaceInputBinding) async throws {
            let resourceID = relayClient.resourceRooms.first { $0.name == request.sessionName }?.id
            let request = request.inResourceSession(resourceID)
            automaticTabFit.cancel()
            guard !isCreatingWindow else {
                throw NewAgentTabConfiguration.LaunchError("A window is already being created. Please wait.")
            }
            // Recheck on Start: the Host can disconnect/downgrade while the
            // sheet is open. The Host still validates the plugin and directory.
            if
                request.pluginID != nil,
                let reason = roomStore.agentWindowLaunchUnavailableReason(
                    hostID: hostId, isConnected: relayClient.isHostConnected
                ) {
                throw NewAgentTabConfiguration.LaunchError(reason)
            }
            initialPaneSelection.cancel()
            _ = PushNotificationService.shared.consumePendingDeepLink()
            isCreatingWindow = true
            initialSessionFit?.cancel(hostID: hostId, sessionName: sessionName)
            let revision = windowCreation.begin(hostID: hostId, automaticFit: settings.newSessionAutoFit, sessionBinding: resourceID == nil ? binding : nil)
            defer {
                if windowCreation.finishAttempt(revision: revision, isCreatingWindow: &isCreatingWindow) {
                    reconcileResourceOnlySelection()
                }
            }
            let response = try await relayClient.sendCommand(request, paneId: "", inputBinding: binding).get()
            let actualSessionName = response.sessionName ?? request.sessionName
            let routedToDirectorySession = actualSessionName != request.sessionName
            if resourceID == nil && !routedToDirectorySession {
                _ = try binding.expectedPane(current: relayClient.workspaceInputState.sessionBinding(name: sessionName))
            } else if resourceID != nil && !routedToDirectorySession && !relayClient.resourceRooms.contains(where: { $0.id == resourceID }) {
                throw CancellationError()
            }
            guard let paneId = response.paneId else {
                throw NewAgentTabConfiguration.LaunchError("Host returned no new pane. Check its windows before retrying.")
            }
            if onWindowCreated == nil, !routedToDirectorySession, windowCreation.receivePaneID(paneId, revision: revision) {
                // State may arrive before or after the command response.
                reconcileWindowSelection(candidates: windowSelectionCandidates)
            }
            await relayClient.requestSessionState()
            if let onWindowCreated {
                let expectedSourceSession: WorkspacePaneIdentity? = if !routedToDirectorySession, case let .session(_, _, identity) = binding {
                    identity
                } else {
                    nil
                }
                onWindowCreated(CreatedWorkspacePaneReceipt(
                    paneID: paneId,
                    sessionName: actualSessionName,
                    routedToDirectorySession: routedToDirectorySession,
                    createdPaneScope: response.createdPaneScope,
                    expectedSourceSession: expectedSourceSession,
                    excludedSourcePaneID: nil
                ))
            } else if routedToDirectorySession, let onOpenRoom {
                let ref = fileWorkspaces.catalogs[hostId]?.reference(sessionName: actualSessionName)
                onOpenRoom(RoomNavigation(
                    sessionName: actualSessionName,
                    hostId: hostId,
                    reference: ref,
                    paneSelection: .init(paneID: paneId)
                ))
            }
        }

        private func reconcileResourceOnlySelection() {
            let creatingTerminal = isCreatingWindow
                || creationSheetIsPresented
                || windowCreation.paneID != nil
                || fileWorkspace.hasPendingTerminalSelection
                || pendingArchivedLaunchTarget != nil
            guard
                windowSelectionCandidates.isEmpty,
                relayClient.isHostConnected,
                fileWorkspace.isResourceOnlyRoom,
                let next = linkedTabs.reconciledResourceOnlySelection(
                    current: selectedLinkedTab,
                    layout: sharedTabLayout,
                    topLevelOrder: fileWorkspace.topLevelTabOrder,
                    isCreatingTerminal: creatingTerminal
                ),
                next != selectedLinkedTab else { return }
            selectTopLevel(.resource(next))
        }

        private func reconcileWindowSelection(
            candidates: [WindowSelectionCandidate], previousCandidates: [WindowSelectionCandidate] = []
        ) {
            if !didPrepareEntrySelection {
                didPrepareEntrySelection = true
                fileWorkspaces.prepareForEntry(fileWorkspace, restoresSelection: restoresSelection)
            }
            if let target = pendingArchivedLaunchTarget {
                if !relayClient.isHostConnected || relayClient.hostConnectionEpoch != target.hostConnectionEpoch {
                    pendingArchivedLaunchTarget = nil
                } else if applyPendingArchivedLaunchFocus(target) {
                    return
                }
            }
            if initialPaneSelection.isPending {
                if case let .select(windowID, paneID) = initialPaneSelection.resolve(candidates: candidates) {
                    selectedWindowId = windowID
                    activePaneId = paneID
                    fileWorkspace.hasPendingTerminalSelection = false
                }
                return
            }
            if !windowCreation.validateSessionBinding(relayClient.workspaceInputState.sessionBinding(name: sessionName)) {
                initialSessionFit?.cancel(hostID: hostId, sessionName: sessionName)
            }
            reconcileResourceOnlySelection()
            guard !fileWorkspace.hasPendingTerminalSelection else { return }
            if
                scopedPaneID == nil,
                !restoresSelection,
                selectedWindowId == nil,
                windowCreation.paneID == nil,
                let preferred = IOSFolderEntrySelection.preferredTarget(
                    in: sessionWindows,
                    hostUUID: roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID,
                    restoredWindowID: fileWorkspace.restoredWindowID,
                    restoredPaneID: fileWorkspace.restoredPaneID,
                    localVisit: settings.lastVisitedAgent
                ) {
                selectedWindowId = preferred.windowId
                activePaneId = preferred.paneId
                return
            }
            if
                let restored = fileWorkspace.restoredWindowID,
                selectedWindowId == nil || (selectedWindowId == restored && activePaneId == nil),
                candidates.contains(where: { $0.windowId == restored }) {
                selectedWindowId = restored
                activePaneId = fileWorkspace.restoredPaneID
                return
            }
            let decision = WindowSelectionReconciliation.resolve(
                selectedWindowId: selectedWindowId,
                candidates: candidates,
                createdPaneId: windowCreation.paneID,
                selectedPaneId: activePaneId,
                previousCandidates: previousCandidates
            )

            switch decision {
            case .unchanged:
                return

            case let .select(windowId, paneId):
                selectedWindowId = windowId
                activePaneId = paneId
                if
                    let destination = windowCreation.takeWindowDestination(
                        selectedPaneID: paneId, paneStates: roomStore.paneStates,
                        isConnected: relayClient.isHostConnected
                    ) {
                    initialSessionFit = destination.initialFit
                    fitCreatedTerminalIfReady()
                }
            }
        }

        private var isShowingBlockingResponseForm: Bool {
            guard
                terminalIsVisible, !chatPaneIDs.contains(activePaneId ?? ""),
                let responseState = activeService?.responseState else { return false }
            return responseState.request.isBlocking
                && AgentInputPresentation.showsResponseForm(
                    for: responseState.request,
                    quickInputEnabled: settings.agentQuickInputEnabled,
                    keyboardActive: isKeyboardActive
                )
        }

        private func windowContent(_ window: TmuxWindow) -> some View {
            VStack(spacing: 0) {
                if let activePaneId {
                    IOSWorkspaceDraftView(
                        paneID: activePaneId,
                        hostID: hostId,
                        activeDraftID: activeService?.responseState?.recoveryDraftID
                    )
                }
                // Response view for active pane's Claude session (full width, above layout)
                if
                    terminalIsVisible, !chatPaneIDs.contains(activePaneId ?? ""),
                    let activeService,
                    let responseState = activeService.responseState,
                    AgentInputPresentation.showsResponseForm(
                        for: responseState.request,
                        quickInputEnabled: settings.agentQuickInputEnabled,
                        keyboardActive: isKeyboardActive
                    ) {
                    responseState.request.responseView(
                        isConnected: relayClient.isHostConnected,
                        submit: { response in
                            let succeeded = await activeService.submitResponse(
                                response,
                                pluginID: responseState.pluginID,
                                requestID: responseState.requestID
                            )
                            if !succeeded {
                                commandError = "Couldn't send the response. Check the current request and try again."
                            }
                            return succeeded
                        },
                        state: responseState
                    )
                    .padding()
                    .background(Color(.systemGroupedBackground))
                    // Preserve blocking forms for their request lifetime, but
                    // give each synthesized reply turn a fresh TextField.
                    .id(responseState.viewIdentity)

                    Divider()
                }

                if let layout = TmuxLayoutParser.parse(window.windowLayout) {
                    tiledLayout(window: window, layout: layout)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    statusBar(window)
                } else {
                    // Fallback: list panes vertically if layout parsing fails
                    VStack(spacing: 1) {
                        ForEach(window.panes) { pane in
                            paneTerminal(pane: pane, windowName: window.windowName, windowID: window.id)
                        }
                    }
                }
            }
        }

        // MARK: - Tiled Layout

        private func tiledLayout(window: TmuxWindow, layout: LayoutNode) -> some View {
            let totalWidth = CGFloat(layout.width)
            let totalHeight = CGFloat(layout.height)
            var positioned: [PositionedPaneState] = []
            flattenNode(
                layout, window: window, origin: .zero,
                totalWidth: totalWidth, totalHeight: totalHeight,
                into: &positioned
            )
            let isMultiPane = positioned.count > 1

            return ProportionalTileLayout(rects: positioned.map(\.rect)) {
                ForEach(positioned) { pane in
                    let isSelected = pane.id == activePaneId
                    paneTerminal(pane: pane.paneState, windowName: window.windowName, windowID: window.id)
                        .overlay {
                            if isMultiPane {
                                // Border: theme-aware subtle divider for inactive, accent for selected.
                                Rectangle()
                                    .strokeBorder(
                                        CtrlxColors.paneSplitBorder(
                                            terminalIsDark: settings.terminalTheme.isDarkCanvas,
                                            isActive: isSelected,
                                            highContrast: colorSchemeContrast == .increased
                                        ),
                                        lineWidth: isSelected ? 2 : 1
                                    )
                                    .allowsHitTesting(false)
                            }
                            // Transparent tap target for non-active panes.
                            // UIKit terminal views absorb touches, so this overlay
                            // intercepts taps to allow pane selection.
                            if !isSelected && isMultiPane {
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        initialPaneSelection.cancel()
                                        activePaneId = pane.id
                                    }
                            }
                        }
                }
            }
        }

        private func flattenNode(
            _ node: LayoutNode,
            window: TmuxWindow,
            origin: CGPoint,
            totalWidth: CGFloat,
            totalHeight: CGFloat,
            into result: inout [PositionedPaneState]
        ) {
            switch node {
            case let .pane(id, width, height):
                let paneIdString = "%\(id)"
                if let paneState = window.panes.first(where: { $0.paneId == paneIdString }) {
                    let rect = CGRect(
                        x: origin.x,
                        y: origin.y,
                        width: CGFloat(width) / totalWidth,
                        height: CGFloat(height) / totalHeight
                    )
                    result.append(PositionedPaneState(id: paneIdString, paneState: paneState, rect: rect))
                }

            case let .horizontal(children, _, _):
                var xOffset = origin.x
                for child in children {
                    flattenNode(
                        child, window: window,
                        origin: CGPoint(x: xOffset, y: origin.y),
                        totalWidth: totalWidth, totalHeight: totalHeight,
                        into: &result
                    )
                    xOffset += CGFloat(child.width) / totalWidth
                }

            case let .vertical(children, _, _):
                var yOffset = origin.y
                for child in children {
                    flattenNode(
                        child, window: window,
                        origin: CGPoint(x: origin.x, y: yOffset),
                        totalWidth: totalWidth, totalHeight: totalHeight,
                        into: &result
                    )
                    yOffset += CGFloat(child.height) / totalHeight
                }
            }
        }

        // MARK: - Pane Terminal

        private func paneTerminal(pane: PaneState, windowName: String, windowID: String) -> some View {
            let preparationID = annotationHandoff.request?.id
            let fitWindowID = window?.stableId
            let connection = connectionManager.connection(for: hostId)
            return AgentChatPane(endpoint: connection.flatMap { .remote(pane: pane, connection: $0) }, isActive: pane.paneId == activePaneId, showsHeader: (window?.panes.count ?? 1) > 1, onActivate: {
                let binding = relayClient.workspaceInputState.binding(paneID: pane.paneId)
                Task { _ = await relayClient.sendCommand(SelectTmuxPane(), paneId: pane.paneId, inputBinding: binding) }
            }, fileSource: { instance in
                guard let current = connectionManager.connection(for: hostId) else { throw AgentWorkflowError("The Host is offline.") }
                return .remote(hostID: hostId, paneID: instance.paneID, connection: current)
            }, onModeChange: { chat in
                if chat {
                    chatPaneIDs.insert(pane.paneId)
                    isKeyboardActive = false
                } else {
                    chatPaneIDs.remove(pane.paneId)
                }
            }) { terminalVisible in
                RemoteWorkspaceRecoveryView(pane: pane, client: relayClient) {
                    LiveTerminalView(
                        paneId: pane.paneId,
                        hostId: hostId,
                        voiceInputPaneMetadata: VoiceInputPaneMetadata(pane: pane),
                        scrollingPluginID: pane.agentSession?.pluginID,
                        codexQuestionID: pane.codexQuestionID,
                        responseState: .constant(nil),
                        terminalTitle: Binding(
                            get: { terminalTitles[pane.paneId] },
                            set: { terminalTitles[pane.paneId] = $0 }
                        ),
                        clipboardContent: Binding(
                            get: { clipboardContents[pane.paneId] },
                            set: { clipboardContents[pane.paneId] = $0 }
                        ),
                        isConnected: relayClient.isHostConnected,
                        hideNavigationBar: false,
                        showsInputControls: false,
                        showCopyButton: false,
                        isActive: terminalVisible && terminalIsVisible && pane.paneId == activePaneId,
                        isInputSuspended: terminalInputSuspension.external,
                        isQuickActionInputSuspended: terminalInputSuspension.quickActionEditor,
                        isViewportMeasurementSuspended: !terminalVisible || terminalHeightWhileShowingTabPanel != nil,
                        parentKeyboardRequested: terminalVisible && isKeyboardActive,
                        mouseReportingEnabled: mouseReportingPaneIDs.contains(pane.paneId),
                        onKeyboardRequest: { requested in
                            guard terminalVisible else { return }
                            if requested {
                                automaticTabFit.cancelKeyboardDismissal()
                            }
                            isKeyboardActive = requested
                        },
                        settings: settings,
                        telemetry: pane.telemetry,
                        // Tiled panes pass `responseState: .constant(nil)`, so no response
                        // form is shown here and the submit closure is never invoked.
                        submitResponse: { _ in false },
                        onTerminalInputQueued: { terminalInputRevision &+= 1 },
                        onCancelVoiceInput: {
                            guard terminalIsVisible, pane.paneId == activePaneId else { return false }
                            return voiceSession.cancelIfPresented()
                        },
                        onPasteImage: { image in
                            guard terminalIsVisible, activePaneId == pane.paneId else { return }
                            clipboardImagePaste = TerminalImagePasteRequest(paneId: pane.paneId, image: image)
                        },
                        onVoiceInputContextProviderChange: { provider in
                            if let provider {
                                voiceInputContextProviders[pane.paneId] = provider
                            } else {
                                voiceInputContextProviders.removeValue(forKey: pane.paneId)
                            }
                        },
                        onCursorNavigationCancellationChange: { cancellation in
                            cursorNavigationCancellations[pane.paneId] = cancellation
                        },
                        onExternalInputSenderChange: { sender in
                            externalInputSenders[pane.paneId] = sender
                        },
                        onToolbarKeySenderChange: { sender in
                            toolbarKeySenders[pane.paneId] = sender
                        },
                        onToolbarInputTokenChange: { tokenProvider in
                            toolbarInputTokens[pane.paneId] = tokenProvider
                        },
                        onTerminalInputReadinessChange: { readiness in
                            terminalInputReadiness[pane.paneId] = readiness
                        },
                        onInputPresentationChange: { input in
                            keyboardDismissalInputs.update(
                                input, paneID: pane.paneId, activePaneID: activePaneId,
                                fit: &automaticTabFit
                            )
                        },
                        onCopyActionChange: { action in
                            terminalCopyActions[pane.paneId] = action
                        },
                        onCopyPresentationChange: { presented in
                            if presented {
                                copySnapshotPaneID = pane.paneId
                            } else if copySnapshotPaneID == pane.paneId {
                                copySnapshotPaneID = nil
                            }
                        },
                        onLinkOrAlertPresentationChange: { presented in
                            if presented {
                                terminalLinkOrAlertPaneIDs.insert(pane.paneId)
                            } else {
                                terminalLinkOrAlertPaneIDs.remove(pane.paneId)
                            }
                        },
                        onViewportGridChange: { grid in
                            if viewportGrids[pane.paneId] != grid {
                                viewportGrids[pane.paneId] = grid
                            }
                        },
                        onKeyboardDismissed: {
                            guard
                                canFitAfterKeyboardDismissal,
                                activePaneId == pane.paneId, let fitWindowID,
                                window?.stableId == fitWindowID else { return }
                            requestAutomaticTabFit(windowID: fitWindowID, requiresHiddenKeyboard: true)
                        },
                        onSwitchWindow: { [frozenRoomTabSwipe = roomTabSwipe] in
                            selectAdjacentWindow(from: windowID, direction: $0, startBridge: frozenRoomTabSwipe)
                        },
                        onWindowSwipeProgress: { [frozenRoomTabSwipe = roomTabSwipe] in
                            updateWindowSwipePreview(translationX: $0, direction: $1, velocityX: $2, startBridge: frozenRoomTabSwipe)
                        },
                        preparationID: preparationID,
                        onPresentationChange: { status in
                            if let preparationID {
                                annotationHandoff.update(status, paneID: pane.paneId, requestID: preparationID)
                            }
                        }
                    )
                    .environment(relayClient)
                }
                .overlay(alignment: .top) {
                    if
                        let status = pane.workflow,
                        AgentInputPresentation.showsWorkflowBanner(
                            for: status,
                            showingBlockingResponseForm: isShowingBlockingResponseForm && pane.paneId == activePaneId
                        ),
                        let host = settings.pairedHosts.first(where: { $0.id == hostId }) {
                        AgentWorkflowContinuationBanner(
                            status: status,
                            endpoint: .remote(host, manager: connectionManager),
                            paneID: pane.workspaceIdentity?.paneID
                        )
                    }
                }
            }
            .gesture(AgentChatWindowSwipe(
                isEnabled: chatPaneIDs.contains(pane.paneId) && pane.paneId == activePaneId && !terminalInputSuspension.suspendsInput && !isChatResourceExpanded,
                onProgress: { [frozenRoomTabSwipe = roomTabSwipe] in
                    updateWindowSwipePreview(translationX: $0, direction: $1, velocityX: $2, startBridge: frozenRoomTabSwipe)
                },
                onSwitch: { [frozenRoomTabSwipe = roomTabSwipe] in
                    selectAdjacentWindow(from: windowID, direction: $0, startBridge: frozenRoomTabSwipe)
                }
            ))
        }

        // MARK: - Status Bar

        private func statusBar(_ window: TmuxWindow) -> some View {
            VStack(spacing: 4) {
                Capsule()
                    .fill(.secondary.opacity(colorSchemeContrast == .increased ? 0.78 : 0.5))
                    .frame(width: 36, height: 5)
                    .offset(y: reduceMotion ? 0 : barSwipeOffset)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)

                HStack {
                    Text("\(window.sessionName):\(window.windowIndex)")
                        .font(.system(.caption, design: .monospaced))

                    if window.panes.count > 1 {
                        Divider()
                            .frame(height: 12)

                        Text("\(window.panes.count) panes")
                    }

                    Spacer()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .ctrlxSurface(.chromeBar)
            .contentShape(.rect)
            .gesture(terminalBarSwipe)
        }

        // MARK: - Tmux Controls

        private var resizeToFitRequest: ResizeTmuxPane? {
            guard
                terminalHeightWhileShowingTabPanel == nil,
                relayClient.hostSupportsTerminalFit,
                let window, let layout = TmuxLayoutParser.parse(window.windowLayout),
                relayClient.workspaceInputState.windowBinding(target: window.stableId) != .unavailable else { return nil }
            return TerminalViewportSizing.request(layout: layout, paneGrids: viewportGrids)
        }

        private func resizeWindowToFit() {
            automaticTabFit.cancel()
            cancelCreationFollowUp()
            guard
                relayClient.isHostConnected, !isResizing,
                let windowID = window?.stableId, let request = resizeToFitRequest else { return }
            resizeWindow(request, windowID: windowID)
        }

        private func cancelCreationFollowUp() {
            windowCreation.cancel()
            pendingArchivedLaunchTarget = nil
            initialSessionFit?.cancel(hostID: hostId, sessionName: sessionName)
        }

        private func creationSheetDidDismiss() {
            creationSheetIsPresented = false
            reconcileResourceOnlySelection()
            fitTerminalIfReady()
        }

        private func requestAutomaticTabFit(windowID: String? = nil, requiresHiddenKeyboard: Bool = false) {
            automaticTabFit.request(
                .init(hostID: hostId, sessionName: sessionName, windowID: windowID),
                requiresHiddenKeyboard: requiresHiddenKeyboard
            )
        }

        private func fitTerminalIfReady() {
            // A delayed Host reply may have just released the resize guard.
            if !canFitAfterKeyboardDismissal {
                automaticTabFit.cancelKeyboardDismissal()
            }
            guard artifactPreview == nil else { return }
            fitCreatedTerminalIfReady()
            guard terminalIsVisible, !isResizing else { return }
            let request = automaticTabFit.takeRequest(
                for: .init(hostID: hostId, sessionName: sessionName, windowID: window?.stableId),
                isAvailable: relayClient.isHostConnected && relayClient.hostSupportsTerminalFit,
                isPresentationReady: !creationSheetIsPresented && !showsTabPanel && scenePhase == .active,
                measuredRequest: resizeToFitRequest
            )
            guard let request, let windowID = window?.stableId else { return }
            resizeWindow(request, windowID: windowID)
        }

        private func fitCreatedTerminalIfReady() {
            guard
                terminalIsVisible, !isResizing, var fit = initialSessionFit,
                fit.matches(hostID: hostId, sessionName: sessionName) else { return }
            let request = fit.takeRequest(
                isAvailable: relayClient.isHostConnected && relayClient.hostSupportsTerminalFit,
                paneIDs: window?.panes.map(\.paneId),
                measuredRequest: resizeToFitRequest,
                isPresentationReady: !creationSheetIsPresented && !showsTabPanel,
                currentSessionBinding: relayClient.workspaceInputState.sessionBinding(name: sessionName)
            )
            // Consume before dispatch, including failures; never retry on later
            // keyboard, rotation, reconnect or geometry changes.
            if fit != initialSessionFit {
                initialSessionFit = fit
            }
            guard let request, let windowID = window?.stableId else { return }
            automaticTabFit.cancel()
            resizeWindow(request, windowID: windowID)
        }

        private func resizeWindow(_ request: ResizeTmuxPane, windowID: String) {
            isResizing = true
            let binding = relayClient.workspaceInputState.windowBinding(target: windowID)
            Task {
                defer { isResizing = false }
                let result = await relayClient.sendCommand(request, paneId: windowID, inputBinding: binding)
                do { _ = try binding.expectedPane(current: relayClient.workspaceInputState.windowBinding(target: windowID)) }
                catch { return }
                if case let .failure(error) = result {
                    commandError = "Failed to resize: \(error.localizedDescription)"
                }
            }
        }

        // MARK: - Active Pane Service

        private var activeRoomHasBlockingForm: Bool {
            activeService?.session?.state.openForm.map {
                AgentInputPresentation.supportsTerminalResponseForm($0.request) && $0.request.isBlocking
            } == true
        }

        private func markVisibleTerminalHandled() {
            guard canAcknowledgeCompletion, !chatPaneIDs.contains(activePaneId ?? ""), let activeService, activeService.paneId == activePaneId else { return }
            activeService.markHandledIfNeeded()
        }

        /// Creates or clears the SessionDetailService when the active pane changes
        private func updateActiveService() {
            guard let activePaneId else {
                activeService = nil
                return
            }
            // Only recreate if the pane changed
            if activeService?.paneId != activePaneId {
                let reference = fileWorkspaces.catalogs[hostId]?.reference(paneID: activePaneId)
                activeService = SessionDetailService(
                    paneId: activePaneId,
                    hostId: hostId,
                    roomStore: roomStore,
                    relayClient: relayClient,
                    onDraftChange: { [fileWorkspaces] id, text in
                        if let reference {
                            fileWorkspaces.recordDraft(id: id, pane: reference, text: text)
                        }
                    },
                    onDraftSubmitted: { [fileWorkspaces] id, text in fileWorkspaces.discardDraft(id, submittedText: text) }
                )
            }
        }

        private func roomInfoPopover(_ service: SessionDetailService) -> some View {
            NavigationStack {
                SessionInfoView(
                    session: service.session,
                    paneId: service.paneId,
                    isPaneActive: service.isPaneActive,
                    telemetry: service.telemetry,
                    permissionMode: service.permissionMode,
                    permissionModeTrigger: service.permissionModeTrigger,
                    recap: service.recap
                )
                .navigationTitle("Agent Info")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            roomInfoSource = nil
                        }
                    }
                }
            }
        }

        // MARK: - Window Tab Label

        private func windowTabLabel(for win: TmuxWindow) -> String {
            if !win.windowName.isEmpty {
                return win.windowName
            }
            return "Window \(win.windowIndex)"
        }

        // MARK: - Command Sending

        private var activePhraseContext: TerminalPhraseContext {
            let pane = window?.panes.first { $0.paneId == activePaneId }
            return TerminalPhraseContext(
                hostID: hostId,
                paneID: pane?.paneId,
                inputRevision: terminalInputRevision,
                isConnected: relayClient.isHostConnected,
                isInputAvailable: scenePhase == .active && !chatPaneIDs.contains(activePaneId ?? "")
                    && pane.map { terminalInputReadiness[$0.paneId]?() == true } == true,
                hasExternalEditor: pane?.editorSession != nil,
                hasBlockingForm: pane?.agentSession?.state.openForm?.request.isBlocking == true
            )
        }

        private func sendPhrase(_ request: TerminalPhraseRequest) -> Bool {
            guard
                request.isValid(in: activePhraseContext, savedPhrases: settings.quickPhrases.phrases),
                let paneId = request.context.target.paneID
            else { return false }
            return enqueueToolbarKeys(request.phrase.keys, paneId: paneId, immediately: true)
        }

        private func sendCustomButton(_ request: TerminalCustomButtonRequest) -> Bool {
            guard
                !quickActionPresentation.suspendsTerminalInput,
                request.isValid(in: activePhraseContext, savedButtons: settings.customButtons.currentButtons()),
                let paneId = request.context.target.paneID else { return false }
            let keys = request.button.action.keys
            return enqueueToolbarKeys(keys, paneId: paneId, immediately: true)
        }

        private var activeAgentCommandContext: AgentCommandContext? {
            let pane = window?.panes.first { $0.paneId == activePaneId }
            return AgentCommandContext(
                hostID: hostId,
                paneID: activePaneId,
                session: pane?.agentSession,
                isConnected: relayClient.isHostConnected,
                isInputAvailable: scenePhase == .active && !chatPaneIDs.contains(activePaneId ?? "")
                    && pane.map { terminalInputReadiness[$0.paneId]?() == true } == true,
                hasExternalEditor: pane?.editorSession != nil,
                inputRevision: terminalInputRevision
            )
        }

        private var activePane: PaneState? {
            window?.panes.first { $0.paneId == activePaneId }
        }

        private var activeModelPane: WorkspacePaneIdentity? {
            activePane?.workspaceIdentity
        }

        private var activeAgentPluginID: String? {
            window?.panes.first { $0.paneId == activePaneId }?.agentSession?.pluginID
        }

        private var modelUnavailableReason: String? {
            if !relayClient.isHostConnected {
                return "Reconnect to the Host to use model shortcuts."
            }
            if !relayClient.hostSupportsAgentModelControls {
                return "Update the Host Mac to use model shortcuts."
            }
            return nil
        }

        private func retryRenameSync(_ notice: AgentSessionRenameNotice) {
            guard !retryingRenameSync, let request = notice.retryRequest else { return }
            retryingRenameSync = true
            Task {
                defer { retryingRenameSync = false }
                let result = await relayClient.sendCommand(
                    request,
                    paneId: "",
                    timeout: SyncAgentSessionTitle.commandTimeout,
                    inputBinding: notice.windowBinding
                )
                switch result {
                case let .failure(error):
                    renameSyncNotice = AgentSessionRenameNotice(message: error.localizedDescription, outcome: .notSent)
                case let .success(response):
                    if !response.success {
                        renameSyncNotice = AgentSessionRenameNotice(message: response.error ?? "Could not sync Agent session title.", outcome: .notSent)
                    } else {
                        renameSyncNotice = AgentSessionRenameNotice.make(
                            feedback: response.agentSessionRenameFeedback,
                            legacyWarning: response.agentSessionRenameWarning,
                            windowID: request.windowId,
                            expectedTitle: request.expectedTitle,
                            target: request.target,
                            hostID: hostId,
                            windowBinding: notice.windowBinding
                        )
                    }
                }
            }
        }

        private func requestAgentModels(_ captured: TerminalAgentModelPresentation, _ spec: AgentModelControls) async throws -> AgentModelSnapshot {
            guard
                terminalIsVisible, quickActionPresentation.panel == .models(captured),
                captured.matches(context: activePhraseContext, pane: activeModelPane, pluginID: activeAgentPluginID),
                spec.workspacePane == captured.pane,
                let paneID = captured.context.target.paneID else { throw CancellationError() }
            if let modelUnavailableReason {
                throw ViewerRelayClientError.commandFailed(modelUnavailableReason)
            }
            let result = await relayClient.sendCommand(spec, paneId: paneID, timeout: AgentModelControls.commandTimeout)
            try Task.checkCancellation()
            guard
                terminalIsVisible, quickActionPresentation.panel == .models(captured),
                captured.matches(context: activePhraseContext, pane: activeModelPane, pluginID: activeAgentPluginID) else { throw CancellationError() }
            let response = try result.get()
            guard response.success, let snapshot = response.agentModels else {
                throw ViewerRelayClientError.commandFailed(response.error ?? "Model controls are unavailable on this Host.")
            }
            return snapshot
        }

        private func sendAgentCommand(_ request: AgentCommandRequest) -> Bool {
            guard request.isValid(in: activeAgentCommandContext) else { return false }

            return enqueueToolbarKeys(request.keys, paneId: request.context.target.paneID, immediately: true)
        }

        private func sendCommand(_ command: CommandType, paneId: String, inputBinding: ViewerWorkspaceInputBinding? = nil) async {
            cursorNavigationCancellations[paneId]?()
            await relayClient.send(command, paneId: paneId, inputBinding: inputBinding)
        }

        private var activeToolbarInputToken: UUID? {
            activePaneId.flatMap { toolbarInputTokens[$0]?() }
        }

        @discardableResult
        private func sendExplicitToolbarKey(
            _ key: TmuxKey,
            expectedTarget: TerminalToolbarKeyTarget? = nil
        ) -> TerminalToolbarKeySendResult {
            let currentToken = activeToolbarInputToken
            let liveTarget = TerminalToolbarKeyTarget(
                hostID: hostId,
                paneID: activePaneId,
                inputBinding: activePaneId.map { relayClient.workspaceInputState.binding(paneID: $0) },
                streamToken: currentToken
            )
            return TerminalToolbarKeyDispatch.send(
                key,
                expectedTarget: expectedTarget,
                isHostConnected: relayClient.isHostConnected,
                liveTarget: liveTarget,
                cancelVoiceIfEscape: { voiceSession.cancelIfPresented() },
                deliver: { key, expectedStreamToken in
                    guard let activePaneId else { return nil }
                    return toolbarKeySenders[activePaneId]?(key, expectedStreamToken)
                },
                onSentKeys: { terminalInputRevision &+= 1 }
            )
        }

        private func insertVoiceTranscript(_ text: String) -> Bool {
            guard
                terminalIsVisible, !quickActionPresentation.isPresented,
                activePhraseContext.canSend, let activePaneId else { return false }
            let keys: [TmuxKey] = [.text(text)]
            return enqueueToolbarKeys(keys, paneId: activePaneId, immediately: true)
        }

        @discardableResult
        private func enqueueToolbarKeys(
            _ keys: [TmuxKey], paneId: String, immediately: Bool = false
        ) -> Bool {
            guard externalInputSenders[paneId]?(keys, immediately) == true else { return false }
            terminalInputRevision &+= 1
            return true
        }

        private func activeVoiceInputContext() -> VoiceInputContextSnapshot? {
            guard let activePaneId else { return nil }

            let metadata = window?.panes.first { $0.paneId == activePaneId }
                .map(VoiceInputPaneMetadata.init(pane:))
                ?? VoiceInputPaneMetadata(sessionName: sessionName, windowName: window?.windowName)
            return VoiceInputContext.terminalSnapshot(
                pane: metadata,
                terminalText: voiceInputContextProviders[activePaneId]?()?.terminalText
            )
        }

        // MARK: - Close Window

        private func requestCloseWindow(
            _ window: TmuxWindow,
            requiresConfirmation: Bool = false,
            skipArchive: Bool = false,
            archiveNote: String? = nil,
            expectedSourceToken: WorkspaceRoomSourceToken? = nil
        ) {
            let liveSourceToken = workspaceRoomStore?.captureSourceToken()
            if
                let sourceError = WorkspaceRoomCloseGuard.validateSourceToken(
                    expected: expectedSourceToken,
                    current: liveSourceToken
                ) {
                commandError = sourceError
                return
            }
            let sourceToken = expectedSourceToken ?? liveSourceToken
            let confirmedPaneIDs = Set(window.panes.map(\.paneId))
            let frozenRoomID = scopedWorkspaceRoomID
            let frozenAgentID: AgentID? = scopedAgentID ?? {
                guard
                    frozenRoomID != nil,
                    window.panes.count == 1,
                    let hostUUID = roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID,
                    let paneUUID = window.panes.first?.workspaceIdentity?.paneID else {
                    return nil
                }
                return AgentID(hostID: hostUUID, paneID: paneUUID)
            }()
            let binding = relayClient.workspaceInputState.windowBinding(target: window.stableId)
            Task {
                guard validateCloseTarget(window) else { return }
                if
                    let ownershipError = WorkspaceRoomCloseGuard.validateWindowCloseOwnership(
                        windowPanes: window.panes,
                        hostUUID: roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID,
                        expectedRoomID: frozenRoomID,
                        expectedAgentID: frozenAgentID,
                        rooms: workspaceRoomStore?.rooms ?? [],
                        claimedAgentIDs: workspaceRoomStore?.claimedAgentIDs ?? []
                    ) {
                    commandError = ownershipError
                    return
                }
                let spec = CheckRunningProcesses(target: .window(window.stableId))
                let result = await relayClient.sendCommand(spec, paneId: "", inputBinding: binding)
                if let sourceToken, workspaceRoomStore?.captureSourceToken() != sourceToken {
                    commandError = "Active Room storage changed while closing. Verify Room membership and try again."
                    return
                }
                if case let .success(response) = result {
                    guard
                        let currentWindow = sessionWindows.first(where: { $0.matchesActionSource(window) }),
                        Set(currentWindow.panes.map(\.paneId)) == confirmedPaneIDs else {
                        commandError = "The terminal changed. Reopen the tab menu and try again."
                        return
                    }
                    if
                        let ownershipError = WorkspaceRoomCloseGuard.validateWindowCloseOwnership(
                            windowPanes: currentWindow.panes,
                            hostUUID: roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID,
                            expectedRoomID: frozenRoomID,
                            expectedAgentID: frozenAgentID,
                            rooms: workspaceRoomStore?.rooms ?? [],
                            claimedAgentIDs: workspaceRoomStore?.claimedAgentIDs ?? []
                        ) {
                        commandError = ownershipError
                        return
                    }
                    let physicalWindow = unfilteredSessionWindows.first(where: { $0.matchesActionSource(window) })
                    let isSharedPaneClose = frozenRoomID != nil
                        || (physicalWindow?.panes.count ?? currentWindow.panes.count) > currentWindow.panes.count
                    let processes: [RunningProcessInfo] = if isSharedPaneClose, currentWindow.panes.count == 1, let onlyPane = currentWindow.panes.first {
                        (response.runningProcesses ?? []).filter { $0.paneIndex == onlyPane.paneIndex }
                    } else {
                        response.runningProcesses ?? []
                    }
                    let closesSession = !isSharedPaneClose && closesEntireRoom(currentWindow)
                    if processes.isEmpty, !closesSession, !requiresConfirmation {
                        performCloseWindow(
                            currentWindow,
                            inputBinding: binding,
                            skipArchive: skipArchive,
                            archiveNote: archiveNote,
                            confirmedPaneIDs: confirmedPaneIDs,
                            expectedSharedPaneClose: isSharedPaneClose,
                            expectedWorkspaceRoomID: frozenRoomID,
                            expectedAgentID: frozenAgentID,
                            expectedSourceToken: sourceToken
                        )
                    } else {
                        closeConfirmation = TerminalCloseConfirmation(
                            target: currentWindow,
                            runningProcesses: processes,
                            inputBinding: binding,
                            closesSession: closesSession,
                            skipArchive: skipArchive,
                            archiveNote: archiveNote,
                            confirmedPaneIDs: confirmedPaneIDs,
                            expectedSharedPaneClose: isSharedPaneClose,
                            scopedWorkspaceRoomID: frozenRoomID,
                            expectedAgentID: frozenAgentID,
                            sourceToken: sourceToken
                        )
                    }
                } else if case let .failure(error) = result {
                    commandError = error.localizedDescription
                }
            }
        }

        private func performCloseWindow(
            _ window: TmuxWindow,
            inputBinding: ViewerWorkspaceInputBinding,
            closesSession: Bool = false,
            skipArchive: Bool = false,
            archiveNote: String? = nil,
            confirmedPaneIDs: Set<String>? = nil,
            expectedSharedPaneClose: Bool? = nil,
            expectedWorkspaceRoomID: UUID? = nil,
            expectedAgentID: AgentID? = nil,
            expectedSourceToken: WorkspaceRoomSourceToken? = nil
        ) {
            let expectedPaneIDs = confirmedPaneIDs ?? Set(window.panes.map(\.paneId))
            let frozenRoomID = expectedWorkspaceRoomID ?? scopedWorkspaceRoomID
            let frozenAgentID = expectedAgentID ?? scopedAgentID
            let frozenSourceToken = expectedSourceToken ?? workspaceRoomStore?.captureSourceToken()
            let previousCandidates = windowSelectionCandidates
            Task {
                if let expectedSourceToken, workspaceRoomStore?.captureSourceToken() != expectedSourceToken {
                    commandError = "Active Room storage changed while closing. Verify Room membership and try again."
                    return
                }
                guard validateCloseTarget(window) else { return }
                guard let physicalWindow = unfilteredSessionWindows.first(where: { $0.matchesActionSource(window) }) else {
                    commandError = "The terminal changed. Reopen the tab menu and try again."
                    return
                }
                guard
                    let currentWindow = sessionWindows.first(where: { $0.matchesActionSource(window) }),
                    !currentWindow.panes.isEmpty else {
                    commandError = "This Agent now belongs to a Room and cannot be closed from this folder."
                    return
                }
                let livePaneIDs = Set(currentWindow.panes.map(\.paneId))
                guard livePaneIDs == expectedPaneIDs else {
                    // Membership changed while the confirmation was open (e.g. a sibling pane
                    // returned from another Room). Never widen a single-pane close into a whole-window close.
                    requestCloseWindow(
                        currentWindow,
                        requiresConfirmation: true,
                        skipArchive: skipArchive,
                        archiveNote: archiveNote,
                        expectedSourceToken: frozenSourceToken
                    )
                    return
                }
                if
                    let ownershipError = WorkspaceRoomCloseGuard.validateWindowCloseOwnership(
                        windowPanes: currentWindow.panes,
                        hostUUID: roomStore.workspaceCatalogsByHost[hostId]?.scope.hostID,
                        expectedRoomID: frozenRoomID,
                        expectedAgentID: frozenAgentID,
                        rooms: workspaceRoomStore?.rooms ?? [],
                        claimedAgentIDs: workspaceRoomStore?.claimedAgentIDs ?? []
                    ) {
                    commandError = ownershipError
                    return
                }
                let sharedWithOtherPanes = physicalWindow.panes.count > currentWindow.panes.count
                let closesAsSinglePane = frozenRoomID != nil
                    || sharedWithOtherPanes
                    || (expectedSharedPaneClose == true && expectedPaneIDs.count == 1)
                if closesAsSinglePane {
                    guard !closesSession else {
                        requestCloseWindow(
                            currentWindow,
                            requiresConfirmation: true,
                            skipArchive: skipArchive,
                            archiveNote: archiveNote,
                            expectedSourceToken: frozenSourceToken
                        )
                        return
                    }
                    guard
                        currentWindow.panes.count == 1,
                        let targetPane = currentWindow.panes.first,
                        relayClient.hostSupportsWorkspaceRooms else {
                        commandError = "Cannot safely close only this Agent because its window is shared with another pane."
                        return
                    }
                    let paneBinding = relayClient.workspaceInputState.binding(paneID: targetPane.paneId)
                    guard case .pane = paneBinding else {
                        commandError = "Cannot verify this Agent's pane identity yet. Refresh and try again."
                        return
                    }
                    let supportsArchive = relayClient.hostSupportsArchivedAgents
                    let spec = CloseTerminalTab(
                        sessionName: window.sessionName,
                        windowID: window.stableId,
                        scope: .pane,
                        paneID: targetPane.paneId,
                        expectedWorkspaceRoomID: frozenRoomID,
                        requireUnclaimedMembership: frozenRoomID == nil ? true : nil,
                        workspaceSourceKey: frozenSourceToken?.sourceKey ?? workspaceRoomStore?.notesReconcileSourceKey,
                        skipArchive: (supportsArchive && skipArchive) ? true : nil,
                        archiveNote: supportsArchive ? archiveNote : nil
                    )
                    let result = await relayClient.sendCommand(spec, paneId: targetPane.paneId, inputBinding: paneBinding)
                    if case let .failure(error) = result {
                        let message = error.localizedDescription
                        if !skipArchive, ArchivedAgentsWire.isSkippableArchiveCloseError(message: message) {
                            pendingArchiveCloseRecovery = PendingArchiveCloseRecovery(
                                message: message,
                                window: currentWindow,
                                inputBinding: paneBinding,
                                closesSession: false,
                                confirmedPaneIDs: expectedPaneIDs,
                                expectedSharedPaneClose: true,
                                scopedWorkspaceRoomID: frozenRoomID,
                                expectedAgentID: frozenAgentID,
                                sourceToken: frozenSourceToken
                            )
                        } else {
                            commandError = message
                        }
                        return
                    }
                    reconcileWindowSelection(
                        candidates: windowSelectionCandidates.filter { $0.stableWindowId != window.stableId },
                        previousCandidates: previousCandidates
                    )
                    return
                }
                guard closesSession == closesEntireRoom(currentWindow) else {
                    requestCloseWindow(
                        currentWindow,
                        requiresConfirmation: true,
                        skipArchive: skipArchive,
                        archiveNote: archiveNote,
                        expectedSourceToken: frozenSourceToken
                    )
                    return
                }
                let supportsArchive = relayClient.hostSupportsArchivedAgents
                let spec = CloseTerminalTab(
                    sessionName: window.sessionName,
                    windowID: window.stableId,
                    scope: closesSession ? .session : .window,
                    requireSinglePane: (scopedPaneID != nil || expectedPaneIDs.count == 1) ? true : nil,
                    expectedPaneIDs: Array(expectedPaneIDs).sorted(),
                    requireUnclaimedMembership: true,
                    workspaceSourceKey: frozenSourceToken?.sourceKey ?? workspaceRoomStore?.notesReconcileSourceKey,
                    skipArchive: (supportsArchive && skipArchive) ? true : nil,
                    archiveNote: supportsArchive ? archiveNote : nil
                )
                let result = await relayClient.sendCommand(spec, paneId: "", inputBinding: inputBinding)
                if case let .failure(error) = result {
                    let message = error.localizedDescription
                    if !skipArchive, ArchivedAgentsWire.isSkippableArchiveCloseError(message: message) {
                        pendingArchiveCloseRecovery = PendingArchiveCloseRecovery(
                            message: message,
                            window: currentWindow,
                            inputBinding: inputBinding,
                            closesSession: closesSession,
                            confirmedPaneIDs: expectedPaneIDs,
                            expectedSharedPaneClose: false,
                            scopedWorkspaceRoomID: frozenRoomID,
                            expectedAgentID: frozenAgentID,
                            sourceToken: frozenSourceToken
                        )
                    } else if visibleTerminalWindow?.matchesActionSource(window) == true, closesSession != closesEntireRoom(currentWindow) {
                        requestCloseWindow(
                            window,
                            requiresConfirmation: true,
                            skipArchive: skipArchive,
                            archiveNote: archiveNote
                        )
                    } else {
                        commandError = message
                    }
                    return
                }
                if closesSession {
                    // Identity-aware destinations leave when the Host removes
                    // the session from its catalog, including external closes.
                    if fileWorkspace.recoveryReference == nil {
                        dismiss()
                    }
                } else {
                    // The push may precede the reply and reuse the closed index.
                    // Reconcile by the pre-command identities, preserving a new manual selection.
                    reconcileWindowSelection(
                        candidates: windowSelectionCandidates.filter { $0.stableWindowId != window.stableId },
                        previousCandidates: previousCandidates
                    )
                }
            }
        }

        private func closesEntireRoom(_ window: TmuxWindow) -> Bool {
            guard
                let physicalWindow = unfilteredSessionWindows.first(where: { $0.matchesActionSource(window) }),
                physicalWindow.panes.count == window.panes.count else {
                return false
            }
            if let scopedPaneID, physicalWindow.panes.contains(where: { $0.paneId != scopedPaneID }) {
                return false
            }
            return unfilteredSessionWindows.count == 1
                && unfilteredSessionWindows.first?.matchesActionSource(window) == true
                && !fileWorkspace.tabs.contains { $0.hostTab?.resourceSessionID != nil }
                && !relayClient.browserTabs.contains { $0.sessionName == sessionName && $0.resourceSessionID != nil }
                && !relayClient.simulatorTabs.contains { $0.sessionName == sessionName && $0.resourceSessionID != nil }
        }

        private func validateCloseTarget(_ source: TmuxWindow) -> Bool {
            guard sessionWindows.contains(where: { $0.matchesActionSource(source) }) else {
                commandError = "The terminal changed. Reopen the tab menu and try again."
                return false
            }
            return true
        }
    }

    /// Let SwiftUI evaluate each layer's body separately. Eagerly composing all
    /// four modifier chains exhausted the iPhone main-thread stack during entry.
    private struct WindowLayoutContent<Content: View>: View {
        private let content: () -> Content

        init(@ViewBuilder content: @escaping () -> Content) {
            self.content = content
        }

        var body: some View {
            content()
        }
    }

    // MARK: - Layout Helpers

    /// A positioned pane state within the layout
    private struct PositionedPaneState: Identifiable {
        let id: String
        let paneState: PaneState
        let rect: CGRect
    }

#endif
