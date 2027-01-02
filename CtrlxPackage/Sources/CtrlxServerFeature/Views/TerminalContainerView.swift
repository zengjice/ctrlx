import AppKit
import CtrlxCommon
import CtrlxNetworking
import CtrlxServerCore
import CtrlxServerRuntime
import Dependencies
import Logging
import SwiftTerm
import SwiftUI

// MARK: - State Change Callback

/// Callback type for reporting terminal state changes to parent view
typealias TerminalStateChangeHandler = @MainActor (StreamState, Int, Int) -> Void

/// Callback type for reporting terminal title changes to parent view
typealias TerminalTitleChangeHandler = @MainActor (String) -> Void

/// Callback type for handling URL clicks in the terminal. Returns `true` if the
/// callback handled the URL, `false` to fall back to `NSWorkspace.shared.open`.
/// The source pane and one-click behavior override travel with the URL.
typealias TerminalOpenURLHandler = @MainActor (URL, String, BrowserLinkBehavior?) -> Bool

/// Tracks the last pane dimensions delivered by SwiftUI so width-only and
/// height-only layout changes are both observed exactly once.
struct TerminalDimensionChangeTracker {
    private var width: Int?
    private var height: Int?

    mutating func record(width newWidth: Int, height newHeight: Int) -> Bool {
        guard width != newWidth || height != newHeight else { return false }
        width = newWidth
        height = newHeight
        return true
    }
}

// MARK: - Terminal Container View

/// A self-contained SwiftUI view that mirrors a tmux pane.
///
/// This view handles everything internally:
/// - Creates and manages the terminal view
/// - Connects to the pane stream
/// - Feeds data to the terminal
/// - Handles dimension changes
/// - Reports state back to parent via callback
struct TerminalContainerView: NSViewRepresentable {
    let paneState: PaneState
    /// When false, the terminal won't auto-grab focus on window add or window-becomes-key.
    /// Used in multi-pane layouts where multiple terminals share one window.
    var autoFocus = true
    /// Shows a focus outline when this terminal is one tile in a multi-pane layout.
    var showsFocusIndicator = false
    let onStateChange: TerminalStateChangeHandler?
    let onTitleChange: TerminalTitleChangeHandler?
    var onOpenURL: TerminalOpenURLHandler?
    /// Fires whenever this terminal becomes the window's first responder.
    /// Used to mirror focus back to tmux so external clients see the same active pane.
    var onFocus: (@MainActor () -> Void)?
    /// Fires after real user input (keystrokes, clicks, paste, file drop) is delivered
    /// to tmux, excluding focus/scroll-only sequences.
    var onUserInteraction: (@MainActor (String, WorkspacePaneIdentity?) -> Void)?

    @Environment(AppSettings.self) private var settings
    @Environment(TmuxService.self) private var tmuxService
    @Environment(PaneStreamManager.self) private var paneStreamManager
    @Environment(EditorSessionManager.self) private var editorSessionManager
    @Environment(\.terminalQuickActions) private var quickActions
    @Environment(\.openTerminalFileLink) private var openFileLink
    @Environment(\.terminalViewportInteraction) private var viewportInteraction
    @Environment(\.terminalContentMenu) private var contextMenu
    @Environment(\.agentChatTerminalVisible) private var agentChatTerminalVisible
    @Environment(\.isRoomWorkspaceVisible) private var isRoomWorkspaceVisible

    private var isTerminalVisible: Bool {
        agentChatTerminalVisible && isRoomWorkspaceVisible
    }

