import CtrlxCommon
import SwiftUI

extension View {
    @ViewBuilder
    func voiceInputAccessory(text: Binding<String>, isDisabled: Bool) -> some View {
        #if os(iOS)
            modifier(VoiceInputAccessory(text: text, isDisabled: isDisabled))
        #else
            self
        #endif
    }
}

#if os(iOS)
    import CtrlxNetworking

    typealias TerminalVoiceInputContextProvider = @MainActor () -> VoiceInputContextSnapshot?

    private struct TerminalInputControlStyle: ViewModifier {
        @Environment(\.colorSchemeContrast) private var contrast
        let isActive: Bool
        let fixedWidth: Bool
        @ScaledMetric(relativeTo: .caption) private var buttonWidth = TerminalInputControlMetrics.buttonWidth
        @ScaledMetric(relativeTo: .caption) private var buttonHeight = TerminalInputControlMetrics.buttonHeight

        func body(content: Content) -> some View {
            content
                .font(.caption.weight(.semibold))
                .foregroundStyle(isActive ? Color.red : Color.primary)
                .padding(.horizontal, fixedWidth ? 6 : 10)
                .frame(width: fixedWidth ? buttonWidth : nil)
                .frame(minHeight: min(buttonHeight, 44))
                .background(
                    Capsule()
                        .fill(isActive ? Color.red.opacity(0.14) : Color.secondary.opacity(contrast == .increased ? 0.2 : 0.11))
                )
                .overlay {
                    Capsule()
                        .stroke(Color.secondary.opacity(contrast == .increased ? 0.65 : 0.3), lineWidth: contrast == .increased ? 1.5 : 1)
                }
        }
    }

    extension View {
        func terminalInputControlStyle(isActive: Bool = false, fixedWidth: Bool = true) -> some View {
            modifier(TerminalInputControlStyle(isActive: isActive, fixedWidth: fixedWidth))
        }

        /// Expands a compact visual capsule into a >= 44x44 pt touch target
        /// without altering the capsule's intrinsic `terminalInputControlStyle` metrics.
        func terminalInputHitTarget() -> some View {
            padding(.vertical, 6)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
    }

    private struct VoiceInputControl: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        let controller: VoiceInputController
        let isDisabled: Bool
        var showsLabel = false
        var usesControlStyle = false
        let toggleRecording: () -> Void

        var body: some View {
            Button(action: toggleRecording) {
                if usesControlStyle, !showsLabel {
                    buttonContent
                        .terminalInputControlStyle(isActive: controller.isRecording)
                        .terminalInputHitTarget()
                } else {
                    buttonContent
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
            }
            .buttonStyle(.ctrlxPill)
            .disabled(isDisabled || controller.phase.tapAction == .none)
            .opacity(isDisabled ? 0.4 : 1)
            .accessibilityLabel("Voice Input")
            .accessibilityValue(controller.phase.accessibilityValue)
            .accessibilityHint(controller.phase.accessibilityHint)
            .accessibilityIdentifier("terminal-voice-input-control")
            .sensoryFeedback(.impact(weight: .light), trigger: controller.isRecording)
        }

        @ViewBuilder private var buttonContent: some View {
            if controller.phase == .requestingPermission || controller.phase == .finalizing {
                if showsLabel {
                    labeledContent {
                        ProgressView()
                            .controlSize(.small)
                    }
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 30, height: 30)
                }
            } else {
                if showsLabel {
                    labeledContent {
                        (controller.isRecording ? Symbols.micFill : Symbols.mic).image
                    }
                } else if usesControlStyle {
                    // The shared row style owns the font, foreground and background.
                    // Standalone accessory styling must not dim an enabled row button.
                    (controller.isRecording ? Symbols.micFill : Symbols.mic).image
                        .frame(width: 30, height: 30)
                        .scaleEffect(controller.isRecording && !reduceMotion ? 1.08 : 1)
                        .ctrlxAnimation(.snappy, value: controller.isRecording)
                } else {
                    (controller.isRecording ? Symbols.micFill : Symbols.mic).image
                        .font(.body)
                        .foregroundStyle(controller.isRecording ? .red : .secondary)
                        .frame(width: 32, height: 32)
                        .background(
                            Circle()
                                .fill(controller.isRecording ? Color.red.opacity(0.14) : Color.clear)
                        )
                        .scaleEffect(controller.isRecording && !reduceMotion ? 1.08 : 1)
                        .ctrlxAnimation(.snappy, value: controller.isRecording)
                }
            }
        }

        private func labeledContent<Icon: View>(@ViewBuilder icon: () -> Icon) -> some View {
            HStack(spacing: 5) {
                icon()
                Text(controller.isRecording ? "Stop" : "Voice")
            }
            .terminalInputControlStyle(isActive: controller.isRecording, fixedWidth: false)
            .scaleEffect(controller.isRecording && !reduceMotion ? 1.04 : 1)
            .ctrlxAnimation(.snappy, value: controller.isRecording)
        }
    }

    /// Native reply editors own their full draft; unlike terminals, they can
    /// provide it as explicit context and append only after finalization.
    private struct VoiceInputAccessory: ViewModifier {
        @Environment(IOSSettings.self) private var settings
        @Environment(\.scenePhase) private var scenePhase
        @Binding var text: String
        let isDisabled: Bool
        @State private var controller = VoiceInputController()
        @State private var baseText = ""

        func body(content: Content) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                content.padding(.trailing, 36)
                    .overlay(alignment: .bottomTrailing) {
                        VoiceInputControl(controller: controller, isDisabled: isDisabled, toggleRecording: toggle)
                    }
                if controller.isFeedbackVisible {
                    VoiceInputPreview(voice: controller, cancel: cancel)
                }
            }
            .onChange(of: controller.completedTranscript) {
                guard let transcript = controller.takeCompletedTranscript() else { return }
                let valid = !transcript.isEmpty && !isDisabled && text == baseText && scenePhase == .active
                if valid {
                    text = VoiceInputTextComposer.appending(transcript, to: baseText)
                }
                controller.recordDelivery(enqueued: valid)
            }
            .onChange(of: text) {
                if controller.phase != .idle && text != baseText {
                    cancel()
                }
            }
            .onChange(of: isDisabled) {
                if isDisabled {
                    cancel()
                }
            }
            .onChange(of: scenePhase) {
                if scenePhase != .active {
                    cancel()
                }
            }
            .onDisappear(perform: cancel)
            .modifier(VoiceInputErrorAlert(voice: controller))
        }

        private func toggle() {
            guard !isDisabled else { return }
            let starting = controller.phase == .idle
            if starting {
                baseText = text
            }
            controller.toggleRecording(
                context: starting ? .init(inputDraft: baseText) : nil,
                correctionSelection: starting ? settings.voiceCorrection.selection : nil
            )
        }

        private func cancel() {
            controller.cancel()
        }
    }

    struct TerminalVoiceInputButton: View {
        @Environment(IOSSettings.self) private var settings
        let session: TerminalVoiceInputSession
        let context: TerminalPhraseContext
        let isDisabled: Bool
        var showsLabel = false
        var usesControlStyle = false
        var contextProvider: TerminalVoiceInputContextProvider = { nil }
        var body: some View {
            VoiceInputControl(
                controller: session.voice,
                isDisabled: isDisabled || !context.canSend,
                showsLabel: showsLabel,
                usesControlStyle: usesControlStyle,
                toggleRecording: toggle
            )
            .onChange(of: isDisabled) {
                if isDisabled {
                    session.cancel()
                }
            }
        }

        private func toggle() {
            guard !isDisabled else { return }
            let starting = session.voice.phase == .idle
            session.toggle(
                in: context, snapshot: starting ? contextProvider() : nil,
                selection: starting ? settings.voiceCorrection.selection : nil
            )
        }
    }
#endif
