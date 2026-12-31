import CtrlxServerCore
import CtrlxCommon
import CtrlxNetworking
import SwiftUI
import UniformTypeIdentifiers

/// Horizontal tab bar for remote session windows, mirroring `WindowTabBar` for
/// local sessions, with Host-backed directory tabs and client-private browser tabs.
///
/// Supports the same affordances as the local bar:
/// - Leading "+" menu opens Agent, Terminal and Browser tabs.
/// - Double-click renames terminal tabs; actions live in the workbench toolbar.
/// - Drag-to-reorder for tmux windows (pushed to the host via
///   `MoveTmuxWindows`) and client-private file/browser tabs.
/// - Cross-divider drag/split toggle so any tab can be sent
///   to a right pane and back.
/// - Trailing drop zone for "drop past the last tab".
struct RemoteWindowTabBar: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.agentManagementMenu) private var agentMenu
    @Environment(\.workbenchTabContext) private var workbenchContext

    let windows: [TmuxWindow]
    var sourcePanes: [PaneState] = []
    let selectedWindow: TmuxWindow?
    let isHostConnected: Bool
    let hasCurrentHostState: Bool
    /// In-app browser tabs scoped to this remote session. Empty when no
    /// terminal-link click has spawned a tab yet.
    let openBrowserTabs: [BrowserTab]
    /// When set, the matching browser tab in `openBrowserTabs` is the active
    /// detail view. The parent renders `BrowserTabContentView` in place of
    /// `RemoteWindowPaneLayoutView` while non-nil.
    let selectedBrowserTabId: UUID?
    /// Per-session tab state (browser tabs, split layout, selections).
    /// `nil` while a session hasn't materialised any tabs yet — the bar
    /// renders as if the lists were empty and `isSplit` were `false`.
    let sessionTabs: RoomFileTabsState?
    let onSelectWindow: (TmuxWindow) -> Void
    let onCloseWindow: (TmuxWindow) -> Void
    let onNewWindow: () -> Void
    @Binding var isNewTabMenuPresented: Bool
    let agentConfiguration: NewAgentTabConfiguration
    let onRenameWindow: (TmuxWindow) -> Void
    let onSelectBrowserTab: (UUID) -> Void
    let onCloseBrowserTab: (UUID) -> Void
    /// Toggles which side of the split a tab strip entry lives on.
    let onToggleSplit: (TabDragPayload) -> Void
    /// Rearranges the tmux windows to match the supplied id order. Invoked
    /// when the user drops a window tab into a new slot. The caller persists
    /// the new order via `MoveTmuxWindows`.
    let onReorderWindows: (_ stableWindowIds: [String], _ rollbackOrder: [TabDragPayload]) -> Void
    /// Reorders the open browser tabs.
    let onReorderBrowserTabs: ([UUID]) -> Void
    var onSelectFileTab: ((UUID) -> Void)?
    var onCloseFileTab: ((UUID) -> Void)?
    var onNewResource: ((ResourceTabKind) -> Void)?
    var onDetachWindow: ((TmuxWindow, CGPoint?) -> Void)?

    /// Cached width of the split-mode tab strip. Measured via the background
    /// `onGeometryChange` so the HStack can drive intrinsic height instead of
    /// being pinned by a `GeometryReader` parent — keeps the split and
    /// non-split rows the same height under Dynamic Type and padding tweaks.
    @State private var splitRowWidth: CGFloat = 0

    @State private var hoveredWindowId: String?
    @State private var hoveredFileTabId: UUID?

    private var selectedRight: TabDragPayload? {
        sessionTabs?.selectedRight
    }

    private var isSplit: Bool {
        sessionTabs?.isSplit ?? false
    }

    private var splitRatio: CGFloat {
        sessionTabs?.splitRatio ?? 0.5
    }

    /// True when the given payload currently lives in the right pane.
    private func isOnRight(_ payload: TabDragPayload) -> Bool {
        sessionTabs?.rightSide.contains(payload) ?? false
    }

    /// Keep source labels for children whose terminal is in another workbench.
    private var groupPanes: [PaneState] {
        let ids = PaneLinkedTabs.ordered(windows.map(\.stableId), stored: sessionTabs?.tabOrder.compactMap(\.windowId) ?? [])
        let visible = ids.flatMap { id in windows.first { $0.stableId == id }?.panes ?? [] }
        let seen = Set(visible.map(\.paneId))
        return visible + sourcePanes.filter { !seen.contains($0.paneId) }
    }

    private func computeEffectiveTabOrder(panes: [PaneState]) -> [TabDragPayload] {
        let order = TabDragPayload.reconciledOrder(
            windowIds: windows.map(\.stableId),
            fileTabIds: sessionTabs?.openFileTabs.map(\.id) ?? [],
            browserTabIds: openBrowserTabs.map(\.id),
            storedOrder: sessionTabs?.tabOrder ?? [],
            includeFileExplorer: false,
            includeGit: false
        )
        return sessionTabs?.presentedTabOrder(order, panes: panes, layout: workbenchContext?.sharedTabLayout?.snapshot) ?? order
    }

    private var effectiveTabOrder: [TabDragPayload] {
        computeEffectiveTabOrder(panes: groupPanes)
    }

    var body: some View {
        let panes = groupPanes
        let tabOrder = computeEffectiveTabOrder(panes: panes)
        let paneOrder = RoomFileTabsState.paneOrder(for: tabOrder, panes: panes)
        let persistableOrder = hasCurrentHostState ? tabOrder : nil
        Group {
            if isSplit {
                let leftOrder = tabOrder.filter { !isOnRight($0) }
                let rightOrder = tabOrder.filter { isOnRight($0) }
                HStack(spacing: SplitLayout.dividerWidth) {
                    leftSection(order: leftOrder, sessionOrder: tabOrder, panes: panes, paneOrder: paneOrder)
                        .frame(width: max(0, splitRowWidth * splitRatio - SplitLayout.dividerWidth / 2))
                    rightSection(order: rightOrder, sessionOrder: tabOrder, panes: panes, paneOrder: paneOrder)
                        .frame(maxWidth: .infinity)
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { newWidth in
                    splitRowWidth = newWidth
                }
                .background { Color.clear.ctrlxSurface(.chromeBar, cornerRadius: 0) }
                .overlay(alignment: .bottom) {
                    tabBarDivider
                }
            } else {
                singleSection(order: tabOrder, panes: panes, paneOrder: paneOrder)
                    .background { Color.clear.ctrlxSurface(.chromeBar, cornerRadius: 0) }
                    .overlay(alignment: .bottom) {
                        tabBarDivider
                    }
            }
        }
        .onChange(of: workbenchContext?.sharedTabLayout?.snapshot, initial: true) { _, snapshot in
            sessionTabs?.sharedManualTabGroups = snapshot?.groups ?? [:]
            sessionTabs?.sharedOrdersTabGroups = snapshot?.layout.ordersGroups == true
        }
        // Persist the reconciled order so newly-appended windows / browsers
        // and pruned entries survive view rebuilds and session switches. The
        // computed value is idempotent so this can't loop.
        .onChange(of: persistableOrder, initial: true) { _, new in
            // Disconnect clears the live pane list, not the saved tab order.
            guard let new else { return }
            sessionTabs?.reconcileLocalTabGroups(visible: new)
            sessionTabs?.recordVisibleTabOrder(new)
        }
    }

    @ViewBuilder private var tabBarDivider: some View {
        if settings.theme.usesSubtleTabBorder {
            Rectangle()
                .fill(settings.theme.workspaceBorderColor)
                .frame(height: 1)
        } else {
            Divider()
        }
    }

    private func singleSection(order: [TabDragPayload], panes: [PaneState], paneOrder: [String]) -> some View {
        HStack(spacing: 0) {
            newWindowButton.padding(.leading, 8)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    tabStrip(order: order, sessionOrder: order, panes: panes, paneOrder: paneOrder, section: .single)
                }
                .padding(.trailing, 8)
                .fixedSize(horizontal: false, vertical: true)
            }
            .safeAreaInset(edge: .trailing, spacing: 0) { paneControls(right: false) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func leftSection(
        order: [TabDragPayload],
        sessionOrder: [TabDragPayload],
        panes: [PaneState],
        paneOrder: [String]
    ) -> some View {
        HStack(spacing: 0) {
            newWindowButton.padding(.leading, 8)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    tabStrip(order: order, sessionOrder: sessionOrder, panes: panes, paneOrder: paneOrder, section: .left)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .safeAreaInset(edge: .trailing, spacing: 0) { paneControls(right: false) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func rightSection(
        order: [TabDragPayload],
        sessionOrder: [TabDragPayload],
        panes: [PaneState],
        paneOrder: [String]
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                tabStrip(order: order, sessionOrder: sessionOrder, panes: panes, paneOrder: paneOrder, section: .right)
            }
            .padding(.trailing, 8)
            .fixedSize(horizontal: false, vertical: true)
        }
        .safeAreaInset(edge: .trailing, spacing: 0) { paneControls(right: true) }
    }

    @ViewBuilder
    private func paneControls(right: Bool) -> some View {
        let id = right ? selectedRight?.windowId : (selectedBrowserTabId == nil && sessionTabs?.selectedFileTabId == nil ? selectedWindow?.stableId : nil)
        if let hostID = workbenchContext?.hostID, let window = windows.first(where: { $0.stableId == id }), let pane = window.activePane {
            MacAgentPaneControls(pane: pane, hostID: hostID, showsMode: window.isSinglePane)
                .ctrlxSurface(.chromeBar, cornerRadius: 0)
        }
    }

    private func tabStrip(
        order: [TabDragPayload],
        sessionOrder: [TabDragPayload],
        panes: [PaneState],
        paneOrder: [String],
        section: TabSection
    ) -> some View {
        let rightSide = section == .right
        let leftSelection: TabDragPayload? = sessionTabs?.selectedFileTabId.map(TabDragPayload.file)
            ?? selectedBrowserTabId.map(TabDragPayload.browser) ?? selectedWindow.map { .window($0.stableId) }
        return PaneLinkedTabStrip(
            order: order, sessionOrder: sessionOrder, tabs: sessionTabs, panes: panes,
            paneOrder: paneOrder, selection: rightSide ? selectedRight : leftSelection,
            rightSide: rightSide, title: tabTitle, onSelect: selectTab, onDrop: handleDrop,
            onEndDrop: { handleEndDrop(payloads: $0, section: section, placement: $1) },
            onUngroup: ungroup, onGroupMoved: { _ in }, trailingDropID: "remote-tab-trailing-drop-\(section.rawValue)"
        ) {
            tabView(for: $0)
        } accessory: { EmptyView() }
    }

    private func selectTab(_ tab: TabDragPayload) {
        switch tab {
        case let .window(id):
            if let window = windows.first(where: { $0.stableId == id }) {
                onSelectWindow(window)
            }
        case let .file(id): onSelectFileTab?(id)
        case let .browser(id): onSelectBrowserTab(id)
        case .git,
             .fileExplorer: break
        }
    }

    private func tabTitle(_ tab: TabDragPayload) -> String {
        switch tab {
        case let .window(id):
            windows.first(where: { $0.stableId == id }).map { windowTabLabel(windowName: $0.windowName, windowIndex: $0.windowIndex) } ?? "Window"
        case let .file(id): sessionTabs?.directoryTabs[id]?.title ?? "Files"
        case let .browser(id): openBrowserTabs.first(where: { $0.id == id })?.tabLabel ?? "Browser"
        case .git: "Git"
        case .fileExplorer: "Files"
        }
    }

    private func ungroup(_ tab: TabDragPayload) {
        if let id = sessionTabs?.manualTabGroups[tab] {
            sessionTabs?.manualTabGroups = sessionTabs?.manualTabGroups.filter { $0.value != id } ?? [:]
        } else {
            workbenchContext?.sharedTabLayout?.ungroup(tab)
        }
    }

    @ViewBuilder
    private func tabView(for ref: TabDragPayload) -> some View {
        switch ref {
        case let .window(id):
            if let window = windows.first(where: { $0.stableId == id }) {
                windowTab(window)
            }
        case let .browser(id):
            if let tab = openBrowserTabs.first(where: { $0.id == id }) {
                openBrowserTabView(tab)
            }
        case let .file(id):
            if let tab = sessionTabs?.directoryTabs[id] {
                fileTab(tab)
            }
        case .fileExplorer,
             .git:
            EmptyView()
        }
    }

    private var newWindowButton: some View {
        NewTabMenuButton(
            helpText: "New agent or terminal tab",
            agentConfiguration: agentConfiguration,
            isPresented: $isNewTabMenuPresented,
            isTerminalDisabled: !isHostConnected,
            onNewTerminal: onNewWindow,
            onNewResource: onNewResource
        )
    }

    private func fileTab(_ tab: FileBrowserTab) -> some View {
        let payload = TabDragPayload.file(tab.id)
        let onRight = isOnRight(payload)
        let selected = onRight ? selectedRight == payload : sessionTabs?.selectedFileTabId == tab.id
        let title = tab.title
        return HStack(spacing: 0) {
            Button { onSelectFileTab?(tab.id) } label: {
                HStack(spacing: 4) {
                    Symbols.folder.image
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TabStripTitleText(title)
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.ctrlxPressable(pressedScale: 0.99, showsHoverHighlight: true, cornerRadius: 0))
            .help(title)
            .accessibilityLabel(title)
            TabReturnToMainButton(tab: payload, name: title)

            TabSplitToggleButton(
                isSplit: isSplit,
                isOnRight: onRight,
                tabKind: "file tab",
                tabName: title,
                action: { onToggleSplit(payload) }
            )
            TabCloseButton(isVisible: selected || hoveredFileTabId == tab.id, accessibilityLabel: "Close \(title)", action: { onCloseFileTab?(tab.id) })
                .padding(.trailing, 6)
        }
        .onHover { hovering in
            if hovering {
                hoveredFileTabId = tab.id
            } else if hoveredFileTabId == tab.id {
                hoveredFileTabId = nil
            }
        }
        .tabStripItemStyle(isSelected: selected, isOnRightSplit: onRight, isSplit: isSplit)
        .workbenchDraggable(payload, label: title) { TabDragPreview(label: title, symbol: .folder) }
    }

    private func windowTab(_ window: TmuxWindow) -> some View {
        let payload = TabDragPayload.window(window.stableId)
        let tabIsOnRight = isOnRight(payload)
        // Match the local `WindowTabBar` styling: when a browser tab is the
        // active detail view, deselect the window tab visually so the user
        // sees at a glance that the in-app browser — not the terminal — owns
        // the content area. Right-side windows are "selected" only when the
        // right-pane selection points at them.
        let isSelected = tabIsOnRight
            ? selectedRight == payload
            : window.id == selectedWindow?.id && selectedBrowserTabId == nil && sessionTabs?.selectedFileTabId == nil
        let isHovered = hoveredWindowId == window.id
        let windowName = windowTabLabel(windowName: window.windowName, windowIndex: window.windowIndex)
        let progress = window.panes.effectiveProgress
        let attention = window.attention

        return HStack(spacing: 0) {
            Button {
                onSelectWindow(window)
            } label: {
                TerminalWindowTabLabel(
                    name: windowName,
                    hasAgent: window.hasClaude,
                    attention: attention,
                    progress: progress
                )
            }
            .buttonStyle(.plain)
            .help(windowName)
            .accessibilityLabel("\(window.id) \(windowName)")
            .accessibilityValue(
                windowTabAccessibilityValue(isSelected: isSelected, attention: attention, progress: progress)
            )
            .background(WindowTabDragSource(windowID: window.stableId, label: windowName) { point in
                onDetachWindow?(window, point)
            })
            .simultaneousGesture(TapGesture(count: 2).onEnded { onRenameWindow(window) })

            TabReturnToMainButton(tab: payload, name: windowName)

            TabSplitToggleButton(
                isSplit: isSplit,
                isOnRight: tabIsOnRight,
                tabKind: "terminal",
                tabName: windowName,
                action: { onToggleSplit(payload) }
            )

            TabCloseButton(
                isVisible: isSelected || isHovered,
                isDisabled: !isHostConnected,
                accessibilityLabel: "Close tab: \(windowName)",
                helpText: "Close tab",
                action: { onCloseWindow(window) }
            )
            .padding(.trailing, 6)
        }
        .tabStripItemStyle(isSelected: isSelected, isOnRightSplit: tabIsOnRight, isSplit: isSplit)
        .onHover { hovering in
            hoveredWindowId = hovering ? window.id : nil
        }
        .stableContextMenu {
            guard let hostID = workbenchContext?.hostID, let paneID = window.activePane?.paneId else { return [] }
            return agentMenu?(hostID, paneID) ?? []
        }
    }

    private func openBrowserTabView(_ tab: BrowserTab) -> some View {
        let payload = TabDragPayload.browser(tab.id)
        let isOnRight = isOnRight(payload)
        let isSelected = isOnRight
            ? selectedRight == payload
            : tab.id == selectedBrowserTabId

        return BrowserTabStripItem(
            tab: tab,
            isSelected: isSelected,
            isOnRight: isOnRight,
            isSplit: isSplit,
            onSelect: { onSelectBrowserTab(tab.id) },
            onClose: { onCloseBrowserTab(tab.id) },
            onToggleSplit: { onToggleSplit(payload) }
        )
    }

    // MARK: - Drag and Drop

    private func handleDrop(payloads: [TabDragPayload], placement: WorkbenchTabDropPlacement) -> Bool {
        let targets = placement.targets
        guard let source = payloads.first, let target = targets.first, !targets.contains(source), effectiveTabOrder.contains(source), effectiveTabOrder.contains(target) else { return false }
        sessionTabs?.beginTabOrderEdit()
        let section = sectionOf(target)
        let applyPlacement: @MainActor () -> Void = {
            sessionTabs?.recordTabDrop(source, at: placement)
            adjustSplitSideIfNeeded(source: source, to: section)
        }
        if workbenchContext?.sharedTabLayout?.drop(source, at: placement, order: effectiveTabOrder, onSuccess: applyPlacement) == true {
            return true
        }
        if case .group = placement {
            guard sessionTabs?.mergeTab(source, into: targets, visible: effectiveTabOrder) == true else { return false }
            applyPlacement()
            return true
        }
        guard sessionTabs?.canReorder(source, before: target) == true else { return false }

        let previousOrder = effectiveTabOrder
        let order = placement.placing(source, in: previousOrder)
        if order == previousOrder, isOnRight(source) == (section == .right) {
            sessionTabs?.updateLocalGroup(for: source, at: placement)
            return true
        }
        let windowOrderChanged = order.compactMap(\.windowId) != windows.map(\.stableId)
        guard !windowOrderChanged || sessionTabs?.isWindowReorderPending != true else { return false }

        sessionTabs?.recordVisibleTabOrder(order)
        sessionTabs?.updateLocalGroup(for: source, at: placement)

        adjustSplitSideIfNeeded(source: source, to: section)
        syncSubsequences(from: order, rollbackOrder: previousOrder)

        return true
    }

    private func handleEndDrop(payloads: [TabDragPayload], section: TabSection, placement: WorkbenchTabDropPlacement) -> Bool {
        guard let source = payloads.first, effectiveTabOrder.contains(source) else { return false }
        sessionTabs?.beginTabOrderEdit()
        if
            workbenchContext?.sharedTabLayout?.drop(source, at: placement, order: effectiveTabOrder, onSuccess: {
                sessionTabs?.recordTabDrop(source, at: placement)
                adjustSplitSideIfNeeded(source: source, to: section)
            }) == true {
            return true
        }

        let previousOrder = effectiveTabOrder
        let order = placement.placing(source, in: previousOrder)
        let windowOrderChanged = order.compactMap(\.windowId) != windows.map(\.stableId)
        guard !windowOrderChanged || sessionTabs?.isWindowReorderPending != true else { return false }
        sessionTabs?.recordVisibleTabOrder(order)
        sessionTabs?.updateLocalGroup(for: source, at: placement)
        adjustSplitSideIfNeeded(source: source, to: section)
        syncSubsequences(from: order, rollbackOrder: previousOrder)
        return true
    }

    private func sectionOf(_ ref: TabDragPayload) -> TabSection {
        if isOnRight(ref) {
            return .right
        }
        return isSplit ? .left : .single
    }

    private func adjustSplitSideIfNeeded(source: TabDragPayload, to section: TabSection) {
        if isOnRight(source) != (section == .right) {
            onToggleSplit(source)
        }
    }

    private func syncSubsequences(from order: [TabDragPayload], rollbackOrder: [TabDragPayload]) {
        if let tabs = sessionTabs {
            let files = Dictionary(uniqueKeysWithValues: tabs.openFileTabs.map { ($0.id, $0) })
            tabs.openFileTabs = order.compactMap {
                if case let .file(id) = $0 {
                    files[id]
                } else {
                    nil
                }
            }
        }
        let windowIds = order.compactMap(\.windowId)
        let browserIds: [UUID] = order.compactMap { ref in
            if case let .browser(id) = ref {
                return id
            } else {
                return nil
            }
        }

        if windowIds != windows.map(\.stableId), !windowIds.isEmpty {
            sessionTabs?.isWindowReorderPending = true
            onReorderWindows(windowIds, rollbackOrder)
        }
        if browserIds != openBrowserTabs.map(\.id) {
            onReorderBrowserTabs(browserIds)
        }
    }
}
