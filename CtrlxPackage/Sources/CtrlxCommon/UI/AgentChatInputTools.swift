import CtrlxNetworking
import Dependencies
#if os(iOS)
    import AVFoundation
#else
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

/// Stable identity of an unstarted Orbiter before its first live instance is prepared.
package struct AgentChatPendingBotIdentity: Equatable, Sendable {
    package let hostID: UUID
    package let conversationID: String
    package let botRevision: Int

    package init(hostID: UUID, conversationID: String, botRevision: Int) {
        self.hostID = hostID
        self.conversationID = conversationID
        self.botRevision = botRevision
    }
}

/// Bind input collected by a system picker or recorder to its original draft.
package struct AgentChatInputScope: Sendable {
    package let instance: AgentWorkflowInstance?
    package let draftID: String
    package let pendingBot: AgentChatPendingBotIdentity?

    package init(instance: AgentWorkflowInstance, draftID: String) {
        self.instance = instance
        self.draftID = draftID
        self.pendingBot = nil
    }

    package init(pendingBot: AgentChatPendingBotIdentity, draftID: String) {
        self.instance = nil
        self.draftID = draftID
        self.pendingBot = pendingBot
    }

    package func matches(
        _ current: AgentWorkflowInstance?,
        draftID: String,
        pendingBot currentBot: AgentChatPendingBotIdentity? = nil
    ) -> Bool {
        guard self.draftID == draftID else { return false }
        if let instance {
            guard let current else { return false }
            return instance.matchesBinding(current)
                && instance.workingDirectory == current.workingDirectory
        }
        guard let pendingBot, let currentBot, currentBot == pendingBot else { return false }
        if let current {
            return current.hostID == pendingBot.hostID
        }
        return true
    }
}

/// Camera permission status abstracted so denied/restricted and first-time
/// `.notDetermined` authorization paths stay deterministic in tests.
package enum AgentChatCameraAccessStatus: Equatable, Sendable {
    case authorized
    case notDetermined
    case denied

    #if os(iOS)
        static var current: Self {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                .authorized
            case .notDetermined:
                .notDetermined
            case .denied, .restricted:
                .denied
            @unknown default:
                .denied
            }
        }
    #endif
}

