#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    /// Shared by the SwiftUI input controls and the native shortcut accessory.
    enum TerminalInputControlMetrics {
        static let buttonHeight: CGFloat = 32
        static let buttonWidth: CGFloat = 44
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
        var contextProvider: TerminalVoiceInputContextProvider = { nil }
        let sendKeys: ([TmuxKey]) -> Void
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
                    sendKeys: sendKeys
                )

                RepeatingTerminalKeyButton(
                    title: "→",
                    key: .right,
                    accessibilityLabel: "Move Right",
                    accessibilityIdentifier: "terminal-right-control",
                    isEnabled: terminalInputEnabled,
                    sendKeys: sendKeys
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
                    sendKeys: sendKeys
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
            sendKeys([.enter])
        }

        private func sendEscape() {
            sendKeys([.escape])
        }

        private func sendSpace() {
            sendKeys([.space])
        }

        private func sendDollar() {
            sendKeys([.text("$")])
        }
    }

    private struct RepeatingTerminalKeyButton: View {
        let title: String
        let key: TmuxKey
        let accessibilityLabel: String
        let accessibilityIdentifier: String
        let isEnabled: Bool
        let sendKeys: ([TmuxKey]) -> Void

        var body: some View {
            Button(action: sendKey) {
                Text(title)
                    .terminalInputControlStyle()
                    .terminalInputHitTarget()
            }
            .buttonStyle(.ctrlxPill)
            .buttonRepeatBehavior(.enabled)
            .disabled(!isEnabled)
            .opacity(isEnabled ? 1 : 0.4)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint("Press and hold to repeat")
            .accessibilityIdentifier(accessibilityIdentifier)
        }

        private func sendKey() {
            sendKeys([key])
        }
    }
#endif
