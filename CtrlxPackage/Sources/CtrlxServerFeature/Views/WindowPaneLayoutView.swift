import CtrlxServerCore
import CtrlxServerRuntime
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

// MARK: - Proportional Tile Layout

/// A positioned pane within the layout, with proportional coordinates relative to the total window.
struct PositionedPane: Identifiable {
    let id: String // paneId (e.g., "%5")
    let paneInfo: PaneInfo
    /// Proportional rectangle (0..1) within the total layout area
    let rect: CGRect
}

/// Renders a `LocalTmuxWindow` by parsing its layout string and arranging
/// `TerminalContainerView` instances in the correct split arrangement.
struct WindowPaneLayoutView: View {
    let window: LocalTmuxWindow
    var onOpenURL: TerminalOpenURLHandler?

    @Environment(AppSettings.self) private var settings
    @Environment(MirrorWindowManager.self) private var windowManager
    @Environment(AppCoordinator.self) private var coordinator

    @Environment(\.agentChatPresentation) private var chatPresentation

    var body: some View {
        VStack(spacing: 0) {
            paneContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if settings.showStatusBar, !focusedChat {
                statusBar
            }
        }
    }

    /// The window's terminals: the parsed tmux split layout, or — when the layout
    /// string can't be parsed — a simple vertical stack of the window's panes. Both
    /// render the same `PaneTileView` and share the window-level `statusBar`.
    @ViewBuilder private var paneContent: some View {
        if let layout = TmuxLayoutParser.parse(window.windowLayout) {
            tiledLayout(from: layout)
        } else {
            VStack(spacing: 1) {
                ForEach(window.panes) { pane in
                    if let paneState = windowManager.presentedPaneState(for: pane.paneId) {
                        PaneTileView(
                            paneState: paneState,
                            paneInfo: pane,
                            isSingle: window.isSinglePane,
                            isActiveInTmux: pane.paneId == window.activePane?.paneId,
                            onOpenURL: onOpenURL
                        )
                    }
                }
            }
        }
    }

    // MARK: - Tiled Layout

    /// Flattens the layout tree into positioned rectangles and renders all terminals
    /// using a custom `Layout` that places each subview at its true position.
    /// This ensures hit-testing matches visual placement (unlike ZStack + offset).
    private func tiledLayout(from layout: LayoutNode) -> some View {
        let totalWidth = CGFloat(layout.width)
        let totalHeight = CGFloat(layout.height)
        var positioned: [PositionedPane] = []
        flattenNode(layout, origin: .zero, totalWidth: totalWidth, totalHeight: totalHeight, into: &positioned)

        // Filter to only panes that have valid state — this ensures the Layout's
        // rect count always matches the ForEach's subview count (no conditional gaps).
        let validPanes = positioned.filter { windowManager.paneStates[$0.paneInfo.paneId] != nil }
        let isSingle = validPanes.count == 1
        // Tmux's active pane (with fallback to the first pane). Used to decide
        // which terminal grabs focus when this window first appears so a
        // multi-pane window doesn't open with no pane selected.
        let activePaneId = window.activePane?.paneId

        return ProportionalTileLayout(rects: validPanes.map(\.rect)) {
            ForEach(validPanes) { pane in
                if let paneState = windowManager.presentedPaneState(for: pane.paneInfo.paneId) {
                    PaneTileView(
                        paneState: paneState,
                        paneInfo: pane.paneInfo,
                        isSingle: isSingle,
                        isActiveInTmux: pane.paneInfo.paneId == activePaneId,
                        onOpenURL: onOpenURL
                    )
                    .id(pane.id)
                }
            }
        }
    }