/// Coordinates transient deactivation during iOS photo-library and camera prompts
/// and re-validates draft/target binding when returning to the active scene.
package enum AgentChatPhotoPickerLifecycle {
    package static let maximumPhotos = 8
    package static let cameraDeniedMessage = "Camera access is turned off for CtrlX. Enable Camera in Settings to take photos."
    package static let targetChangedAttachmentMessage = "The Agent conversation changed. The attachment was not added to this draft."
    package static let cancelledPendingCameraPhotoMessage = "The captured photo was not attached. Take the photo again."

    package enum SubmissionValidation: Equatable, Sendable {
        case ready(AgentChatInputScope)
        case retryable(String)
        case targetChanged(String)
    }

    package enum CameraLaunchDecision: Equatable, Sendable {
        case presentCamera
        case requestAuthorization
        case unavailable(String)
        case denied(String)
    }

    package struct PendingCameraPhoto: Sendable {
        package let scope: AgentChatInputScope
        package let data: Data

        package init(scope: AgentChatInputScope, data: Data) {
            self.scope = scope
            self.data = data
        }
    }

    package enum CameraSubmissionAction: Equatable, Sendable {
        case upload(AgentChatInputScope)
        case deferUntilReady(String)
        case fail(String)
    }

    package struct Preservation: Equatable, Sendable {
        package let preservePhotos: Bool
        package let preserveCamera: Bool
    }

    package static func cameraLaunchDecision(
        available: Bool,
        status: AgentChatCameraAccessStatus
    ) -> CameraLaunchDecision {
        guard available else {
            return .unavailable("Camera is unavailable on this device.")
        }
        switch status {
        case .authorized:
            return .presentCamera
        case .notDetermined:
            return .requestAuthorization
        case .denied:
            return .denied(cameraDeniedMessage)
        }
    }

    package static func shouldPreservePickerOnSceneDeactivation(
        isPickingPhotos: Bool,
        isAuthorizingPhotos: Bool,
        scenePhase: ScenePhase,
        isIOS: Bool
    ) -> Bool {
        isIOS && isPickingPhotos && isAuthorizingPhotos && scenePhase == .inactive
    }

    package static func shouldPreserveMediaPickerOnSceneDeactivation(
        isPickingPhotos: Bool,
        isAuthorizingPhotos: Bool,
        isTakingPhoto: Bool,
        isAuthorizingCamera: Bool = false,
        hasPendingCameraPhoto: Bool = false,
        scenePhase: ScenePhase,
        isIOS: Bool
    ) -> Preservation {
        Preservation(
            preservePhotos: shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: isPickingPhotos,
                isAuthorizingPhotos: isAuthorizingPhotos,
                scenePhase: scenePhase,
                isIOS: isIOS
            ),
            preserveCamera: isIOS && (isTakingPhoto || isAuthorizingCamera || hasPendingCameraPhoto) && scenePhase == .inactive
        )
    }

    package static func shouldIgnoreDisappear(
        isTakingPhoto: Bool,
        isIOS: Bool
    ) -> Bool {
        isIOS && isTakingPhoto
    }

    package static func resolveCameraSubmission(
        _ scope: AgentChatInputScope?,
        instance: AgentWorkflowInstance?,
        draftID: String,
        pendingBot: AgentChatPendingBotIdentity? = nil,
        isVisible: Bool,
        sceneActive: Bool,
        enabled: Bool,
        isBusy: Bool,
        canStage: Bool
    ) -> CameraSubmissionAction {
        guard isVisible, let scope, scope.matches(instance, draftID: draftID, pendingBot: pendingBot) else {
            return .fail(targetChangedAttachmentMessage)
        }
        guard sceneActive, enabled, !isBusy else {
            return .deferUntilReady("Reconnecting to the Agent session. Your photo will attach once connected.")
        }
        guard canStage else {
            return .fail("Attachments require an updated Host connection.")
        }
        return .upload(scope)
    }

    /// On returning from `.inactive` (e.g. Photos or Camera permission alert), only close immediately
    /// if visibility or target identity changed; transient `enabled == false` while the parent
    /// view refreshes its snapshot is tolerated until submission.
    package static func isTargetIdentityValid(
        _ scope: AgentChatInputScope?,
        instance: AgentWorkflowInstance?,
        draftID: String,
        pendingBot: AgentChatPendingBotIdentity? = nil,
        isVisible: Bool
    ) -> Bool {
        guard isVisible, let scope else { return false }
        return scope.matches(instance, draftID: draftID, pendingBot: pendingBot)
    }

    package static func validateSubmission(
        _ scope: AgentChatInputScope?,
        instance: AgentWorkflowInstance?,
        draftID: String,
        pendingBot: AgentChatPendingBotIdentity? = nil,
        isVisible: Bool,
        enabled: Bool,
        isBusy: Bool,
        canStage: Bool,
        targetChangedMessage: String = "The Agent conversation changed. Open Photo Library again to attach photos."
    ) -> SubmissionValidation {
        guard isVisible, let scope, scope.matches(instance, draftID: draftID, pendingBot: pendingBot) else {
            return .targetChanged(targetChangedMessage)
        }
        guard !isBusy else {
            return .retryable("Wait for the current attachment to finish, then try again.")
        }
        guard enabled else {
            return .retryable("Reconnecting to the Agent session. Try Add again in a moment.")
        }
        guard canStage else {
            return .retryable("Attachments require an updated Host connection.")
        }
        return .ready(scope)
    }
}

extension AgentChatInputScope: Equatable {
    package static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.draftID == rhs.draftID, lhs.pendingBot == rhs.pendingBot else { return false }
        switch (lhs.instance, rhs.instance) {
        case let (.some(a), .some(b)):
            return a.matchesBinding(b) && a.workingDirectory == b.workingDirectory
        case (.none, .none):
            return true
        default:
            return false
        }
    }
}

@MainActor
struct AgentChatImagePaste {
    let id = UUID()
    let scope: AgentChatInputScope
    let sources: [AgentWorkflowImageSource]
}

/// Captures bounded in-memory chat context for voice correction at recording start.
/// Only verified current-session messages are included; chat text stays in read-only
/// `terminalText` and is never mined for ASR `contextualTerms`.
enum AgentChatVoiceContext {
    static let maximumMessages = 6
    static let maximumMessageCharacters = 2_000

    static func paneMetadata(title: String, workingDirectory: String?) -> [String] {
        var metadata: [String] = []
        let normalizedTitle = singleLineMetadata(title)
        if !normalizedTitle.isEmpty {
            metadata.append("Chat: \(normalizedTitle)")
        }
        if let workingDirectory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !workingDirectory.isEmpty {
            metadata.append("Current path: \(workingDirectory)")
        }
        return metadata
    }

