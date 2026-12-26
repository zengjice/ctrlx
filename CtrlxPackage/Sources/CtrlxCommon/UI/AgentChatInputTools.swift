import CtrlxNetworking
import Dependencies
#if os(macOS)
    import PhotosUI
#endif
import SwiftUI
import UniformTypeIdentifiers

private struct AgentChatVoiceCorrectionKey: EnvironmentKey {
    static let defaultValue: VoiceCorrectionSettings? = nil
}

private struct AgentChatQuickPhrasesKey: EnvironmentKey {
    static let defaultValue: QuickPhraseStore? = nil
}

package extension EnvironmentValues {
    var agentChatVoiceCorrection: VoiceCorrectionSettings? {
        get { self[AgentChatVoiceCorrectionKey.self] }
        set { self[AgentChatVoiceCorrectionKey.self] = newValue }
    }

    var agentChatQuickPhrases: QuickPhraseStore? {
        get { self[AgentChatQuickPhrasesKey.self] }
        set { self[AgentChatQuickPhrasesKey.self] = newValue }
    }
}

/// Bind input collected by a system picker or recorder to its original draft.
package struct AgentChatInputScope: Sendable {
    package let instance: AgentWorkflowInstance
    package let draftID: String

    package init(instance: AgentWorkflowInstance, draftID: String) {
        self.instance = instance
        self.draftID = draftID
    }

    package func matches(_ current: AgentWorkflowInstance?, draftID: String) -> Bool {
        guard let current else { return false }
        return self.draftID == draftID && instance.matchesBinding(current)
            && instance.workingDirectory == current.workingDirectory
    }
}

/// Coordinates transient deactivation during iOS photo-library authorization prompts
/// and re-validates draft/target binding when returning to the active scene.
package enum AgentChatPhotoPickerLifecycle {
    package static let maximumPhotos = 8

    package enum SubmissionValidation: Equatable, Sendable {
        case ready(AgentChatInputScope)
        case retryable(String)
        case targetChanged(String)
    }

    package static func shouldPreservePickerOnSceneDeactivation(
        isPickingPhotos: Bool,
        isAuthorizingPhotos: Bool,
        scenePhase: ScenePhase,
        isIOS: Bool
    ) -> Bool {
        isIOS && isPickingPhotos && isAuthorizingPhotos && scenePhase == .inactive
    }

    /// On returning from `.inactive` (e.g. Photos permission alert), only close immediately
    /// if visibility or target identity changed; transient `enabled == false` while the parent
    /// view refreshes its snapshot is tolerated until submission.
    package static func isTargetIdentityValid(
        _ scope: AgentChatInputScope?,
        instance: AgentWorkflowInstance?,
        draftID: String,
        isVisible: Bool
    ) -> Bool {
        guard isVisible, let scope else { return false }
        return scope.matches(instance, draftID: draftID)
    }

    package static func validateSubmission(
        _ scope: AgentChatInputScope?,
        instance: AgentWorkflowInstance?,
        draftID: String,
        isVisible: Bool,
        enabled: Bool,
        isBusy: Bool,
        canStage: Bool
    ) -> SubmissionValidation {
        guard isVisible, let scope, scope.matches(instance, draftID: draftID) else {
            return .targetChanged("The Agent conversation changed. Open Photo Library again to attach photos.")
        }
        guard !isBusy else {
            return .retryable("Wait for the current attachment to finish, then try again.")
        }
        guard canStage else {
            return .retryable("Attachments require an updated Host connection.")
        }
        guard enabled else {
            return .retryable("Reconnecting to the Agent session. Try Add again in a moment.")
        }
        return .ready(scope)
    }
}

extension AgentChatInputScope: Equatable {
    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.draftID == rhs.draftID
            && lhs.instance.matchesBinding(rhs.instance)
            && lhs.instance.workingDirectory == rhs.instance.workingDirectory
    }
}

@MainActor
struct AgentChatImagePaste {
    let id = UUID()
    let scope: AgentChatInputScope
    let sources: [AgentWorkflowImageSource]
}