    /// Recursively walks the layout tree, computing proportional rectangles for each leaf pane.
    private func flattenNode(
        _ node: LayoutNode,
        origin: CGPoint,
        totalWidth: CGFloat,
        totalHeight: CGFloat,
        into result: inout [PositionedPane]
    ) {
        switch node {
        case let .pane(id, width, height):
            let paneIdString = "%\(id)"
            if let paneInfo = window.panes.first(where: { $0.paneId == paneIdString }) {
                let rect = CGRect(
                    x: origin.x,
                    y: origin.y,
                    width: CGFloat(width) / totalWidth,
                    height: CGFloat(height) / totalHeight
                )
                result.append(PositionedPane(id: paneIdString, paneInfo: paneInfo, rect: rect))
            }

        case let .horizontal(children, _, _):
            var xOffset = origin.x
            for child in children {
                flattenNode(child, origin: CGPoint(x: xOffset, y: origin.y), totalWidth: totalWidth, totalHeight: totalHeight, into: &result)
                xOffset += CGFloat(child.width) / totalWidth
            }

        case let .vertical(children, _, _):
            var yOffset = origin.y
            for child in children {
                flattenNode(child, origin: CGPoint(x: origin.x, y: yOffset), totalWidth: totalWidth, totalHeight: totalHeight, into: &result)
                yOffset += CGFloat(child.height) / totalHeight
            }
        }
    }

    // MARK: - Pane Tile

    /// Wraps a terminal pane with hover-triggered split buttons.
    private struct PaneTileView: View {
        let paneState: PaneState
        let paneInfo: PaneInfo
        let isSingle: Bool
        /// True when this pane is the one tmux currently marks as active.
        /// Drives initial focus selection when the window appears so a
        /// multi-pane window opens with the tmux-active pane focused.
        let isActiveInTmux: Bool
        var onOpenURL: TerminalOpenURLHandler?

        @Environment(MirrorWindowManager.self) private var windowManager
        @Environment(TmuxService.self) private var tmuxService
        @Environment(AppCoordinator.self) private var coordinator
        @Environment(AppSettings.self) private var settings
        @Environment(\.openWindow) private var openWindow
        @Environment(\.colorSchemeContrast) private var colorSchemeContrast
        @State private var isHovering = false

        var body: some View {
            if
                let recovery = coordinator.workspaceRecovery,
                let failure = recovery.failure(for: paneInfo.paneId), failure.blocksInput {
                ScrollView {
                    WorkspaceRecoveryFailureView(recovery: recovery, failure: failure).padding()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottomLeading) { WorkspaceRecoveryDraftView(paneID: paneState.paneId) }
            } else {
                terminal
            }
        }

