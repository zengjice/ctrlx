#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftTerm
    import SwiftUI
    import UIKit

    /// Displays a live streaming terminal from the host app.
    ///
    /// This view requests a terminal stream from the host, displays the live output,
    /// and handles dimension changes. It replaces the static snapshot view.
    ///
    /// When `isInteractive` is true, the terminal accepts keyboard input which is
    /// forwarded to tmux via the relay server.
    struct LiveTerminalView: View {
        let paneId: String
        let hostId: String
        let voiceInputPaneMetadata: VoiceInputPaneMetadata
        let scrollingPluginID: String?
        let codexQuestionID: String?

        /// Binding to the response state for displaying response options above the terminal
        @Binding var responseState: ResponseState?

        /// Binding to the terminal title detected via OSC escape sequences
        @Binding var terminalTitle: String?

        /// Binding to the latest clipboard content from the host (OSC 52)
        @Binding var clipboardContent: String?

        /// Whether the host is connected
        let isConnected: Bool

        /// Whether yolo mode is enabled for this pane
        let isYoloMode: Bool

        /// Whether the navigation bar is hidden (show an overlay copy button)
        let hideNavigationBar: Bool

        /// Whether to show the terminal input controls in the bottom safe area.
        /// Set to false when used in multi-pane layouts where the parent manages the keyboard.
        let showsInputControls: Bool

        /// Shared terminal display and input settings.
        let settings: IOSSettings

        /// Whether this pane owns the terminal-copy toolbar action.
        /// Multi-pane layouts enable it only for the selected pane.
        let showCopyButton: Bool

        /// Whether this terminal pane is the active/selected one.
        /// When false, keyboard input and its shortcut bar are suppressed.
        /// Used in multi-pane layouts where only the selected pane accepts input.
        let isActive: Bool
        let isInputSuspended: Bool
        let isQuickActionInputSuspended: Bool
        let isViewportMeasurementSuspended: Bool

        /// Whether a parent-managed multi-pane layout wants the software keyboard.
        /// The selected pane keeps its shortcut bar available even when this is false.
        let parentKeyboardRequested: Bool
        let mouseReportingEnabled: Bool
        let onKeyboardRequest: (@MainActor (Bool) -> Void)?

        /// Submits a structured `AgentResponse` for the open response form.
        let submitResponse: ResponseSender

        /// Invalidates parent command/phrase contexts as soon as input is queued.
        let onTerminalInputQueued: @MainActor () -> Void
        let onCancelVoiceInput: @MainActor () -> Bool

        /// Lets a parent-owned input bar capture this pane's terminal text only
        /// when dictation starts, without continuously mirroring terminal output.
        let onVoiceInputContextProviderChange: @MainActor (TerminalVoiceInputContextProvider?) -> Void

        /// Parent-owned input controls must cancel a pending tap correction
        /// before sending their own keys to this pane.
        let onCursorNavigationCancellationChange: @MainActor ((@MainActor () -> Void)?) -> Void

        /// Parent controls use this pane's existing FIFO, not a second queue
        /// that could overtake a native keyboard edit or caret movement.
        /// Used for non-key text/phrase/voice/custom-button actions (never consumes sticky Alt/Ctrl).
        let onExternalInputSenderChange: @MainActor ((@MainActor ([TmuxKey], Bool) -> Bool)?) -> Void

        /// Dedicated channel for explicit single-key buttons on `TerminalKeyboardBar`
        /// so only real key presses combine with and consume sticky `Ctrl`/`Alt`.
        let onToolbarKeySenderChange: @MainActor (
            (@MainActor (TmuxKey, UUID?) -> InteractiveTerminalView.ToolbarKeyResolution?)?
        ) -> Void

        /// Lets a parent-owned toolbar bind repeating key holds to the active
        /// ready stream session token (P1-3).
        let onToolbarInputTokenChange: @MainActor ((@MainActor () -> UUID?)?) -> Void

        /// Lets a parent-owned command menu fail closed while this pane is
        /// bootstrapping or reconnecting, without reading terminal pixels.
        let onTerminalInputReadinessChange: @MainActor ((@MainActor () -> Bool)?) -> Void
        let onInputPresentationChange: @MainActor (TerminalInputPresentation.State?) -> Void
        /// Parent toolbars can place Copy without moving the pane-owned snapshot sheet.
        let onCopyActionChange: @MainActor ((@MainActor () -> Void)?) -> Void
        let onCopyPresentationChange: @MainActor (Bool) -> Void
        let onLinkOrAlertPresentationChange: @MainActor (Bool) -> Void
        let onViewportGridChange: @MainActor (TerminalViewportSizing.Grid?) -> Void
        let onKeyboardDismissed: @MainActor () -> Void
        let onPasteImage: (@MainActor (ClipboardImage?) -> Void)?
        let onSwitchWindow: (@MainActor (TerminalWindowSwipePolicy.Direction) -> Void)?
        let onWindowSwipeProgress: (@MainActor (CGFloat, TerminalWindowSwipePolicy.Direction?, CGFloat) -> Void)?
        let preparationID: UUID?
        let onPresentationChange: @MainActor (TerminalPresentationStatus) -> Void

        /// Live OTEL telemetry for this pane's session (issue #597), shown as a
        /// thin meter strip above the terminal (surface C).
        var telemetry: SessionTelemetry?

        @Environment(ViewerRelayClient.self) private var relayClient
        @Environment(\.openTerminalFileLink) private var openFileLink
        @Environment(\.openTerminalBrowserLink) private var openBrowserLink
        private var openHostURLAction: (@MainActor (URL) -> Void)? {
            guard let openBrowserLink else { return nil }
            return { url in openBrowserLink(.init(url: url, paneID: paneId, hostID: hostId)) }
        }

        private var openPathAction: (@MainActor (String) -> Void)? {
            guard let openFileLink else { return nil }
            return { path in openFileLink(.init(path: path, paneID: paneId, hostID: hostId)) }
        }

        private struct FileLinkActions {
            let path: String
            let binding: ViewerWorkspaceInputBinding
        }

        @State private var fileLinkActions: FileLinkActions?
        private var canOpenFileLinkActions: Bool {
            isConnected && fileLinkActions?.binding == relayClient.workspaceInputState.binding(paneID: paneId)
        }

        @State private var coordinator: StreamCoordinator
        @State private var presentedTerminal: TerminalState?

        /// Whether this standalone terminal requests the software keyboard.
        @State private var isInteractive = false
        @State private var quickActionPresentation = TerminalQuickActionPresentation()
        @State private var phraseInputRevision: UInt64 = 0
        @State private var voiceSession = TerminalVoiceInputSession()
        @State private var keyboardIsTransitioning = false
        @Environment(\.scenePhase) private var scenePhase

        /// Changes when the user manually retries a failed stream. Combined with
        /// `isConnected`, this gives the stream task a stable, explicit identity.
        @State private var streamRetryGeneration = 0

        /// Immutable terminal text shown in the native iOS copy surface.
        @State private var textSnapshot: TerminalTextSnapshot?
        @State private var linkPresentation = TerminalLinkPresentation()
        private var isLinkOrAlertPresented: Bool {
            linkPresentation.suspendsTerminalInput || fileLinkActions != nil
                || showsEmptySnapshotAlert || coordinator.pasteError != nil || notePasteConfirmation != nil
        }

        @State private var clipboardImagePaste: TerminalImagePasteRequest?
        @State private var notePasteConfirmation: NotePasteRequest?

        private struct NotePasteRequest: Identifiable {
            let id = UUID()
            let paneID: String
            let content: RoomNoteContent
            let binding: ViewerWorkspaceInputBinding
            let epoch: UUID
        }

        /// Restores toolbar-controlled terminal input after the copy sheet closes.
        /// Parent-controlled multi-pane input is restored by its existing binding.
        @State private var restoresTerminalInputAfterCopy = false

        /// Whether the terminal had no meaningful text when a snapshot was requested.
        @State private var showsEmptySnapshotAlert = false

        init(
            paneId: String,
            hostId: String,
            voiceInputPaneMetadata: VoiceInputPaneMetadata = .init(),
            scrollingPluginID: String? = nil,
            codexQuestionID: String? = nil,
            responseState: Binding<ResponseState?>,
            terminalTitle: Binding<String?>,
            clipboardContent: Binding<String?> = .constant(nil),
            isConnected: Bool,
            isYoloMode: Bool = false,
            hideNavigationBar: Bool = false,
            showsInputControls: Bool = true,
            showCopyButton: Bool = true,
            isActive: Bool = true,
            isInputSuspended: Bool = false,
            isQuickActionInputSuspended: Bool = false,
            isViewportMeasurementSuspended: Bool = false,
            parentKeyboardRequested: Bool = false,
            mouseReportingEnabled: Bool = false,
            onKeyboardRequest: (@MainActor (Bool) -> Void)? = nil,
            settings: IOSSettings,
            telemetry: SessionTelemetry? = nil,
            submitResponse: @escaping ResponseSender,
            onTerminalInputQueued: @escaping @MainActor () -> Void = { },
            onCancelVoiceInput: @escaping @MainActor () -> Bool = { false },
            onPasteImage: (@MainActor (ClipboardImage?) -> Void)? = nil,
            onVoiceInputContextProviderChange: @escaping @MainActor (
                TerminalVoiceInputContextProvider?
            ) -> Void = { _ in },
            onCursorNavigationCancellationChange: @escaping @MainActor ((@MainActor () -> Void)?) -> Void = { _ in },
            onExternalInputSenderChange: @escaping @MainActor ((@MainActor ([TmuxKey], Bool) -> Bool)?) -> Void = { _ in },
            onToolbarKeySenderChange: @escaping @MainActor (
                (@MainActor (TmuxKey, UUID?) -> InteractiveTerminalView.ToolbarKeyResolution?)?
            ) -> Void = { _ in },
            onToolbarInputTokenChange: @escaping @MainActor ((@MainActor () -> UUID?)?) -> Void = { _ in },
            onTerminalInputReadinessChange: @escaping @MainActor ((@MainActor () -> Bool)?) -> Void = { _ in },
            onInputPresentationChange: @escaping @MainActor (TerminalInputPresentation.State?) -> Void = { _ in },
            onCopyActionChange: @escaping @MainActor ((@MainActor () -> Void)?) -> Void = { _ in },
            onCopyPresentationChange: @escaping @MainActor (Bool) -> Void = { _ in },
            onLinkOrAlertPresentationChange: @escaping @MainActor (Bool) -> Void = { _ in },
            onViewportGridChange: @escaping @MainActor (TerminalViewportSizing.Grid?) -> Void = { _ in },
            onKeyboardDismissed: @escaping @MainActor () -> Void = { },
            onSwitchWindow: (@MainActor (TerminalWindowSwipePolicy.Direction) -> Void)? = nil,
            onWindowSwipeProgress: (@MainActor (CGFloat, TerminalWindowSwipePolicy.Direction?, CGFloat) -> Void)? = nil,
            preparationID: UUID? = nil,
            onPresentationChange: @escaping @MainActor (TerminalPresentationStatus) -> Void = { _ in }
        ) {
            self.paneId = paneId
            self.hostId = hostId
            self.voiceInputPaneMetadata = voiceInputPaneMetadata
            self.scrollingPluginID = scrollingPluginID
            self.codexQuestionID = codexQuestionID
            self._responseState = responseState
            self._terminalTitle = terminalTitle
            self._clipboardContent = clipboardContent
            self.isConnected = isConnected
            self.isYoloMode = isYoloMode
            self.hideNavigationBar = hideNavigationBar
            self.showsInputControls = showsInputControls
            self.settings = settings
            self.showCopyButton = showCopyButton
            self.isActive = isActive
            self.isInputSuspended = isInputSuspended
            self.isQuickActionInputSuspended = isQuickActionInputSuspended
            self.isViewportMeasurementSuspended = isViewportMeasurementSuspended
            self.parentKeyboardRequested = parentKeyboardRequested
            self.mouseReportingEnabled = mouseReportingEnabled
            self.onKeyboardRequest = onKeyboardRequest
            self.telemetry = telemetry
            self.submitResponse = submitResponse
            self.onTerminalInputQueued = onTerminalInputQueued
            self.onCancelVoiceInput = onCancelVoiceInput
            self.onVoiceInputContextProviderChange = onVoiceInputContextProviderChange
            self.onCursorNavigationCancellationChange = onCursorNavigationCancellationChange
            self.onExternalInputSenderChange = onExternalInputSenderChange
            self.onToolbarKeySenderChange = onToolbarKeySenderChange
            self.onToolbarInputTokenChange = onToolbarInputTokenChange
            self.onTerminalInputReadinessChange = onTerminalInputReadinessChange
            self.onInputPresentationChange = onInputPresentationChange
            self.onCopyActionChange = onCopyActionChange
            self.onCopyPresentationChange = onCopyPresentationChange
            self.onLinkOrAlertPresentationChange = onLinkOrAlertPresentationChange
            self.onViewportGridChange = onViewportGridChange
            self.onKeyboardDismissed = onKeyboardDismissed
            self.onSwitchWindow = onSwitchWindow
            self.onWindowSwipeProgress = onWindowSwipeProgress
            self.preparationID = preparationID
            self.onPresentationChange = onPresentationChange
            self.onPasteImage = onPasteImage
            self.coordinator = StreamCoordinator(
                paneId: paneId,
                fontName: settings.terminalFontName,
                fontSize: CGFloat(settings.terminalFontSize)
            )
        }

        private var primaryLayout: some View {
            VStack(spacing: 0) {
                // Response view above terminal (hidden when terminal keyboard is active)
                // We use isInteractive (explicit terminal input mode) rather than keyboardVisible
                // to avoid hiding when response view's own TextField activates the keyboard
                if
                    !isInteractive,
                    let responseState,
                    AgentInputPresentation.supportsTerminalResponseForm(responseState.request) {
                    responseState.request.responseView(
                        isConnected: isConnected,
                        submit: submitResponse,
                        state: responseState
                    )
                    .padding()
                    .background(Color(.systemGroupedBackground))
                    // Preserve blocking forms for their request lifetime, but
                    // give each synthesized reply turn a fresh TextField.
                    .id(responseState.viewIdentity)

                    Divider()
                }

                // Live OTEL meter strip for the viewed session (issue #597, surface C).
                if let telemetry, telemetry.tokensUsed > 0 || telemetry.costUSD > 0 || telemetry.lastLocalRoundDurationMs != nil {
                    mirrorMeterStrip(telemetry)
                }

                // Keep the copy action reachable when the navigation bar is hidden.
                terminalContent
                    .foregroundStyle(Color(uiColor: settings.terminalTheme.palette.foreground.nativeColor))
                    .background(Color(uiColor: settings.terminalTheme.palette.background.nativeColor))
                    .overlay(alignment: .topTrailing) {
                        if hideNavigationBar, showCopyButton {
                            copyOverlayButton
                        }
                    }
            }
            .modifier(TerminalQuickActionOverlay(
                presentation: $quickActionPresentation,
                store: settings.quickPhrases,
                customButtonStore: settings.customButtons,
                phraseContext: phraseContext,
                sendPhrase: sendPhrase
            ))
            .modifier(TerminalVoiceInputOverlay(
                session: voiceSession, context: phraseContext,
                isSuspended: !canSendTerminalInput || inputSuspension.suspendsInput || textSnapshot != nil
                    || linkPresentation.suspendsTerminalInput || quickActionPresentation.isPresented,
                insert: insertVoiceTranscript
            ))
            .onChange(of: inputSuspension.invalidatesQuickActions || textSnapshot != nil || linkPresentation.suspendsTerminalInput) { _, suspended in
                if suspended, isActive {
                    // The parent toolbar owns dictation for embedded panes.
                    // A child sheet must invalidate that capture as well.
                    phraseInputRevision &+= 1
                    onTerminalInputQueued()
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if showsInputControls {
                    TerminalKeyboardBar(
                        voiceSession: voiceSession,
                        relayClient: relayClient,
                        clipboardPaste: $clipboardImagePaste,
                        isEnabled: isConnected && coordinator.isReadyForToolbarInput,
                        activeStreamToken: coordinator.toolbarInputToken,
                        contextProvider: terminalVoiceInputContext,
                        sendKey: sendExplicitToolbarKey,
                        phraseContext: phraseContext,
                        quickActionPresentation: $quickActionPresentation,
                        customButtonStore: settings.customButtons,
                        sendCustomButton: sendCustomButton
                    )
                }
            }
            .toolbar {
                if showCopyButton {
                    ToolbarItem(placement: .topBarTrailing) {
                        copyButton
                    }
                }
            }
        }

        var body: some View {
            primaryLayout
                .sheet(item: $textSnapshot, onDismiss: restoreTerminalInputAfterCopy) { snapshot in
                    TerminalTextCopyView(snapshot: snapshot)
                        .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(item: $notePasteConfirmation) { content in
                    notePasteSheet(content)
                        .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(item: $linkPresentation.item, onDismiss: linkDidDismiss) { item in
                    TerminalLinkSheet(url: item.url, isHostConnected: isConnected, openHostURL: openHostURLAction)
                        .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .confirmationDialog("File Reference", isPresented: .init(get: { fileLinkActions != nil }, set: {
                    if !$0 {
                        setFileLinkActions(nil)
                    }
                }), titleVisibility: .visible) {
                    if let selection = fileLinkActions, let openFileLink {
                        Button("Open in Files") {
                            guard isConnected, selection.binding == relayClient.workspaceInputState.binding(paneID: paneId) else { return }
                            openFileLink(.init(path: selection.path, paneID: paneId, hostID: hostId, prefersPreview: false))
                        }.disabled(!canOpenFileLinkActions)
                        if relayClient.hostSupportsIndependentResources {
                            Button("Open in New Files Tab") {
                                guard isConnected, selection.binding == relayClient.workspaceInputState.binding(paneID: paneId) else { return }
                                openFileLink(.init(path: selection.path, paneID: paneId, hostID: hostId, prefersPreview: false, opensNewTab: true))
                            }.disabled(!canOpenFileLinkActions)
                        }
                    }
                    Button("Cancel", role: .cancel) { setFileLinkActions(nil) }
                } message: {
                    Text(canOpenFileLinkActions ? (fileLinkActions?.path ?? "") : "The source terminal changed or disconnected. Open the link again.")
                }
                .alert("No Terminal Text", isPresented: .init(get: { showsEmptySnapshotAlert }, set: setEmptySnapshotAlert)) {
                    Button("OK", role: .cancel) { }
                } message: {
                    Text("The terminal buffer does not contain any text to copy.")
                }
                .alert("Paste Failed", isPresented: .init(
                    get: { coordinator.pasteError != nil },
                    set: {
                        if !$0 {
                            setPasteError(nil)
                        }
                    }
                )) {
                    Button("OK") { setPasteError(nil) }
                } message: {
                    Text(coordinator.pasteError ?? "")
                }
                .task(id: StreamTaskID(isConnected: isConnected, retryGeneration: streamRetryGeneration, inputBinding: relayClient.workspaceInputState.binding(paneID: paneId))) {
                    await synchronizeStreamingWithConnection()
                }
                .onAppear {
                    onInputPresentationChange(currentInputPresentation)
                    publishLinkOrAlertPresentation()
                    onCopyActionChange(coordinator.streamState == .streaming ? presentTextSnapshot : nil)
                    publishVoiceInputContextProvider()
                    onCursorNavigationCancellationChange { [weak coordinator] in
                        coordinator?.terminalState?.cancelCursorNavigation?()
                    }
                    onExternalInputSenderChange { [weak coordinator, relayClient] keys, immediately in
                        guard
                            let coordinator, coordinator.isReadyForToolbarInput,
                            relayClient.isHostConnected, !keys.isEmpty else { return false }
                        coordinator.terminalState?.prepareForExternalInput?()
                        coordinator.enqueueKeySend(keys: keys, relayClient: relayClient, immediately: immediately)
                        return true
                    }
                    onToolbarKeySenderChange { [weak coordinator, relayClient, paneId] key, expectedStreamToken in
                        guard
                            let coordinator, coordinator.isReadyForToolbarInput,
                            let currentToken = coordinator.toolbarInputToken,
                            relayClient.isHostConnected,
                            relayClient.workspaceInputState.binding(paneID: paneId) != .unavailable else { return nil }
                        if let expectedStreamToken, expectedStreamToken != currentToken {
                            return nil
                        }
                        let resolution = coordinator.terminalState?.resolveExplicitToolbarKey?(key)
                            ?? .init(keys: [key], didConsumeModifier: false, shouldSuppressRepeat: false)
                        if !resolution.keys.isEmpty {
                            coordinator.terminalState?.prepareForExternalInput?()
                            coordinator.enqueueKeySend(keys: resolution.keys, relayClient: relayClient, immediately: false)
                        }
                        return resolution
                    }
                    onToolbarInputTokenChange { [weak coordinator] in
                        coordinator?.toolbarInputToken
                    }
                    onTerminalInputReadinessChange { [weak coordinator] in
                        coordinator?.isReadyForToolbarInput == true
                    }
                }
                .onDisappear {
                    onInputPresentationChange(nil)
                    onViewportGridChange(nil)
                    onVoiceInputContextProviderChange(nil)
                    onCursorNavigationCancellationChange(nil)
                    onExternalInputSenderChange(nil)
                    onToolbarKeySenderChange(nil)
                    onToolbarInputTokenChange(nil)
                    onTerminalInputReadinessChange(nil)
                    onCopyActionChange(nil)
                    onCopyPresentationChange(false)
                    onLinkOrAlertPresentationChange(false)
                    coordinator.cancelPendingKeys()
                    Task { await stopStreaming() }
                }
                .onChange(of: voiceInputPaneMetadata) {
                    publishVoiceInputContextProvider()
                }
                .onChange(of: coordinator.pasteError != nil) {
                    publishLinkOrAlertPresentation()
                }
                .onChange(of: notePasteConfirmation != nil) {
                    publishLinkOrAlertPresentation()
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    let activeScene = phase == .active && isActive
                    coordinator.isSceneActive = activeScene
                    if !activeScene {
                        coordinator.cancelAllMomentumScroll()
                    }
                }
                .onChange(of: isActive, initial: true) { _, active in
                    let activeScene = scenePhase == .active && active
                    coordinator.isSceneActive = activeScene
                    if !activeScene {
                        coordinator.cancelAllMomentumScroll()
                    }
                    if !active {
                        linkPresentation.item = nil
                        notePasteConfirmation = nil
                    }
                }
                .onChange(of: currentInputPresentation) {
                    // A queued observer must not undo synchronous modal invalidation.
                    onInputPresentationChange(currentInputPresentation)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    // The viewport is final now. One deterministic scroll replaces
                    // the old uncancelled 350 ms tasks fired by keyboardWillShow.
                    coordinator.terminalState?.scrollToBottom?()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { _ in
                    keyboardIsTransitioning = true
                    coordinator.terminalState?.onKeyboardTransitionChange?(true)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)) { _ in
                    keyboardIsTransitioning = false
                    coordinator.terminalState?.onKeyboardTransitionChange?(false)
                }
                .onChange(of: coordinator.streamState) { _, newState in
                    if newState != .streaming {
                        presentedTerminal = nil
                    }
                    onCopyActionChange(newState == .streaming ? presentTextSnapshot : nil)
                    if
                        newState == .ended,
                        coordinator.shouldRetryUnexpectedEnd(isConnected: isConnected) {
                        streamRetryGeneration &+= 1
                    }
                }
                .onChange(of: presentationStatus, initial: true) { _, status in
                    onPresentationChange(status)
                }
                .onChange(of: preparationID) {
                    onPresentationChange(presentationStatus)
                }
                .onChange(of: coordinator.terminalTitle) { _, newTitle in
                    terminalTitle = newTitle
                }
                .onChange(of: coordinator.pendingClipboardContent) { _, newContent in
                    clipboardContent = newContent
                }
        }

        /// Thin meter strip showing the viewed session's live tokens · cost ·
        /// last-turn latency (issue #597, surface C).
        private func mirrorMeterStrip(_ telemetry: SessionTelemetry) -> some View {
            HStack(spacing: 8) {
                if telemetry.tokensUsed > 0 || telemetry.costUSD > 0 {
                    SessionMeterView(telemetry: telemetry)
                }
                if let latency = telemetry.lastTurnLatencyMs {
                    Text("· \(latency.latencyString)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if let duration = telemetry.lastLocalRoundDurationMs {
                    Text("Local round: \(duration.latencyString)")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(.bar)
        }

        private var copyButton: some View {
            Button(action: presentTextSnapshot) {
                Label("Copy Terminal Text", symbol: .docOnClipboard)
            }
            .disabled(coordinator.streamState != .streaming)
        }

        private var copyOverlayButton: some View {
            Button(action: presentTextSnapshot) {
                Symbols.docOnClipboard.image
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(minWidth: 44, minHeight: 44)
                    .ctrlxSurface(.floatingPanel, cornerRadius: CtrlxCornerRadius.sm)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.ctrlxPressable(pressedScale: 0.94))
            .accessibilityLabel("Copy Terminal Text")
            .disabled(coordinator.streamState != .streaming)
            .padding(8)
        }

        private func presentTextSnapshot() {
            guard !linkPresentation.suspendsTerminalInput else { return }
            guard let snapshot = coordinator.terminalState?.makeTextSnapshot?() else {
                setEmptySnapshotAlert(true)
                return
            }

            let presentation = terminalInputPresentation(isCopyPresented: false)
            restoresTerminalInputAfterCopy = showsInputControls && presentation.keyboardRequested
            isInteractive = false
            // Cancel a parent-owned pending Fit before resigning can emit
            // keyboard/layout notifications or a queued Host reply is handled.
            onInputPresentationChange(terminalInputPresentation(isCopyPresented: true))
            onCopyPresentationChange(true)

            // Sheet presentation does not reliably release the terminal's
            // UIKit first responder. Resign synchronously before changing the
            // presentation state; the effective-interactivity guard below
            // prevents a later SwiftUI update from activating it again.
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil,
                from: nil,
                for: nil
            )
            textSnapshot = snapshot
        }

        private func presentLink(_ url: URL) {
            guard
                isActive, !inputSuspension.suspendsInput, textSnapshot == nil,
                !quickActionPresentation.isPresented, linkPresentation.present(url) else { return }
            publishLinkOrAlertPresentation()
            onInputPresentationChange(currentInputPresentation)
            coordinator.terminalState?.cancelCursorNavigation?()
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
            )
        }

        private func linkDidDismiss() {
            linkPresentation.didDismiss()
            publishLinkOrAlertPresentation()
        }

        private func setFileLinkActions(_ actions: FileLinkActions?) {
            fileLinkActions = actions
            publishLinkOrAlertPresentation()
        }

        private func setEmptySnapshotAlert(_ presented: Bool) {
            showsEmptySnapshotAlert = presented
            publishLinkOrAlertPresentation()
        }

        private func setPasteError(_ message: String?) {
            coordinator.pasteError = message
            publishLinkOrAlertPresentation()
        }

        private func publishLinkOrAlertPresentation() {
            onLinkOrAlertPresentationChange(isLinkOrAlertPresented)
        }

        private func terminalVoiceInputContext() -> VoiceInputContextSnapshot? {
            VoiceInputContext.terminalSnapshot(
                pane: voiceInputPaneMetadata,
                terminalText: coordinator.voiceInputContext()
            )
        }

        private func publishVoiceInputContextProvider() {
            let coordinator = coordinator
            let metadata = voiceInputPaneMetadata
            onVoiceInputContextProviderChange { [weak coordinator] in
                VoiceInputContext.terminalSnapshot(
                    pane: metadata,
                    terminalText: coordinator?.voiceInputContext()
                )
            }
        }

        private func restoreTerminalInputAfterCopy() {
            onCopyPresentationChange(false)
            defer { restoresTerminalInputAfterCopy = false }
            guard restoresTerminalInputAfterCopy, isActive else { return }
            isInteractive = true
        }

        private var presentationStatus: TerminalPresentationStatus {
            switch coordinator.streamState {
            case .error: .failed(coordinator.error ?? "Could not open the Agent terminal.")
            case .ended: .failed("The Agent terminal stream ended. Try Open Agent again.")
            case .streaming:
                if let state = coordinator.terminalState, presentedTerminal === state {
                    .ready
                } else {
                    .preparing
                }
            case .idle,
                 .connecting: .preparing
            }
        }

        @ViewBuilder
        private var terminalContent: some View {
            switch coordinator.streamState {
            case .idle,
                 .connecting:
                ProgressView("Connecting to terminal...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .streaming:
                if let state = coordinator.terminalState {
                    // A presented sheet always wins over both toolbar and
                    // parent-controlled input. This prevents the underlying
                    // UIKit terminal from reclaiming first responder mid-sheet.
                    let inputPresentation = currentInputPresentation
                    TerminalStreamContainerView(
                        terminalState: state,
                        theme: settings.terminalTheme,
                        scrollingPluginID: scrollingPluginID,
                        codexQuestionID: codexQuestionID,
                        inputEnabled: inputPresentation.inputEnabled,
                        isSceneActive: scenePhase == .active && isActive,
                        mouseReportingEnabled: mouseReportingEnabled,
                        keyboardRequested: inputPresentation.keyboardRequested,
                        onKeyboardRequest: setKeyboardRequested,
                        keyboardIsTransitioning: keyboardIsTransitioning,
                        isViewportMeasurementSuspended: isViewportMeasurementSuspended,
                        questionExpansionEnabled: scenePhase == .active && isConnected && !inputSuspension.suspendsInput
                            && relayClient.hostSupportsCodexQuestionAcknowledgement
                            && !linkPresentation.suspendsTerminalInput
                            && coordinator.isReadyForToolbarInput && responseState?.request.isBlocking != true,
                        onExpandCodexQuestions: { count, completion in
                            guard isConnected, relayClient.isHostConnected else { return false }
                            return coordinator.enqueueCodexQuestionExpansion(count: count, questionID: codexQuestionID, relayClient: relayClient, onResult: completion)
                        },
                        inputSessionTokenProvider: { [weak coordinator] in
                            coordinator?.toolbarInputToken
                        },
                        onInput: { keys in
                            enqueueTerminalKeys(keys)
                        },
                        onRawInput: { data in
                            phraseInputRevision &+= 1
                            onTerminalInputQueued()
                            coordinator.enqueueRawInput(data: data, relayClient: relayClient)
                        },
                        onMomentumScrollInput: { data in
                            coordinator.enqueueMomentumScrollInput(data: data, relayClient: relayClient)
                        },
                        onCancelMomentumScroll: {
                            coordinator.cancelPendingMomentumScroll()
                        },
                        onCompositionStart: {
                            phraseInputRevision &+= 1
                            onTerminalInputQueued()
                        },
                        onPasteText: { text in
                            guard canSendTerminalInput, coordinator.isReadyForToolbarInput else { return }
                            guard text.utf8.count <= PasteTerminalText.maximumUTF8Bytes else {
                                setPasteError("Clipboard text exceeds 64 KiB.")
                                return
                            }
                            phraseInputRevision &+= 1
                            onTerminalInputQueued()
                            coordinator.enqueuePasteText(text, relayClient: relayClient)
                        },
                        onPasteImage: terminalImagePasteAction,
                        onPasteNote: requestNotePaste,
                        onPasteFailure: { setPasteError($0) },
                        onViewportGridChange: onViewportGridChange,
                        onKeyboardDismissed: onKeyboardDismissed,
                        onInitialPresentation: {
                            guard coordinator.terminalState === state else { return }
                            presentedTerminal = state
                        },
                        onOpenPath: openPathAction,
                        onFileLinkActions: { setFileLinkActions(.init(path: $0, binding: relayClient.workspaceInputState.binding(paneID: paneId))) },
                        onOpenURL: presentLink,
                        onSwitchWindow: isActive && !inputSuspension.suspendsInput && textSnapshot == nil
                            && !linkPresentation.suspendsTerminalInput && scenePhase == .active
                            ? onSwitchWindow : nil,
                        onWindowSwipeProgress: isActive && !inputSuspension.suspendsInput && textSnapshot == nil
                            && !linkPresentation.suspendsTerminalInput && scenePhase == .active
                            ? onWindowSwipeProgress : nil
                    )
                } else {
                    ProgressView("Initializing terminal...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

            case .ended:
                VStack(spacing: 16) {
                    ContentUnavailableView(
                        "Terminal Stream Ended",
                        symbol: .exclamationmarkTriangle,
                        description: "The pane still exists, but its terminal stream stopped."
                    )

                    Button("Reconnect") {
                        streamRetryGeneration &+= 1
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isConnected)
                }

            case .error:
                VStack(spacing: 16) {
                    ContentUnavailableView(
                        "Stream Error",
                        symbol: .exclamationmarkTriangle,
                        description: coordinator.error ?? "Unknown error"
                    )

                    Button("Retry") {
                        streamRetryGeneration &+= 1
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isConnected)
                }
            }
        }

        private var terminalImagePasteAction: (@MainActor (ClipboardImage?) -> Void)? {
            guard onPasteImage != nil || showsInputControls else { return nil }
            return { image in
                guard canSendTerminalInput, coordinator.isReadyForToolbarInput else { return }
                if let onPasteImage {
                    onPasteImage(image)
                } else if showsInputControls {
                    clipboardImagePaste = TerminalImagePasteRequest(paneId: paneId, image: image)
                }
            }
        }

        private func notePasteSheet(_ request: NotePasteRequest) -> RoomNotePasteConfirmation {
            RoomNotePasteConfirmation(content: request.content, send: {
                notePasteConfirmation = nil
                guard isActive, canSendTerminalInput, paneId == request.paneID, relayClient.hostConnectionEpoch == request.epoch, relayClient.workspaceInputState.binding(paneID: paneId) == request.binding else {
                    setPasteError("The source terminal changed. Paste the note again.")
                    return
                }
                enqueueNotePaste(request.content)
            }, cancel: { notePasteConfirmation = nil })
        }

        private func requestNotePaste(_ content: RoomNoteContent) {
            guard canSendTerminalInput, coordinator.isReadyForToolbarInput else { return }
            if settings.confirmImageUploads {
                notePasteConfirmation = .init(paneID: paneId, content: content, binding: relayClient.workspaceInputState.binding(paneID: paneId), epoch: relayClient.hostConnectionEpoch)
            } else {
                enqueueNotePaste(content)
            }
        }

        private func enqueueNotePaste(_ content: RoomNoteContent) {
            phraseInputRevision &+= 1
            onTerminalInputQueued()
            coordinator.enqueueNotePaste(content, relayClient: relayClient)
        }

        private func setKeyboardRequested(_ requested: Bool) {
            if showsInputControls {
                isInteractive = requested
            } else {
                onKeyboardRequest?(requested)
            }
        }

        private var canSendTerminalInput: Bool {
            isConnected && coordinator.streamState == .streaming
        }

        private var inputSuspension: TerminalInputSuspension {
            TerminalInputSuspension(
                external: isInputSuspended,
                quickActionEditor: isQuickActionInputSuspended || quickActionPresentation.suspendsTerminalInput
            )
        }

        private var currentInputPresentation: TerminalInputPresentation.State {
            terminalInputPresentation(isCopyPresented: textSnapshot != nil)
        }

        private func terminalInputPresentation(
            isCopyPresented: Bool
        ) -> TerminalInputPresentation.State {
            TerminalInputPresentation.resolve(
                keyboardRequested: showsInputControls ? isInteractive : parentKeyboardRequested,
                isActive: isActive,
                isCopyPresented: isCopyPresented,
                isInputSuspended: inputSuspension.suspendsInput
                    || linkPresentation.suspendsTerminalInput
            )
        }

        @discardableResult
        private func sendExplicitToolbarKey(
            _ key: TmuxKey,
            expectedTarget: TerminalToolbarKeyTarget? = nil
        ) -> TerminalToolbarKeySendResult {
            let liveTarget = TerminalToolbarKeyTarget(
                hostID: hostId,
                paneID: paneId,
                inputBinding: relayClient.workspaceInputState.binding(paneID: paneId),
                streamToken: coordinator.toolbarInputToken
            )
            return TerminalToolbarKeyDispatch.send(
                key,
                expectedTarget: expectedTarget,
                isHostConnected: canSendTerminalInput && coordinator.isReadyForToolbarInput,
                liveTarget: liveTarget,
                cancelVoiceIfEscape: { voiceSession.cancelIfPresented() || onCancelVoiceInput() },
                deliver: { key, expectedStreamToken in
                    guard
                        coordinator.isReadyForToolbarInput,
                        let currentToken = coordinator.toolbarInputToken,
                        expectedStreamToken == nil || expectedStreamToken == currentToken else { return nil }
                    let resolution = coordinator.terminalState?.resolveExplicitToolbarKey?(key)
                        ?? .init(keys: [key], didConsumeModifier: false, shouldSuppressRepeat: false)
                    if !resolution.keys.isEmpty {
                        coordinator.terminalState?.prepareForExternalInput?()
                        enqueueTerminalKeys(resolution.keys)
                    }
                    return resolution
                }
            )
        }

        private func insertVoiceTranscript(_ text: String) -> Bool {
            guard
                phraseContext.canSend, canSendTerminalInput, !inputSuspension.suspendsInput, textSnapshot == nil,
                !linkPresentation.suspendsTerminalInput, !quickActionPresentation.isPresented else { return false }
            coordinator.terminalState?.prepareForExternalInput?()
            enqueueTerminalKeys([.text(text)])
            return true
        }

        private func enqueueTerminalKeys(_ keys: [TmuxKey]) {
            if keys == [.escape], voiceSession.cancelIfPresented() || onCancelVoiceInput() {
                return
            }
            guard canSendTerminalInput, !keys.isEmpty else { return }
            phraseInputRevision &+= 1
            onTerminalInputQueued()
            coordinator.enqueueKeySend(keys: keys, relayClient: relayClient)
        }

        private var phraseContext: TerminalPhraseContext {
            TerminalPhraseContext(
                hostID: hostId, paneID: paneId, inputRevision: phraseInputRevision,
                isConnected: isConnected,
                isInputAvailable: scenePhase == .active && isActive && coordinator.isReadyForToolbarInput,
                hasBlockingForm: responseState?.request.isBlocking == true
            )
        }

        private func sendPhrase(_ request: TerminalPhraseRequest) -> Bool {
            guard request.isValid(in: phraseContext, savedPhrases: settings.quickPhrases.phrases) else { return false }
            coordinator.terminalState?.prepareForExternalInput?()
            phraseInputRevision &+= 1
            onTerminalInputQueued()
            coordinator.enqueueKeySend(keys: request.phrase.keys, relayClient: relayClient, immediately: true)
            return true
        }

        private func sendCustomButton(_ request: TerminalCustomButtonRequest) -> Bool {
            guard
                !inputSuspension.suspendsInput,
                request.isValid(in: phraseContext, savedButtons: settings.customButtons.currentButtons()) else { return false }
            coordinator.terminalState?.prepareForExternalInput?()
            let keys = request.button.action.keys
            phraseInputRevision &+= 1
            onTerminalInputQueued()
            coordinator.enqueueKeySend(keys: keys, relayClient: relayClient, immediately: true)
            return true
        }

        // MARK: - Streaming

        private func synchronizeStreamingWithConnection() async {
            guard isConnected, relayClient.workspaceInputState.binding(paneID: paneId) != .unavailable else {
                coordinator.prepareForReconnect()
                return
            }

            await startStreaming()
        }

        private func startStreaming() async {
            let inputBinding = relayClient.workspaceInputState.binding(paneID: paneId)
            var startMode = coordinator.nextStartMode()

            // One retry handles a command response lost during an otherwise
            // successful reconnect. WebSocket reconnection remains responsible
            // for longer outages; this loop must never become an infinite poll.
            for attempt in 0..<2 {
                guard !Task.isCancelled, relayClient.isHostConnected else {
                    coordinator.prepareForReconnect()
                    return
                }

                let previousLeaseId = coordinator.activeLeaseId
                let leaseId = UUID()
                let streamSessionId = coordinator.beginAttempt(leaseId: leaseId)
                let currentCoordinator = coordinator
                let currentPaneId = paneId

                // Install the handler before sending commands. The host sends the
                // initial state before its start response, so registering later can
                // lose the only complete screen snapshot.
                let handlerRegistrationId = relayClient.registerTerminalStreamHandler(
                    for: currentPaneId
                ) { message in
                    guard
                        currentCoordinator.streamSessionId == streamSessionId,
                        message.matchesLease(leaseId, requiresLease: relayClient.workspaceInputState.supportsStreamIdentity) else { return }
                    currentCoordinator.handleStreamMessage(message)
                }
                coordinator.setHandlerRegistrationId(handlerRegistrationId)

                if startMode == .replaceExisting, let previousLeaseId {
                    _ = await relayClient.sendCommand(
                        StopTerminalStream(leaseId: previousLeaseId),
                        paneId: paneId
                    )

                    guard
                        !Task.isCancelled,
                        relayClient.isHostConnected,
                        coordinator.streamSessionId == streamSessionId
                    else {
                        coordinator.prepareForReconnect()
                        return
                    }
                }

                coordinator.willSendStartRequest()
                let result = await relayClient.sendCommand(
                    StartTerminalStream(leaseId: leaseId),
                    paneId: paneId,
                    inputBinding: inputBinding
                )

                guard coordinator.streamSessionId == streamSessionId else { return }

                switch result {
                case .success:
                    // A Stage 16 host sends every bootstrap byte before this
                    // response. Keep the terminal offscreen until both events
                    // have arrived, matching the macOS viewer.
                    coordinator.receiveStartAcknowledgement()
                    switch TerminalStreamRecoveryPolicy.resolveSuccessfulStart(
                        hasInitialState: coordinator.hasInitialState,
                        canRetry: attempt == 0
                    ) {
                    case .ready:
                        coordinator.revealTerminalIfReady()
                        return
                    case .retryReplacement:
                        startMode = .replaceExisting
                        continue
                    case .failMissingInitialState:
                        coordinator.fail(MissingInitialStateError())
                        return
                    }

                case let .failure(error):
                    guard !Task.isCancelled, relayClient.isHostConnected else {
                        coordinator.prepareForReconnect()
                        return
                    }

                    if attempt == 0 {
                        startMode = .replaceExisting
                        do {
                            try await Task.sleep(for: .milliseconds(500))
                        } catch {
                            return
                        }
                        continue
                    }

                    coordinator.fail(error)
                }
            }
        }

        private struct MissingInitialStateError: LocalizedError {
            var errorDescription: String? {
                "The host accepted the terminal stream, but did not send its initial state."
            }
        }

        private func stopStreaming() async {
            let leaseId = coordinator.endStreaming()
            if let registrationId = coordinator.takeHandlerRegistrationId() {
                relayClient.unregisterTerminalStreamHandler(
                    for: paneId,
                    registrationId: registrationId
                )
            }

            guard let leaseId, isConnected else { return }
            _ = await relayClient.sendCommand(
                StopTerminalStream(leaseId: leaseId),
                paneId: paneId
            )
        }

        private struct StreamTaskID: Equatable {
            let isConnected: Bool
            let retryGeneration: Int
            let inputBinding: ViewerWorkspaceInputBinding
        }
    }

    // MARK: - Stream Coordinator

    /// Observable class that manages stream state.
    /// Uses a session ID to prevent stale callbacks from processing messages.
    @Observable
    @MainActor
    final class StreamCoordinator {
        let paneId: String
        let fontName: String
        let fontSize: CGFloat

        var streamState: StreamState = .idle
        var terminalState: TerminalState?
        var terminalTitle: String?
        var error: String?
        var pasteError: String?

        /// Latest clipboard content received from the host via OSC 52.
        /// The parent view checks focus state before applying to UIPasteboard.
        var pendingClipboardContent: String?

        /// Unique identifier for the current streaming session.
        /// Set when streaming starts, cleared when streaming stops.
        /// Prevents race conditions where old callbacks process messages meant for new sessions.
        var streamSessionId: UUID?

        /// Unique token for the current ready toolbar-input session.
        /// Cleared to `nil` whenever the stream stops, reconnects, fails, or begins
        /// an atomic reset, and rotated to a fresh `UUID` whenever streaming becomes
        /// ready or applies a reset (P1-3).
        private(set) var toolbarInputToken: UUID?

        /// Lease currently authorized to own the host stream for this view.
        private(set) var activeLeaseId: UUID?

        /// Token proving ownership of the relay client's per-pane callback.
        private var handlerRegistrationId: UUID?

        @ObservationIgnored private var stabilityTask: Task<Void, Never>?

        @ObservationIgnored private var keystrokeDebouncer: KeystrokeDebouncer?

        @ObservationIgnored var isSceneActive = true

        @ObservationIgnored private var bootstrapPolicy = TerminalStreamBootstrapPolicy()
        @ObservationIgnored private var bootstrapBuffer = TerminalStreamBootstrapBuffer()
        @ObservationIgnored private var bootstrapAccumulator = TerminalStreamSnapshotAccumulator()
        @ObservationIgnored private var recoveryPolicy = TerminalStreamRecoveryPolicy()
        @ObservationIgnored private var resetAccumulator = TerminalStreamSnapshotAccumulator()
        /// Command availability must refresh when an atomic reset starts/ends,
        /// even while streamState stays .streaming throughout the reset.
        private var pendingResetState: TerminalStreamMessage.InitialState?

        private var bootstrapDimensions: (width: Int, height: Int)?
        private var bootstrapScrollbackLineLimit = TerminalScrollbackPolicy.defaultLineLimit

        init(paneId: String, fontName: String, fontSize: CGFloat) {
            self.paneId = paneId
            self.fontName = fontName
            self.fontSize = fontSize
        }

        /// Cancel any in-flight key-send chain.
        func cancelPendingKeys() {
            terminalState?.cancelAccessoryRepeat?()
            terminalState?.cancelCursorNavigation?()
            terminalState?.cancelQuestionCheck?()
            keystrokeDebouncer?.cancelAll()
            keystrokeDebouncer = nil
        }

        func voiceInputContext() -> String? {
            terminalState?.makeVoiceInputContext?()
        }

        var isReadyForToolbarInput: Bool {
            streamState == .streaming && terminalState != nil && pendingResetState == nil
        }

        func nextStartMode() -> TerminalStreamRecoveryPolicy.StartMode {
            recoveryPolicy.nextStartMode()
        }

        func shouldRetryUnexpectedEnd(isConnected: Bool) -> Bool {
            recoveryPolicy.shouldRetryUnexpectedEnd(isConnected: isConnected)
        }

        var hasInitialState: Bool {
            bootstrapPolicy.hasInitialState
        }

        func willSendStartRequest() {
            bootstrapPolicy.willSendStartRequest()
        }

        func receiveStartAcknowledgement() {
            bootstrapPolicy.receiveStartAcknowledgement()
        }

        /// Starts a fresh attempt and invalidates callbacks from every earlier
        /// attempt. Old terminal contents are discarded because output emitted
        /// while disconnected cannot be safely replayed as incremental chunks.
        func beginAttempt(leaseId: UUID) -> UUID {
            cancelPendingKeys()
            stabilityTask?.cancel()
            bootstrapPolicy.beginAttempt()
            bootstrapBuffer.reset()
            bootstrapAccumulator.cancel()
            cancelPendingReset()
            bootstrapDimensions = nil
            bootstrapScrollbackLineLimit = TerminalScrollbackPolicy.defaultLineLimit
            let id = UUID()
            streamSessionId = id
            activeLeaseId = leaseId
            toolbarInputToken = nil
            streamState = .connecting
            terminalState = nil
            error = nil
            return id
        }

        func prepareForReconnect() {
            cancelPendingKeys()
            stabilityTask?.cancel()
            bootstrapPolicy.beginAttempt()
            bootstrapBuffer.reset()
            bootstrapAccumulator.cancel()
            cancelPendingReset()
            bootstrapDimensions = nil
            bootstrapScrollbackLineLimit = TerminalScrollbackPolicy.defaultLineLimit
            streamSessionId = nil
            toolbarInputToken = nil
            streamState = .connecting
            terminalState = nil
            error = nil
        }

        func fail(_ error: Error) {
            bootstrapPolicy.beginAttempt()
            bootstrapBuffer.reset()
            bootstrapAccumulator.cancel()
            cancelPendingReset()
            bootstrapDimensions = nil
            bootstrapScrollbackLineLimit = TerminalScrollbackPolicy.defaultLineLimit
            toolbarInputToken = nil
            terminalState?.cancelAccessoryRepeat?()
            streamState = .error
            self.error = error.localizedDescription
        }

        /// Returns the exact lease this view may need to balance with a Stop.
        func endStreaming() -> UUID? {
            cancelPendingKeys()
            stabilityTask?.cancel()
            bootstrapPolicy.beginAttempt()
            bootstrapBuffer.reset()
            bootstrapAccumulator.cancel()
            cancelPendingReset()
            bootstrapDimensions = nil
            bootstrapScrollbackLineLimit = TerminalScrollbackPolicy.defaultLineLimit
            streamSessionId = nil
            toolbarInputToken = nil
            defer { activeLeaseId = nil }
            return recoveryPolicy.hasRequestedStream ? activeLeaseId : nil
        }

        func setHandlerRegistrationId(_ id: UUID) {
            handlerRegistrationId = id
        }

        func takeHandlerRegistrationId() -> UUID? {
            defer { handlerRegistrationId = nil }
            return handlerRegistrationId
        }

        /// Accumulates rapid keystrokes and flushes them as a single command after a short delay.
        func enqueueKeySend(
            keys: [TmuxKey], relayClient: ViewerRelayClient, immediately: Bool = false
        ) {
            terminalState?.cancelCursorNavigation?()
            terminalState?.cancelQuestionCheck?()
            if keystrokeDebouncer == nil {
                keystrokeDebouncer = makeInputQueue(relayClient: relayClient)
            }
            if immediately {
                keystrokeDebouncer?.enqueueImmediately(keys)
            } else {
                keystrokeDebouncer?.enqueue(keys)
            }
        }

        /// Forwards raw bytes (e.g., SGR mouse escape sequences) to the host via the relay.
        /// Routes through the same debouncer as keystrokes so order is preserved with
        /// any in-flight typed input.
        func enqueueRawInput(data: Data, relayClient: ViewerRelayClient) {
            terminalState?.cancelCursorNavigation?()
            terminalState?.cancelQuestionCheck?()
            if keystrokeDebouncer == nil {
                keystrokeDebouncer = makeInputQueue(relayClient: relayClient)
            }
            keystrokeDebouncer?.enqueueRawInput(data)
        }

        func enqueueMomentumScrollInput(data: Data, relayClient: ViewerRelayClient) {
            guard isSceneActive else { return }
            if keystrokeDebouncer == nil {
                keystrokeDebouncer = makeInputQueue(relayClient: relayClient)
            }
            keystrokeDebouncer?.enqueueMomentumScrollInput(data)
        }

        func cancelPendingMomentumScroll() {
            keystrokeDebouncer?.cancelPendingMomentumScroll()
        }

        func cancelAllMomentumScroll() {
            terminalState?.cancelMouseScroll?()
            keystrokeDebouncer?.cancelPendingMomentumScroll()
        }

        func enqueueCodexQuestionExpansion(count: Int, questionID: String?, relayClient: ViewerRelayClient, onResult: @escaping @MainActor (Bool) -> Void) -> Bool {
            guard isReadyForToolbarInput else { return false }
            if keystrokeDebouncer == nil {
                keystrokeDebouncer = makeInputQueue(relayClient: relayClient)
            }
            keystrokeDebouncer?.enqueueCodexQuestionExpansion(expectedCount: count, expectedQuestionID: questionID, onResult: onResult)
            return true
        }

        func enqueuePasteText(_ text: String, relayClient: ViewerRelayClient) {
            terminalState?.cancelCursorNavigation?()
            terminalState?.cancelQuestionCheck?()
            if keystrokeDebouncer == nil {
                keystrokeDebouncer = makeInputQueue(relayClient: relayClient)
            }
            keystrokeDebouncer?.enqueuePasteText(text)
        }

        func enqueueNotePaste(_ content: RoomNoteContent, relayClient: ViewerRelayClient) {
            terminalState?.cancelCursorNavigation?()
            terminalState?.cancelQuestionCheck?()
            if keystrokeDebouncer == nil {
                keystrokeDebouncer = makeInputQueue(relayClient: relayClient)
            }
            keystrokeDebouncer?.enqueueRoomNote(content)
        }

        private func makeInputQueue(relayClient: ViewerRelayClient) -> KeystrokeDebouncer {
            let debouncer = KeystrokeDebouncer(paneId: paneId, relayClient: relayClient) { [weak self] error in
                self?.pasteError = error
            }
            debouncer.shouldSendMomentumScroll = { [weak self, weak relayClient] in
                guard let self, let relayClient else { return false }
                return UIApplication.shared.applicationState == .active
                    && self.isSceneActive
                    && self.isReadyForToolbarInput
                    && relayClient.isHostConnected
            }
            return debouncer
        }

        func handleStreamMessage(_ message: TerminalStreamMessage) {
            switch message.updateType {
            case let .initialState(initial):
                guard let content = initial.content else { return }
                let expectedByteCount = validSnapshotByteCount(
                    initial.contentByteCount,
                    initialContent: content
                )
                guard
                    bootstrapPolicy.receiveInitialState(
                        snapshotIsComplete: expectedByteCount == nil
                    ) else { return }

                bootstrapDimensions = (initial.width, initial.height)
                bootstrapScrollbackLineLimit = TerminalScrollbackPolicy.normalizedLineLimit(
                    initial.scrollbackLineLimit ?? TerminalScrollbackPolicy.defaultLineLimit
                )
                bootstrapBuffer.appendDimensions(cols: initial.width, rows: initial.height)
                if let expectedByteCount {
                    beginBootstrapSnapshot(
                        expectedByteCount: expectedByteCount,
                        initialContent: content
                    )
                } else {
                    bootstrapBuffer.appendData(content)
                }
                revealTerminalIfReady()

            case let .resetState(snapshot):
                guard let content = snapshot.content else { return }
                let scrollbackLineLimit = TerminalScrollbackPolicy.normalizedLineLimit(
                    snapshot.scrollbackLineLimit ?? TerminalScrollbackPolicy.defaultLineLimit
                )
                if streamState == .streaming {
                    if !beginAtomicReset(snapshot, initialContent: content) {
                        applyReset(
                            snapshot,
                            content: content,
                            scrollbackLineLimit: scrollbackLineLimit
                        )
                    }
                } else if bootstrapPolicy.hasInitialState {
                    // A high-water resync is authoritative. Drop bootstrap bytes
                    // that precede it, then preserve later live bytes in order.
                    bootstrapBuffer.reset()
                    bootstrapDimensions = (snapshot.width, snapshot.height)
                    bootstrapScrollbackLineLimit = scrollbackLineLimit
                    bootstrapBuffer.appendDimensions(cols: snapshot.width, rows: snapshot.height)
                    if
                        let expectedByteCount = validSnapshotByteCount(
                            snapshot.contentByteCount,
                            initialContent: content
                        ) {
                        bootstrapPolicy.expectSnapshotCompletion()
                        beginBootstrapSnapshot(
                            expectedByteCount: expectedByteCount,
                            initialContent: content
                        )
                    } else {
                        bootstrapAccumulator.cancel()
                        bootstrapPolicy.receiveSnapshotCompletion()
                        bootstrapBuffer.appendData(content)
                    }
                }

            case let .dataChunk(chunk):
                guard bootstrapPolicy.hasInitialState, let data = chunk.data else { return }
                if bootstrapAccumulator.isCollecting {
                    if let completion = bootstrapAccumulator.append(data) {
                        completeBootstrapSnapshot(completion)
                    }
                    return
                }
                if pendingResetState != nil {
                    if let completion = resetAccumulator.append(data) {
                        completeAtomicReset(completion)
                    }
                    return
                }
                if streamState == .streaming {
                    terminalState?.feed(data)
                } else {
                    bootstrapBuffer.appendData(data)
                }

            case let .dimensionChange(dims):
                guard bootstrapPolicy.hasInitialState else { return }
                if streamState == .streaming {
                    terminalState?.resize(width: dims.width, height: dims.height)
                } else {
                    bootstrapBuffer.appendDimensions(cols: dims.width, rows: dims.height)
                }

            case let .titleChange(change):
                terminalTitle = change.title

            case .notification:
                // Terminal notifications are not displayed on iOS yet
                break

            case let .clipboardUpdate(update):
                pendingClipboardContent = update.content

            case .streamEnd:
                // Only process streamEnd if we're actually streaming.
                // Ignore if we're still connecting - this can happen when the host restarts
                // a stale stream (stops old, starts new) and the streamEnd from the old
                // stream arrives before our new initialState.
                guard streamState == .streaming else { return }
                cancelPendingReset()
                toolbarInputToken = nil
                terminalState?.cancelAccessoryRepeat?()
                streamState = .ended
            }
        }

        private func validSnapshotByteCount(
            _ advertisedByteCount: Int?,
            initialContent: Data
        ) -> Int? {
            guard
                let advertisedByteCount,
                advertisedByteCount >= initialContent.count
            else { return nil }
            return advertisedByteCount
        }

        private func beginBootstrapSnapshot(
            expectedByteCount: Int,
            initialContent: Data
        ) {
            if let completion = bootstrapAccumulator.begin(expectedByteCount: expectedByteCount) {
                completeBootstrapSnapshot(completion)
            } else if
                !initialContent.isEmpty,
                let completion = bootstrapAccumulator.append(initialContent) {
                completeBootstrapSnapshot(completion)
            }
        }

        private func completeBootstrapSnapshot(
            _ completion: TerminalStreamSnapshotAccumulator.Completion
        ) {
            bootstrapBuffer.appendData(completion.content)
            bootstrapBuffer.appendData(completion.remainder)
            bootstrapPolicy.receiveSnapshotCompletion()
            revealTerminalIfReady()
        }

        /// Starts a reset transaction when the Host advertises its byte
        /// boundary. Older Hosts omit the count and retain the legacy immediate
        /// behavior so mixed-version pairs stay usable.
        private func beginAtomicReset(
            _ snapshot: TerminalStreamMessage.InitialState,
            initialContent: Data
        ) -> Bool {
            guard
                let expectedByteCount = validSnapshotByteCount(
                    snapshot.contentByteCount,
                    initialContent: initialContent
                )
            else {
                cancelPendingReset()
                return false
            }

            pendingResetState = snapshot
            toolbarInputToken = nil
            terminalState?.cancelAccessoryRepeat?()
            if let completion = resetAccumulator.begin(expectedByteCount: expectedByteCount) {
                completeAtomicReset(completion)
            } else if
                !initialContent.isEmpty,
                let completion = resetAccumulator.append(initialContent) {
                completeAtomicReset(completion)
            }
            return true
        }

        private func completeAtomicReset(
            _ completion: TerminalStreamSnapshotAccumulator.Completion
        ) {
            guard let snapshot = pendingResetState else { return }
            pendingResetState = nil
            let scrollbackLineLimit = TerminalScrollbackPolicy.normalizedLineLimit(
                snapshot.scrollbackLineLimit ?? TerminalScrollbackPolicy.defaultLineLimit
            )
            applyReset(
                snapshot,
                content: completion.content,
                scrollbackLineLimit: scrollbackLineLimit
            )
            if !completion.remainder.isEmpty {
                terminalState?.feed(completion.remainder)
            }
        }

        private func applyReset(
            _ snapshot: TerminalStreamMessage.InitialState,
            content: Data,
            scrollbackLineLimit: Int
        ) {
            terminalState?.replace(
                width: snapshot.width,
                height: snapshot.height,
                content: content,
                scrollbackLineLimit: scrollbackLineLimit
            )
            if isReadyForToolbarInput {
                toolbarInputToken = UUID()
            }
        }

        private func cancelPendingReset() {
            pendingResetState = nil
            resetAccumulator.cancel()
        }

        func revealTerminalIfReady() {
            guard
                bootstrapPolicy.isReady,
                streamState != .streaming,
                let bootstrapDimensions
            else { return }

            let state = TerminalState(
                width: bootstrapDimensions.width,
                height: bootstrapDimensions.height,
                fontName: fontName,
                fontSize: fontSize,
                scrollbackLineLimit: bootstrapScrollbackLineLimit
            )
            state.stageInitialEvents(bootstrapBuffer.takeEvents())
            terminalState = state
            streamState = .streaming
            toolbarInputToken = UUID()
            scheduleStableRecoveryReset()
        }

        private func scheduleStableRecoveryReset() {
            stabilityTask?.cancel()
            guard let streamSessionId else { return }
            stabilityTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .seconds(15))
                } catch {
                    return
                }
                guard
                    let self,
                    self.streamSessionId == streamSessionId,
                    self.streamState == .streaming
                else { return }
                self.recoveryPolicy.markStreamingStable()
            }
        }
    }

    // MARK: - Stream State

    enum StreamState {
        case idle
        case connecting
        case streaming
        case ended
        case error
    }

    // MARK: - Terminal State

    /// Manages the terminal state for the streaming view.
    @Observable
    @MainActor
    final class TerminalState {
        private(set) var width: Int
        private(set) var height: Int
        let fontName: String
        let fontSize: CGFloat
        private(set) var scrollbackLineLimit: Int

        /// Bootstrap events retained until the UIKit terminal is wired.
        /// Keeping dimensions between data events preserves terminal parsing
        /// order when the host pane changes size during startup.
        private var pendingInitialEvents: [TerminalStreamBootstrapBuffer.Event] = []
        private var pendingDimensions: (width: Int, height: Int)?

        /// Callback to feed data to the terminal view
        var onData: ((Data) -> Void)?

        /// Callback to atomically reset the existing UIKit terminal instance.
        var onReset: ((Int, Int, Int, Data) -> Void)?

        /// Call after wiring data and resize callbacks to replay the complete
        /// bootstrap into the still-offscreen UIKit terminal.
        func flushPendingContent() {
            guard !pendingInitialEvents.isEmpty, let onData else { return }
            let events = pendingInitialEvents
            pendingInitialEvents = []
            pendingDimensions = nil

            for event in events {
                switch event {
                case let .dimensions(cols, rows):
                    width = cols
                    height = rows
                    onResize?(cols, rows)
                case let .data(data):
                    onData(data)
                }
            }
        }

        /// Callback when dimensions change
        var onResize: ((Int, Int) -> Void)?

        var onKeyboardTransitionChange: ((Bool) -> Void)?

        /// Scrolls the terminal to the bottom. Set by UIKit side, callable from SwiftUI.
        var scrollToBottom: (() -> Void)?

        /// Captures the local SwiftTerm buffer without a host or relay request.
        var makeTextSnapshot: (() -> TerminalTextSnapshot?)?
        var makeVoiceInputContext: (() -> String?)?

        var cancelAccessoryRepeat: (() -> Void)?
        var cancelCursorNavigation: (() -> Void)?
        var cancelQuestionCheck: (() -> Void)?
        var cancelMouseScroll: (() -> Void)?
        var prepareForExternalInput: (() -> Void)?
        var resolveExplicitToolbarKey: ((TmuxKey) -> InteractiveTerminalView.ToolbarKeyResolution)?

        init(
            width: Int,
            height: Int,
            fontName: String,
            fontSize: CGFloat,
            scrollbackLineLimit: Int = TerminalScrollbackPolicy.defaultLineLimit
        ) {
            self.width = width
            self.height = height
            self.fontName = fontName
            self.fontSize = fontSize
            self.scrollbackLineLimit = TerminalScrollbackPolicy.normalizedLineLimit(scrollbackLineLimit)
        }

        func stageInitialEvents(_ events: [TerminalStreamBootstrapBuffer.Event]) {
            pendingInitialEvents = events
            pendingDimensions = events.reversed().lazy.compactMap { event in
                if case let .dimensions(cols, rows) = event {
                    return (cols, rows)
                }
                return nil
            }.first
        }

        func feed(_ data: Data) {
            if let onData {
                onData(data)
            } else {
                pendingInitialEvents.append(.data(data))
            }
        }

        func replace(width: Int, height: Int, content: Data, scrollbackLineLimit: Int) {
            self.width = width
            self.height = height
            self.scrollbackLineLimit = TerminalScrollbackPolicy.normalizedLineLimit(scrollbackLineLimit)
            pendingInitialEvents = []
            pendingDimensions = nil
            if let onReset {
                onReset(width, height, self.scrollbackLineLimit, content)
            } else {
                pendingInitialEvents = [
                    .dimensions(cols: width, rows: height),
                    .data(content),
                ]
                pendingDimensions = (width, height)
            }
        }

        func resize(width: Int, height: Int) {
            let current = pendingDimensions ?? (self.width, self.height)
            guard current.width != width || current.height != height else { return }
            if let onResize {
                self.width = width
                self.height = height
                onResize(width, height)
            } else {
                pendingInitialEvents.append(.dimensions(cols: width, rows: height))
                pendingDimensions = (width, height)
            }
        }
    }

    // MARK: - Terminal Container View

    /// UIKit container for the streaming terminal.
    ///
    /// Uses `InteractiveTerminalView` which keeps its shortcut accessory available
    /// independently from the software keyboard.
    struct TerminalStreamContainerView: UIViewRepresentable {
        let terminalState: TerminalState
        let theme: TerminalTheme
        let scrollingPluginID: String?
        let codexQuestionID: String?

        /// Whether this terminal owns the input accessory and accepts input.
        let inputEnabled: Bool
        var isSceneActive = true
        var mouseReportingEnabled = false

        /// Whether the software keyboard should be visible below the accessory.
        let keyboardRequested: Bool
        let onKeyboardRequest: (@MainActor (Bool) -> Void)?
        let keyboardIsTransitioning: Bool
        var isViewportMeasurementSuspended = false

        let questionExpansionEnabled: Bool
        let onExpandCodexQuestions: @MainActor (Int, @escaping @MainActor (Bool) -> Void) -> Bool
        var inputSessionTokenProvider: (@MainActor () -> UUID?)?

        /// Callback when user types (keys are ready for relay transmission)
        let onInput: @MainActor ([TmuxKey]) -> Void

        /// Callback for raw escape sequences (e.g., SGR mouse events) ready for relay transmission
        let onRawInput: @MainActor (Data) -> Void
        var onMomentumScrollInput: (@MainActor (Data) -> Void)?
        var onCancelMomentumScroll: (@MainActor () -> Void)?
        let onCompositionStart: @MainActor () -> Void
        let onPasteText: @MainActor (String) -> Void
        let onPasteImage: (@MainActor (ClipboardImage?) -> Void)?
        var onPasteNote: (@MainActor (RoomNoteContent) -> Void)?
        var onPasteFailure: (@MainActor (String) -> Void)?
        let onViewportGridChange: @MainActor (TerminalViewportSizing.Grid?) -> Void
        var onKeyboardDismissed: @MainActor () -> Void = { }
        let onInitialPresentation: @MainActor () -> Void

        var onOpenPath: (@MainActor (String) -> Void)?
        var onFileLinkActions: (@MainActor (String) -> Void)?
        var onOpenURL: (@MainActor (URL) -> Void)?
        var onSwitchWindow: (@MainActor (TerminalWindowSwipePolicy.Direction) -> Void)?
        var onWindowSwipeProgress: (@MainActor (CGFloat, TerminalWindowSwipePolicy.Direction?, CGFloat) -> Void)?

        func makeUIView(context: Context) -> UIScrollView {
            // Calculate cell size using FontMetrics (matches SwiftTerm's computeFontDimensions)
            let cellSize = FontMetrics.calculateCellSize(
                fontName: terminalState.fontName,
                fontSize: terminalState.fontSize
            )

            let exactWidth = CGFloat(terminalState.width) * cellSize.width + FontMetrics.horizontalBuffer
            let exactHeight = CGFloat(terminalState.height) * cellSize.height

            // Create font
            let font = UIFont(name: terminalState.fontName, size: terminalState.fontSize)
                ?? UIFont.monospacedSystemFont(ofSize: terminalState.fontSize, weight: .regular)

            // Create interactive terminal view
            let initialFrame = CGRect(x: 0, y: 0, width: exactWidth, height: exactHeight)
            let terminalView = InteractiveTerminalView(frame: initialFrame, font: font)
            terminalView.changeScrollback(terminalState.scrollbackLineLimit)
            terminalView.translatesAutoresizingMaskIntoConstraints = false

            // Configure terminal
            terminalView.applyTheme(theme)
            terminalView.isSceneActive = isSceneActive
            terminalView.allowMouseReporting = mouseReportingEnabled
            terminalView.isScrollEnabled = true
            terminalView.inputAssistantItem.leadingBarButtonGroups = []
            terminalView.inputAssistantItem.trailingBarButtonGroups = []

            // Wire up input callback
            terminalView.inputSessionTokenProvider = inputSessionTokenProvider
            terminalView.onInput = onInput
            context.coordinator.onKeyboardRequest = onKeyboardRequest
            terminalView.onKeyboardRequest = onKeyboardRequest.map { _ in
                { [weak coordinator = context.coordinator] requested in
                    coordinator?.requestKeyboard(requested)
                }
            }
            terminalView.onRawInput = onRawInput
            terminalView.onMomentumScrollInput = onMomentumScrollInput
            terminalView.onCancelMomentumScroll = onCancelMomentumScroll
            terminalView.onCompositionStart = onCompositionStart
            terminalView.onPasteText = onPasteText
            terminalView.onPasteImage = onPasteImage
            terminalView.onPasteNote = onPasteNote
            terminalView.onPasteFailure = onPasteFailure
            terminalView.onOpenPath = onOpenPath
            terminalView.onFileLinkActions = onFileLinkActions
            terminalView.onOpenURL = onOpenURL
            terminalView.onExpandCodexQuestions = onExpandCodexQuestions
            terminalView.codexQuestionID = codexQuestionID
            terminalView.questionExpansionEnabled = questionExpansionEnabled
            terminalView.scrollingPluginID = scrollingPluginID

            // Create an outer scroll view and a passive canvas. The canvas may
            // grow to fill the phone, but the SwiftTerm view itself must always
            // retain the Host's exact pixel dimensions; resizing the terminal
            // renderer to fill the viewport silently changes its rows/columns.
            let scrollView = BottomAnchoredTerminalScrollView()
            scrollView.backgroundColor = theme.palette.background.nativeColor
            scrollView.showsHorizontalScrollIndicator = true
            scrollView.showsVerticalScrollIndicator = false
            scrollView.alwaysBounceVertical = false
            scrollView.alwaysBounceHorizontal = false
            // Lock to one axis once a drag direction is established so a
            // horizontal scroll can't accidentally start scrolling vertically
            // when the user's finger drifts off-axis mid-pan. Diagonal initial
            // drags fall through to the coordinator's stricter mouse-mode lock.
            scrollView.isDirectionalLockEnabled = true
            scrollView.delegate = context.coordinator
            context.coordinator.outerScrollView = scrollView

            let canvasView = UIView()
            canvasView.backgroundColor = theme.palette.background.nativeColor
            context.coordinator.canvasView = canvasView
            canvasView.translatesAutoresizingMaskIntoConstraints = false
            scrollView.addSubview(canvasView)
            canvasView.addSubview(terminalView)

            // Let our mouse-mode pan win over tall-terminal vertical scrolling.
            terminalView.attachOuterScrollPanGesture(scrollView.panGestureRecognizer)
            terminalView.attachInputProxy(to: scrollView)

            let widthConstraint = terminalView.widthAnchor.constraint(equalToConstant: exactWidth)
            let heightConstraint = terminalView.heightAnchor.constraint(equalToConstant: exactHeight)

            let canvasMatchesViewportWidth = canvasView.widthAnchor.constraint(
                equalTo: scrollView.frameLayoutGuide.widthAnchor
            )
            canvasMatchesViewportWidth.priority = .defaultHigh
            let canvasMatchesTerminalWidth = canvasView.widthAnchor.constraint(
                equalTo: terminalView.widthAnchor
            )
            canvasMatchesTerminalWidth.priority = .defaultHigh
            let canvasMatchesViewportHeight = canvasView.heightAnchor.constraint(
                equalTo: scrollView.frameLayoutGuide.heightAnchor
            )
            canvasMatchesViewportHeight.priority = .defaultHigh
            let canvasMatchesTerminalHeight = canvasView.heightAnchor.constraint(
                equalTo: terminalView.heightAnchor
            )
            canvasMatchesTerminalHeight.priority = .defaultHigh

            NSLayoutConstraint.activate([
                canvasView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
                canvasView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
                canvasView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
                canvasView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
                canvasView.widthAnchor.constraint(greaterThanOrEqualTo: scrollView.frameLayoutGuide.widthAnchor),
                canvasView.heightAnchor.constraint(greaterThanOrEqualTo: scrollView.frameLayoutGuide.heightAnchor),
                canvasView.widthAnchor.constraint(greaterThanOrEqualTo: terminalView.widthAnchor),
                canvasView.heightAnchor.constraint(greaterThanOrEqualTo: terminalView.heightAnchor),
                canvasMatchesViewportWidth,
                canvasMatchesTerminalWidth,
                canvasMatchesViewportHeight,
                canvasMatchesTerminalHeight,
                terminalView.leadingAnchor.constraint(equalTo: canvasView.leadingAnchor),
                terminalView.trailingAnchor.constraint(lessThanOrEqualTo: canvasView.trailingAnchor),
                terminalView.topAnchor.constraint(greaterThanOrEqualTo: canvasView.topAnchor),
                terminalView.bottomAnchor.constraint(equalTo: canvasView.bottomAnchor),
                widthConstraint,
                heightConstraint,
            ])

            // Store references
            context.coordinator.terminalView = terminalView
            context.coordinator.terminalState = terminalState
            context.coordinator.cellSize = cellSize
            context.coordinator.widthConstraint = widthConstraint
            context.coordinator.heightConstraint = heightConstraint
            context.coordinator.onViewportGridChange = onViewportGridChange
            context.coordinator.onKeyboardDismissed = onKeyboardDismissed
            context.coordinator.onInitialPresentation = onInitialPresentation
            let windowSwipe = TerminalWindowSwipeGesture(viewport: scrollView, terminal: terminalView)
            windowSwipe.onSwitchWindow = onSwitchWindow
            windowSwipe.onProgress = onWindowSwipeProgress
            context.coordinator.windowSwipe = windowSwipe
            scrollView.addGestureRecognizer(TerminalSelectionNavigationGuard(terminal: terminalView))
            scrollView.cursorTop = { [weak terminalView, weak scrollView] in
                guard let terminalView, let scrollView, let rect = terminalView.liveCursorRect else { return nil }
                return terminalView.convert(rect, to: scrollView).minY
            }
            scrollView.isInputPresentationReady = { [weak terminalView] in
                terminalView?.isInputPresentationReady == true
            }
            scrollView.isSelectionActive = { [weak terminalView] in
                terminalView?.selectionActive == true
            }
            scrollView.onViewportChange = { [weak coordinator = context.coordinator] size in
                coordinator?.reportViewport(size)
            }
            context.coordinator.setViewportMeasurementSuspended(isViewportMeasurementSuspended)
            terminalView.onInputPresentationChange = { [weak scrollView] in
                scrollView?.setNeedsLayout()
            }
            scrollView.setKeyboardTransitioning(keyboardIsTransitioning)
            terminalState.onKeyboardTransitionChange = { [weak scrollView, weak coordinator = context.coordinator] transitioning in
                scrollView?.setKeyboardTransitioning(transitioning)
                // The transparent input view keeps the accessory/responder,
                // so hiding the software keyboard need not emit didHide.
                if !transitioning, let requested = coordinator?.terminalView?.keyboardRequested {
                    coordinator?.keyboardTransitionDidFinish(keyboardRequested: requested)
                }
            }

            // Wire up data callbacks
            terminalState.onData = { [weak coordinator = context.coordinator] data in
                coordinator?.enqueue(data)
            }
            terminalState.onReset = { [weak coordinator = context.coordinator] width, height, lineLimit, data in
                coordinator?.replace(
                    width: width,
                    height: height,
                    scrollbackLineLimit: lineLimit,
                    content: data
                )
            }
            terminalState.onResize = { [weak coordinator = context.coordinator] newWidth, newHeight in
                coordinator?.resizeAfterPendingFeed(width: newWidth, height: newHeight)
            }

            // Show live scrollback and keep its cursor visible through native
            // viewport changes. Fullscreen applications retain bottom anchoring.
            terminalState.scrollToBottom = { [weak terminalView, weak scrollView] in
                guard let terminalView else { return }
                // Inner: scroll SwiftTerm's scrollback to bottom
                terminalView.scrollToBottom()
                // Outer: keep the cursor/prompt visible through the next real
                // UIKit layout, including safe-area and keyboard changes.
                scrollView?.requestScrollToBottom()
            }

            // Parse the complete bootstrap before returning the native view.
            // UIKit cannot display intermediate terminal states while makeUIView
            // is still executing, which removes the visible replay/flicker.
            terminalState.flushPendingContent()
            context.coordinator.flushPendingFeedNow()

            terminalState.makeTextSnapshot = { [weak terminalView] in
                terminalView?.makeTextSnapshot()
            }
            terminalState.makeVoiceInputContext = { [weak terminalView] in
                guard let terminalView else { return nil }
                return VoiceInputContext.recentTerminalText(terminalView.getTerminal())
            }
            terminalState.cancelAccessoryRepeat = { [weak terminalView] in
                terminalView?.ctrlxAccessory?.cancelRepeat()
            }
            terminalState.cancelCursorNavigation = { [weak terminalView] in
                terminalView?.cancelCursorNavigation()
            }
            terminalState.cancelQuestionCheck = { [weak terminalView] in
                terminalView?.cancelQuestionCheck()
            }
            terminalState.cancelMouseScroll = { [weak terminalView] in
                terminalView?.cancelMouseScroll()
            }
            terminalState.prepareForExternalInput = { [weak terminalView] in
                terminalView?.prepareForExternalInput()
            }
            terminalState.resolveExplicitToolbarKey = { [weak terminalView] key in
                terminalView?.resolveExplicitToolbarKey(key)
                    ?? .init(keys: [key], didConsumeModifier: false, shouldSuppressRepeat: false)
            }

            // Record input intent and request the initial native tail reveal.
            // Focus is deferred; the bottom anchor follows later inset changes.
            context.coordinator.finishInitialPresentation(
                scrollView: scrollView,
                inputEnabled: inputEnabled,
                keyboardRequested: keyboardRequested
            )

            return scrollView
        }

        func updateUIView(_ scrollView: UIScrollView, context: Context) {
            guard let terminalView = context.coordinator.terminalView else { return }

            terminalView.applyTheme(theme)
            terminalView.isSceneActive = isSceneActive
            terminalView.allowMouseReporting = mouseReportingEnabled
            scrollView.backgroundColor = theme.palette.background.nativeColor
            context.coordinator.canvasView?.backgroundColor = theme.palette.background.nativeColor

            // A UIViewRepresentable may outlive many value-type SwiftUI views.
            // Refresh callbacks on every update so the native terminal never
            // sends through the host or pane state captured by its
            // first render.
            terminalView.inputSessionTokenProvider = inputSessionTokenProvider
            terminalView.onInput = onInput
            context.coordinator.onKeyboardRequest = onKeyboardRequest
            terminalView.onKeyboardRequest = onKeyboardRequest.map { _ in
                { [weak coordinator = context.coordinator] requested in
                    coordinator?.requestKeyboard(requested)
                }
            }
            terminalView.onRawInput = onRawInput
            terminalView.onMomentumScrollInput = onMomentumScrollInput
            terminalView.onCancelMomentumScroll = onCancelMomentumScroll
            terminalView.onCompositionStart = onCompositionStart
            terminalView.onPasteText = onPasteText
            terminalView.onPasteImage = onPasteImage
            terminalView.onPasteNote = onPasteNote
            terminalView.onPasteFailure = onPasteFailure
            terminalView.onOpenPath = onOpenPath
            terminalView.onFileLinkActions = onFileLinkActions
            terminalView.onOpenURL = onOpenURL
            terminalView.onExpandCodexQuestions = onExpandCodexQuestions
            terminalView.codexQuestionID = codexQuestionID
            terminalView.questionExpansionEnabled = questionExpansionEnabled
            terminalView.scrollingPluginID = scrollingPluginID
            context.coordinator.onViewportGridChange = onViewportGridChange
            context.coordinator.onKeyboardDismissed = onKeyboardDismissed
            context.coordinator.onInitialPresentation = onInitialPresentation
            context.coordinator.windowSwipe?.onSwitchWindow = onSwitchWindow
            context.coordinator.windowSwipe?.onProgress = onWindowSwipeProgress
            context.coordinator.setViewportMeasurementSuspended(isViewportMeasurementSuspended)
            (scrollView as? BottomAnchoredTerminalScrollView)?.setKeyboardTransitioning(keyboardIsTransitioning)

            context.coordinator.updateInteraction(
                inputEnabled: inputEnabled,
                keyboardRequested: keyboardRequested
            )
        }

        func makeCoordinator() -> Coordinator {
            Coordinator()
        }

        static func dismantleUIView(_ uiView: UIScrollView, coordinator: Coordinator) {
            coordinator.viewportReportTask?.cancel()
            coordinator.presentationTask?.cancel()
            coordinator.windowSwipe?.onSwitchWindow = nil
            coordinator.windowSwipe?.onProgress = nil
            coordinator.terminalView?.onOpenURL = nil
            coordinator.terminalView?.onOpenPath = nil
            coordinator.terminalView?.onFileLinkActions = nil
            coordinator.terminalView?.onKeyboardRequest = nil
            coordinator.keyboardDismissalFit.cancel()
            coordinator.terminalView?.invalidateInput()
        }

        @MainActor
        final class Coordinator: NSObject, UIScrollViewDelegate {
            var terminalView: InteractiveTerminalView?
            weak var terminalState: TerminalState?
            weak var outerScrollView: BottomAnchoredTerminalScrollView?
            weak var canvasView: UIView?
            var windowSwipe: TerminalWindowSwipeGesture?
            var cellSize: CGSize = .zero
            var widthConstraint: NSLayoutConstraint?
            var heightConstraint: NSLayoutConstraint?
            var onViewportGridChange: (@MainActor (TerminalViewportSizing.Grid?) -> Void)?
            var onKeyboardRequest: (@MainActor (Bool) -> Void)?
            var onKeyboardDismissed: (@MainActor () -> Void)?
            var keyboardDismissalFit = TerminalKeyboardDismissalFit()
            var onInitialPresentation: (@MainActor () -> Void)?
            private(set) var presentationTask: Task<Void, Never>?
            private var isViewportMeasurementSuspended = false
            private var reportedGrid: TerminalViewportSizing.Grid?
            private var pendingGrid: TerminalViewportSizing.Grid?
            private(set) var viewportReportTask: Task<Void, Never>?

            func requestKeyboard(_ requested: Bool) {
                keyboardDismissalFit.requestKeyboard(requested)
                onKeyboardRequest?(requested)
            }

            func keyboardTransitionDidFinish(keyboardRequested: Bool) {
                guard !keyboardRequested, keyboardDismissalFit.keyboardDidHide() else { return }
                resetViewportMeasurement()
            }

            func setViewportMeasurementSuspended(_ suspended: Bool) {
                guard isViewportMeasurementSuspended != suspended else { return }
                isViewportMeasurementSuspended = suspended
                resetViewportMeasurement()
            }

            private func resetViewportMeasurement() {
                // Drop queued measurements and report again even if the grid is unchanged.
                viewportReportTask?.cancel()
                viewportReportTask = nil
                pendingGrid = nil
                reportedGrid = nil
                outerScrollView?.setNeedsLayout()
            }

            func reportViewport(_ size: CGSize?) {
                guard !isViewportMeasurementSuspended else { return }
                let grid = size.flatMap { TerminalViewportSizing.grid(viewport: $0, cellSize: cellSize) }
                guard grid != pendingGrid else { return }
                pendingGrid = grid
                viewportReportTask?.cancel()
                viewportReportTask = Task { @MainActor [weak self] in
                    // Native layout may run inside a SwiftUI update. Publish
                    // only its latest measurement outside that update.
                    await Task.yield()
                    guard let self, !Task.isCancelled else { return }
                    viewportReportTask = nil
                    guard pendingGrid != reportedGrid else { return }
                    reportedGrid = pendingGrid
                    onViewportGridChange?(reportedGrid)
                    if keyboardDismissalFit.consumeIfReady(hasViewport: reportedGrid != nil) {
                        onKeyboardDismissed?()
                    }
                }
            }

            /// Remote mouse scrolling locks Y for this drag and its momentum.
            /// Local selection/history keeps ownership even if output clears it.
            private var dragInitialOffsetY: CGFloat?

            private lazy var feedCoalescer = TerminalFeedCoalescer(
                id: "ios:\(ObjectIdentifier(self))"
            ) { [weak self] data in
                guard let terminalView = self?.terminalView else { return }
                terminalView.feedTerminalData([UInt8](data)[...])
            }

            func enqueue(_ data: Data) {
                feedCoalescer.enqueue(data)
            }

            func flushPendingFeedNow() {
                feedCoalescer.flushPendingNow()
            }

            func replace(width: Int, height: Int, scrollbackLineLimit: Int, content: Data) {
                terminalView?.cancelCursorNavigation()
                terminalView?.cancelQuestionCheck()
                feedCoalescer.replace(with: content) { [weak self] in
                    self?.terminalView?.resetTerminal()
                    self?.terminalView?.changeScrollback(scrollbackLineLimit)
                    self?.handleResize(width: width, height: height)
                }
                terminalView?.scrollToBottom()
                outerScrollView?.requestScrollToBottom()
                terminalView?.setNeedsLayout()
                if let terminalView {
                    terminalView.setNeedsDisplay(terminalView.bounds)
                }
            }

            func handleResize(width: Int, height: Int) {
                guard let terminalView else { return }
                let terminal = terminalView.getTerminal()
                if terminal.cols != width || terminal.rows != height {
                    // Replay selected output at its original dimensions before reflow.
                    terminalView.clearSelection()
                }
                terminalView.cancelCursorNavigation()
                terminalView.cancelQuestionCheck()

                // Constraints update the outer geometry on the next layout
                // pass. Resize SwiftTerm now so following bootstrap bytes are
                // parsed with the dimensions that preceded them on the wire.
                // SwiftTerm also synchronizes its native scroll offset after
                // that layout, even when these rows/columns already match. Do
                // not resize again or force history to the tail from layout.
                terminalView.getTerminal().resize(cols: width, rows: height)

                let newWidth = CGFloat(width) * cellSize.width + FontMetrics.horizontalBuffer
                widthConstraint?.constant = newWidth

                let newHeight = CGFloat(height) * cellSize.height
                heightConstraint?.constant = newHeight
            }

            /// A dimension message is ordered relative to terminal bytes. Drain
            /// earlier bytes before applying the new geometry.
            func resizeAfterPendingFeed(width: Int, height: Int) {
                feedCoalescer.flushPendingNow()
                handleResize(width: width, height: height)
            }

            func finishInitialPresentation(
                scrollView: BottomAnchoredTerminalScrollView,
                inputEnabled: Bool,
                keyboardRequested: Bool
            ) {
                updateInteraction(
                    inputEnabled: inputEnabled,
                    keyboardRequested: keyboardRequested
                )

                // Focus is applied asynchronously outside SwiftUI's update.
                // The native bottom anchor follows the later accessory/inset
                // change, independently of this one-time initial tail reveal.
                scrollView.requestInitialTailPresentation { [weak self, weak terminalView] in
                    terminalView?.presentCurrentTail()
                    // Report only after the bootstrapped native view has real
                    // window bounds, and never mutate SwiftUI during layout.
                    self?.presentationTask = Task { @MainActor [weak self] in
                        await Task.yield()
                        guard let self, !Task.isCancelled else { return }
                        presentationTask = nil
                        onInitialPresentation?()
                    }
                }
            }

            func updateInteraction(inputEnabled: Bool, keyboardRequested: Bool) {
                let input = TerminalInputPresentation.State(inputEnabled: inputEnabled, keyboardRequested: keyboardRequested)
                if !input.allowsKeyboardDismissalFit {
                    keyboardDismissalFit.cancel()
                }
                terminalView?.updateInput(
                    isEnabled: inputEnabled,
                    keyboardRequested: keyboardRequested
                )
            }

            func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
                terminalView?.cancelQuestionCheck()
                dragInitialOffsetY = terminalView?.usesRemoteMouseScrolling == true ? scrollView.contentOffset.y : nil
                (scrollView as? BottomAnchoredTerminalScrollView)?.userWillBeginScrolling()
            }

            func scrollViewDidScroll(_ scrollView: UIScrollView) {
                guard
                    scrollView.isDragging || scrollView.isDecelerating,
                    let initialY = dragInitialOffsetY,
                    scrollView.contentOffset.y != initialY
                else { return }
                scrollView.contentOffset.y = initialY
            }

            func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
                dragInitialOffsetY = nil
                (scrollView as? BottomAnchoredTerminalScrollView)?.userDidEndScrolling()
                terminalView?.scheduleQuestionCheck()
            }

            func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
                if !decelerate {
                    dragInitialOffsetY = nil
                    (scrollView as? BottomAnchoredTerminalScrollView)?.userDidEndScrolling()
                    terminalView?.scheduleQuestionCheck()
                }
            }
        }
    }

    /// Keep the live cursor visible across automatic viewport changes; TUIs
    /// without a normal-screen cursor retain bottom anchoring. A user drag wins.
    final class BottomAnchoredTerminalScrollView: UIScrollView {
        private var anchorPolicy = TerminalBottomAnchorPolicy()
        private var initialPresentationPolicy = TerminalInitialTailPresentationPolicy()
        private var initialTailPresentation: (() -> Void)?
        var cursorTop: (() -> CGFloat?)?
        var isInputPresentationReady: (() -> Bool)?
        var isSelectionActive: (() -> Bool)?
        var onViewportChange: ((CGSize?) -> Void)?
        private var keyboardIsTransitioning = false

        func setKeyboardTransitioning(_ transitioning: Bool) {
            guard keyboardIsTransitioning != transitioning else { return }
            keyboardIsTransitioning = transitioning
            if transitioning {
                onViewportChange?(nil)
            }
            setNeedsLayout()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            setNeedsLayout()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            anchorToBottomIfNeeded()
        }

        override func adjustedContentInsetDidChange() {
            super.adjustedContentInsetDidChange()
            anchorToBottomIfNeeded()
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()

            if
                initialPresentationPolicy.consumeIfReady(
                    isAttachedToWindow: window != nil,
                    hasUsableBounds: bounds.width > 0 && bounds.height > 0
                ) {
                let presentation = initialTailPresentation
                initialTailPresentation = nil
                presentation?()
            }

            anchorToBottomIfNeeded()
            // Fit must not consume geometry from before deferred focus or a
            // keyboard/accessory transition. Inactive panes need no responder.
            guard
                window != nil, !keyboardIsTransitioning,
                isInputPresentationReady?() == true else {
                onViewportChange?(nil)
                return
            }
            var visible = bounds.inset(by: adjustedContentInset)
            let keyboard = keyboardLayoutGuide.layoutFrame
            if keyboard.height > 0, visible.intersects(keyboard) {
                visible.size.height = max(0, keyboard.minY - visible.minY)
            }
            onViewportChange?(visible.size)
        }

        func requestInitialTailPresentation(_ presentation: @escaping () -> Void) {
            initialTailPresentation = presentation
            initialPresentationPolicy.request()
            requestScrollToBottom()
        }

        override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
            super.setContentOffset(contentOffset, animated: animated)
            // SwiftTerm's selection edge auto-scroll moves the outer scroll view
            // programmatically without triggering UIScrollViewDelegate drag hooks.
            // Sync the bottom-anchor policy so later layout passes preserve that offset.
            if isSelectionActive?() == true {
                anchorPolicy.userDidEndScrolling(
                    currentOffset: Double(self.contentOffset.y),
                    maximumOffset: Double(bottomOffset)
                )
            }
        }

        private func anchorToBottomIfNeeded() {
            guard isSelectionActive?() != true else { return }
            guard
                let targetOffset = anchorPolicy.targetOffset(
                    maximumOffset: Double(bottomOffset),
                    cursorTop: cursorTop?().map { Double($0) },
                    topInset: Double(adjustedContentInset.top)
                ) else {
                return
            }
            let targetY = CGFloat(targetOffset)
            guard abs(contentOffset.y - targetY) > CGFloat(TerminalBottomAnchorPolicy.tolerance) else {
                return
            }
            contentOffset.y = targetY
        }

        func requestScrollToBottom() {
            anchorPolicy.requestScrollToBottom()
            setNeedsLayout()
            if window != nil, bounds.width > 0, bounds.height > 0 {
                anchorToBottomIfNeeded()
            }
        }

        func userWillBeginScrolling() {
            anchorPolicy.userWillBeginScrolling()
        }

        func userDidEndScrolling() {
            anchorPolicy.userDidEndScrolling(
                currentOffset: Double(contentOffset.y),
                maximumOffset: Double(bottomOffset)
            )
        }

        /// UIScrollView offsets include automatically adjusted safe-area and
        /// keyboard insets. Ignoring them leaves the last terminal rows hidden
        /// even when the raw content-size calculation appears to be at bottom.
        private var bottomOffset: CGFloat {
            max(
                -adjustedContentInset.top,
                contentSize.height - bounds.height + adjustedContentInset.bottom
            )
        }
    }

    // MARK: - Preview

    #Preview("Live Terminal") {
        let settings = IOSSettings()
        NavigationStack {
            LiveTerminalView(
                paneId: "%1",
                hostId: "preview",
                responseState: .init(get: { nil }, set: { _ in }),
                terminalTitle: .init(get: { nil }, set: { _ in }),
                isConnected: true,
                settings: settings,
                submitResponse: { _ in true }
            )
        }
        .environment(ViewerRelayClient())
        .environment(settings)
    }
#endif