/// These controls edit the local draft; native commands explicitly return to TUI.
@MainActor
struct AgentChatInputTools<Editor: View, Model: View, Refresh: View, Navigation: View>: View {
    let isEditing: Bool
    let isComposing: Bool
    #if os(iOS)
        var photoLibraryTestBacking: PhotoLibraryPickerTestBacking?
        var loadLibraryPhoto: (@MainActor (PhotoLibraryPhoto) async throws -> Data)?
        var photoPickerTestTriggerID: UUID?
    #endif
    let editor: Editor
    let model: Model
    let refresh: Refresh
    let navigation: Navigation
    @Binding var text: String
    let title: String
    let pluginID: String?
    let showsCommands: Bool
    let showsNavigation: Bool
    let instance: AgentWorkflowInstance?
    let draftID: String
    let isVisible: Bool
    let enabled: Bool
    let openTerminal: () -> Void
    let report: (String) -> Void
    let stageFiles: (@MainActor ([DroppedFile], AgentWorkflowInstance) async throws -> [String])?
    let runInsertCommand: (@MainActor (String, AgentWorkflowInstance) async throws -> Void)?
    @Binding var imagePaste: AgentChatImagePaste?
    @Binding var uploading: Bool
    let receiveAttachments: (AgentChatInputScope, [ChatDraftAttachment]) -> Void
    let cacheStagedImagePreviews: ((AgentChatInputScope, [(path: String, data: Data)]) -> Void)?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.agentChatQuickPhrases) private var sharedPhrases
    @Environment(\.agentChatVoiceCorrection) private var correction
    @State private var voice: VoiceInputController
    @State private var recordingScope: VoiceScope?
    @State private var recordingBaseText = ""
    @State private var pickerScope: AgentChatInputScope?
    @State private var pickingPhotos = false
    @State private var authorizingPhotos = false
    @State private var importing = false
    #if os(macOS)
        @State private var photos: [PhotosPickerItem] = []
    #endif
    @State private var task: Task<Void, Never>?
    @State private var busy = false
    @State private var operationID: UUID?

    private struct VoiceScope: Sendable {
        let instance: AgentWorkflowInstance?
        let draftID: String

        func matches(_ current: AgentWorkflowInstance?, draftID: String) -> Bool {
            guard self.draftID == draftID else { return false }
            switch (instance, current) {
            case let (.some(captured), .some(active)):
                return captured.matchesBinding(active) && captured.workingDirectory == active.workingDirectory
            case (.none, .none):
                return true
            default:
                return false
            }
        }
    }

    #if os(iOS)
        private struct QuickActionPresentation: Identifiable {
            let id = UUID()
            let kind: AgentChatQuickActionList.Kind
            let scope: AgentChatInputScope
        }

        @State private var quickAction: QuickActionPresentation?
    #endif
    @Dependency(FileBrowserUploadReader.self) private var reader

    init(
        text: Binding<String>,
        title: String,
        pluginID: String? = nil,
        showsCommands: Bool = false,
        showsNavigation: Bool = false,
        instance: AgentWorkflowInstance?,
        draftID: String,
        isVisible: Bool,
        enabled: Bool,
        openTerminal: @escaping () -> Void,
        report: @escaping (String) -> Void,
        stageFiles: (@MainActor ([DroppedFile], AgentWorkflowInstance) async throws -> [String])? = nil,
        insertCommand: (@MainActor (String, AgentWorkflowInstance) async throws -> Void)? = nil,
        imagePaste: Binding<AgentChatImagePaste?> = .constant(nil),
        uploading: Binding<Bool> = .constant(false),
        receiveAttachments: @escaping (AgentChatInputScope, [ChatDraftAttachment]) -> Void = { _, _ in },
        cacheStagedImagePreviews: ((AgentChatInputScope, [(path: String, data: Data)]) -> Void)? = nil,
        voice: VoiceInputController? = nil,
        isEditing: Bool = false,
        isComposing: Bool = false,
        @ViewBuilder editor: () -> Editor,
        @ViewBuilder model: () -> Model,
        @ViewBuilder refresh: () -> Refresh,
        @ViewBuilder navigation: () -> Navigation
    ) {
        self.isEditing = isEditing
        self.isComposing = isComposing
        self.editor = editor()
        self.model = model()
        self.refresh = refresh()
        self.navigation = navigation()
        self._text = text
        self.title = title
        self.pluginID = pluginID
        self.showsCommands = showsCommands
        self.showsNavigation = showsNavigation
        self.instance = instance
        self.draftID = draftID
        self.isVisible = isVisible
        self.enabled = enabled
        self.openTerminal = openTerminal
        self.report = report
        self.stageFiles = stageFiles
        self.runInsertCommand = insertCommand
        self._imagePaste = imagePaste
        self._uploading = uploading
        self.receiveAttachments = receiveAttachments
        self.cacheStagedImagePreviews = cacheStagedImagePreviews
        self._voice = State(initialValue: voice ?? VoiceInputController())
    }

    init(text: Binding<String>, endpoint: AgentChatEndpoint, instance: AgentWorkflowInstance?, draftID: String, isVisible: Bool, enabled: Bool, openTerminal: @escaping () -> Void, report: @escaping (String) -> Void, imagePaste: Binding<AgentChatImagePaste?> = .constant(nil), uploading: Binding<Bool> = .constant(false), receiveAttachments: @escaping (AgentChatInputScope, [ChatDraftAttachment]) -> Void = { _, _ in }, voice: VoiceInputController? = nil, isEditing: Bool = false, isComposing: Bool = false, @ViewBuilder editor: () -> Editor, @ViewBuilder model: () -> Model, @ViewBuilder refresh: () -> Refresh, @ViewBuilder navigation: () -> Navigation) {
        self.init(
            text: text,
            title: endpoint.title,
            pluginID: endpoint.target.pluginID,
            showsCommands: true,
            showsNavigation: true,
            instance: instance,
            draftID: draftID,
            isVisible: isVisible,
            enabled: enabled,
            openTerminal: openTerminal,
            report: report,
            stageFiles: { files, targetInstance in
                let response = try await endpoint.request(.stageAttachments(files), instance: targetInstance)
                guard let paths = response.attachmentPaths, paths.count == files.count else {
                    throw AgentWorkflowError("The Host did not confirm the attachments.")
                }
                return paths
            },
            insertCommand: { command, targetInstance in
                _ = try await endpoint.request(.insertCommand(command), instance: targetInstance)
            },
            imagePaste: imagePaste,
            uploading: uploading,
            receiveAttachments: receiveAttachments,
            voice: voice,
            isEditing: isEditing,
            isComposing: isComposing,
            editor: editor,
            model: model,
            refresh: refresh,
            navigation: navigation
        )
    }

    var body: some View {
        VStack(spacing: 6) {
            if voice.isFeedbackVisible {
                VoiceInputPreview(voice: voice, cancel: cancelVoice)
            }
            VStack(spacing: 6) {
                HStack(alignment: .bottom, spacing: 0) {
                    if !isEditing {
                        attachments
                    }
                    editor
                    if !isEditing {
                        microphone
                    }
                }
                GeometryReader { geometry in
                    let navigationWidth = showsNavigation ? navigationSize * 2 : 0
                    let remaining = max(0, geometry.size.width - navigationWidth - (isEditing ? toolSize * 2 : 0))
                    let actionWidth = (showsCommands ? toolSize : 0) + toolSize + navigationSize
                    let modelWidth = max(32, remaining - actionWidth)
                    HStack(spacing: 0) {
                        if isEditing {
                            attachments
                        }
                        model.frame(width: modelWidth, alignment: .leading)
                        ScrollView(.horizontal) {
                            HStack(spacing: 0) {
                                if showsCommands {
                                    commands
                                }
                                quickPhrases
                                refresh
                            }
                        }
                        .scrollDisabled(remaining >= modelWidth + actionWidth)
                        .scrollIndicators(.hidden)
                        .frame(width: max(0, remaining - modelWidth))
                        if showsNavigation {
                            navigation
                        }
                        if isEditing {
                            microphone
                        }
                    }
                }
                .frame(height: 44)
            }
            .labelStyle(.iconOnly).buttonStyle(.plain)
            .controlSize(.small)
        }
        #if os(iOS)
        .onChange(of: photoPickerTestTriggerID) {
            if photoPickerTestTriggerID != nil {
                presentPicker(forPhotos: true)
            }
        }
        .sheet(isPresented: $pickingPhotos, onDismiss: handlePhotoPickerDismiss) {
            if let photoLibraryTestBacking {
                PhotoLibraryPicker(
                    limit: AgentChatPhotoPickerLifecycle.maximumPhotos,
                    isAuthorizingAccess: $authorizingPhotos,
                    testBacking: photoLibraryTestBacking
                ) { selected in
                    try attachLibraryPhotos(selected)
                }
            } else {
                PhotoLibraryPicker(
                    limit: AgentChatPhotoPickerLifecycle.maximumPhotos,
                    isAuthorizingAccess: $authorizingPhotos
                ) { selected in
                    try attachLibraryPhotos(selected)
                }
            }
        }
        #else
        .photosPicker(isPresented: $pickingPhotos, selection: $photos, maxSelectionCount: AgentChatPhotoPickerLifecycle.maximumPhotos, matching: .images)
        .onChange(of: photos) { attachPhotos() }
        #endif
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .image], allowsMultipleSelection: true) { result in
            guard pickerScope?.matches(instance, draftID: draftID) == true, isVisible else { return }
            pickerScope = nil
            switch result {
            case let .success(urls):
                if isVisible {
                    attach(urls)
                }
            case let .failure(error): report(error.localizedDescription)
            }
        }
        .onChange(of: imagePaste?.id) { pasteImages() }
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
        .onChange(of: draftID) { cancel() }
        .onChange(of: instance) { previous, current in
            if let previous, let current, previous.matchesBinding(current), previous.workingDirectory == current.workingDirectory {
                return
            }
            cancel()
        }
        .onChange(of: isVisible) {
            if !isVisible {
                cancel()
            }
        }
        .onChange(of: enabled) {
            if !enabled {
                cancelVoice()
            }
        }
        .onChange(of: scenePhase) {
            handleScenePhaseChange()
        }
        .onDisappear { cancel() }
        .modifier(VoiceInputErrorAlert(voice: voice))
        #if os(iOS)
            .sheet(item: $quickAction) { selection in
                AgentChatQuickActionList(
                    kind: selection.kind, pluginID: pluginID ?? instance?.pluginID ?? "",
                    phrases: phrases, loadError: sharedPhrases?.loadError,
                    isEnabled: isVisible && enabled && !busy,
                    chooseCommand: { command in
                        guard selection.scope.matches(instance, draftID: draftID), isVisible, enabled, !busy else { return }
                        quickAction = nil
                        insertCommand(command)
                    },
                    choosePhrase: { phrase in
                        guard selection.scope.matches(instance, draftID: draftID), isVisible, enabled, !busy else { return }
                        quickAction = nil
                        append(phrase.text)
                    },
                    close: { quickAction = nil }
                )
                .id(selection.id)
            }
        #endif
    }

    private var attachments: some View {
        Menu {
            Button("Choose Files…") { presentPicker(forPhotos: false) }
            Button { presentPicker(forPhotos: true) } label: { Label("Choose Photos…", symbol: .photo) }
        } label: {
            Label("Attachments", symbol: .plus)
                .opacity(busy ? 0 : 1)
                .overlay {
                    if busy {
                        ProgressView().controlSize(.small)
                    }
                }
        }
        .frame(width: toolSize, height: toolSize)
        .disabled(!enabled || busy || stageFiles == nil).accessibilityIdentifier("agent-chat-attachments")
    }

    private var microphone: some View {
        Button {
            let starting = voice.phase == .idle
            if starting {
                guard isVisible, enabled, !isComposing, scenePhase == .active else { return }
                recordingBaseText = text
                recordingScope = .init(instance: instance, draftID: draftID)
            } else if voice.phase.tapAction == .cancelPreparation {
                recordingScope = nil
            }
            voice.toggleRecording(
                context: starting ? .init(paneMetadata: [title], inputDraft: recordingBaseText) : nil,
                correctionSelection: starting ? correction?.selection : nil
            ) {
                isVisible && enabled && !isComposing && scenePhase == .active
                    && text == recordingBaseText
                    && recordingScope?.matches(instance, draftID: draftID) == true
            }
            if starting, voice.phase == .idle {
                recordingScope = nil
            }
        } label: {
            Group {
                if voice.phase == .requestingPermission || voice.phase == .finalizing {
                    ProgressView().controlSize(.small)
                } else {
                    (voice.isRecording ? Symbols.micFill : Symbols.mic).image
                        .foregroundStyle(voice.isRecording ? Color.red : .primary)
                        .frame(width: voiceHighlightSize, height: voiceHighlightSize)
                        .background(
                            Circle()
                                .fill(voice.isRecording ? Color.red.opacity(0.12) : Color.clear)
                        )
                }
            }
            .frame(width: toolSize, height: toolSize)
            .contentShape(Rectangle())
        }
        .disabled(((!enabled || isComposing) && voice.phase == .idle) || voice.phase.tapAction == .none)
        .accessibilityLabel(voice.isRecording ? "Finish Voice Input" : "Voice Input")
        .accessibilityValue(voice.phase.accessibilityValue)
        .accessibilityHint(voice.phase.accessibilityHint)
        .sensoryFeedback(.impact(weight: .light), trigger: voice.isRecording)
        .accessibilityIdentifier("agent-chat-voice")
    }

    private var commands: some View {
        Group {
            #if os(iOS)
                Button { presentQuickAction(.commands) } label: {
                    Text("/").font(.body.monospaced().bold()).accessibilityLabel("Agent Commands")
                }
            #else
                Menu {
                    ForEach(AgentCommandSection.sections(for: AgentQuickCommand.commands(for: pluginID ?? instance?.pluginID ?? ""))) { section in
                        Section(section.id == .sessionActions ? "Session Actions" : "Native Commands") {
                            ForEach(section.commands) { command in
                                Button(command.text) { insertCommand(command) }
                                    .accessibilityHint("Insert into Terminal, then run it there.")
                            }
                        }
                    }
                } label: { Text("/").font(.body.monospaced().bold()).accessibilityLabel("Agent Commands") }
            #endif
        }
        .frame(width: toolSize, height: toolSize)
        .disabled(!enabled || busy).accessibilityIdentifier("agent-chat-commands")
    }

    private var quickPhrases: some View {
        Group {
            #if os(iOS)
                Button { presentQuickAction(.phrases) } label: {
                    Label("Quick Phrases", symbol: .textBubbleFill)
                }
            #else
                Menu {
                    if let issue = sharedPhrases?.loadError {
                        Text(issue)
                    }
                    if phrases.isEmpty {
                        Text("No saved phrases")
                    }
                    ForEach(phrases) { phrase in
                        Button(phrase.text) { append(phrase.text) }
                    }
                } label: { Label("Quick Phrases", symbol: .textBubbleFill) }

            #endif
        }
        .frame(width: toolSize, height: toolSize)
        .disabled(!enabled || busy).accessibilityIdentifier("agent-chat-phrases")
    }

    private var navigationSize: CGFloat {
        #if os(iOS)
            44
        #else
            24
        #endif
    }

    private var toolSize: CGFloat {
        #if os(iOS)
            44
        #else
            22
        #endif
    }

    private var voiceHighlightSize: CGFloat {
        #if os(iOS)
            30
        #else
            20
        #endif
    }

    private var phrases: [QuickPhrase] {
        sharedPhrases?.phrases ?? []
    }

    private func append(_ value: String) {
        text += (text.isEmpty || text.last?.isWhitespace == true ? "" : " ") + value
    }

    #if os(iOS)
        private func presentQuickAction(_ kind: AgentChatQuickActionList.Kind) {
            guard isVisible, enabled, !busy, let instance else { return }
            quickAction = .init(kind: kind, scope: .init(instance: instance, draftID: draftID))
        }
    #endif

    private func deliverVoiceTranscript() {
        guard let result = voice.takeCompletedTranscript() else { return }
        let scope = recordingScope
        let baseText = recordingBaseText
        recordingScope = nil
        let trimmed = VoiceInputTextComposer.terminalTranscript(result)
        let matchesScope = scope?.matches(instance, draftID: draftID) == true
        let valid = !trimmed.isEmpty && !isComposing && text == baseText && matchesScope && isVisible && enabled && scenePhase == .active
        if valid {
            text = VoiceInputTextComposer.appending(trimmed, to: baseText)
        }
        voice.recordDelivery(enqueued: valid)
    }

    private func cancelVoice() {
        recordingScope = nil
        voice.cancel()
    }

    private func handleScenePhaseChange() {
        #if os(iOS)
            let isIOS = true
        #else
            let isIOS = false
        #endif
        if scenePhase != .active {
            let preservePhotoPicker = AgentChatPhotoPickerLifecycle.shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: pickingPhotos,
                isAuthorizingPhotos: authorizingPhotos,
                scenePhase: scenePhase,
                isIOS: isIOS
            )
            cancel(preservePhotoPicker: preservePhotoPicker)
            return
        }
        if
            pickingPhotos, !AgentChatPhotoPickerLifecycle.isTargetIdentityValid(
                pickerScope,
                instance: instance,
                draftID: draftID,
                isVisible: isVisible
            ) {
            pickingPhotos = false
            authorizingPhotos = false
            pickerScope = nil
        }
    }

    private func cancel(preservePhotoPicker: Bool = false) {
        #if os(iOS)
            quickAction = nil
        #endif
        task?.cancel()
        task = nil
        operationID = nil
        busy = false
        uploading = false
        imagePaste = nil
        importing = false
        if !preservePhotoPicker {
            pickingPhotos = false
            authorizingPhotos = false
            pickerScope = nil
        }
        #if os(macOS)
            photos = []
        #endif
        cancelVoice()
    }

    private func presentPicker(forPhotos: Bool) {
        guard isVisible, enabled, !busy, let instance else { return }
        pickerScope = .init(instance: instance, draftID: draftID)
        pickingPhotos = forPhotos
        importing = !forPhotos
    }

    private func insertCommand(_ command: AgentQuickCommand) {
        guard showsCommands, isVisible, enabled, !busy, let instance, let runInsertCommand else { return }
        perform {
            try await runInsertCommand(command.text, instance)
            try Task.checkCancellation()
            openTerminal()
        }
    }

    private func attach(_ urls: [URL]) {
        guard isVisible, enabled, !busy, let instance else { return }
        perform {
            guard !urls.isEmpty, urls.count <= 16 else { throw AgentWorkflowError("Choose up to 16 files.") }
            var files: [DroppedFile] = []
            var total = 0
            for url in urls {
                let file = try await reader.open(url)
                do {
                    guard file.size <= SendDroppedFiles.maxRawBytes - total else { throw AgentWorkflowError("Attachments exceed the 512 KB transfer limit. Choose fewer or smaller files.") }
                    var data = Data()
                    while data.count < file.size {
                        try Task.checkCancellation()
                        let chunk = try await reader.read(file.id)
                        guard !chunk.isEmpty, chunk.count <= file.size - data.count else { throw AgentWorkflowError("The attachment changed while reading.") }
                        data.append(chunk)
                    }
                    _ = try await reader.finish(file.id)
                    files.append(.init(name: file.name, data: data))
                    total += data.count
                } catch {
                    await reader.close(file.id)
                    throw error
                }
                await reader.close(file.id)
            }
            try await stage(files, scope: .init(instance: instance, draftID: draftID))
        }
    }

    #if os(iOS)
        func testPhotoLibrary(
            backing: PhotoLibraryPickerTestBacking,
            triggerID: UUID?,
            loader: @escaping @MainActor (PhotoLibraryPhoto) async throws -> Data
        ) -> Self {
            var copy = self
            copy.photoLibraryTestBacking = backing
            copy.photoPickerTestTriggerID = triggerID
            copy.loadLibraryPhoto = loader
            return copy
        }

        private func handlePhotoPickerDismiss() {
            authorizingPhotos = false
            if !busy {
                pickerScope = nil
            }
        }

        private func attachLibraryPhotos(_ selected: [PhotoLibraryPhoto]) throws {
            guard !selected.isEmpty else { return }
            let validation = AgentChatPhotoPickerLifecycle.validateSubmission(
                pickerScope,
                instance: instance,
                draftID: draftID,
                isVisible: isVisible,
                enabled: enabled,
                isBusy: busy,
                canStage: stageFiles != nil
            )
            switch validation {
            case let .retryable(message):
                throw AgentWorkflowError(message)
            case let .targetChanged(message):
                pickerScope = nil
                report(message)
                return
            case let .ready(scope):
                pickerScope = nil
                perform {
                    var originals: [Data] = []
                    originals.reserveCapacity(selected.count)
                    for photo in selected {
                        try Task.checkCancellation()
                        let data = if let loadLibraryPhoto {
                            try await loadLibraryPhoto(photo)
                        } else {
                            try await photo.load()
                        }
                        originals.append(data)
                    }
                    let data = originals
                    guard
                        let images = await Task.detached(priority: .userInitiated, operation: {
                            RelayImagePreparer.prepareBatch(data, maxTotalBytes: SendDroppedFiles.maxRawBytes)
                        }).value else { throw AgentWorkflowError("Choose fewer photos to fit the transfer limit.") }
                    try await stage(
                        images.enumerated().map { .init(name: "photo-\($0.offset + 1).\($0.element.format.fileExtension)", data: $0.element.data) },
                        scope: scope
                    )
                }
            }
        }
    #else
        private func attachPhotos() {
            guard !photos.isEmpty else { return }
            guard isVisible, enabled, !busy, let instance, pickerScope?.matches(instance, draftID: draftID) == true else {
                photos = []
                return
            }
            let selected = photos
            photos = []
            pickerScope = nil
            perform {
                var originals: [Data] = []
                for photo in selected {
                    guard let data = try await photo.loadTransferable(type: Data.self) else { throw AgentWorkflowError("This photo could not be read.") }
                    originals.append(data)
                }
                let data = originals
                guard
                    let images = await Task.detached(priority: .userInitiated, operation: {
                        RelayImagePreparer.prepareBatch(data, maxTotalBytes: SendDroppedFiles.maxRawBytes)
                    }).value else { throw AgentWorkflowError("Choose fewer photos to fit the transfer limit.") }
                try await stage(images.enumerated().map { .init(name: "photo-\($0.offset + 1).\($0.element.format.fileExtension)", data: $0.element.data) }, scope: .init(instance: instance, draftID: draftID))
            }
        }
    #endif

    private func pasteImages() {
        guard let paste = imagePaste else { return }
        imagePaste = nil
        guard isVisible, enabled, paste.scope.matches(instance, draftID: draftID) else { return }
        guard !busy else { report("Wait for the current attachment to finish, then paste again.")
            return
        }
        perform {
            guard !paste.sources.isEmpty, paste.sources.count <= 16 else { throw AgentWorkflowError("Choose up to 16 images.") }
            var files: [DroppedFile] = []
            var total = 0
            for source in paste.sources {
                try Task.checkCancellation()
                let image = try await source.load()
                total += image.data.count
                guard total <= SendDroppedFiles.maxRawBytes else { throw AgentWorkflowError("Images exceed the 512 KB transfer limit. Paste fewer images.") }
                files.append(.init(name: image.name, data: image.data))
            }
            try await stage(files, scope: paste.scope)
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        let id = UUID()
        operationID = id
        busy = true
        uploading = true
        task = Task { @MainActor in
            defer {
                if operationID == id {
                    operationID = nil
                    busy = false
                    uploading = false
                    task = nil
                }
            }
            do { try await operation() }
            catch is CancellationError { return }
            catch {
                if operationID == id, !Task.isCancelled {
                    report(error.localizedDescription)
                }
            }
        }
    }

    private func stage(_ files: [DroppedFile], scope: AgentChatInputScope) async throws {
        guard let stageFiles else { throw AgentWorkflowError("Attachments require an updated Host connection.") }
        try Task.checkCancellation()
        let paths = try await stageFiles(files, scope.instance)
        try Task.checkCancellation()
        guard paths.count == files.count else { throw AgentWorkflowError("The Host did not confirm the attachments.") }
        let previews: [(path: String, data: Data)] = zip(files, paths).compactMap { file, path in
            guard ChatStagedAttachmentParser.isImageFilename(file.name), let data = file.data, !data.isEmpty else { return nil }
            return (path: path, data: data)
        }
        if !previews.isEmpty {
            cacheStagedImagePreviews?(scope, previews)
        }
        receiveAttachments(scope, zip(files, paths).map { ChatDraftAttachment(name: $0.0.name, path: $0.1) })
    }
}
