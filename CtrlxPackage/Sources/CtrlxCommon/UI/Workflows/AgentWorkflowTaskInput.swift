import CtrlxNetworking
import Dependencies
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct AgentWorkflowTaskInput: View {
    let title: String
    @Binding var text: String
    let ids: [UUID]
    let attachments: [UUID: AgentWorkflowAttachment]
    let add: () -> Void
    let photos: () -> Void
    let canAddPhotos: Bool
    let receive: ([AgentWorkflowImageSource]) -> Void
    let remove: (UUID) -> Void
    let progress: (name: String, value: Double)?
    let error: String?
    var thumbnails: [UUID: Data] = [:]
    var pasteError: (String) -> Void = { _ in }
    var isVisible = true
    var focusRequestToken = 0
    var onFocusConsumed: (Int) -> Void = { _ in }
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isWorkflowWorkspaceVisible) private var isWorkflowWorkspaceVisible
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.agentChatVoiceCorrection) private var voiceCorrection
    @Dependency(ClipboardClient.self) private var clipboard
    @State private var targeted = false
    @State private var voice: VoiceInputController
    @State private var recordingBaseText = ""
    @State private var isComposing = false

    init(
        title: String,
        text: Binding<String>,
        ids: [UUID],
        attachments: [UUID: AgentWorkflowAttachment],
        add: @escaping () -> Void,
        photos: @escaping () -> Void,
        canAddPhotos: Bool,
        receive: @escaping ([AgentWorkflowImageSource]) -> Void,
        remove: @escaping (UUID) -> Void,
        progress: (name: String, value: Double)?,
        error: String?,
        thumbnails: [UUID: Data] = [:],
        pasteError: @escaping (String) -> Void = { _ in },
        voice: VoiceInputController? = nil,
        isVisible: Bool = true,
        focusRequestToken: Int = 0,
        onFocusConsumed: @escaping (Int) -> Void = { _ in }
    ) {
        self.title = title
        self._text = text
        self.ids = ids
        self.attachments = attachments
        self.add = add
        self.photos = photos
        self.canAddPhotos = canAddPhotos
        self.receive = receive
        self.remove = remove
        self.progress = progress
        self.error = error
        self.thumbnails = thumbnails
        self.pasteError = pasteError
        self._voice = State(initialValue: voice ?? VoiceInputController())
        self.isVisible = isVisible
        self.focusRequestToken = focusRequestToken
        self.onFocusConsumed = onFocusConsumed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if voice.isFeedbackVisible {
                VoiceInputPreview(voice: voice, cancel: cancelVoice)
            }
            AgentWorkflowTextInput(
                title: title,
                text: $text,
                isEditable: isEnabled,
                receive: receive,
                pasteError: pasteError,
                onCompositionChange: { isComposing = $0 },
                isVisible: isVisible,
                focusRequestToken: focusRequestToken,
                onFocusConsumed: onFocusConsumed
            )
            // A locked task still allows selection and copying.
            .environment(\.isEnabled, true)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(title).foregroundStyle(.tertiary).padding(.top, 8).allowsHitTesting(false)
                }
            }
            AgentWorkflowAttachmentRows(ids: ids, attachments: attachments, remove: remove, thumbnails: thumbnails)
            HStack(spacing: 16) {
                Menu {
                    Button("Photo Library…", action: photos).disabled(!canAddPhotos)
                    Button("Choose image files…", action: add)
                } label: { Label("Add images", symbol: .photoBadgePlus) }
                voiceButton
                #if os(macOS)
                    PasteButton(supportedContentTypes: AgentWorkflowImageSource.contentTypes + [UTType(exportedAs: RoomNoteClipboardClient.contentType), .flatRTFD]) { providers in
                        do {
                            if let note = try clipboard.imageNoteContent() {
                                text += note.plainText
                                receive(note.images.map { .image(.init(data: $0.data, format: $0.format == .png ? .png : .jpeg)) })
                            } else {
                                receiveProviders(providers)
                            }
                        } catch { pasteError(error.localizedDescription) }
                    }
                    .labelStyle(.titleOnly)
                #endif
            }
            .buttonStyle(.borderless)
            Text("Paste or drop images here. Reference other files by their workspace paths.")
                .font(.caption).foregroundStyle(.secondary)
            if let progress {
                Text(progress.name).font(.caption)
                ProgressView(value: progress.value)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onDrop(of: AgentWorkflowImageSource.contentTypes, isTargeted: $targeted) { providers in
            guard isEnabled, !providers.isEmpty else { return false }
            receiveProviders(providers)
            return true
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 8).stroke(.tint, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .onChange(of: voice.completedTranscript) { deliverVoiceTranscript() }
        .onChange(of: isComposing) {
            if isComposing, voice.phase != .idle {
                cancelVoice()
            }
        }
        .onChange(of: text) {
            if voice.phase != .idle, text != recordingBaseText {
                cancelVoice()
            }
        }
        .onChange(of: isEnabled) {
            if !isEnabled {
                cancelVoice()
            }
        }
        .onChange(of: isVoiceInputVisible) {
            if !isVoiceInputVisible {
                cancelVoice()
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase != .active {
                cancelVoice()
            }
        }
        .onDisappear { cancelVoice() }
        .modifier(VoiceInputErrorAlert(voice: voice))
    }

    private var isVoiceInputVisible: Bool {
        isVisible && isWorkflowWorkspaceVisible
    }

    private var voiceButton: some View {
        Button {
            let starting = voice.phase == .idle
            if starting {
                guard isEnabled, !isComposing, isVoiceInputVisible, scenePhase == .active else { return }
                recordingBaseText = text
            }
            let taskTitle = AgentChatVoiceContext.singleLineMetadata(title)
            voice.toggleRecording(
                context: starting
                    ? .init(
                        paneMetadata: taskTitle.isEmpty ? [] : ["Task: \(taskTitle)"],
                        inputDraft: recordingBaseText
                    )
                    : nil,
                correctionSelection: starting ? voiceCorrection?.selection : nil
            ) {
                isEnabled && !isComposing && isVoiceInputVisible && scenePhase == .active && text == recordingBaseText
            }
        } label: {
            if voice.phase == .requestingPermission || voice.phase == .finalizing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(voice.phase == .finalizing ? "Transcribing…" : "Starting…")
                }
            } else {
                Label(voice.isRecording ? "Finish voice" : "Voice input", symbol: voice.isRecording ? .micFill : .mic)
                    .foregroundStyle(voice.isRecording ? Color.red : .accentColor)
            }
        }
        .disabled(((!isEnabled || isComposing || !isVoiceInputVisible) && voice.phase == .idle) || voice.phase.tapAction == .none)
        .accessibilityLabel(voice.isRecording ? "Finish Voice Input" : "Voice Input")
        .accessibilityValue(voice.phase.accessibilityValue)
        .accessibilityIdentifier("workflow-task-voice-input")
    }

    private func deliverVoiceTranscript() {
        guard let result = voice.takeCompletedTranscript() else { return }
        let baseText = recordingBaseText
        let trimmed = VoiceInputTextComposer.terminalTranscript(result)
        let valid = !trimmed.isEmpty && !isComposing && text == baseText && isEnabled && isVoiceInputVisible && scenePhase == .active
        if valid {
            text = VoiceInputTextComposer.appending(trimmed, to: baseText)
        }
        voice.recordDelivery(enqueued: valid)
    }

    private func cancelVoice() {
        voice.cancel()
    }

    private func receiveProviders(_ providers: [NSItemProvider]) {
        let images = providers.filter { provider in
            AgentWorkflowImageSource.contentTypes.contains { provider.hasItemConformingToTypeIdentifier($0.identifier) }
        }
        if !images.isEmpty {
            receive(images.map(AgentWorkflowImageSource.provider))
        }
    }
}