    static func singleLineMetadata(_ value: String) -> String {
        value
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func recentMessagesText(from messages: [RichChatMessage], isVerified: Bool) -> String? {
        guard isVerified, !messages.isEmpty else { return nil }
        var blocks: [String] = []
        for message in messages.suffix(maximumMessages) {
            var parts: [String] = []
            let userText = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !userText.isEmpty {
                parts.append("User: \(bounded(userText))")
            }
            if let answer = message.answer?.trimmingCharacters(in: .whitespacesAndNewlines), !answer.isEmpty {
                parts.append("Assistant: \(bounded(answer))")
            }
            if !parts.isEmpty {
                blocks.append(parts.joined(separator: "\n"))
            }
        }
        guard !blocks.isEmpty else { return nil }
        return blocks.joined(separator: "\n\n")
    }

    static func snapshot(
        title: String,
        workingDirectory: String?,
        messages: [RichChatMessage] = [],
        isVerified: Bool = false,
        inputDraft: String? = nil
    ) -> VoiceInputContextSnapshot {
        VoiceInputContextSnapshot(
            paneMetadata: paneMetadata(title: title, workingDirectory: workingDirectory),
            terminalText: recentMessagesText(from: messages, isVerified: isVerified),
            inputDraft: inputDraft
        )
    }

    private static func bounded(_ text: String) -> String {
        guard text.count > maximumMessageCharacters else { return text }
        return "…" + text.suffix(maximumMessageCharacters - 1)
    }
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
        var cameraAvailable: @MainActor () -> Bool = { UIImagePickerController.isSourceTypeAvailable(.camera) }
        var cameraAccessStatus: @MainActor () -> AgentChatCameraAccessStatus = { .current }
        var requestCameraAccess: @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .video) }
        var testCameraView: ((@escaping (Data) -> Void, @escaping () -> Void) -> AnyView)?
    #else
        var cameraAvailable: @MainActor () -> Bool = { false }
        var cameraAccessStatus: @MainActor () -> AgentChatCameraAccessStatus = { .denied }
        var requestCameraAccess: @MainActor () async -> Bool = { false }
    #endif
    var cameraPickerTestTriggerID: UUID?
    var cameraCaptureTestTrigger: (id: UUID, data: Data?)?
    var fileImportTestTrigger: (id: UUID, urls: [URL])?
    var filePickerPresentTestTriggerID: UUID?
    var filePickerCancelTestTriggerID: UUID?
    var pasteImageTestTriggerID: UUID?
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
    let pendingBot: AgentChatPendingBotIdentity?
    let draftID: String
    let isVisible: Bool
    let enabled: Bool
    let openTerminal: () -> Void
    let report: (String) -> Void
    let onAttachmentInterrupted: ((String) -> Void)?
    let prepareInstanceForAttachments: (@MainActor (AgentChatPendingBotIdentity) async throws -> AgentWorkflowInstance)?
    let stageFiles: (@MainActor ([DroppedFile], AgentWorkflowInstance) async throws -> [String])?
    let runInsertCommand: (@MainActor (String, AgentWorkflowInstance) async throws -> Void)?
    @Binding var imagePaste: AgentChatImagePaste?
    @Binding var uploading: Bool
    let receiveAttachments: (AgentChatInputScope, [ChatDraftAttachment]) -> Void
    let cacheStagedImagePreviews: ((AgentChatInputScope, [(path: String, data: Data)]) -> Void)?
    let voiceContextSnapshot: (@MainActor (_ inputDraft: String) -> VoiceInputContextSnapshot)?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.agentChatQuickPhrases) private var sharedPhrases
    @Environment(\.agentChatVoiceCorrection) private var correction
    @Dependency(ClipboardClient.self) private var clipboard
    @State private var voice: VoiceInputController
    @State private var recordingScope: VoiceScope?
    @State private var recordingBaseText = ""
    @State private var pickerScope: AgentChatInputScope?
    @State private var activeOperationScope: AgentChatInputScope?
    @State private var pendingCameraPhoto: AgentChatPhotoPickerLifecycle.PendingCameraPhoto?
    @State private var pickingPhotos = false
    @State private var authorizingPhotos = false
    @State private var authorizingCamera = false
    @State private var cameraAuthTask: Task<Void, Never>?
    @State private var importing = false
    @State private var takingPhoto = false
    @State private var capturedCameraPhoto: Data?
    #if !os(iOS)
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
        pendingBot: AgentChatPendingBotIdentity? = nil,
        draftID: String,
        isVisible: Bool,
        enabled: Bool,
        openTerminal: @escaping () -> Void,
        report: @escaping (String) -> Void,
        onAttachmentInterrupted: ((String) -> Void)? = nil,
        prepareInstanceForAttachments: (@MainActor (AgentChatPendingBotIdentity) async throws -> AgentWorkflowInstance)? = nil,
        stageFiles: (@MainActor ([DroppedFile], AgentWorkflowInstance) async throws -> [String])? = nil,
        insertCommand: (@MainActor (String, AgentWorkflowInstance) async throws -> Void)? = nil,
        imagePaste: Binding<AgentChatImagePaste?> = .constant(nil),
        uploading: Binding<Bool> = .constant(false),
        receiveAttachments: @escaping (AgentChatInputScope, [ChatDraftAttachment]) -> Void = { _, _ in },
        cacheStagedImagePreviews: ((AgentChatInputScope, [(path: String, data: Data)]) -> Void)? = nil,
        voiceContextSnapshot: (@MainActor (_ inputDraft: String) -> VoiceInputContextSnapshot)? = nil,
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
        self.pendingBot = pendingBot
        self.draftID = draftID
        self.isVisible = isVisible
        self.enabled = enabled
        self.openTerminal = openTerminal
        self.report = report
        self.onAttachmentInterrupted = onAttachmentInterrupted
        self.prepareInstanceForAttachments = prepareInstanceForAttachments
        self.stageFiles = stageFiles
        self.runInsertCommand = insertCommand
        self._imagePaste = imagePaste
        self._uploading = uploading
        self.receiveAttachments = receiveAttachments
        self.cacheStagedImagePreviews = cacheStagedImagePreviews
        self.voiceContextSnapshot = voiceContextSnapshot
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
        inputActionObservers
            .onChange(of: draftID) { cancel(reportTargetChange: true) }
            .onChange(of: pendingBot) { previous, current in
                if previous != current {
                    cancel(reportTargetChange: true)
                }
            }
            .onChange(of: instance) { previous, current in
                handleInstanceChange(previous: previous, current: current)
            }
            .onChange(of: isVisible) {
                if !isVisible {
                    cancel()
                }
            }
            .onChange(of: enabled) {
                if !enabled {
                    cancelVoice()
                } else {
                    resumePendingCameraPhotoIfReady()
                }
            }
            .onChange(of: busy) {
                if !busy {
                    resumePendingCameraPhotoIfReady()
                }
            }
            .onChange(of: stageFiles != nil) {
                if stageFiles != nil {
                    resumePendingCameraPhotoIfReady()
                }
            }
            .onChange(of: scenePhase) {
                handleScenePhaseChange()
            }
            .onDisappear(perform: handleDisappear)
            .modifier(VoiceInputErrorAlert(voice: voice))
    }

    private var inputActionObservers: some View {
        mediaPresentations
            .onChange(of: cameraPickerTestTriggerID) {
                if cameraPickerTestTriggerID != nil {
                    presentCamera()
                }
            }
            .onChange(of: cameraCaptureTestTrigger?.id) {
                handleCameraCaptureTestTrigger()
            }
            .onChange(of: fileImportTestTrigger?.id) {
                handleFileImportTestTrigger()
            }
            .onChange(of: filePickerPresentTestTriggerID) {
                if filePickerPresentTestTriggerID != nil {
                    presentPicker(forPhotos: false)
                }
            }
            .onChange(of: filePickerCancelTestTriggerID) {
                if filePickerCancelTestTriggerID != nil {
                    importing = false
                    handleFileImportCancellation()
                }
            }
            .onChange(of: pasteImageTestTriggerID) {
                if pasteImageTestTriggerID != nil {
                    pasteClipboardImage()
                }
            }
            .fileImporter(
                isPresented: $importing,
                allowedContentTypes: [.data, .image],
                allowsMultipleSelection: true,
                onCompletion: handleFileImportResult,
                onCancellation: handleFileImportCancellation
            )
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
    }

    private var toolbarLayout: some View {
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
    }

    private var mediaPresentations: some View {
        toolbarLayout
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
            .fullScreenCover(isPresented: $takingPhoto, onDismiss: handleCameraDismiss) {
                if let testCameraView {
                    testCameraView(
                        { data in
                            capturedCameraPhoto = data
                            takingPhoto = false
                        },
                        {
                            capturedCameraPhoto = nil
                            takingPhoto = false
                        }
                    )
                } else {
                    CameraImagePicker(
                        onCapture: { data in
                            capturedCameraPhoto = data
                            takingPhoto = false
                        },
                        onCancel: {
                            capturedCameraPhoto = nil
                            takingPhoto = false
                        }
                    )
                    .ignoresSafeArea()
                }
            }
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
        #else
            .photosPicker(isPresented: $pickingPhotos, selection: $photos, maxSelectionCount: AgentChatPhotoPickerLifecycle.maximumPhotos, matching: .images)
            .onChange(of: photos) { attachPhotos() }
            .onChange(of: pickingPhotos) { _, presented in
                if !presented, photos.isEmpty, !busy {
                    pickerScope = nil
                }
            }
        #endif
    }

    private var attachments: some View {
        Menu {
            #if os(iOS)
                Button { presentPicker(forPhotos: true) } label: {
                    Label("Photo Library…", symbol: .photoBadgePlus)
                }
                Button { presentPicker(forPhotos: false) } label: {
                    Label("Choose Files…", symbol: .folder)
                }
                Button { presentCamera() } label: {
                    Label("Take Photo", symbol: .camera)
                }
                .disabled(!cameraAvailable())
                Button { pasteClipboardImage() } label: {
                    Label("Paste Image", symbol: .docOnClipboard)
                }
            #else
                Button { presentPicker(forPhotos: false) } label: {
                    Label("Choose Files…", symbol: .folder)
                }
                Button { presentPicker(forPhotos: true) } label: {
                    Label("Choose Photos…", symbol: .photo)
                }
                Button { pasteClipboardImage() } label: {
                    Label("Paste Image", symbol: .docOnClipboard)
                }
            #endif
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
        .disabled(!enabled || busy || authorizingCamera || stageFiles == nil).accessibilityIdentifier("agent-chat-attachments")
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
            let capturedContext: VoiceInputContextSnapshot? = if starting {
                voiceContextSnapshot?(recordingBaseText)
                    ?? AgentChatVoiceContext.snapshot(
                        title: title,
                        workingDirectory: instance?.workingDirectory,
                        inputDraft: recordingBaseText
                    )
            } else {
                nil
            }
            voice.toggleRecording(
                context: capturedContext,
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

    private var currentInputScope: AgentChatInputScope? {
        if let instance {
            return .init(instance: instance, draftID: draftID)
        }
        if let pendingBot, prepareInstanceForAttachments != nil {
            return .init(pendingBot: pendingBot, draftID: draftID)
        }
        return nil
    }

    private var hasActiveAttachmentWork: Bool {
        activeOperationScope != nil
            || pickerScope != nil
            || pendingCameraPhoto != nil
            || imagePaste != nil
            || pickingPhotos
            || importing
            || authorizingCamera
            || takingPhoto
    }

    private func handleCameraCaptureTestTrigger() {
        guard let trigger = cameraCaptureTestTrigger else { return }
        capturedCameraPhoto = trigger.data
        takingPhoto = false
        handleCameraDismiss()
    }

    private func handleFileImportTestTrigger() {
        guard let trigger = fileImportTestTrigger, let scope = currentInputScope else { return }
        attach(trigger.urls, scope: scope)
    }

    private func handleFileImportCancellation() {
        pickerScope = nil
    }

    private func handleFileImportResult(_ result: Result<[URL], any Error>) {
        guard let capturedScope = pickerScope else { return }
        pickerScope = nil
        switch result {
        case let .success(urls):
            guard !urls.isEmpty else { return }
            guard isVisible, capturedScope.matches(instance, draftID: draftID, pendingBot: pendingBot) else {
                if isVisible {
                    report(AgentChatPhotoPickerLifecycle.targetChangedAttachmentMessage)
                }
                return
            }
            attach(urls, scope: capturedScope)
        case let .failure(error):
            if isVisible {
                report(error.localizedDescription)
            }
        }
    }

    private func handleInstanceChange(previous: AgentWorkflowInstance?, current: AgentWorkflowInstance?) {
        if let previous, let current, previous.matchesBinding(current), previous.workingDirectory == current.workingDirectory {
            return
        }
        // Allow an unstarted Orbiter's own prepareBot transition (`nil -> first instance`)
        // to continue staging its already-validated attachment batch without cancelling itself.
        if
            previous == nil,
            let current,
            activeOperationScope?.matches(current, draftID: draftID, pendingBot: pendingBot) == true
                || pendingCameraPhoto?.scope.matches(current, draftID: draftID, pendingBot: pendingBot) == true {
            resumePendingCameraPhotoIfReady()
            return
        }
        cancel(reportTargetChange: true)
    }

    private func handleDisappear() {
        #if os(iOS)
            let isIOS = true
        #else
            let isIOS = false
        #endif
        guard !AgentChatPhotoPickerLifecycle.shouldIgnoreDisappear(isTakingPhoto: takingPhoto, isIOS: isIOS) else {
            return
        }
        if isVisible, scenePhase == .active, hasActiveAttachmentWork {
            onAttachmentInterrupted?(AgentChatPhotoPickerLifecycle.targetChangedAttachmentMessage)
        }
        cancel()
    }

    private func handleScenePhaseChange() {
        #if os(iOS)
            let isIOS = true
        #else
            let isIOS = false
        #endif
        if scenePhase != .active {
            let preservation = AgentChatPhotoPickerLifecycle.shouldPreserveMediaPickerOnSceneDeactivation(
                isPickingPhotos: pickingPhotos,
                isAuthorizingPhotos: authorizingPhotos,
                isTakingPhoto: takingPhoto,
                isAuthorizingCamera: authorizingCamera,
                hasPendingCameraPhoto: pendingCameraPhoto != nil,
                scenePhase: scenePhase,
                isIOS: isIOS
            )
            cancel(
                preservePhotoPicker: preservation.preservePhotos,
                preserveCamera: preservation.preserveCamera
            )
            return
        }
        if
            pickingPhotos || takingPhoto || authorizingCamera,
            !AgentChatPhotoPickerLifecycle.isTargetIdentityValid(
                pickerScope,
                instance: instance,
                draftID: draftID,
                pendingBot: pendingBot,
                isVisible: isVisible
            ) {
            pickingPhotos = false
            authorizingPhotos = false
            authorizingCamera = false
            cameraAuthTask?.cancel()
            cameraAuthTask = nil
            takingPhoto = false
            capturedCameraPhoto = nil
            pickerScope = nil
            if isVisible {
                report(AgentChatPhotoPickerLifecycle.targetChangedAttachmentMessage)
            }
        }
        resumePendingCameraPhotoIfReady()
    }

    private func cancel(
        preservePhotoPicker: Bool = false,
        preserveCamera: Bool = false,
        reportTargetChange: Bool = false
    ) {
        let shouldReportTargetChange = reportTargetChange && isVisible && hasActiveAttachmentWork
        let discardedPendingCameraPhoto = !preserveCamera && pendingCameraPhoto != nil
        #if os(iOS)
            quickAction = nil
        #endif
        task?.cancel()
        task = nil
        operationID = nil
        activeOperationScope = nil
        busy = false
        uploading = false
        imagePaste = nil
        importing = false
        if !preservePhotoPicker {
            pickingPhotos = false
            authorizingPhotos = false
        }
        if !preserveCamera {
            authorizingCamera = false
            cameraAuthTask?.cancel()
            cameraAuthTask = nil
            takingPhoto = false
            capturedCameraPhoto = nil
            pendingCameraPhoto = nil
        }
        #if !os(iOS)
            photos = []
        #endif
        if !preservePhotoPicker && !preserveCamera {
            pickerScope = nil
        }
        cancelVoice()
        if shouldReportTargetChange {
            report(AgentChatPhotoPickerLifecycle.targetChangedAttachmentMessage)
        } else if discardedPendingCameraPhoto, isVisible {
            report(AgentChatPhotoPickerLifecycle.cancelledPendingCameraPhotoMessage)
        }
    }

    private func presentPicker(forPhotos: Bool) {
        guard isVisible, enabled, !busy, !authorizingCamera, let scope = currentInputScope else { return }
        pendingCameraPhoto = nil
        pickerScope = scope
        pickingPhotos = forPhotos
        importing = !forPhotos
    }

    private func presentCamera() {
        guard isVisible, enabled, !busy, !authorizingCamera, let scope = currentInputScope else { return }
        pendingCameraPhoto = nil
        switch AgentChatPhotoPickerLifecycle.cameraLaunchDecision(
            available: cameraAvailable(),
            status: cameraAccessStatus()
        ) {
        case .presentCamera:
            pickerScope = scope
            capturedCameraPhoto = nil
            takingPhoto = true
        case .requestAuthorization:
            pickerScope = scope
            authorizingCamera = true
            cameraAuthTask?.cancel()
            cameraAuthTask = Task { @MainActor in
                let granted = await requestCameraAccess()
                guard !Task.isCancelled else { return }
                authorizingCamera = false
                cameraAuthTask = nil
                guard
                    isVisible,
                    let activeScope = pickerScope,
                    activeScope.matches(instance, draftID: draftID, pendingBot: pendingBot) else {
                    pickerScope = nil
                    if isVisible {
                        report(AgentChatPhotoPickerLifecycle.targetChangedAttachmentMessage)
                    }
                    return
                }
                guard granted else {
                    pickerScope = nil
                    report(AgentChatPhotoPickerLifecycle.cameraDeniedMessage)
                    return
                }
                capturedCameraPhoto = nil
                takingPhoto = true
            }
        case let .unavailable(message), let .denied(message):
            report(message)
        }
    }

    private func handleCameraDismiss() {
        let photo = capturedCameraPhoto
        capturedCameraPhoto = nil
        let capturedScope = pickerScope
        pickerScope = nil
        guard let photo else {
            if cameraAccessStatus() == .denied, isVisible {
                report(AgentChatPhotoPickerLifecycle.cameraDeniedMessage)
            }
            return
        }
        submitCameraPhoto(photo, scope: capturedScope)
    }

    private func submitCameraPhoto(_ photo: Data, scope capturedScope: AgentChatInputScope?) {
        switch AgentChatPhotoPickerLifecycle.resolveCameraSubmission(
            capturedScope,
            instance: instance,
            draftID: draftID,
            pendingBot: pendingBot,
            isVisible: isVisible,
            sceneActive: scenePhase == .active,
            enabled: enabled,
            isBusy: busy,
            canStage: stageFiles != nil
        ) {
        case let .upload(scope):
            pendingCameraPhoto = nil
            uploadCameraPhoto(photo, scope: scope)
        case let .deferUntilReady(message):
            if let capturedScope {
                pendingCameraPhoto = .init(scope: capturedScope, data: photo)
            }
            report(message)
        case let .fail(message):
            pendingCameraPhoto = nil
            report(message)
        }
    }

    private func resumePendingCameraPhotoIfReady() {
        guard let pending = pendingCameraPhoto else { return }
        switch AgentChatPhotoPickerLifecycle.resolveCameraSubmission(
            pending.scope,
            instance: instance,
            draftID: draftID,
            pendingBot: pendingBot,
            isVisible: isVisible,
            sceneActive: scenePhase == .active,
            enabled: enabled,
            isBusy: busy,
            canStage: stageFiles != nil
        ) {
        case let .upload(scope):
            pendingCameraPhoto = nil
            uploadCameraPhoto(pending.data, scope: scope)
        case .deferUntilReady:
            return
        case let .fail(message):
            pendingCameraPhoto = nil
            if isVisible {
                report(message)
            }
        }
    }

    private func uploadCameraPhoto(_ photo: Data, scope: AgentChatInputScope) {
        perform(scope: scope) {
            guard
                let images = await Task.detached(priority: .userInitiated, operation: {
                    RelayImagePreparer.prepareBatch([photo], maxTotalBytes: SendDroppedFiles.maxRawBytes)
                }).value,
                let prepared = images.first else {
                throw AgentWorkflowError("This photo exceeds the 512 KB transfer limit.")
            }
            try await stage(
                [.init(name: "camera-photo.\(prepared.format.fileExtension)", data: prepared.data)],
                scope: scope
            )
        }
    }

    func testCameraFlow(
        available: @escaping @MainActor () -> Bool = { true },
        accessStatus: @escaping @MainActor () -> AgentChatCameraAccessStatus = { .authorized },
        requestAccess: @escaping @MainActor () async -> Bool = { true },
        presentTriggerID: UUID? = nil,
        captureTrigger: (id: UUID, data: Data?)? = nil
    ) -> Self {
        var copy = self
        copy.cameraAvailable = available
        copy.cameraAccessStatus = accessStatus
        copy.requestCameraAccess = requestAccess
        copy.cameraPickerTestTriggerID = presentTriggerID
        copy.cameraCaptureTestTrigger = captureTrigger
        return copy
    }

    func testFileImport(
        trigger: (id: UUID, urls: [URL])? = nil,
        presentTriggerID: UUID? = nil,
        cancelTriggerID: UUID? = nil
    ) -> Self {
        var copy = self
        copy.fileImportTestTrigger = trigger
        copy.filePickerPresentTestTriggerID = presentTriggerID
        copy.filePickerCancelTestTriggerID = cancelTriggerID
        return copy
    }

    func testPasteImage(triggerID: UUID?) -> Self {
        var copy = self
        copy.pasteImageTestTriggerID = triggerID
        return copy
    }

    private func pasteClipboardImage() {
        guard isVisible, enabled, !busy, !authorizingCamera, let scope = currentInputScope else { return }
        pendingCameraPhoto = nil
        let rawImages: [Data]
        do {
            if let note = try clipboard.imageNoteContent(), !note.images.isEmpty {
                rawImages = note.images.map(\.data)
            } else if let image = clipboard.getImage() {
                rawImages = [image.data]
            } else {
                report("Copy an image before pasting.")
                return
            }
        } catch {
            report(error.localizedDescription)
            return
        }
        guard rawImages.count <= 16 else {
            report("Choose up to 16 images.")
            return
        }
        perform(scope: scope) {
            guard
                let prepared = await Task.detached(priority: .userInitiated, operation: {
                    RelayImagePreparer.prepareBatch(rawImages, maxTotalBytes: SendDroppedFiles.maxRawBytes)
                }).value else {
                throw AgentWorkflowError("Images exceed the 512 KB transfer limit. Paste fewer images.")
            }
            try await stage(
                prepared.enumerated().map { .init(name: "clipboard-\($0.offset + 1).\($0.element.format.fileExtension)", data: $0.element.data) },
                scope: scope
            )
        }
    }

    private func insertCommand(_ command: AgentQuickCommand) {
        guard showsCommands, isVisible, enabled, !busy, let instance, let runInsertCommand else { return }
        perform {
            try await runInsertCommand(command.text, instance)
            try Task.checkCancellation()
            openTerminal()
        }
    }

    private func attach(_ urls: [URL], scope: AgentChatInputScope) {
        guard isVisible, enabled, !busy, scope.matches(instance, draftID: draftID, pendingBot: pendingBot) else { return }
        perform(scope: scope) {
            guard !urls.isEmpty, urls.count <= 16 else { throw AgentWorkflowError("Choose up to 16 files.") }
            var files: [DroppedFile] = []
            var total = 0
            for url in urls {
                let file = try await reader.open(url)
                do {
                    guard ChatStagedAttachmentParser.isValidUploadFilename(file.name) else {
                        throw AgentWorkflowError("An attachment has an invalid name.")
                    }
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
            try await stage(files, scope: scope)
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

        func testCamera(
            available: @escaping @MainActor () -> Bool = { true },
            accessStatus: @escaping @MainActor () -> AgentChatCameraAccessStatus = { .authorized },
            requestAccess: @escaping @MainActor () async -> Bool = { true },
            triggerID: UUID?,
            view: ((@escaping (Data) -> Void, @escaping () -> Void) -> AnyView)? = nil
        ) -> Self {
            var copy = self
            copy.cameraAvailable = available
            copy.cameraAccessStatus = accessStatus
            copy.requestCameraAccess = requestAccess
            copy.cameraPickerTestTriggerID = triggerID
            copy.testCameraView = view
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
                pendingBot: pendingBot,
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
                perform(scope: scope) {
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
            guard
                isVisible, enabled, !busy,
                let capturedScope = pickerScope,
                capturedScope.matches(instance, draftID: draftID, pendingBot: pendingBot) else {
                let mismatched = pickerScope != nil && isVisible
                photos = []
                pickerScope = nil
                if mismatched {
                    report(AgentChatPhotoPickerLifecycle.targetChangedAttachmentMessage)
                }
                return
            }
            let selected = photos
            photos = []
            pickerScope = nil
            perform(scope: capturedScope) {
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
                try await stage(images.enumerated().map { .init(name: "photo-\($0.offset + 1).\($0.element.format.fileExtension)", data: $0.element.data) }, scope: capturedScope)
            }
        }
    #endif

    private func pasteImages() {
        guard let paste = imagePaste else { return }
        imagePaste = nil
        guard isVisible, enabled else { return }
        guard paste.scope.matches(instance, draftID: draftID, pendingBot: pendingBot) else {
            report(AgentChatPhotoPickerLifecycle.targetChangedAttachmentMessage)
            return
        }
        guard !busy, !authorizingCamera else {
            report("Wait for the current attachment to finish, then paste again.")
            return
        }
        pendingCameraPhoto = nil
        perform(scope: paste.scope) {
            guard !paste.sources.isEmpty, paste.sources.count <= 16 else { throw AgentWorkflowError("Choose up to 16 images.") }
            var files: [DroppedFile] = []
            var total = 0
            for source in paste.sources {
                try Task.checkCancellation()
                let image = try await source.load()
                guard ChatStagedAttachmentParser.isValidUploadFilename(image.name) else {
                    throw AgentWorkflowError("An attachment has an invalid name.")
                }
                total += image.data.count
                guard total <= SendDroppedFiles.maxRawBytes else { throw AgentWorkflowError("Images exceed the 512 KB transfer limit. Paste fewer images.") }
                files.append(.init(name: image.name, data: image.data))
            }
            try await stage(files, scope: paste.scope)
        }
    }

    private func perform(
        scope: AgentChatInputScope? = nil,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        let id = UUID()
        operationID = id
        activeOperationScope = scope
        busy = true
        uploading = true
        task = Task { @MainActor in
            defer {
                if operationID == id {
                    operationID = nil
                    activeOperationScope = nil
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
        let targetInstance: AgentWorkflowInstance
        let resolvedScope: AgentChatInputScope
        if let existing = scope.instance {
            targetInstance = existing
            resolvedScope = scope
        } else if let pending = scope.pendingBot {
            if let liveInstance = instance, scope.matches(liveInstance, draftID: scope.draftID, pendingBot: pendingBot) {
                targetInstance = liveInstance
                resolvedScope = .init(instance: liveInstance, draftID: scope.draftID)
            } else if let prepareInstanceForAttachments {
                let prepared = try await prepareInstanceForAttachments(pending)
                try Task.checkCancellation()
                guard scope.matches(prepared, draftID: scope.draftID, pendingBot: pending) else {
                    throw AgentWorkflowError("The Agent conversation changed. Refresh before attaching files.")
                }
                targetInstance = prepared
                resolvedScope = .init(instance: prepared, draftID: scope.draftID)
            } else {
                throw AgentWorkflowError("Wait for the current Agent chat to be ready before attaching files.")
            }
        } else {
            throw AgentWorkflowError("Wait for the current Agent chat to be ready before attaching files.")
        }
        let paths = try await stageFiles(files, targetInstance)
        try Task.checkCancellation()
        guard paths.count == files.count else { throw AgentWorkflowError("The Host did not confirm the attachments.") }
        let previews: [(path: String, data: Data)] = zip(files, paths).compactMap { file, path in
            guard ChatStagedAttachmentParser.isImageFilename(file.name), let data = file.data, !data.isEmpty else { return nil }
            return (path: path, data: data)
        }
        if !previews.isEmpty {
            cacheStagedImagePreviews?(resolvedScope, previews)
        }
        receiveAttachments(resolvedScope, zip(files, paths).map { ChatDraftAttachment(name: $0.0.name, path: $0.1) })
    }
}