    private var openPathAction: (@MainActor (String, NSEvent.ModifierFlags) -> Void)? {
        guard let openFileLink else { return nil }
        return { path, modifiers in
            openFileLink(.init(path: path, paneID: paneState.paneId, hostID: nil, prefersPreview: modifiers.intersection([.command, .option]).isEmpty, opensNewTab: modifiers.contains(.option)))
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> InteractiveTerminalView {
        let coordinator = context.coordinator

        // Configure auto-focus before starting (must be set before viewDidMoveToWindow fires).
        // Same applies to isEditorActive: if a pane tile is (re)created while an editor
        // session is already active on that pane (e.g., tab switch), viewDidMoveToWindow
        // would otherwise auto-grab focus before updateNSView flips the flag.
        coordinator.terminalView.autoFocusEnabled = autoFocus && isTerminalVisible
        coordinator.terminalView.setTerminalHidden(!isTerminalVisible, deferInViewUpdate: false)
        coordinator.terminalView.showsFocusIndicator = showsFocusIndicator
        coordinator.terminalView.isEditorActive =
            editorSessionManager.session(for: paneState.paneId) != nil

        // Start the coordinator with all dependencies
        coordinator.start(
            paneState: paneState,
            tmuxService: tmuxService,
            paneStreamManager: paneStreamManager,
            settings: settings,
            onStateChange: onStateChange,
            onTitleChange: onTitleChange,
            onUserInteraction: onUserInteraction
        )

        // URL-click handler is set on every layout pass so it picks up fresh
        // state captured by parent closures (window/session selection).
        coordinator.terminalView.onOpenURL = { url, behavior in onOpenURL?(url, paneState.paneId, behavior) ?? false }
        coordinator.terminalView.onOpenPath = openPathAction
        coordinator.terminalView.onContentClick = { viewportInteraction?(nil, paneState.paneId, .contentClick) }
        if let contextMenu {
            coordinator.terminalView.onContextMenu = { contextMenu(nil, paneState.paneId) }
        }
        coordinator.terminalView.onFocusRestored = { viewportInteraction?(nil, paneState.paneId, .focus) }
        coordinator.bindQuickActions(quickActions, onFocus: onFocus)

        quickActions?.applyRequestedFocus(to: coordinator.terminalView, hostID: nil, paneID: paneState.paneId, autoFocus: autoFocus && isTerminalVisible)
        coordinator.terminalView.autoFocusEnabled = coordinator.terminalView.autoFocusEnabled && isTerminalVisible
        return coordinator.terminalView
    }

    func updateNSView(_ nsView: InteractiveTerminalView, context: Context) {
        let wasHidden = nsView.isTerminalHidden
        nsView.autoFocusEnabled = autoFocus && isTerminalVisible
        nsView.setTerminalHidden(!isTerminalVisible, deferInViewUpdate: true)
        if wasHidden, isTerminalVisible, autoFocus, nsView.window?.isKeyWindow == true {
            nsView.restoreFocusAfterViewUpdate(requiresAutoFocus: true)
        }
        let coordinator = context.coordinator

        nsView.showsFocusIndicator = showsFocusIndicator

        // Update editor state — suppress keyboard/focus when editor overlay is active
        let editorActive = editorSessionManager.session(for: paneState.paneId) != nil
        let wasEditorActive = nsView.isEditorActive
        nsView.isEditorActive = editorActive

        // When editor just closed, restore focus to the terminal
        if wasEditorActive, !editorActive, isTerminalVisible {
            nsView.restoreFocusAfterViewUpdate(requiresAutoFocus: false)
        }

        // Update pane state — tmux rearranges pane indices when panes are
        // added or removed, so the target (e.g., "session:0.1") can change.
        // The coordinator must track the current target for key routing.
        coordinator.updatePaneState(paneState)
        coordinator.onUserInteraction = onUserInteraction

        // Update settings if changed
        coordinator.updateSettings(settings)

        // Re-bind the URL click handler so closures captured here reflect the
        // current parent state on every layout pass.
        nsView.onOpenURL = { url, behavior in onOpenURL?(url, paneState.paneId, behavior) ?? false }
        nsView.onOpenPath = openPathAction
        nsView.onContentClick = { viewportInteraction?(nil, paneState.paneId, .contentClick) }
        if let contextMenu {
            nsView.onContextMenu = { contextMenu(nil, paneState.paneId) }
        } else {
            nsView.onContextMenu = nil
        }
        coordinator.terminalView.onFocusRestored = { viewportInteraction?(nil, paneState.paneId, .focus) }
        coordinator.bindQuickActions(quickActions, onFocus: onFocus)

        // Update container size on layout changes
        coordinator.updateContainerSize(nsView.frame.size)

        // Check for dimension changes from pane state (updated after %layout-change)
        coordinator.handleExternalDimensionChange(width: paneState.width, height: paneState.height)
        quickActions?.applyRequestedFocus(to: nsView, hostID: nil, paneID: paneState.paneId, autoFocus: autoFocus && isTerminalVisible)
        nsView.autoFocusEnabled = nsView.autoFocusEnabled && isTerminalVisible
    }

    static func dismantleNSView(_ nsView: InteractiveTerminalView, coordinator: Coordinator) {
        coordinator.stop()
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: @unchecked Sendable {
        private static let logger = Logger(label: "com.jicezeng.ctrlx.terminal")
        // MARK: Views

        let terminalView: InteractiveTerminalView

        // MARK: Services (held for lifetime)

        private weak var paneStreamManager: PaneStreamManager?
        private weak var tmuxService: TmuxService?

        // MARK: State

        private var paneState: PaneState?
        private(set) var quickActionEndpoint: TerminalQuickActionEndpoint?
        private weak var quickActionRouter: TerminalQuickActionRouter?
        private var subscriptionId: UUID?
        private var connectionTask: Task<Void, Never>?
        private var mouseSyncTask: Task<Void, Never>?
        private var terminalStateEpoch: UInt64 = 0
        private var isStopped = false
        private var streamState: StreamState = .disconnected
        private var columns = 80
        private var rows = 24
        private var externalDimensionTracker = TerminalDimensionChangeTracker()
        /// When connected, rows are locked to the tmux pane height so that
        /// absolute cursor positioning in live `%output` maps correctly.
        private var rowsLockedToTmux = false

        private var fontName: String?
        private var fontSize: CGFloat?
        private var scrollbackLineLimit: Int?
        private var containerSize: NSSize = .zero

        private var onStateChange: TerminalStateChangeHandler?
        private var onTitleChange: TerminalTitleChangeHandler?
        var onUserInteraction: (@MainActor (String, WorkspacePaneIdentity?) -> Void)?

        /// Track initial scroll state
        private var hasScrolledInitial = false

        // Track consecutive key send failures for error reporting
        private var consecutiveKeyFailures = 0
        private let maxConsecutiveKeyFailures = 3

        /// Serializes key sends so concurrent onInput callbacks don't race.
        /// Keys flow through `keyCoalescer`, which chains onto this task on the
        /// *next* runloop turn, while raw input chains synchronously — so the raw
        /// path calls `keyCoalescer.flushPending()` first to keep key-vs-raw FIFO.
        /// File drop (a heavyweight paste) is intentionally off this chain, so its
        /// ordering relative to keystrokes is best-effort.
        private var pendingKeyTask: Task<Void, Never>?
        private var pendingInputBatchCount = 0
        private var pendingInputBytes = 0
        private var inputGeneration: UInt64 = 0
        private let transportMetrics = TerminalTransportMetrics.shared

        /// Coalesces the two synchronous `send()` callbacks SwiftTerm emits for a
        /// Meta/Option sequence (ESC + key) into one batch, sent as a single
        /// `send-keys` so the app sees one Meta keypress. See `KeystrokeCoalescer`.
        private lazy var keyCoalescer = KeystrokeCoalescer { [weak self] batch in
            guard let self, let paneState = self.paneState else { return }
            let token = self.transportMetrics.beginLocalInput(
                paneId: paneState.paneId,
                acceptedAt: batch.acceptedAt
            )
            let byteCount = batch.keys.reduce(0) { $0 + max(1, $1.tmuxKeyName.utf8.count) }
            let generation = self.inputGeneration
            self.addPendingInput(byteCount: byteCount, paneId: paneState.paneId)
            let previous = self.pendingKeyTask
            self.pendingKeyTask = Task { @MainActor [weak self] in
                _ = await previous?.value
                guard let self, !Task.isCancelled, self.inputGeneration == generation else {
                    self?.transportMetrics.discardLocalInput(token)
                    return
                }
                defer { self.removePendingInput(byteCount: byteCount, paneId: paneState.paneId) }
                self.transportMetrics.recordLocalInput(token, stage: .sendStarted)
                await AgentWorkflowInputGate.$receivedAt.withValue(batch.acceptedAt) {
                    await self.sendKeysToTmux(
                        batch.keys,
                        paneId: paneState.paneId,
                        target: paneState.target,
                        expectedWorkspacePane: paneState.workspaceIdentity,
                        metricsToken: token
                    )
                }
            }
        }

        private static let maximumQueuedBytes = 512 * 1_024
        private static let earlyDrainQueuedBytes = 256 * 1_024

        /// Limits SwiftTerm parsing/drawing to a bounded MainActor time slice.
        /// Steady bulk output is paced at ~60 Hz while initial/small bursts,
        /// pending keyboard input, and backpressure approaching the 512 KiB
        /// resync cap wake immediately without losing byte order.
        private lazy var feedCoalescer = TerminalFeedCoalescer(
            id: "local:\(paneState?.paneId ?? "unknown")",
            maximumFeedBytes: 8_192,
            prioritizedFeedBytes: 4_096,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: Self.earlyDrainQueuedBytes,
            shouldPrioritizeInput: { [weak self] in
                guard let self else { return false }
                return self.pendingInputBatchCount > 0 || self.keyCoalescer.hasPendingKeys
            }
        ) { [weak self] data in
            self?.feedDataNow(data)
        }

        // MARK: Initialization

        init() {
            self.terminalView = InteractiveTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            // Disable custom block glyph rendering. SwiftTerm's drawBoxDrawings snaps cell
            // widths to integer pixels (baseCellWidthPx), while text uses fractional
            // cellDimension.width. For non-integer cell widths (e.g. SF Mono 12pt = 7.42pt),
            // this causes cumulative positioning drift — up to ~42pt at column 100 on non-Retina.
            // Using the font's own box drawing glyphs keeps them on the same text grid.
            terminalView.customBlockGlyphs = false
            terminalView.applyTheme(.defaultDark)
        }

        // MARK: Lifecycle

        func start(
            paneState: PaneState,
            tmuxService: TmuxService,
            paneStreamManager: PaneStreamManager,
            settings: AppSettings,
            onStateChange: TerminalStateChangeHandler?,
            onTitleChange: TerminalTitleChangeHandler?,
            onUserInteraction: (@MainActor (String, WorkspacePaneIdentity?) -> Void)? = nil
        ) {
            self.paneState = paneState
            terminalView.scrollingPluginID = paneState.agentSession?.pluginID
            terminalView.codexQuestionID = paneState.codexQuestionID
            self.paneStreamManager = paneStreamManager
            self.tmuxService = tmuxService
            self.onStateChange = onStateChange
            self.onTitleChange = onTitleChange
            self.onUserInteraction = onUserInteraction
            quickActionEndpoint = TerminalQuickActionEndpoint(
                hostID: nil, paneID: paneState.paneId,
                isVisible: { [weak self] in
                    guard let view = self?.terminalView else { return false }
                    return view.window != nil && !view.isEffectivelyHidden
                },
                terminalText: { [weak self] in
                    guard let self else { return nil }
                    return VoiceInputContext.recentTerminalText(self.terminalView.getTerminal())
                },
                admitInput: { [weak self] in self?.admitEdit() == true },
                enqueue: { [weak self] keys in
                    guard let self else { return }
                    self.keyCoalescer.enqueueImmediately(keys)
                }
            )
            _ = externalDimensionTracker.record(width: paneState.width, height: paneState.height)

            terminalView.terminalAccessibilityIdentifier = "terminal-\(paneState.paneId)"

            // Apply initial settings
            updateFont(name: settings.fontName, size: CGFloat(settings.fontSize))
            updateScrollbackLineLimit(settings.scrollbackLines)
            terminalView.applyTheme(settings.theme)

            // Wire up input handling. SwiftTerm emits a Meta/Option sequence as
            // TWO synchronous send() callbacks — a lone ESC, then the key — so we
            // coalesce keys that land in the same runloop turn into one batch (see
            // `keyCoalescer.enqueue`). Sent as separate `send-keys` calls, tmux
            // delivers a bare Escape followed by the key, so Option-Backspace only
            // deletes one character; batched into a single `send-keys` they arrive
            // as the intended Meta combination (ESC DEL → delete word).
            terminalView.onInput = { [weak self] keys in
                guard let self, !keys.isEmpty, self.admitEdit() else { return }
                self.quickActionEndpoint?.recordInput()
                self.keyCoalescer.enqueue(keys)
                self.feedCoalescer.wakeForPendingInput()
            }

            terminalView.onExpandCodexQuestions = { [weak self] count, questionID in
                guard let self else { return false }
                let receivedAt = ContinuousClock.now
                self.keyCoalescer.flushPending()
                let generation = self.inputGeneration
                await self.pendingKeyTask?.value
                guard
                    !Task.isCancelled, self.inputGeneration == generation,
                    self.streamState == .connected,
                    self.terminalView.canExpandCodexQuestions,
                    self.terminalView.currentQuestionPrompt?.count == count,
                    let paneID = self.paneState?.paneId, let tmux = self.tmuxService
                else { return false }
                do {
                    self.feedCoalescer.wakeForPendingInput()
                    return try await AgentWorkflowInputGate.$receivedAt.withValue(receivedAt) {
                        try await tmux.expandCodexQuestions(paneID: paneID, expectedCount: count, expectedQuestionID: questionID)
                    }
                } catch {
                    // Optional convenience must not replace a healthy terminal
                    // with an error view. The manual shortcut still works.
                    Self.logger.debug("Codex question auto-expand skipped: \(error)")
                    return false
                }
            }

            // Wire up raw input (mouse escape sequences) — same serialization chain.
            // The coalescer defers its `pendingKeyTask` chaining to the next runloop
            // turn, so flush any keys buffered earlier in *this* turn first; that
            // chains them ahead of this raw send and keeps overall input FIFO.
            terminalView.onRawInput = { [weak self] data in
                guard let self, let paneState = self.paneState else { return }
                let receivedAt = ContinuousClock.now
                if AgentWorkflowInputGate.editsInput(data), !self.admitEdit() {
                    return
                }
                self.quickActionEndpoint?.recordInput()
                self.keyCoalescer.flushPending()
                let token = self.transportMetrics.beginLocalInput(
                    paneId: paneState.paneId, acceptedAt: receivedAt
                )
                let generation = self.inputGeneration
                let byteCount = data.count
                self.addPendingInput(byteCount: byteCount, paneId: paneState.paneId)
                let previous = self.pendingKeyTask
                self.pendingKeyTask = Task { @MainActor [weak self] in
                    _ = await previous?.value
                    guard let self, !Task.isCancelled, self.inputGeneration == generation else {
                        self?.transportMetrics.discardLocalInput(token)
                        return
                    }
                    defer { self.removePendingInput(byteCount: byteCount, paneId: paneState.paneId) }
                    self.transportMetrics.recordLocalInput(token, stage: .sendStarted)
                    await AgentWorkflowInputGate.$receivedAt.withValue(receivedAt) {
                        await self.sendRawBytesToTmux(
                            data,
                            paneId: paneState.paneId,
                            target: paneState.target,
                            expectedWorkspacePane: paneState.workspaceIdentity,
                            metricsToken: token
                        )
                    }
                }
            }

            // Wire up file-drop forwarding. For the local mirror the dropped
            // paths are already addressable on the host filesystem, so we
            // skip the SendDroppedFiles round-trip and paste the paths
            // straight into tmux's bracketed-paste buffer.
            terminalView.onFileDrop = { [weak self] urls in
                guard let self, let paneState = self.paneState, self.admitEdit() else { return }
                self.quickActionEndpoint?.recordInput()
                self.feedCoalescer.wakeForPendingInput()
                let receivedAt = ContinuousClock.now
                Task {
                    await AgentWorkflowInputGate.$receivedAt.withValue(receivedAt) {
                        await self.handleLocalFileDrop(
                            urls: urls,
                            paneId: paneState.paneId,
                            target: paneState.target,
                            expectedWorkspacePane: paneState.workspaceIdentity
                        )
                    }
                }
            }

            terminalView.onNotePaste = { [weak self] content in
                guard let self, let pane = self.paneState, self.admitEdit() else { return }
                let receivedAt = ContinuousClock.now
                self.quickActionEndpoint?.recordInput()
                self.keyCoalescer.flushPending()
                let estimatedBytes = max(1, content.plainText.utf8.count + content.images.count)
                self.addPendingInput(byteCount: estimatedBytes, paneId: pane.paneId)
                let generation = self.inputGeneration
                let previous = self.pendingKeyTask
                self.pendingKeyTask = Task { @MainActor [weak self] in
                    await previous?.value
                    guard let self else { return }
                    defer { self.removePendingInput(byteCount: estimatedBytes, paneId: pane.paneId) }
                    guard !Task.isCancelled, self.inputGeneration == generation, let tmux = self.tmuxService else { return }
                    do {
                        @Dependency(RoomNotePasteClient.self) var paste
                        let parts = try await paste.localPastes(content)
                        for part in parts {
                            try Task.checkCancellation()
                            guard self.inputGeneration == generation else { return }
                            self.feedCoalescer.wakeForPendingInput()
                            try await AgentWorkflowInputGate.$receivedAt.withValue(receivedAt) {
                                try await tmux.loadAndPasteBuffer(target: pane.paneId, content: part, bufferName: "ctrlx-note-\(UUID())", preserveLineFeeds: true, expectedWorkspacePane: pane.workspaceIdentity)
                            }
                        }
                        self.onUserInteraction?(pane.paneId, pane.workspaceIdentity)
                    } catch is CancellationError {
                        return
                    } catch { self.terminalView.presentError(error) }
                }
            }

            // Wire up title change handling
            terminalView.onTitleChange = { [weak self] title in
                self?.handleTitleChange(title)
            }

            // The native view owns bootstrap as well as the eventual subscription.
            connectionTask = Task { [weak self] in
                guard let self, !Task.isCancelled, !self.isStopped else { return }
                await self.connect(paneState: paneState, tmuxService: tmuxService)
            }
        }

        // MARK: - Input Handling

        private func admitEdit() -> Bool {
            guard let paneState, tmuxService?.workflowInputGate?.admitEdit(paneID: paneState.paneId) == false else { return true }
            if terminalView.window != nil {
                NSSound.beep()
            }
            return false
        }

        private func sendKeysToTmux(
            _ keys: [TmuxKey],
            paneId: String,
            target: String,
            expectedWorkspacePane: WorkspacePaneIdentity?,
            metricsToken: TerminalTransportMetrics.LocalInputToken
        ) async {
            guard let tmuxService else {
                transportMetrics.failLocalInput(metricsToken)
                return
            }

            do {
                let sentThroughControlMode = if let paneStreamManager {
                    try await paneStreamManager.sendKeystrokesIfConnected(
                        paneId: paneId,
                        keys: keys,
                        onFirstCommandWritten: { [metrics = transportMetrics] in
                            metrics.recordLocalInput(metricsToken, stage: .tmuxWrite)
                        }
                    )
                } else {
                    false
                }

                if !sentThroughControlMode {
                    transportMetrics.recordLocalInput(metricsToken, stage: .tmuxWrite)
                    try await tmuxService.sendKeystrokes(target, keys: keys)
                }
                transportMetrics.recordLocalInput(metricsToken, stage: .tmuxAcknowledged)
                consecutiveKeyFailures = 0
                onUserInteraction?(paneId, expectedWorkspacePane)
            } catch is AgentRestartError {
                // Exit started after the callback. The transport is still healthy.
                transportMetrics.discardLocalInput(metricsToken)
            } catch {
                transportMetrics.failLocalInput(metricsToken)
                consecutiveKeyFailures += 1
                print("Failed to send keys to tmux: \(error)")

                if consecutiveKeyFailures >= maxConsecutiveKeyFailures {
                    updateState(.error("Failed to send keystrokes to tmux"))
                }
            }
        }

        private func sendRawBytesToTmux(
            _ data: Data,
            paneId: String,
            target: String,
            expectedWorkspacePane: WorkspacePaneIdentity?,
            metricsToken: TerminalTransportMetrics.LocalInputToken
        ) async {
            guard let tmuxService else {
                transportMetrics.failLocalInput(metricsToken)
                return
            }

            let started = ContinuousClock.now
            defer { transportMetrics.recordDuration(.rawInputSend, since: started) }
            do {
                let sentThroughControlMode = if let paneStreamManager {
                    try await paneStreamManager.sendRawBytesIfConnected(
                        paneId: paneId,
                        data: data,
                        onFirstCommandWritten: { [metrics = transportMetrics] in
                            metrics.recordLocalInput(metricsToken, stage: .tmuxWrite)
                        }
                    )
                } else {
                    false
                }
                if !sentThroughControlMode {
                    transportMetrics.recordLocalInput(metricsToken, stage: .tmuxWrite)
                    try await tmuxService.sendRawBytes(target, data: data)
                }
                transportMetrics.recordLocalInput(metricsToken, stage: .tmuxAcknowledged)
                consecutiveKeyFailures = 0
                if AgentWorkflowInputGate.editsInput(data) {
                    onUserInteraction?(paneId, expectedWorkspacePane)
                }
            } catch is AgentRestartError {
                transportMetrics.discardLocalInput(metricsToken)
            } catch {
                transportMetrics.failLocalInput(metricsToken)
                consecutiveKeyFailures += 1
                print("Failed to send raw bytes to tmux: \(error)")

                if consecutiveKeyFailures >= maxConsecutiveKeyFailures {
                    updateState(.error("Failed to send mouse events to tmux"))
                }
            }
        }

        private func handleLocalFileDrop(
            urls: [URL],
            paneId: String,
            target: String,
            expectedWorkspacePane: WorkspacePaneIdentity?
        ) async {
            guard
                let tmuxService,
                let content = DroppedPathFormatter.format(urls: urls)
            else { return }
            let byteCount = max(1, content.utf8.count)
            addPendingInput(byteCount: byteCount, paneId: paneId)
            defer { removePendingInput(byteCount: byteCount, paneId: paneId) }
            do {
                // Per-drop buffer name. The host's tmux command queue isn't
                // strictly ordered across our async load/paste pair (the
                // process spawn for one drop's `paste-buffer` can land after
                // the next drop's `load-buffer` if the user drops twice
                // quickly), so a stable name like `ctrlx-drop` would lose
                // the first drop's contents under that race. The UUID suffix
                // gives each drop its own buffer; `-d` cleans them up.
                feedCoalescer.wakeForPendingInput()
                try await tmuxService.loadAndPasteBuffer(
                    target: target,
                    content: content,
                    bufferName: "ctrlx-drop-\(UUID().uuidString.prefix(8))"
                )
                onUserInteraction?(paneId, expectedWorkspacePane)
            } catch {
                print("Failed to paste dropped files into tmux: \(error)")
            }
        }

        /// Updates the pane state when tmux rearranges pane indices.
        /// The `onInput` closure reads `self.paneState.target` on each call,
        /// so updating the stored state is sufficient — no closure re-wiring needed.
        func updatePaneState(_ newState: PaneState) {
            paneState = newState
            terminalView.scrollingPluginID = newState.agentSession?.pluginID
            terminalView.codexQuestionID = newState.codexQuestionID
        }

        func bindQuickActions(_ router: TerminalQuickActionRouter?, onFocus: (@MainActor () -> Void)?) {
            quickActionRouter = router
            terminalView.voiceInputRouter = router
            terminalView.voiceInputEndpoint = quickActionEndpoint
            terminalView.onBecomeFirstResponder = { [weak self] in
                if let self, let endpoint = self.quickActionEndpoint {
                    self.quickActionRouter?.focus(endpoint)
                }
                onFocus?()
            }
        }

        func stop() {
            isStopped = true
            connectionTask?.cancel()
            connectionTask = nil
            terminalView.cancelVoiceInputPress()
            terminalView.voiceInputRouter = nil
            terminalView.voiceInputEndpoint = nil
            terminalView.stopQuestionChecks()
            if let endpoint = quickActionEndpoint {
                endpoint.invalidate()
                let router = quickActionRouter
                Task { @MainActor in router?.retire(endpoint) }
            }
            terminalView.onBecomeFirstResponder = nil
            terminalView.onFocusRestored = nil
            // Disconnect input handlers first so no new tmux commands fire
            // after the pane is destroyed (prevents SIGABRT from NSTask).
            terminalView.onInput = nil
            terminalView.onRawInput = nil
            terminalView.onFileDrop = nil
            terminalView.onNotePaste = nil
            terminalView.onOpenPath = nil
            terminalView.onContentClick = nil
            terminalView.onContextMenu = nil

            pendingKeyTask?.cancel()
            pendingKeyTask = nil
            _ = advanceTerminalStateEpoch()
            inputGeneration &+= 1
            pendingInputBatchCount = 0
            pendingInputBytes = 0
            if let paneId = paneState?.paneId {
                transportMetrics.clearQueue(.localInput, id: paneId)
            }
            keyCoalescer.reset()
            feedCoalescer.discardPending()
            rowsLockedToTmux = false
            terminalView.lockedDimensions = nil
            guard let subId = subscriptionId else { return }
            let manager = paneStreamManager
            Task {
                await manager?.unsubscribe(subId)
            }
            subscriptionId = nil
            // Don't call updateState here - the view is being dismantled
            // and updating @State during teardown causes a crash
        }

        // MARK: Connection

        private func connect(paneState: PaneState, tmuxService: TmuxService) async {
            let expectedWorkspacePane = paneState.workspaceIdentity
            let paneID = paneState.paneId
            updateState(.connecting)

            // Get initial dimensions from tmux. Rows must match the tmux pane
            // so that absolute cursor positioning in live %output events maps correctly.
            do {
                let dims = try await tmuxService.getPaneDimensions(paneState.target)
                updateTerminalDimensions(cols: dims.width, rows: dims.height)
            } catch {
                updateTerminalDimensions(cols: paneState.width, rows: paneState.height)
            }

            guard !Task.isCancelled, !isStopped else { return }
            clear()

            // Subscribe to stream
            guard let paneStreamManager else {
                updateState(.error("Stream manager unavailable"))
                return
            }

            do {
                let target = paneID
                // Note: onTitleChange is intentionally omitted here. Title changes are detected
                // locally by SwiftTerm's delegate (terminalView.onTitleChange) and then reported
                // back to PaneStreamManager via reportTitleChange(), which forwards to other
                // subscribers. This avoids a circular callback loop.
                let result = try await paneStreamManager.subscribeLocal(
                    paneId: paneID,
                    target: target,
                    expectedWorkspacePane: expectedWorkspacePane,
                    onData: { [weak self] data in
                        guard let self, !self.isStopped else { return true }
                        guard self.feedCoalescer.queuedBytes + data.count <= Self.maximumQueuedBytes else { return false }
                        self.handleData(data)
                        return true
                    },
                    onDimensionChange: { [weak self] newWidth, newHeight in
                        guard let self, !self.isStopped else { return }
                        self.handleStreamDimensionChange(width: newWidth, height: newHeight)
                    },
                    onResync: { [weak self] result in
                        self?.handleResync(result)
                    }
                )

                _ = await completeLocalBootstrap(
                    result: result,
                    activateSubscription: { id in
                        await paneStreamManager.activateLocalSubscription(id)
                    },
                    unsubscribe: { id in
                        await paneStreamManager.unsubscribe(id)
                    },
                    fetchMouseMode: {
                        try await tmuxService.getPaneMouseMode(target)
                    }
                )
            } catch {
                guard !Task.isCancelled, !isStopped else { return }
                updateState(.error(error.localizedDescription))
            }
        }

        @discardableResult
        package func completeLocalBootstrap(
            result: PaneStreamManager.SubscriptionResult,
            activateSubscription: @MainActor (UUID) async -> Void,
            unsubscribe: @MainActor (UUID) async -> Void,
            fetchMouseMode: @escaping @MainActor () async throws -> TmuxService.PaneMouseMode
        ) async -> Bool {
            guard !Task.isCancelled, !isStopped else {
                await unsubscribe(result.subscriptionId)
                return false
            }
            subscriptionId = result.subscriptionId
            updateState(.connected)

            // Update dimensions from result
            let stateEpoch = advanceTerminalStateEpoch()
            updateTerminalDimensions(cols: result.width, rows: result.height)

            // Feed initial content in time-sliced batches before activating
            // live streaming and mouse-mode sync so bootstrap bytes stay
            // ordered without blocking MainActor on large scrollback.
            if !result.initialContent.isEmpty {
                handleData(result.initialContent)
                let drained = await feedCoalescer.drainPendingInSlices()
                guard drained else {
                    if Task.isCancelled || isStopped {
                        await unsubscribe(result.subscriptionId)
                    }
                    return false
                }
            }
            guard !Task.isCancelled, !isStopped, terminalStateEpoch == stateEpoch else {
                if Task.isCancelled || isStopped {
                    await unsubscribe(result.subscriptionId)
                }
                return false
            }
            await activateSubscription(result.subscriptionId)

            // Re-verify epoch after awaiting actor-isolated activation in case
            // a queued resync snapshot or failure superseded this bootstrap.
            guard !Task.isCancelled, !isStopped, terminalStateEpoch == stateEpoch else {
                return false
            }

            // capture-pane doesn't include DEC private mode state (mouse
            // tracking). Query tmux for the pane's mouse flags and inject
            // the enable sequences so SwiftTerm enters the correct mode.
            let syncTask = scheduleMouseModeSync(
                expectedEpoch: stateEpoch,
                fetchMouseMode: fetchMouseMode
            )
            await syncTask.value
            return true
        }

        // MARK: Title Handling

        private func handleTitleChange(_ title: String) {
            guard !isStopped else { return }
            // Notify the parent view
            onTitleChange?(title)

            // Report to PaneStreamManager so other subscribers (e.g., TerminalStreamService) are notified
            if let paneState, let subscriptionId {
                let manager = paneStreamManager
                let paneID = paneState.paneId
                Task { await manager?.reportTitleChange(paneId: paneID, title: title, fromSubscription: subscriptionId) }
            }
        }

        // MARK: Data Handling

        private func handleData(_ data: Data) {
            guard !isStopped else { return }
            feedCoalescer.enqueue(data)
        }

        private func feedDataNow(_ data: Data) {
            let bytes = [UInt8](data)[...]

            if !hasScrolledInitial {
                // First data - feed and enable scroll preservation.
                // Don't scrollToBottom here: for terminals taller than the viewport,
                // scrolling to bottom shows empty rows and hides the prompt at the top.
                // SwiftTerm's natural rendering starts from the top which is correct.
                terminalView.feed(byteArray: bytes)
                terminalView.preserveUserScroll = true
                hasScrolledInitial = true
            } else {
                // Subsequent data - preserve user's scroll position
                terminalView.feedPreservingScroll(bytes)
            }
            if let paneId = paneState?.paneId {
                transportMetrics.recordLocalFeed(paneId: paneId)
            }
        }

        private func addPendingInput(byteCount: Int, paneId: String) {
            pendingInputBatchCount += 1
            pendingInputBytes += byteCount
            feedCoalescer.wakeForPendingInput()
            recordPendingInput(paneId: paneId)
        }

        private func removePendingInput(byteCount: Int, paneId: String) {
            pendingInputBatchCount = max(0, pendingInputBatchCount - 1)
            pendingInputBytes = max(0, pendingInputBytes - byteCount)
            recordPendingInput(paneId: paneId)
        }

        private func recordPendingInput(paneId: String) {
            transportMetrics.recordQueue(
                .localInput,
                id: paneId,
                depth: pendingInputBatchCount,
                bytes: pendingInputBytes
            )
        }

        private func advanceTerminalStateEpoch() -> UInt64 {
            terminalStateEpoch &+= 1
            mouseSyncTask?.cancel()
            mouseSyncTask = nil
            return terminalStateEpoch
        }

        private func handleResync(_ result: Result<PaneStreamManager.SubscriptionResult, Error>) {
            guard !isStopped else { return }
            switch result {
            case let .success(snapshot):
                let stateEpoch = advanceTerminalStateEpoch()
                applyResyncSnapshot(
                    width: snapshot.width,
                    height: snapshot.height,
                    initialContent: snapshot.initialContent
                )

                if let paneState, let tmuxService {
                    _ = scheduleMouseModeSync(
                        target: paneState.target,
                        tmuxService: tmuxService,
                        expectedEpoch: stateEpoch
                    )
                }

            case let .failure(error):
                _ = advanceTerminalStateEpoch()
                updateState(.error("Terminal resync failed: \(error.localizedDescription)"))
            }
        }

        private func applyResyncSnapshot(width: Int, height: Int, initialContent: Data) {
            feedCoalescer.discardPending()
            updateTerminalDimensions(cols: width, rows: height)
            feedCoalescer.replace(with: initialContent) { [weak self] in
                guard let self else { return }
                hasScrolledInitial = false
                terminalView.getTerminal().resetToInitialState()
                terminalView.preserveUserScroll = false
            }
            terminalView.preserveUserScroll = true
        }

        /// Test seam exposing resync snapshot reset + epoch advancement.
        @discardableResult
        package func applyResyncSnapshotForTesting(
            width: Int = 80,
            height: Int = 24,
            initialContent: Data = Data()
        ) -> UInt64 {
            let stateEpoch = advanceTerminalStateEpoch()
            applyResyncSnapshot(width: width, height: height, initialContent: initialContent)
            return stateEpoch
        }

        package func enqueueDataForTesting(_ data: Data) {
            handleData(data)
        }

        package func configureFeedCoalescerForTesting(_ coalescer: TerminalFeedCoalescer) {
            feedCoalescer = coalescer
        }

        package var hasPendingInputForTesting: Bool {
            pendingInputBatchCount > 0 || keyCoalescer.hasPendingKeys
        }

        package func feedDataNowForTesting(_ data: Data) {
            feedDataNow(data)
        }

        // MARK: Mouse Mode Sync

        package static func mouseTrackingEscapeSequence(for mode: TmuxService.PaneMouseMode) -> String? {
            let prefix: String
            switch mode {
            case .standard:
                prefix = "\u{1b}[?1000h"
            case .button:
                prefix = "\u{1b}[?1002h"
            case .any:
                prefix = "\u{1b}[?1003h"
            case .off:
                return nil
            }
            // SGR encoding (almost always paired with mouse tracking)
            return prefix + "\u{1b}[?1006h"
        }

        @discardableResult
        private func scheduleMouseModeSync(
            target: String,
            tmuxService: TmuxService,
            expectedEpoch: UInt64
        ) -> Task<Void, Never> {
            scheduleMouseModeSync(expectedEpoch: expectedEpoch) {
                try await tmuxService.getPaneMouseMode(target)
            }
        }

        @discardableResult
        package func scheduleMouseModeSync(
            expectedEpoch: UInt64,
            fetchMouseMode: @escaping @MainActor () async throws -> TmuxService.PaneMouseMode
        ) -> Task<Void, Never> {
            guard !isStopped, terminalStateEpoch == expectedEpoch else {
                return Task { }
            }
            mouseSyncTask?.cancel()
            let task: Task<Void, Never> = Task { @MainActor [weak self] in
                guard let self else { return }
                await syncMouseMode(expectedEpoch: expectedEpoch, fetchMouseMode: fetchMouseMode)
            }
            mouseSyncTask = task
            return task
        }

        /// Queries the tmux pane's mouse tracking flags and injects the
        /// corresponding DEC private mode sequences into SwiftTerm.
        /// `capture-pane` only captures text + SGR attributes, not terminal
        /// state like mouse mode, so the mirror must sync this separately.
        package func syncMouseMode(
            expectedEpoch: UInt64,
            fetchMouseMode: @MainActor () async throws -> TmuxService.PaneMouseMode
        ) async {
            do {
                let result = try await fetchMouseMode()
                guard !Task.isCancelled, !isStopped, terminalStateEpoch == expectedEpoch else { return }
                guard let sequences = Self.mouseTrackingEscapeSequence(for: result) else { return }

                let pendingBeforeMouseSync = feedCoalescer.queuedBytes
                if pendingBeforeMouseSync > 0 {
                    let drained = await feedCoalescer.drainPendingInSlices(maxBytes: pendingBeforeMouseSync)
                    guard drained else { return }
                }
                guard !Task.isCancelled, !isStopped, terminalStateEpoch == expectedEpoch else { return }
                terminalView.feed(byteArray: Array(sequences.utf8)[...])
            } catch {
                // Non-fatal — mouse just won't work until the app redraws
            }
        }

        // MARK: Terminal Operations

        func feed(_ data: Data) {
            let bytes = [UInt8](data)
            terminalView.feed(byteArray: bytes[...])
        }

        func clear() {
            feed(Data("\u{1b}[2J\u{1b}[H".utf8))
        }

        /// Updates terminal dimensions from tmux pane size.
        /// Rows are locked to the tmux pane height so that absolute cursor
        /// positioning in live `%output` events maps correctly to mirror rows.
        @discardableResult
        func updateTerminalDimensions(cols newColumns: Int, rows newRows: Int) -> Bool {
            let changed = newColumns != columns || newRows != rows
            columns = newColumns
            rows = newRows
            rowsLockedToTmux = true
            // Lock dimensions on the terminal view so its sizeChanged delegate
            // can re-apply them when SwiftTerm's async processSizeChange fires.
            terminalView.lockedDimensions = (cols: columns, rows: rows)
            if changed {
                feedCoalescer.flushPendingNow()
                terminalView.getTerminal().resize(cols: columns, rows: rows)
                updateTerminalFrameSize()
                reapplyDimensionsIfNeeded()
                notifyStateChange()
            }
            return changed
        }

        func scrollToBottom() {
            terminalView.scroll(toPosition: 1)
        }

        func updateContainerSize(_ size: NSSize) {
            guard size != containerSize else { return }
            containerSize = size
            recalculateRowsAndResize()
        }

        // MARK: Settings

        func updateSettings(_ settings: AppSettings) {
            updateFont(name: settings.fontName, size: CGFloat(settings.fontSize))
            updateScrollbackLineLimit(settings.scrollbackLines)
            terminalView.applyTheme(settings.theme)
            terminalView.autoCopyOnSelect = settings.autoCopyOnSelect
        }

        private func updateScrollbackLineLimit(_ requested: Int) {
            let lineLimit = TerminalScrollbackPolicy.normalizedLineLimit(requested)
            guard lineLimit != scrollbackLineLimit else { return }
            scrollbackLineLimit = lineLimit
            terminalView.changeScrollback(lineLimit)
        }

        private func updateFont(name: String, size: CGFloat) {
            guard
                name != fontName || size != fontSize else { return }
            fontName = name
            fontSize = size

            let font = NSFont(name: name, size: size)
                ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            terminalView.font = font
            updateTerminalFrameSize()
            // SwiftTerm's resetFont() recalculates cols/rows from frame.width
            // without subtracting scroller width. Re-apply our correct dimensions.
            reapplyDimensionsIfNeeded()
        }

        // MARK: External Dimension Changes

        func handleExternalDimensionChange(width: Int, height: Int) {
            guard externalDimensionTracker.record(width: width, height: height) else { return }
            guard let manager = paneStreamManager, let subscriptionId, let paneID = paneState?.paneId else {
                updateTerminalDimensions(cols: width, rows: height)
                return
            }
            Task { [weak self] in
                await manager.refreshDimensions(paneId: paneID)
                let dimensions = await manager.dimensions(for: paneID)
                guard let self, !self.isStopped, self.subscriptionId == subscriptionId, let dimensions else { return }
                self.updateTerminalDimensions(cols: dimensions.width, rows: dimensions.height)
            }
        }

        private func handleStreamDimensionChange(width: Int, height: Int) {
            updateTerminalDimensions(cols: width, rows: height)
        }

        // MARK: Private Helpers

        /// Recalculates rows based on container height and resizes terminal.
        /// When rows are locked to tmux pane height, only re-applies locked
        /// dimensions — frame updates are skipped to avoid triggering SwiftTerm's
        /// processSizeChange which would override the locked row count.
        private func recalculateRowsAndResize() {
            guard rows > 0 else { return }

            if rowsLockedToTmux {
                // When locked, skip row recalculation but still update the
                // frame size so the terminal width tracks the container.
                // setTerminalSize uses locked optimal height (not bounds.height)
                // to avoid triggering processSizeChange row recalculation.
                updateTerminalFrameSize()
                reapplyDimensionsIfNeeded()
                return
            }

            // Derive cell height from SwiftTerm's optimal frame size
            let currentOptimalSize = terminalView.getOptimalFrameSize().size
            let cellHeight = currentOptimalSize.height / CGFloat(rows)
            guard cellHeight > 0 else { return }

            // Calculate rows from container height
            let newRows = max(1, Int(containerSize.height / cellHeight))

            if newRows != rows {
                rows = newRows
                terminalView.getTerminal().resize(cols: columns, rows: rows)
                notifyStateChange()
            }

            updateTerminalFrameSize()
            reapplyDimensionsIfNeeded()
        }

        // MARK: - Size Calculations

        private func updateTerminalFrameSize() {
            // Let SwiftTerm tell us the optimal size - it knows its own cell dimensions and scroller width
            let optimalSize = terminalView.getOptimalFrameSize().size
            terminalView.setTerminalSize(optimalSize)
        }

        /// Re-applies the correct terminal dimensions if SwiftTerm's internal
        /// sizing logic (processSizeChange/resetFont) has overridden them.
        /// This happens because setTerminalSize uses bounds.height which may
        /// not be an exact multiple of cellHeight * rows, causing SwiftTerm
        /// to recalculate different dimensions.
        private func reapplyDimensionsIfNeeded() {
            let terminal = terminalView.getTerminal()
            if terminal.cols != columns || terminal.rows != rows {
                terminal.resize(cols: columns, rows: rows)
            }
        }

        private func updateState(_ state: StreamState) {
            streamState = state
            quickActionEndpoint?.isReady = state == .connected
            notifyStateChange()
        }

        private func notifyStateChange() {
            onStateChange?(streamState, columns, rows)
        }
    }
}
