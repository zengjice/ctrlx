#if os(iOS) || os(macOS)
    import AVFoundation
    import Dependencies
    import Foundation
    import Observation
    import Speech

    @Observable
    @MainActor
    final public class VoiceInputController {
        typealias Correct = @MainActor (
            VoiceRecognitionResult, [String], VoiceInputContextSnapshot?, VoiceCorrectionSelection?,
            (VoiceInputStage) -> Void
        ) async -> VoiceCorrectionResult

        public private(set) var phase: VoiceInputPhase = .idle
        public private(set) var isAwaitingAuthorization = false
        public private(set) var stage: VoiceInputStage = .preparing
        public private(set) var transcript = ""
        /// Only successful finalization publishes a result for one-shot input surfaces.
        public private(set) var completedTranscript: String?
        public var errorMessage: String?
        public private(set) var correctionNotice: String?
        private(set) var reviewTranscripts: VoiceRecognitionResult?
        private(set) var debugReport: VoiceInputDebugReport?
        @ObservationIgnored private var pendingCorrectionNotice: String?
        @ObservationIgnored private var pendingDebugReport: VoiceInputDebugReport?

        @ObservationIgnored private var audioEngine: AVAudioEngine?
        @ObservationIgnored @Dependency(VoiceInputAuthorization.self) private var authorization
        @ObservationIgnored @Dependency(VoiceInputAvailability.self) private var availability
        @ObservationIgnored @Dependency(PreferencesService.self) private var preferences
        @ObservationIgnored @Dependency(PersonalVocabularyClient.self) private var vocabulary
        @ObservationIgnored @Dependency(VoiceInputDebugLogClient.self) private var debugLog
        @ObservationIgnored private let audioMonitor = VoiceInputAudioMonitor()
        @ObservationIgnored private var canStartRecording: @MainActor @Sendable () -> Bool = { true }
        @ObservationIgnored private var localeIdentifier = VoiceInputLanguage.system.localeIdentifier
        @ObservationIgnored private let ownership: VoiceInputRecordingOwnership
        @ObservationIgnored private var recordingLease: UUID?
        @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
        @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
        @ObservationIgnored private var permissionTask: Task<Void, Never>?
        @ObservationIgnored private var finalizationTask: Task<Void, Never>?
        @ObservationIgnored private var hasAudioTap = false
        @ObservationIgnored private var ownsAudioSession = false
        @ObservationIgnored private var activeRecognitionID: UUID?
        @ObservationIgnored private var modernSession: (any VoiceInputRecognitionSession)?
        @ObservationIgnored private let makeSession: @MainActor ([String], String) throws -> any VoiceInputRecognitionSession
        @ObservationIgnored private let customCorrect: Correct?
        @ObservationIgnored private var recognitionContext: VoiceInputContextSnapshot?
        @ObservationIgnored private var timing: VoiceInputTiming?
        @ObservationIgnored private var stageTimingsMs: [String: Int] = [:]
        @ObservationIgnored private var diagnosticID = UUID().uuidString
        @ObservationIgnored private var lastLoggedDiagnosticID: String?
        @ObservationIgnored private var contextualTerms = VoiceInputVocabulary.terms
        @ObservationIgnored private var correctionSelection: VoiceCorrectionSelection?
        @ObservationIgnored private var providerSkipReason: String?

        public convenience init() {
            self.init(ownership: .shared)
        }

        init(
            ownership: VoiceInputRecordingOwnership,
            makeSession: @escaping @MainActor ([String], String) throws -> any VoiceInputRecognitionSession = { terms, id in
                if #available(iOS 26.0, macOS 26.0, *) {
                    return SpeechAnalyzerVoiceSession(contextualTerms: terms, diagnosticID: id)
                }
                throw VoiceInputError.recognizerUnavailable
            },
            correct: Correct? = nil
        ) {
            self.ownership = ownership
            self.makeSession = makeSession
            self.customCorrect = correct
        }

        private func performCorrection(
            recognition: VoiceRecognitionResult,
            contextualTerms: [String],
            terminalContext: VoiceInputContextSnapshot?,
            selection: VoiceCorrectionSelection?,
            providerSkipReason: String?,
            onStage: (VoiceInputStage) -> Void
        ) async -> VoiceCorrectionResult {
            if let customCorrect {
                return await customCorrect(recognition, contextualTerms, terminalContext, selection, onStage)
            }
            return await VoiceTranscriptCorrector.correct(
                recognition,
                contextualTerms: contextualTerms,
                terminalContext: terminalContext,
                providerSelection: selection,
                providerSkipReason: providerSkipReason,
                onStage: onStage
            )
        }

        public var isRecording: Bool {
            phase == .recording
        }

        public var isFeedbackVisible: Bool {
            phase != .idle || correctionNotice != nil
        }

        private var isDebugModeEnabled: Bool {
            preferences.optionalBool("debugModeEnabled") == true
        }

        private var isDebugCopyBannerEnabled: Bool {
            isDebugModeEnabled
                && preferences.optionalBool(VoiceCorrectionSettings.debugCopyBannerKey) == true
        }

        func copyTranscript(_ text: String) {
            guard isDebugCopyBannerEnabled, reviewTranscripts != nil else { return }
            @Dependency(ClipboardClient.self) var clipboard
            clipboard.setString(text)
        }

        func copyDebugReport() {
            guard isDebugCopyBannerEnabled, let debugReport else { return }
            do {
                let json = try debugReport.json()
                @Dependency(ClipboardClient.self) var clipboard
                clipboard.setString(json)
            } catch {
                errorMessage = "Could not copy voice input debug details: \(error.localizedDescription)"
            }
        }

        public func dismissCorrectionNotice() {
            correctionNotice = nil
            reviewTranscripts = nil
            debugReport = nil
        }

        private func beginRecording(
            context: VoiceInputContextSnapshot?,
            correctionSelection: VoiceCorrectionSelection?,
            canStart: @escaping @MainActor @Sendable () -> Bool
        ) {
            guard phase == .idle else { return }
            if let undelivered = pendingDebugReport {
                finishTiming()
                persistCompletedReportIfNeeded(
                    undelivered,
                    delivered: false,
                    failureReason: "Delivery superseded by a new voice input session.",
                    timings: stageTimingsMs
                )
            }
            errorMessage = nil
            correctionNotice = nil
            reviewTranscripts = nil
            debugReport = nil
            pendingCorrectionNotice = nil
            pendingDebugReport = nil
            stageTimingsMs = [:]
            let attemptLocale = (VoiceInputLanguage(rawValue: preferences.string("voiceInputLanguage") ?? "") ?? .system).localeIdentifier
            let attemptTerms = VoiceInputVocabulary.terms(for: context)
            guard !availability.callInProgress() else {
                let message = VoiceInputStartError.audioInUse.localizedDescription
                errorMessage = message
                persistFailureIfNeeded(
                    diagnosticID: UUID().uuidString,
                    localeIdentifier: attemptLocale,
                    failureReason: message,
                    context: context,
                    contextualTerms: attemptTerms,
                    timings: [:]
                )
                return
            }
            guard let lease = ownership.acquire() else {
                let message = "Voice input is already active in another window, or is still stopping."
                errorMessage = message
                persistFailureIfNeeded(
                    diagnosticID: UUID().uuidString,
                    localeIdentifier: attemptLocale,
                    failureReason: message,
                    context: context,
                    contextualTerms: attemptTerms,
                    timings: [:]
                )
                return
            }
            recordingLease = lease
            diagnosticID = lease.uuidString
            stage = .preparing
            timing = VoiceInputTiming(stage: .preparing)
            completedTranscript = nil
            recognitionContext = context
            contextualTerms = attemptTerms
            self.correctionSelection = correctionSelection
            self.providerSkipReason = correctionSelection == nil
                ? VoiceCorrectionSettings.providerSkipReason(preferences: preferences)
                : nil
            canStartRecording = canStart
            localeIdentifier = attemptLocale
            transcript = ""
            isAwaitingAuthorization = true
            phase = .requestingPermission

            permissionTask = Task { [weak self] in
                guard !Task.isCancelled, let self else { return }
                do {
                    let personal = try await vocabulary.read()
                    guard !Task.isCancelled else { return }
                    let snapshot = VoiceInputVocabulary.snapshot(context: context, personal: personal)
                    contextualTerms = snapshot.terms
                    recognitionContext = VoiceInputContextSnapshot(
                        paneMetadata: context?.paneMetadata ?? [], terminalText: context?.terminalText,
                        inputDraft: context?.inputDraft, vocabularyHints: snapshot.aliasHints
                    )
                } catch {
                    guard !Task.isCancelled else { return }
                    finishPermissionRequest(message: "Could not read personal vocabulary: \(error.localizedDescription)")
                    return
                }
                let speechStatus = await authorization.speech()
                guard !Task.isCancelled else { return }
                guard speechStatus == .authorized else {
                    finishPermissionRequest(
                        message: "Allow Speech Recognition in Settings to use voice input."
                    )
                    return
                }

                let microphoneGranted = await authorization.microphone()
                guard !Task.isCancelled else { return }
                guard microphoneGranted else {
                    finishPermissionRequest(
                        message: "Allow Microphone access in Settings to use voice input."
                    )
                    return
                }

                isAwaitingAuthorization = false
                do {
                    try await startRecognition()
                } catch {
                    guard !Task.isCancelled else { return }
                    finishPermissionRequest(message: VoiceInputStartError.message(for: error))
                }
            }
        }

        private func finishRecording() {
            guard phase == .recording else { return }
            updateStage(.finishingRecognition)

            if #available(iOS 26.0, macOS 26.0, *), let session = modernSession {
                finishModernRecognition(session)
            } else {
                finishLegacyRecognition()
            }
        }

        public func toggleRecording(
            context: VoiceInputContextSnapshot?,
            correctionSelection: VoiceCorrectionSelection?,
            canStart: @escaping @MainActor @Sendable () -> Bool = { true }
        ) {
            switch phase.tapAction {
            case .start:
                beginRecording(
                    context: context,
                    correctionSelection: correctionSelection,
                    canStart: canStart
                )
            case .cancelPreparation:
                cancel()
            case .finish:
                finishRecording()
            case .none:
                break
            }
        }

        public func cancel() {
            finishTiming()
            let undeliveredReport = pendingDebugReport
            let undeliveredTimings = stageTimingsMs
            isAwaitingAuthorization = false
            canStartRecording = { true }
            correctionNotice = nil
            reviewTranscripts = nil
            debugReport = nil
            pendingCorrectionNotice = nil
            pendingDebugReport = nil
            stageTimingsMs = [:]
            let preparation = permissionTask
            let finalization = finalizationTask
            preparation?.cancel()
            finalization?.cancel()
            permissionTask = nil
            let session = modernSession
            modernSession = nil
            stopAudio(cancelRecognition: true)
            recognitionContext = nil
            correctionSelection = nil
            providerSkipReason = nil
            completedTranscript = nil
            phase = .idle

            if let undeliveredReport {
                // Recognition already completed; cancelling before delivery is a
                // delivery rejection rather than a user-cancelled recording.
                persistCompletedReportIfNeeded(
                    undeliveredReport,
                    delivered: false,
                    failureReason: "Delivery cancelled before insertion (target changed, suspended, or dismissed).",
                    timings: undeliveredTimings
                )
            }

            guard let lease = recordingLease else { return }
            recordingLease = nil
            if let session {
                Task { [ownership] in
                    // Do not race cancel() against start()/finish() on the same analyzer.
                    await preparation?.value
                    await finalization?.value
                    await session.cancel()
                    ownership.release(lease)
                }
            } else {
                ownership.release(lease)
            }
        }

        /// Consume before enqueueing. Observers can never insert the same result twice.
        public func takeCompletedTranscript() -> String? {
            defer { completedTranscript = nil }
            return completedTranscript
        }

        public func recordDelivery(enqueued: Bool) {
            finishTiming()
            let reportToPersist = pendingDebugReport
            let timings = stageTimingsMs
            let showDiagnostics = enqueued && isDebugCopyBannerEnabled
            correctionNotice = showDiagnostics ? pendingCorrectionNotice : nil
            debugReport = showDiagnostics ? pendingDebugReport : nil
            if !showDiagnostics {
                reviewTranscripts = nil
            }
            if showDiagnostics, correctionNotice == nil, debugReport != nil {
                correctionNotice = "Voice input inserted. Debug details are available to copy."
            }
            pendingCorrectionNotice = nil
            pendingDebugReport = nil
            stageTimingsMs = [:]
            persistCompletedReportIfNeeded(
                reportToPersist,
                delivered: enqueued,
                failureReason: enqueued ? nil : "Target input changed or became unavailable before insertion.",
                timings: timings
            )
            VoiceInputDiagnostics.delivery(enqueued: enqueued, id: diagnosticID)
        }

        private func updateStage(_ next: VoiceInputStage) {
            guard next != stage else { return }
            if var timing {
                let previous = timing.stage
                let elapsed = timing.advance(to: next)
                recordStageDuration(previous, elapsed: elapsed)
                VoiceInputDiagnostics.stageFinished(previous, elapsed: elapsed, id: diagnosticID)
                self.timing = timing
            }
            stage = next
        }

        private func finishTiming() {
            if var timing {
                let previous = timing.stage
                let elapsed = timing.advance(to: .ready)
                recordStageDuration(previous, elapsed: elapsed)
                VoiceInputDiagnostics.stageFinished(previous, elapsed: elapsed, id: diagnosticID)
            }
            timing = nil
        }

        private func recordStageDuration(_ completedStage: VoiceInputStage, elapsed: Duration) {
            guard completedStage != .ready else { return }
            let components = elapsed.components
            let millis = Int(components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000)
            stageTimingsMs[completedStage.rawValue, default: 0] += max(0, millis)
        }

        private func persistCompletedReportIfNeeded(
            _ report: VoiceInputDebugReport?,
            delivered: Bool,
            failureReason: String? = nil,
            timings: [String: Int]
        ) {
            guard
                isDebugModeEnabled,
                let report,
                lastLoggedDiagnosticID != report.diagnosticID
            else { return }
            lastLoggedDiagnosticID = report.diagnosticID
            debugLog.enqueueAppend(
                VoiceInputDebugLogEntry(
                    report: report,
                    delivered: delivered,
                    failureReason: failureReason,
                    stageTimingsMs: timings
                )
            )
        }

        private func persistFailureIfNeeded(
            diagnosticID: String,
            localeIdentifier: String,
            failureReason: String,
            context: VoiceInputContextSnapshot?,
            contextualTerms: [String],
            timings: [String: Int]
        ) {
            guard
                isDebugModeEnabled,
                lastLoggedDiagnosticID != diagnosticID
            else { return }
            lastLoggedDiagnosticID = diagnosticID
            debugLog.enqueueAppend(
                VoiceInputDebugLogEntry(
                    failedDiagnosticID: diagnosticID,
                    localeIdentifier: localeIdentifier,
                    failureReason: failureReason,
                    context: context,
                    contextualTerms: contextualTerms,
                    stageTimingsMs: timings
                )
            )
        }

        private func finishPermissionRequest(message: String) {
            finishTiming()
            let failedID = diagnosticID
            let failedLocale = localeIdentifier
            let failedContext = recognitionContext
            let failedTerms = contextualTerms
            let failedTimings = stageTimingsMs
            pendingDebugReport = nil
            cancel()
            errorMessage = message
            persistFailureIfNeeded(
                diagnosticID: failedID,
                localeIdentifier: failedLocale,
                failureReason: message,
                context: failedContext,
                contextualTerms: failedTerms,
                timings: failedTimings
            )
        }

        private func startRecognition() async throws {
            guard !availability.callInProgress() else { throw VoiceInputStartError.audioInUse }
            if #available(iOS 26.0, macOS 26.0, *) {
                try await startModernRecognition()
            } else {
                try startLegacyRecognition()
            }
        }

        @available(iOS 26.0, macOS 26.0, *)
        private func startModernRecognition() async throws {
            let session = try makeSession(contextualTerms, diagnosticID)
            modernSession = session

            do {
                try await session.start(
                    localeIdentifier: localeIdentifier,
                    canStart: canStartRecording,
                    onFailure: { [weak self, weak session] message in
                        guard let self, let session, modernSession === session else { return }
                        finishPermissionRequest(message: message)
                    }
                ) { [weak self, weak session] updatedTranscript in
                    guard
                        let self, let session, modernSession === session,
                        phase == .requestingPermission || phase == .recording,
                        transcript != updatedTranscript
                    else { return }
                    transcript = updatedTranscript
                }
            } catch {
                if modernSession === session {
                    modernSession = nil
                }
                await session.cancel()
                throw error
            }

            guard !Task.isCancelled, modernSession === session else {
                await session.cancel()
                return
            }

            phase = .recording
            updateStage(.recording)
        }

        private func startLegacyRecognition() throws {
            guard canStartRecording() else { throw VoiceInputStartError.targetChanged }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)) else {
                throw VoiceInputError.unsupportedLanguage
            }
            guard recognizer.isAvailable else {
                throw VoiceInputError.recognizerUnavailable
            }
            guard recognizer.supportsOnDeviceRecognition else {
                throw VoiceInputError.onDeviceRecognitionUnavailable
            }

            recognitionTask?.cancel()
            recognitionTask = nil

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = true
            request.addsPunctuation = true
            request.taskHint = .dictation
            request.contextualStrings = contextualTerms
            recognitionRequest = request
            let recognitionID = UUID()
            activeRecognitionID = recognitionID

            #if os(iOS)
                let audioSession = AVAudioSession.sharedInstance()
                try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
                try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
                ownsAudioSession = true
            #endif

            let audioEngine = AVAudioEngine()
            self.audioEngine = audioEngine
            let inputNode = audioEngine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
                throw VoiceInputError.microphoneUnavailable
            }

            let inputActivity = VoiceInputAudioActivity()
            inputNode.installTap(
                onBus: 0,
                bufferSize: 1_024,
                format: recordingFormat
            ) { @Sendable [weak request] buffer, _ in
                inputActivity.receive(buffer)
                request?.append(buffer)
            }
            hasAudioTap = true

            audioMonitor.start(engine: audioEngine, inputActivity: inputActivity) { [weak self] message in
                self?.finishPermissionRequest(message: message)
            }
            audioEngine.prepare()
            try audioEngine.start()
            phase = .recording
            updateStage(.recording)

            recognitionTask = recognizer.recognitionTask(with: request) {
                @Sendable [weak self] result, error in
                let update = result.map { ($0.bestTranscription.formattedString, $0.isFinal) }
                let errorMessage = error?.localizedDescription

                Task { @MainActor [weak self, update, errorMessage, recognitionID] in
                    self?.handleRecognitionUpdate(
                        recognitionID: recognitionID,
                        update,
                        errorMessage: errorMessage
                    )
                }
            }
        }

        @available(iOS 26.0, macOS 26.0, *)
        private func finishModernRecognition(_ session: any VoiceInputRecognitionSession) {
            phase = .finalizing
            finalizationTask?.cancel()
            let terminalContext = recognitionContext
            let correctionSelection = correctionSelection
            let providerSkipReason = providerSkipReason
            let contextualTerms = contextualTerms
            finalizationTask = Task { [weak self, session, terminalContext, correctionSelection, providerSkipReason, contextualTerms] in
                do {
                    let result = try await session.finish { [weak self] stage in
                        guard !Task.isCancelled else { return }
                        self?.updateStage(stage)
                    }
                    guard !Task.isCancelled, let self else { return }
                    let recognition = result.withLocale(localeIdentifier)
                    reviewTranscripts = recognition
                    modernSession = nil
                    let correctedTranscript = await performCorrection(
                        recognition: recognition,
                        contextualTerms: contextualTerms,
                        terminalContext: terminalContext,
                        selection: correctionSelection,
                        providerSkipReason: providerSkipReason
                    ) { [weak self] stage in
                        guard !Task.isCancelled else { return }
                        self?.updateStage(stage)
                    }
                    guard !Task.isCancelled else { return }
                    completeModernRecognition(correctedTranscript)
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    modernSession = nil
                    let fallbackTranscript = transcript
                    if fallbackTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        finishPermissionRequest(message: error.localizedDescription)
                    } else {
                        let fallbackRecognition = VoiceRecognitionResult(
                            primaryTranscript: fallbackTranscript,
                            diagnosticID: diagnosticID,
                            localeIdentifier: localeIdentifier,
                            accurateFallbackError: error.localizedDescription
                        )
                        reviewTranscripts = fallbackRecognition
                        let correctedTranscript = await performCorrection(
                            recognition: fallbackRecognition,
                            contextualTerms: contextualTerms,
                            terminalContext: terminalContext,
                            selection: correctionSelection,
                            providerSkipReason: providerSkipReason
                        ) { [weak self] stage in
                            guard !Task.isCancelled else { return }
                            self?.updateStage(stage)
                        }
                        guard !Task.isCancelled else { return }
                        completeModernRecognition(correctedTranscript)
                    }
                }
            }
        }

        private func completeModernRecognition(_ result: VoiceCorrectionResult) {
            canStartRecording = { true }
            updateStage(.ready)
            finalizationTask = nil
            let insertedText = VoiceInputTextComposer.terminalTranscript(result.text)
            if !insertedText.isEmpty, let recognition = reviewTranscripts {
                pendingDebugReport = VoiceInputDebugReport(
                    recognition: recognition, context: recognitionContext,
                    contextualTerms: contextualTerms, correction: result, insertedText: insertedText
                )
            }
            recognitionContext = nil
            correctionSelection = nil
            providerSkipReason = nil
            transcript = insertedText
            if transcript.isEmpty {
                reviewTranscripts = nil
            } else if
                let reviewTranscripts, result.outcome != .rejected,
                !reviewTranscripts.prefersLiveTranscript,
                reviewTranscripts.bestAvailableTranscript == reviewTranscripts.primaryTranscript,
                reviewTranscripts.bestAvailableTranscript == result.text {
                self.reviewTranscripts = nil
            }
            pendingCorrectionNotice = transcript.isEmpty ? nil : result.notice
            completedTranscript = transcript
            if let lease = recordingLease {
                recordingLease = nil
                ownership.release(lease)
            }
            phase = .idle
        }

        private func finishLegacyRecognition() {
            guard phase == .recording else { return }
            phase = .finalizing
            stopAudioInput()
            recognitionRequest?.endAudio()

            let recognitionID = activeRecognitionID
            finalizationTask?.cancel()
            finalizationTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard
                    !Task.isCancelled,
                    let self,
                    phase == .finalizing,
                    activeRecognitionID == recognitionID
                else { return }

                completeRecognition(cancelRecognition: true)
            }
        }

        private func handleRecognitionUpdate(
            recognitionID: UUID,
            _ update: (String, Bool)?,
            errorMessage: String?
        ) {
            guard activeRecognitionID == recognitionID else { return }

            if let update, transcript != update.0 {
                transcript = update.0
            }

            if update?.1 == true {
                completeRecognition(cancelRecognition: false)
                return
            }

            if let errorMessage {
                let wasFinalizing = phase == .finalizing
                if wasFinalizing, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    completeRecognition(cancelRecognition: false)
                    return
                }
                finishPermissionRequest(message: errorMessage)
            }
        }

        private func completeRecognition(cancelRecognition: Bool) {
            updateStage(.finishingRecognition)
            let completedTranscript = transcript
            let terminalContext = recognitionContext
            let correctionSelection = correctionSelection
            let providerSkipReason = providerSkipReason
            let contextualTerms = contextualTerms
            stopAudio(cancelRecognition: cancelRecognition)
            phase = .finalizing
            finalizationTask = Task {
                [weak self, completedTranscript, terminalContext, correctionSelection, providerSkipReason, contextualTerms] in
                guard let self else { return }
                let recognition = VoiceRecognitionResult(primaryTranscript: completedTranscript, diagnosticID: diagnosticID, localeIdentifier: localeIdentifier)
                reviewTranscripts = recognition
                let correctedTranscript = await performCorrection(
                    recognition: recognition,
                    contextualTerms: contextualTerms,
                    terminalContext: terminalContext,
                    selection: correctionSelection,
                    providerSkipReason: providerSkipReason
                ) { [weak self] stage in
                    guard !Task.isCancelled else { return }
                    self?.updateStage(stage)
                }
                guard !Task.isCancelled else { return }
                completeModernRecognition(correctedTranscript)
            }
        }

        private func stopAudioInput() {
            audioMonitor.stop()
            guard let audioEngine else { return }
            if audioEngine.isRunning {
                audioEngine.stop()
            }
            if hasAudioTap {
                audioEngine.inputNode.removeTap(onBus: 0)
                hasAudioTap = false
            }
            self.audioEngine = nil
        }

        private func stopAudio(cancelRecognition: Bool) {
            stopAudioInput()
            finalizationTask?.cancel()
            finalizationTask = nil

            if cancelRecognition {
                recognitionTask?.cancel()
            }
            recognitionTask = nil
            recognitionRequest = nil
            activeRecognitionID = nil

            #if os(iOS)
                if ownsAudioSession {
                    ownsAudioSession = false
                    let session = AVAudioSession.sharedInstance()
                    if session.category == .record, session.mode == .measurement {
                        try? session.setActive(false, options: .notifyOthersOnDeactivation)
                    }
                }
            #endif
        }
    }

    private enum VoiceInputError: LocalizedError {
        case microphoneUnavailable
        case onDeviceRecognitionUnavailable
        case recognizerUnavailable
        case unsupportedLanguage

        var errorDescription: String? {
            switch self {
            case .microphoneUnavailable:
                "The microphone is unavailable."
            case .onDeviceRecognitionUnavailable:
                "On-device speech recognition is unavailable for the current language."
            case .recognizerUnavailable:
                "Speech recognition is temporarily unavailable."
            case .unsupportedLanguage:
                "Speech recognition does not support the current language."
            }
        }
    }

#endif
