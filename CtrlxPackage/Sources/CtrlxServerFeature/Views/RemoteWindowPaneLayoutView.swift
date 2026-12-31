import CtrlxServerCore
import CtrlxServerRuntime
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

// MARK: - Proportional Tile Layout

/// A positioned remote pane within the layout, with proportional coordinates.
private struct PositionedRemotePane: Identifiable {
    let id: String // paneId (e.g., "%5")
    let paneState: PaneState
    /// Proportional rectangle (0..1) within the total layout area
    let rect: CGRect
}

/// Renders a remote `TmuxWindow` by parsing its layout string and arranging
/// `RemoteTerminalContainerView` instances in the correct split arrangement,
/// matching the local `WindowPaneLayoutView`.
struct RemoteWindowPaneLayoutView: View {
    let window: TmuxWindow
    let connection: ViewerConnection
    let settings: AppSettings
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.openWindow) private var openWindow
    /// Handler invoked when a URL is clicked inside any of this window's
    /// remote terminals. Returning `true` consumes the click; `false` lets
    /// `InteractiveTerminalView` fall back to `URLOpener` (system default
    /// browser). Wired by the parent so the same `browserLinkBehavior`
    /// prompt as local sessions is honoured.
    var onOpenURL: TerminalOpenURLHandler?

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

    @ViewBuilder private var paneContent: some View {
        if let layout = TmuxLayoutParser.parse(window.windowLayout) {
            tiledLayout(from: layout)
        } else if window.isSinglePane, let pane = window.panes.first {
            // Fallback for unparseable single-pane layout
            singlePaneView(pane: pane)
        } else {
            // Fallback: stack panes vertically if layout parsing fails
            VStack(spacing: 1) {
                ForEach(window.panes) { pane in
                    singlePaneView(pane: pane)
                }
            }
        }
    }

    // MARK: - Tiled Layout

    private func tiledLayout(from layout: LayoutNode) -> some View {
        let totalWidth = CGFloat(layout.width)
        let totalHeight = CGFloat(layout.height)
        var positioned: [PositionedRemotePane] = []
        flattenNode(layout, origin: .zero, totalWidth: totalWidth, totalHeight: totalHeight, into: &positioned)

        let isSingle = positioned.count == 1
        // Tmux's active pane (with fallback to the first pane). Drives initial
        // focus so a multi-pane window opens with the tmux-active pane focused.
        let activePaneId = window.activePane?.paneId

        return ProportionalTileLayout(rects: positioned.map(\.rect)) {
            ForEach(positioned) { pane in
                RemotePaneTileView(
                    paneState: pane.paneState,
                    connection: connection,
                    settings: settings,
                    isSingle: isSingle,
                    isActiveInTmux: pane.paneState.paneId == activePaneId,
                    onOpenURL: onOpenURL
                )
                .id(pane.id)
            }
        }
    }

    private func flattenNode(
        _ node: LayoutNode,
        origin: CGPoint,
        totalWidth: CGFloat,
        totalHeight: CGFloat,
        into result: inout [PositionedRemotePane]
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
                result.append(PositionedRemotePane(id: paneIdString, paneState: paneState, rect: rect))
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

    // MARK: - Single Pane Fallback

    private func singlePaneView(pane: PaneState) -> some View {
        RemoteWorkspaceRecoveryView(pane: pane, client: connection.relayClient) {
            RemoteTerminalContainerView(
                paneId: pane.paneId,
                hostName: connection.hostName,
                connection: connection,
                settings: settings,
                scrollingPluginID: pane.agentSession?.pluginID,
                codexQuestionID: pane.codexQuestionID,
                showStatusBar: false,
                isEditorActive: pane.editorSession != nil,
                onOpenURL: onOpenURL
            )
        }
        .modifier(VisiblePaneAttentionModifier(paneId: pane.paneId, connection: connection))
        .agentChat(endpoint: .remote(pane: pane, connection: connection), showsHeader: !window.isSinglePane, fileSource: { instance in
            .remote(hostID: connection.id, paneID: instance.paneID, connection: connection)
        })
        .overlay(alignment: .top) {
            if let status = pane.workflow, AgentWorkflowContinuationBanner.shouldDisplay(for: status) {
                AgentWorkflowContinuationBanner(
                    status: status,
                    endpoint: .remote(connection.pairedDevice, manager: coordinator.viewerConnectionManager),
                    paneID: pane.workspaceIdentity?.paneID,
                    openRun: {
                        coordinator.openMainWorkflows(
                            path: [.host(connection.id), .run(route: connection.id, hostID: status.hostID, id: status.runID)],
                            source: .userSelection,
                            openWindow: openWindow
                        )
                    }
                )
            }
        }
        .overlay(alignment: .bottomLeading) { WorkspaceRecoveryDraftView(paneID: pane.paneId, hostID: connection.id) }
        .overlay {
            if let editorInfo = pane.editorSession {
                RemotePaneEditorOverlay(
                    sessionId: editorInfo.sessionId,
                    initialContent: editorInfo.content,
                    connection: connection,
                    paneId: pane.paneId,
                    inputBinding: connection.relayClient.workspaceInputState.binding(paneID: pane.paneId)
                )
            }
        }
    }

    // MARK: - Pane Tile

    /// Wraps a remote terminal pane with hover-triggered split buttons,
    /// mirroring the local `PaneTileView` so remote panes get the same
    /// top-right split controls as local panes.
    private struct RemotePaneTileView: View {
        let paneState: PaneState
        let connection: ViewerConnection
        let settings: AppSettings
        let isSingle: Bool
        /// True when this pane is the one tmux currently marks as active on the
        /// remote host. Drives initial focus so a multi-pane window opens with
        /// the tmux-active pane focused.
        let isActiveInTmux: Bool
        let onOpenURL: TerminalOpenURLHandler?

        @Environment(AppCoordinator.self) private var coordinator
        @Environment(\.openWindow) private var openWindow
        @Environment(\.colorSchemeContrast) private var colorSchemeContrast
        @State private var isHovering = false

        var body: some View {
            let binding = connection.relayClient.workspaceInputState.binding(paneID: paneState.paneId)
            RemoteWorkspaceRecoveryView(pane: paneState, client: connection.relayClient) {
                RemoteTerminalContainerView(
                    paneId: paneState.paneId,
                    hostName: connection.hostName,
                    connection: connection,
                    settings: settings,
                    scrollingPluginID: paneState.agentSession?.pluginID,
                    codexQuestionID: paneState.codexQuestionID,
                    showStatusBar: false,
                    isEditorActive: paneState.editorSession != nil,
                    autoFocus: isSingle || isActiveInTmux,
                    showsFocusIndicator: !isSingle,
                    onFocus: {
                        // Mirror focus back to the remote tmux so external clients
                        // attached on the host see the same active pane. Idempotent
                        // when the pane is already active.
                        let target = paneState.paneId
                        Task {
                            _ = await connection.sendCommand(
                                SelectTmuxPane(),
                                paneId: target, inputBinding: binding
                            )
                        }
                    },
                    onOpenURL: onOpenURL
                )
                .overlay(alignment: .topTrailing) {
                    PaneSplitButtons { direction in
                        _ = await connection.sendCommand(
                            SplitTmuxPane(direction: direction),
                            paneId: paneState.paneId, inputBinding: binding
                        )
                    }
                    .opacity(isHovering ? 1 : 0)
                    .allowsHitTesting(isHovering)
                    .accessibilityHidden(!isHovering)
                    .ctrlxAnimation(.snappy, value: isHovering, skipWhenReduced: true)
                }
            }
            .modifier(VisiblePaneAttentionModifier(paneId: paneState.paneId, connection: connection))
            .agentChat(endpoint: .remote(pane: paneState, connection: connection), isActive: isSingle || isActiveInTmux, showsHeader: !isSingle, onActivate: {
                Task { _ = await connection.sendCommand(SelectTmuxPane(), paneId: paneState.paneId, inputBinding: binding) }
            }, fileSource: { instance in
                .remote(hostID: connection.id, paneID: instance.paneID, connection: connection)
            })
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
                if let editorInfo = paneState.editorSession {
                    RemotePaneEditorOverlay(
                        sessionId: editorInfo.sessionId,
                        initialContent: editorInfo.content,
                        connection: connection,
                        paneId: paneState.paneId,
                        inputBinding: connection.relayClient.workspaceInputState.binding(paneID: paneState.paneId)
                    )
                }
            }
            .overlay(alignment: .bottomLeading) {
                WorkspaceRecoveryDraftView(paneID: paneState.paneId, hostID: connection.id)
            }
            .overlay(alignment: .top) {
                if let status = paneState.workflow, AgentWorkflowContinuationBanner.shouldDisplay(for: status) {
                    AgentWorkflowContinuationBanner(
                        status: status,
                        endpoint: .remote(connection.pairedDevice, manager: coordinator.viewerConnectionManager),
                        paneID: paneState.workspaceIdentity?.paneID,
                        openRun: {
                            coordinator.openMainWorkflows(
                                path: [.host(connection.id), .run(route: connection.id, hostID: status.hostID, id: status.runID)],
                                source: .userSelection,
                                openWindow: openWindow
                            )
                        }
                    )
                }
            }
            .onHover { isHovering = $0 }
        }
    }

    // MARK: - Status Bar

    private var focusedChat: Bool {
        guard settings.experimentalAgentChatEnabled else { return false }
        return focusedAgentPane.flatMap { AgentChatEndpoint.remote(pane: $0, connection: connection) }.map { $0.isSupported && chatPresentation?.showsChat(for: $0) == true } ?? false
    }

    private var statusBar: some View {
        TerminalWindowStatusBar(
            hostID: connection.id,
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
    /// the source of the status-bar meter / model / permission chip. Read straight
    /// off the relay-delivered `PaneState`s.
    private var focusedAgentPane: PaneState? {
        window.activePane ?? window.panes.first { $0.agentSession != nil }
    }
}

/// Wrapper for `PromptEditorOverlay` in remote viewer contexts.
///
/// Edits are persisted in `RemoteEditorContentStore` keyed by `sessionId`, so they
/// survive SwiftUI view teardown/recreation (tab switch, window tab rebuild) just
/// like the host-side overlay persists via `EditorSessionManager.editedContents`.
private struct RemotePaneEditorOverlay: View {
    let sessionId: UUID
    let initialContent: String
    let connection: ViewerConnection
    let paneId: String
    let inputBinding: ViewerWorkspaceInputBinding

    @Environment(RemoteEditorContentStore.self) private var store
    @State private var errorMessage: String?

    private var key: RemoteEditorContentStore.Key {
        .init(hostID: connection.id, sessionID: sessionId)
    }

    var body: some View {
        PromptEditorOverlay(
            content: Binding(
                get: { store.editedContents[key] ?? initialContent },
                set: { store.editedContents[key] = $0 }
            ),
            onSubmit: { content in
                Task {
                    // Only clear on success — on a transient relay failure the host's
                    // session stays open and the overlay remains visible, so keeping
                    // the edit in the store lets the user retry without retyping.
                    switch await connection.relayClient.sendCommand(
                        SubmitEditorContent(content: content, expectedSessionID: sessionId),
                        paneId: paneId, inputBinding: inputBinding
                    ) {
                    case .success: store.clear(key, submittedText: content)
                    case let .failure(error): errorMessage = error.localizedDescription
                    }
                }
            },
            onCancel: {
                Task {
                    switch await connection.relayClient.sendCommand(
                        CancelEditorSession(expectedSessionID: sessionId),
                        paneId: paneId, inputBinding: inputBinding
                    ) {
                    case .success: store.clear(key)
                    case let .failure(error): errorMessage = error.localizedDescription
                    }
                }
            }
        )
        .alert("Cannot Update Editor", isPresented: Binding(get: { errorMessage != nil }, set: {
            if !$0 {
                errorMessage = nil
            }
        })) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "The editor request could not be completed.")
        }
    }
}