        private var terminal: some View {
            VStack(spacing: 0) {
                if let handoff = windowManager.handoffStatus(for: paneState) {
                    AgentHandoffDeliveryBanner(
                        status: handoff,
                        paneID: paneState.paneId,
                        isConnected: true,
                        onRetry: { request in
                            _ = try await coordinator.retryAgentHandoffDelivery(
                                request,
                                expectedWorkspacePane: paneState.workspaceIdentity
                            )
                        },
                        onCopy: { handoffID in
                            await coordinator.handoffRenderedPrompt(handoffID: handoffID)
                        }
                    )
                }
                TerminalContainerView(
                    paneState: paneState,
                    autoFocus: isSingle || isActiveInTmux,
                    showsFocusIndicator: !isSingle,
                    onStateChange: { _, _, _ in },
                    onTitleChange: { title in
                        windowManager.updateTerminalTitle(paneId: paneState.paneId, title: title)
                    },
                    onOpenURL: onOpenURL,
                    onFocus: {
                        // Mirror focus back to tmux so external clients attached
                        // to this window land on the same active pane. Idempotent
                        // when the pane is already active (e.g., on initial focus).
                        let target = paneInfo.paneId
                        let identity = paneState.workspaceIdentity
                        Task {
                            do {
                                try await tmuxService.selectPane(target, expectedWorkspacePane: identity)
                            } catch {
                                print("Failed to select tmux pane \(target): \(error)")
                            }
                        }
                    },
                    onUserInteraction: { paneID, expectedWorkspacePane in
                        coordinator.scheduleTerminalTargetUserInteraction(
                            target: paneID,
                            expectedWorkspacePane: expectedWorkspacePane,
                            scope: .pane
                        )
                    }
                )
                .overlay(alignment: .topTrailing) {
                    PaneSplitButtons { direction in
                        do {
                            let identity = paneState.workspaceIdentity
                            _ = try await tmuxService.splitPane(
                                paneInfo.paneId,
                                horizontal: direction == .horizontal,
                                expectedWorkspacePane: identity
                            )
                            coordinator.scheduleTerminalTargetUserInteraction(
                                target: paneInfo.paneId,
                                expectedWorkspacePane: identity,
                                scope: .pane
                            )
                        } catch {
                            print("Failed to split pane: \(error)")
                        }
                    }
                    .opacity(isHovering ? 1 : 0)
                    .allowsHitTesting(isHovering)
                    .accessibilityHidden(!isHovering)
                    .ctrlxAnimation(.snappy, value: isHovering, skipWhenReduced: true)
                }
            }
            .id("\(paneInfo.tmuxServerID ?? ""):\(paneState.workspaceIdentity?.paneID.uuidString ?? paneState.paneId)")
            .modifier(VisiblePaneAttentionModifier(paneId: paneState.paneId))
            .agentChat(endpoint: coordinator.agentChatEndpoint(for: paneState), isActive: isSingle || isActiveInTmux, showsHeader: !isSingle, onActivate: {
                let target = paneState.paneId, identity = paneState.workspaceIdentity
                Task {
                    do { try await tmuxService.selectPane(target, expectedWorkspacePane: identity) }
                    catch { print("Failed to select Agent chat pane: \(error)") }
                }
            }, fileSource: { instance in
                .local(paneID: instance.paneID, tmux: coordinator.tmuxService, windows: windowManager, expectedWorkspacePane: instance.workspacePane)
            })
            .overlay(alignment: .top) {
                if let status = paneState.workflow ?? windowManager.workflowStatus(for: paneState), AgentWorkflowContinuationBanner.shouldDisplay(for: status) {
                    AgentWorkflowContinuationBanner(
                        status: status,
                        endpoint: coordinator.localWorkflowEndpoint(),
                        paneID: paneState.workspaceIdentity?.paneID,
                        openRun: {
                            coordinator.openMainWorkflows(
                                path: [.host("local"), .run(route: "local", hostID: status.hostID, id: status.runID)],
                                source: .userSelection,
                                openWindow: openWindow
                            )
                        }
                    )
                }
            }
            .overlay {
                if !isSingle {
                    Rectangle()
                        .strokeBorder(
                            CtrlxColors.paneSplitBorder(
                                terminalIsDark: settings.theme.isDarkCanvas,
                                isActive: isActiveInTmux,
                                highContrast: colorSchemeContrast == .increased
                            ),
                            lineWidth: isActiveInTmux ? 1.5 : 1
                        )
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                PaneEditorOverlay(paneId: paneState.paneId)
            }
            .overlay(alignment: .bottomLeading) {
                WorkspaceRecoveryDraftView(paneID: paneState.paneId)
            }
            .onHover { isHovering = $0 }
        }
    }

    // MARK: - Status Bar

    private var focusedChat: Bool {
        guard settings.experimentalAgentChatEnabled else { return false }
        return focusedAgentPane.flatMap { coordinator.agentChatEndpoint(for: $0) }.map { $0.isSupported && chatPresentation?.showsChat(for: $0) == true } ?? false
    }

    private var statusBar: some View {
        TerminalWindowStatusBar(
            hostID: nil,
            paneIDs: window.panes.map(\.paneId),
            activePaneID: window.activePane?.paneId,
            sessionName: window.sessionName,
            windowIndex: window.windowIndex,
            terminalSize: window.activePane.map { "\($0.width)x\($0.height)" },
            telemetry: focusedAgentPane?.telemetry,
            permissionMode: focusedAgentPane?.permissionMode
        )
    }

    /// The window's agent-session pane (first pane carrying an `AgentSession`) —
    /// the source of the status-bar meter / model / permission chip. Read from the
    /// observable window manager so it updates live as telemetry and permission-mode
    /// changes arrive.
    private var focusedAgentPane: PaneState? {
        if let pane = window.activePane, let state = windowManager.paneStates[pane.paneId] {
            return state
        }
        for pane in window.panes {
            if let state = windowManager.paneStates[pane.paneId], state.agentSession != nil {
                return state
            }
        }
        return nil
    }
}
