#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    /// Shared by the SwiftUI input controls and the native shortcut accessory.
    enum TerminalInputControlMetrics {
        static let buttonHeight: CGFloat = 32
        static let buttonWidth: CGFloat = 44
    }

    /// Result of attempting to send one explicit single key from `TerminalKeyboardBar`.
    enum TerminalToolbarKeySendResult: Equatable {
        /// Key was delivered to the bound target and ordinary auto-repeat may continue.
        case sentAllowRepeat
        /// Key consumed or dropped a sticky modifier (A2); stop repeating until release.
        case sentStopRepeat
        /// Send was rejected (target changed, disconnected, pane not ready, or voice cancelled);
        /// stop repeating immediately so recovery cannot replay stale keys (P1-3).
        case rejected
    }

    /// Exact target identity captured when a repeating toolbar key press starts (P1-3).
    struct TerminalToolbarKeyTarget: Equatable {
        let hostID: String
        let paneID: String?
        let inputBinding: ViewerWorkspaceInputBinding?
        let streamToken: UUID?

        /// Validates that this live target is ready for input and still matches the
        /// exact target/stream session captured when a repeating press started (P1-3).
        func canSend(expectedTarget: Self?) -> Bool {
            guard
                paneID != nil,
                let inputBinding,
                inputBinding != .unavailable,
                streamToken != nil else {
                return false
            }
            if let expectedTarget {
                return self == expectedTarget
            }
            return true
        }
    }

    /// Shared dispatch and target-session guard used by both `WindowLayoutView` and
    /// standalone `LiveTerminalView` explicit single-key toolbar buttons (P1-3).
    enum TerminalToolbarKeyDispatch {
        @MainActor
        static func send(
            _ key: TmuxKey,
            expectedTarget: TerminalToolbarKeyTarget?,
            isHostConnected: Bool,
            liveTarget: TerminalToolbarKeyTarget,
            cancelVoiceIfEscape: () -> Bool,
            deliver: (TmuxKey, UUID?) -> InteractiveTerminalView.ToolbarKeyResolution?,
            onSentKeys: () -> Void = { }
        ) -> TerminalToolbarKeySendResult {
            if key == .escape, cancelVoiceIfEscape() {
                return .rejected
            }
            guard isHostConnected, liveTarget.canSend(expectedTarget: expectedTarget) else {
                return .rejected
            }
            let expectedToken = expectedTarget?.streamToken ?? liveTarget.streamToken
            guard let resolution = deliver(key, expectedToken) else {
                return .rejected
            }
            if !resolution.keys.isEmpty {
                onSentKeys()
            }
            return resolution.shouldSuppressRepeat ? .sentStopRepeat : .sentAllowRepeat
        }
    }

    /// A dedicated terminal-input control that stays outside terminal content.
    struct TerminalKeyboardBar: View {
        @Environment(IOSShareInbox.self) private var shareInbox
        @Environment(IOSSettings.self) private var settings
        @State private var shareReceiverID = UUID()
        @State private var sendFeedbackTrigger = 0
        let voiceSession: TerminalVoiceInputSession
        let relayClient: ViewerRelayClient
        @Binding var clipboardPaste: TerminalImagePasteRequest?
        let isEnabled: Bool
        let activeStreamToken: UUID?
        var contextProvider: TerminalVoiceInputContextProvider = { nil }
        /// Sends one explicit single key press, optionally verifying that the active
        /// target still matches `expectedTarget` captured when a hold began (P1-3).
        let sendKey: (TmuxKey, TerminalToolbarKeyTarget?) -> TerminalToolbarKeySendResult
        let phraseContext: TerminalPhraseContext
        @Binding var quickActionPresentation: TerminalQuickActionPresentation
        let customButtonStore: TerminalCustomButtonStore
        let sendCustomButton: (TerminalCustomButtonRequest) -> Bool
        var agentCommandContext: AgentCommandContext? = nil
        var agentPluginID: String? = nil
        var agentPane: WorkspacePaneIdentity? = nil
        var onAttachmentPresentationChange: @MainActor (Bool) -> Void = { _ in }

        /// Editing disables terminal keystrokes, not the panel toggles.
        private var terminalInputEnabled: Bool {
            isEnabled && !quickActionPresentation.suspendsTerminalInput
        }

        var currentTarget: TerminalToolbarKeyTarget {
            let paneID = phraseContext.target.paneID
            let binding = paneID.map { relayClient.workspaceInputState.binding(paneID: $0) }
            return TerminalToolbarKeyTarget(
                hostID: phraseContext.target.hostID,
                paneID: paneID,
                inputBinding: binding,
                streamToken: activeStreamToken
            )
        }

        var body: some View {
            VStack(spacing: 4) {
                if agentPluginID != nil, !shareInbox.photos.isEmpty {
                    Button("Add \(min(5, shareInbox.photos.count)) Shared Photo(s) to This Agent") {
                        shareInbox.requestPhotos(for: phraseContext, receiverID: shareReceiverID)
                    }
                    .font(.callout)
                    .disabled(!terminalInputEnabled || !phraseContext.canSend || quickActionPresentation.isPresented
                        || shareInbox.isDiscarding || shareInbox.photosBusy || shareInbox.photoRequest != nil)
                    .accessibilityIdentifier("attach-shared-photos")
                }
                HStack(spacing: 4) {
                    // Keep Send visible even on narrow screens or large text sizes.
                    ScrollView(.horizontal) {
                        inputControls
                            .padding(.trailing, 10)
                    }
                    .scrollIndicators(.hidden)
                    .mask(
                        HStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 14)
                        }
                    )
                    .fixedSize(horizontal: false, vertical: true)

                    Button(action: sendReturn) {
                        Text("Send")
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .terminalInputControlStyle()
                            .terminalInputHitTarget()
                    }
                    .buttonStyle(.ctrlxPill)
                    .disabled(!terminalInputEnabled)
                    .opacity(terminalInputEnabled ? 1 : 0.4)
                    .sensoryFeedback(.impact(weight: .light), trigger: sendFeedbackTrigger)
                    .accessibilityLabel("Send Return")
                    .accessibilityIdentifier("terminal-return-control")
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            .padding(.vertical, 1)
            .ctrlxSurface(.chromeBar)
            .overlay(alignment: .top) {
                Divider()
            }
            .onChange(of: phraseContext.target) { previous, _ in shareInbox.cancelPhotoRequest(for: previous, receiverID: shareReceiverID) }
            .onChange(of: phraseContext.inputRevision) { shareInbox.cancelPhotoRequest(for: phraseContext.target, receiverID: shareReceiverID) }
            .onDisappear { shareInbox.cancelPhotoRequest(for: phraseContext.target, receiverID: shareReceiverID) }
        }

        private var inputControls: some View {
            HStack(spacing: 4) {
                ImageUploadToolbarButton(
                    paneId: terminalInputEnabled && !quickActionPresentation.isPresented ? phraseContext.target.paneID : nil,
                    relayClient: relayClient,
                    clipboardPaste: $clipboardPaste,
                    sharedContext: agentPluginID == nil ? nil : phraseContext,
                    shareReceiverID: shareReceiverID,
                    onAttachmentPresentationChange: onAttachmentPresentationChange
                )

                TerminalVoiceInputButton(
                    session: voiceSession, context: phraseContext,
                    isDisabled: !terminalInputEnabled || quickActionPresentation.isPresented,
                    showsLabel: false,
                    usesControlStyle: true,
                    contextProvider: contextProvider
                )
                .id(phraseContext.target)

                TerminalQuickPhraseButton(
                    context: phraseContext,
                    presentation: $quickActionPresentation
                )

                TerminalAgentCommandButton(
                    context: agentCommandContext,
                    terminalContext: phraseContext,
                    presentation: $quickActionPresentation
                )

                RepeatingTerminalKeyButton(
                    title: "←",
                    key: .left,
                    accessibilityLabel: "Move Left",
                    accessibilityIdentifier: "terminal-left-control",
                    isEnabled: terminalInputEnabled,
                    target: currentTarget,
                    sendKey: sendKey
                )

                RepeatingTerminalKeyButton(
                    title: "→",
                    key: .right,
                    accessibilityLabel: "Move Right",
                    accessibilityIdentifier: "terminal-right-control",
                    isEnabled: terminalInputEnabled,
                    target: currentTarget,
                    sendKey: sendKey
                )

                if agentPluginID != nil {
                    Button(action: sendSpace) {
                        Text("␣")
                            .terminalInputControlStyle()
                            .terminalInputHitTarget()
                    }
                    .buttonStyle(.ctrlxPill)
                    .disabled(!terminalInputEnabled)
                    .opacity(terminalInputEnabled ? 1 : 0.4)
                    .accessibilityLabel("Space")
                    .accessibilityHint("Insert a space without sending")
                    .accessibilityIdentifier("terminal-space-control")
                }

                RepeatingTerminalKeyButton(
                    title: "⌫",
                    key: .backspace,
                    accessibilityLabel: "Delete",
                    accessibilityIdentifier: "terminal-delete-control",
                    isEnabled: terminalInputEnabled,
                    target: currentTarget,
                    sendKey: sendKey
                )

                Button(action: sendEscape) {
                    Text("esc")
                        .terminalInputControlStyle()
                        .terminalInputHitTarget()
                }
                .buttonStyle(.ctrlxPill)
                .disabled(!terminalInputEnabled)
                .opacity(terminalInputEnabled ? 1 : 0.4)
                .accessibilityLabel("Escape")
                .accessibilityIdentifier("terminal-escape-control")

                Button(action: sendDollar) {
                    Text("$")
                        .terminalInputControlStyle()
                        .terminalInputHitTarget()
                }
                .buttonStyle(.ctrlxPill)
                .disabled(!terminalInputEnabled)
                .opacity(terminalInputEnabled ? 1 : 0.4)
                .accessibilityLabel("Dollar Sign")
                .accessibilityIdentifier("terminal-dollar-control")

                if let agentPluginID {
                    TerminalAgentModelButton(
                        context: phraseContext,
                        pluginID: agentPluginID,
                        pane: agentPane,
                        presentation: $quickActionPresentation
                    )
                }

                Divider()
                    .frame(height: TerminalInputControlMetrics.buttonHeight - 8)
                    .padding(.horizontal, 4)
                    .accessibilityHidden(true)

                ForEach(customButtonStore.buttons) { button in
                    TerminalCustomButtonControl(
                        button: button,
                        store: customButtonStore,
                        context: phraseContext,
                        isInputEnabled: terminalInputEnabled,
                        onEdit: { target in
                            quickActionPresentation.show(.editCustomButton(target, phraseContext))
                        },
                        send: sendCustomButton
                    )
                }
                .id(phraseContext.target)

                Button {
                    quickActionPresentation.toggle(.addCustomButton(phraseContext))
                } label: {
                    Label("Add Button", symbol: .plus)
                        .labelStyle(.iconOnly)
                        .terminalInputControlStyle()
                        .terminalInputHitTarget()
                }
                .buttonStyle(.ctrlxPill)
                .accessibilityIdentifier("terminal-add-custom-button")
            }
        }

        private func sendReturn() {
            sendFeedbackTrigger &+= 1
            _ = sendKey(.enter, nil)
        }

        private func sendEscape() {
            _ = sendKey(.escape, nil)
        }

        private func sendSpace() {
            _ = sendKey(.space, nil)
        }

        private func sendDollar() {
            _ = sendKey(.text("$"), nil)
        }
    }

    /// Coordinates touch-down, cancelled scroll/swipe gestures, discrete taps,
    /// and target-bound press-and-hold auto-repeat for `TerminalKeyboardBar` keys.
    ///
    /// - Touch-down (`pressBegan`) arms a pending hold timer without emitting
    ///   immediately, so horizontal scroll or vertical swipe gestures that cancel
    ///   the button never fire an accidental key (P2-4).
    /// - Short tap (`activateTap` before `initialDelay`) cancels the hold timer
    ///   and emits exactly 1 key.
    /// - Confirmed hold (past `initialDelay`) emits press #1 bound to the target
    ///   captured at press start; `.sentStopRepeat` (A2 Alt consumption) or
    ///   `.rejected` (P1-3 pane switch / binding change / disconnect) terminates
    ///   repeat immediately.
    @MainActor
    final class TerminalKeyRepeatController {
        let initialDelay: Duration
        let repeatInterval: Duration
        private var repeatTask: Task<Void, Never>?
        private var isPressActive = false
        private var suppressCurrentPressTap = false
        private var lastSuppressedPressEndedAt: ContinuousClock.Instant?
        private var holdGeneration: UInt64 = 0

        init(
            initialDelay: Duration = .milliseconds(500),
            repeatInterval: Duration = .milliseconds(100)
        ) {
            self.initialDelay = initialDelay
            self.repeatInterval = repeatInterval
        }

        var isRepeating: Bool {
            repeatTask != nil && repeatTask?.isCancelled == false
        }

        func pressBegan(send: @escaping @MainActor () -> TerminalToolbarKeySendResult) {
            cancelPendingHold()
            isPressActive = true
            suppressCurrentPressTap = false
            lastSuppressedPressEndedAt = nil
            holdGeneration &+= 1
            let generation = holdGeneration

            let delay = initialDelay
            let interval = repeatInterval
            repeatTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.holdGeneration == generation else { return }

                self.suppressCurrentPressTap = true
                let firstResult = send()
                guard firstResult == .sentAllowRepeat else {
                    if self.holdGeneration == generation {
                        self.repeatTask = nil
                    }
                    return
                }

                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: interval)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, self.holdGeneration == generation else { return }
                    let nextResult = send()
                    if nextResult != .sentAllowRepeat {
                        if self.holdGeneration == generation {
                            self.repeatTask = nil
                        }
                        return
                    }
                }
            }
        }

        func pressEnded() {
            let shouldSuppressRelease = suppressCurrentPressTap
            isPressActive = false
            cancelPendingHold()
            if shouldSuppressRelease {
                lastSuppressedPressEndedAt = ContinuousClock.now
            }
        }

        /// Stops any active repeat immediately and suppresses the tap release
        /// of an in-flight touch (e.g. target switch or temporary disable mid-hold).
        func cancelActivePress() {
            cancelPendingHold()
            if isPressActive {
                suppressCurrentPressTap = true
            }
        }

        func reset() {
            cancelPendingHold()
            isPressActive = false
            suppressCurrentPressTap = false
            lastSuppressedPressEndedAt = nil
        }

        func activateTap(send: @escaping @MainActor () -> TerminalToolbarKeySendResult) {
            cancelPendingHold()
            if suppressCurrentPressTap {
                let isSameTouchRelease = isPressActive
                    || lastSuppressedPressEndedAt.map { ContinuousClock.now - $0 < .milliseconds(150) } == true
                suppressCurrentPressTap = false
                lastSuppressedPressEndedAt = nil
                if isSameTouchRelease {
                    return
                }
            }
            _ = send()
        }

        private func cancelPendingHold() {
            holdGeneration &+= 1
            repeatTask?.cancel()
            repeatTask = nil
        }
    }

    private struct RepeatingCtrlxPillButtonStyle: ButtonStyle {
        let onPressedChange: (Bool) -> Void

        func makeBody(configuration: Configuration) -> some View {
            CtrlxPillButtonStyle()
                .makeBody(configuration: configuration)
                .onChange(of: configuration.isPressed) { _, pressed in
                    onPressedChange(pressed)
                }
        }
    }

    private struct RepeatingTerminalKeyButton: View {
        let title: String
        let key: TmuxKey
        let accessibilityLabel: String
        let accessibilityIdentifier: String
        let isEnabled: Bool
        let target: TerminalToolbarKeyTarget
        let sendKey: (TmuxKey, TerminalToolbarKeyTarget?) -> TerminalToolbarKeySendResult

        @State private var repeatController = TerminalKeyRepeatController()

        var body: some View {
            Button(action: handleTap) {
                Text(title)
                    .terminalInputControlStyle()
                    .terminalInputHitTarget()
            }
            .buttonStyle(RepeatingCtrlxPillButtonStyle(onPressedChange: handlePressedChange))
            .disabled(!isEnabled)
            .opacity(isEnabled ? 1 : 0.4)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint("Press and hold to repeat")
            .accessibilityIdentifier(accessibilityIdentifier)
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    repeatController.cancelActivePress()
                }
            }
            .onChange(of: target) { _, _ in
                repeatController.cancelActivePress()
            }
            .onDisappear {
                repeatController.reset()
            }
        }

        private func handlePressedChange(_ pressed: Bool) {
            if pressed {
                guard isEnabled else { return }
                let capturedTarget = target
                repeatController.pressBegan {
                    sendKey(key, capturedTarget)
                }
            } else {
                repeatController.pressEnded()
            }
        }

        private func handleTap() {
            guard isEnabled else { return }
            let capturedTarget = target
            repeatController.activateTap {
                sendKey(key, capturedTarget)
            }
        }
    }
#endif
