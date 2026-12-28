#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    /// Lives above the terminal content, outside its sizing and responder paths.
    /// Unlike a sheet, opening this does not transform the presenting page or
    /// remove the native keyboard/accessory from the active terminal.
    @MainActor
    struct TerminalQuickActionOverlay: ViewModifier {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        @Environment(\.colorScheme) private var colorScheme
        @Binding var presentation: TerminalQuickActionPresentation
        let store: QuickPhraseStore
        let customButtonStore: TerminalCustomButtonStore
        let phraseContext: TerminalPhraseContext
        let sendPhrase: @MainActor (TerminalPhraseRequest) -> Bool
        var commandContext: AgentCommandContext?
        var sendCommand: @MainActor (AgentCommandRequest) -> Bool = { _ in false }
        var modelPane: WorkspacePaneIdentity?
        var modelPluginID: String?
        var modelShortcuts = AgentModelShortcuts()
        var modelUnavailableReason: String?
        var modelNeedsHumanResponse = false
        var modelIsActiveWorking = false
        var requestModels: @MainActor (TerminalAgentModelPresentation, AgentModelControls) async throws -> AgentModelSnapshot = { _, _ in
            throw CancellationError()
        }

        @State private var dismissDragOffset: CGFloat = 0
        @State private var dismissDragAxis: TerminalQuickActionDismissPolicy.AxisDecision = .undecided

        func body(content: Content) -> some View {
            content
                .overlay {
                    // Measure only the overlay's available viewport. It must
                    // never contribute height to the terminal or safe-area bar.
                    GeometryReader { geometry in
                        ZStack(alignment: .bottom) {
                            if let panel = presentation.panel {
                                Button(action: close) {
                                    CtrlxColors.modalScrim(colorScheme: colorScheme, reduceTransparency: reduceTransparency)
                                        .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Close Quick Actions")
                                .accessibilityIdentifier("terminal-quick-action-backdrop")
                                .transition(.opacity)

                                panelContent(panel)
                                    .frame(
                                        width: max(0, min(560, geometry.size.width - 24)),
                                        height: max(0, min(420, geometry.size.height - 24))
                                    )
                                    .ctrlxSurface(.floatingPanel, cornerRadius: CtrlxCornerRadius.sheet)
                                    .offset(y: reduceMotion ? 0 : dismissDragOffset)
                                    .gesture(dismissDragGesture)
                                    .padding(12)
                                    .accessibilityAddTraits(.isModal)
                                    .accessibilityIdentifier("terminal-quick-action-panel")
                                    // Avoid sweeping a full-height live glass
                                    // surface over the continuously updating terminal.
                                    .transition(reduceMotion ? .opacity : .offset(y: 28).combined(with: .scale(scale: 0.97, anchor: .bottom)).combined(with: .opacity))
                                    .zIndex(1)
                            }
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottom)
                        // Keep animation transactions inside the overlay. The
                        // terminal, safe-area bar and responder must not animate.
                        .animation(
                            CtrlxMotion.animation(.standard, reduceMotion: reduceMotion),
                            value: presentation.isPresented
                        )
                        .allowsHitTesting(presentation.isPresented)
                    }
                    // Sliding out must not cover the fixed keyboard rows.
                    .clipped()
                }
                .onChange(of: presentation.isPresented) { _, presented in
                    if !presented {
                        dismissDragOffset = 0
                        dismissDragAxis = .undecided
                    }
                }
                .onChange(of: presentation.suspendsTerminalInput) { _, editing in
                    if editing {
                        dismissDragOffset = 0
                        dismissDragAxis = .undecided
                    }
                }
                .onChange(of: phraseContext) { validate() }
                .onChange(of: commandContext) { validate() }
                .onChange(of: modelPane) { validate() }
                .onChange(of: modelPluginID) { validate() }
                .onDisappear(perform: close)
        }

        private var dismissDragGesture: some Gesture {
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    let isEditing = presentation.suspendsTerminalInput
                    if dismissDragAxis == .undecided {
                        dismissDragAxis = TerminalQuickActionDismissPolicy.classifyAxis(
                            translation: value.translation,
                            isEditing: isEditing
                        )
                    }
                    guard dismissDragAxis == .downward, !isEditing else { return }
                    dismissDragOffset = max(0, value.translation.height)
                }
                .onEnded { value in
                    let wasLocked = dismissDragAxis == .downward
                    dismissDragAxis = .undecided
                    if
                        TerminalQuickActionDismissPolicy.shouldCommit(
                            wasLockedDownward: wasLocked,
                            isEditing: presentation.suspendsTerminalInput,
                            translation: value.translation,
                            velocity: value.velocity
                        ) {
                        dismissDragOffset = 0
                        close()
                    } else {
                        let remaining = max(24, dismissDragOffset)
                        CtrlxMotion.withMomentumAnimation(
                            gestureVelocity: -value.velocity.height,
                            remainingDistance: remaining,
                            reduceMotion: reduceMotion
                        ) {
                            dismissDragOffset = 0
                        }
                    }
                }
        }

        @ViewBuilder
        private func panelContent(_ panel: TerminalQuickActionPresentation.Panel) -> some View {
            switch panel {
            case let .models(captured):
                TerminalAgentModelPanel(
                    captured: captured,
                    currentContext: phraseContext,
                    hidden: modelShortcuts,
                    unavailableReason: modelUnavailableReason,
                    needsHumanResponse: modelNeedsHumanResponse,
                    isActiveWorking: modelIsActiveWorking,
                    request: { spec in try await requestModels(captured, spec) },
                    close: {
                        if presentation.panel == .models(captured) {
                            close()
                        }
                    }
                )
                .id(captured.id)
            case let .commands(captured):
                TerminalAgentCommandPanel(
                    capturedContext: captured,
                    currentContext: commandContext,
                    sendCommand: sendCommand,
                    close: close
                )
            case let .commandsUnavailable(captured):
                TerminalAgentCommandUnavailablePanel(
                    hasSelectedPane: captured.target.paneID != nil,
                    close: close
                )
            case let .phrases(captured):
                TerminalQuickPhrasePanel(
                    store: store,
                    capturedContext: captured,
                    currentContext: phraseContext,
                    sendPhrase: sendPhrase,
                    close: close,
                    isEditingPhrase: $presentation.isEditingPhrase
                )
            case .addCustomButton:
                TerminalCustomButtonEditor(store: customButtonStore, close: close)
            case let .editCustomButton(button, _):
                TerminalCustomButtonEditor(store: customButtonStore, editing: button, close: close)
            }
        }

        private func close() {
            presentation.dismiss()
        }

        private func validate() {
            presentation.validate(phraseContext: phraseContext, commandContext: commandContext, modelPane: modelPane, modelPluginID: modelPluginID)
        }
    }

    /// A panel-local header, not a navigation bar. Overlays inherit the session's
    /// navigation environment, so they must not introduce another NavigationStack
    /// or use the environment dismiss action to implement panel-local navigation.
    @MainActor
    struct TerminalQuickActionPanelHeader<Trailing: View>: View {
        let title: LocalizedStringKey
        let close: () -> Void
        @ViewBuilder let trailing: () -> Trailing

        init(
            title: LocalizedStringKey,
            close: @escaping () -> Void,
            @ViewBuilder trailing: @escaping () -> Trailing
        ) {
            self.title = title
            self.close = close
            self.trailing = trailing
        }

        var body: some View {
            VStack(spacing: 4) {
                Capsule()
                    .fill(.secondary.opacity(0.45))
                    .frame(width: 36, height: 4)
                    .padding(.top, 8)
                    .accessibilityHidden(true)
                HStack(spacing: 4) {
                    Text(title).font(.headline)
                    Spacer()
                    trailing()
                    Button(action: close) {
                        Label("Close", symbol: .xmark).labelStyle(.iconOnly)
                    }
                    .buttonStyle(.ctrlxToolbarIcon)
                    .accessibilityIdentifier("terminal-quick-action-close")
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
    }

    extension TerminalQuickActionPanelHeader where Trailing == EmptyView {
        init(title: LocalizedStringKey, close: @escaping () -> Void) {
            self.init(title: title, close: close, trailing: { EmptyView() })
        }
    }
#endif
