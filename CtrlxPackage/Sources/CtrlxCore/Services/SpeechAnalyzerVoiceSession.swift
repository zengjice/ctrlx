#if os(iOS) || os(macOS)
    import AVFoundation
    import Dependencies
    import Foundation
    import os
    import Speech

    @available(iOS 26.0, macOS 26.0, *)
    @MainActor
    final package class SpeechAnalyzerVoiceSession: VoiceInputRecognitionSession {
        package typealias UpdateHandler = @MainActor @Sendable (String) -> Void

        private let audioEngine = AVAudioEngine()
        private let audioMonitor = VoiceInputAudioMonitor()
        private var onFailure: UpdateHandler?
        private var preferredLocale = Locale.current
        private let contextualTerms: [String]
        private let diagnosticID: String

        private var analyzer: SpeechAnalyzer?
        private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
        private var resultTask: Task<Void, Never>?
        private var resultError: Error?
        private var transcriptState = VoiceInputTranscriptState()
        private var stableTranscriptState = VoiceInputStableTranscriptState()
        private var isFinishing = false
        private var hasAudioTap = false
        private var ownsAudioSession = false
        private var audioRecorder: VoiceAudioRecorder?

        package init(contextualTerms: [String], diagnosticID: String = UUID().uuidString) {
            self.contextualTerms = contextualTerms
            self.diagnosticID = diagnosticID
        }

        package func start(
            localeIdentifier: String,
            canStart: @escaping @MainActor @Sendable () -> Bool,
            onFailure: @escaping UpdateHandler,
            onUpdate: @escaping UpdateHandler
        ) async throws {
            preferredLocale = Locale(identifier: localeIdentifier)
            self.onFailure = onFailure
            let transcriber = try await ModernSpeechTranscriber.preferred(for: preferredLocale)
            try Task.checkCancellation()
            let modules = [transcriber.module]
            VoiceInputDiagnostics.recognizer(
                transcriber.diagnosticName,
                stage: "live",
                locale: transcriber.selectedLocale,
                id: diagnosticID
            )

            if
                let installationRequest = try await AssetInventory.assetInstallationRequest(
                    supporting: modules
                ) {
                try Task.checkCancellation()
                try await installationRequest.downloadAndInstall()
            }
            try Task.checkCancellation()

            guard
                let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                    compatibleWith: modules
                ) else {
                throw SpeechAnalyzerVoiceSessionError.compatibleAudioFormatUnavailable
            }

            try Task.checkCancellation()
            let options = SpeechAnalyzer.Options(
                priority: .userInitiated,
                modelRetention: .lingering
            )
            let analyzer = SpeechAnalyzer(modules: modules, options: options)
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualTerms
            try await analyzer.setContext(context)
            try Task.checkCancellation()
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
            try Task.checkCancellation()

            let (inputSequence, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
            self.analyzer = analyzer
            self.inputContinuation = inputContinuation
            resultTask = makeResultTask(for: transcriber, onUpdate: onUpdate)

            do {
                try await analyzer.start(inputSequence: inputSequence)
                try Task.checkCancellation()
                guard canStart() else { throw VoiceInputStartError.targetChanged }
                try startAudioInput(
                    analyzerFormat: analyzerFormat,
                    inputContinuation: inputContinuation
                )
            } catch {
                await cancel()
                throw error
            }
        }

        package func finish(onStage: (VoiceInputStage) -> Void = { _ in }) async throws -> VoiceRecognitionResult {
            isFinishing = true
            stopAudioInput()
            let recordingURL = audioRecorder?.finish()
            inputContinuation?.finish()
            inputContinuation = nil

            do {
                if let analyzer {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                }
                if let resultTask {
                    await resultTask.value
                }

                let liveText = transcriptState.text
                let liveResultError = resultError
                analyzer = nil
                resultTask = nil
                resultError = nil

                var recognitionResult = VoiceRecognitionResult(
                    primaryTranscript: "",
                    liveTranscript: liveText,
                    diagnosticID: diagnosticID
                )
                var accurateResultError: Error?
                if let recordingURL {
                    do {
                        try Task.checkCancellation()
                        onStage(.accurateTranscription)
                        recognitionResult = try await Self.transcribeRecording(
                            at: recordingURL,
                            localeIdentifier: preferredLocale.identifier,
                            contextualTerms: contextualTerms,
                            accurate: true,
                            liveTranscript: liveText,
                            diagnosticID: diagnosticID
                        )
                    } catch {
                        accurateResultError = error
                        recognitionResult = recognitionResult.withFallbackError(error.localizedDescription)
                        VoiceInputDiagnostics.recognitionFallback(error: error, id: diagnosticID)
                    }
                }

                if
                    recognitionResult.bestAvailableTranscript.isEmpty,
                    let resultError = accurateResultError ?? liveResultError {
                    throw resultError
                }

                VoiceInputDiagnostics.recognitionResult(recognitionResult)
                cleanup()
                return recognitionResult
            } catch {
                await cancel()
                throw error
            }
        }

        package func cancel() async {
            stopAudioInput()
            inputContinuation?.finish()
            inputContinuation = nil
            await analyzer?.cancelAndFinishNow()
            resultTask?.cancel()
            cleanup()
        }

        private func recognitionFailed(_ error: Error) {
            resultError = error
            if !isFinishing {
                onFailure?(error.localizedDescription)
            }
        }

        private func makeResultTask(
            for transcriber: ModernSpeechTranscriber,
            onUpdate: @escaping UpdateHandler
        ) -> Task<Void, Never> {
            switch transcriber {
            case let .speech(transcriber):
                Task { @MainActor [weak self] in
                    do {
                        for try await result in transcriber.results {
                            self?.receive(
                                text: String(result.text.characters),
                                isFinal: result.isFinal,
                                onUpdate: onUpdate
                            )
                        }
                    } catch is CancellationError {
                    } catch {
                        self?.recognitionFailed(error)
                    }
                }

            case let .dictation(transcriber):
                Task { @MainActor [weak self] in
                    do {
                        for try await result in transcriber.results {
                            self?.receive(
                                text: String(result.text.characters),
                                isFinal: result.isFinal,
                                onUpdate: onUpdate
                            )
                        }
                    } catch is CancellationError {
                    } catch {
                        self?.recognitionFailed(error)
                    }
                }
            }
        }

        private func receive(
            text: String,
            isFinal: Bool,
            onUpdate: UpdateHandler
        ) {
            let candidate = transcriptState.receive(text, isFinal: isFinal)
            guard !isFinishing else { return }
            onUpdate(stableTranscriptState.receive(candidate))
        }

        private func startAudioInput(
            analyzerFormat: AVAudioFormat,
            inputContinuation: AsyncStream<AnalyzerInput>.Continuation
        ) throws {
            let inputActivity = VoiceInputAudioActivity()
            audioMonitor.start(engine: audioEngine, inputActivity: inputActivity) { [weak self] message in
                self?.onFailure?(message)
            }
            #if os(iOS)
                let audioSession = AVAudioSession.sharedInstance()
                try audioSession.setCategory(.playAndRecord, mode: .spokenAudio, options: .duckOthers)
                try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
                ownsAudioSession = true
            #endif
            let inputNode = audioEngine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw SpeechAnalyzerVoiceSessionError.microphoneUnavailable
            }
            guard
                let converter = AnalyzerAudioBufferConverter(
                    inputFormat: inputFormat,
                    outputFormat: analyzerFormat
                ) else {
                throw SpeechAnalyzerVoiceSessionError.audioConverterUnavailable
            }
            let audioRecorder = try VoiceAudioRecorder(format: inputFormat)
            self.audioRecorder = audioRecorder

            inputNode.installTap(
                onBus: 0,
                bufferSize: 1_024,
                format: inputFormat
            ) { @Sendable buffer, _ in
                inputActivity.receive(buffer)
                audioRecorder.append(buffer)
                guard let convertedBuffer = converter.convert(buffer) else { return }
                inputContinuation.yield(AnalyzerInput(buffer: convertedBuffer))
            }
            hasAudioTap = true

            audioEngine.prepare()
            try audioEngine.start()
        }

        private func stopAudioInput() {
            audioMonitor.stop()
            if audioEngine.isRunning {
                audioEngine.stop()
            }
            if hasAudioTap {
                audioEngine.inputNode.removeTap(onBus: 0)
                hasAudioTap = false
            }
            // A cancelled preparation can finish after a new recording starts.
            // Only deactivate audio if this session actually activated it.
            #if os(iOS)
                if ownsAudioSession {
                    ownsAudioSession = false
                    let session = AVAudioSession.sharedInstance()
                    if session.category == .playAndRecord, session.mode == .spokenAudio {
                        try? session.setActive(false, options: .notifyOthersOnDeactivation)
                    }
                }
            #endif
        }

        package static func transcribeRecording(
            at url: URL,
            localeIdentifier: String,
            contextualTerms: [String],
            accurate: Bool,
            liveTranscript: String = "",
            diagnosticID: String = UUID().uuidString
        ) async throws -> VoiceRecognitionResult {
            try Task.checkCancellation()
            let locale = Locale(identifier: localeIdentifier)
            let transcriber: ModernSpeechTranscriber = if accurate {
                try await ModernSpeechTranscriber.accurate(for: locale)
            } else {
                try await ModernSpeechTranscriber.preferred(for: locale)
            }
            try Task.checkCancellation()
            let modules = [transcriber.module]
            VoiceInputDiagnostics.recognizer(
                transcriber.diagnosticName,
                stage: accurate ? "final" : "live-replay",
                locale: transcriber.selectedLocale,
                id: diagnosticID
            )

            if
                let installationRequest = try await AssetInventory.assetInstallationRequest(
                    supporting: modules
                ) {
                try await installationRequest.downloadAndInstall()
            }
            try Task.checkCancellation()

            let options = SpeechAnalyzer.Options(
                priority: .userInitiated,
                modelRetention: .lingering
            )
            let analyzer = SpeechAnalyzer(modules: modules, options: options)
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualTerms
            try await analyzer.setContext(context)
            try Task.checkCancellation()

            let sourceFile = try AVAudioFile(forReading: url)
            guard
                let format = await SpeechAnalyzer.bestAvailableAudioFormat(
                    compatibleWith: modules,
                    considering: sourceFile.processingFormat
                ) else { throw SpeechAnalyzerVoiceSessionError.compatibleAudioFormatUnavailable }
            var convertedURL: URL?
            defer {
                if let convertedURL, FileManager.default.fileExists(atPath: convertedURL.path) {
                    do { try FileManager.default.removeItem(at: convertedURL) }
                    catch { Logger(subsystem: "com.jicezeng.ctrlx", category: "VoiceInput").error("Could not remove converted speech recording: \(error.localizedDescription)") }
                }
            }
            let audioFile: AVAudioFile
            if sourceFile.processingFormat == format {
                audioFile = sourceFile
            } else {
                @Dependency(SpeechAudioFileConverter.self) var converter
                let destination = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ctrlx-speech-converted-\(UUID().uuidString).caf")
                convertedURL = destination
                try await converter.convert(url, destination, format)
                // SpeechAnalyzer's file reader needs Float32 processing even when the stored samples are Int16.
                audioFile = try AVAudioFile(forReading: destination)
            }
            try Task.checkCancellation()
            try await analyzer.prepareToAnalyze(in: format)
            let resultTask = Task {
                try await transcriber.collectedResult(
                    liveTranscript: liveTranscript,
                    diagnosticID: diagnosticID
                )
            }

            do {
                if let lastSample = try await analyzer.analyzeSequence(from: audioFile) {
                    try await analyzer.finalizeAndFinish(through: lastSample)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
                let result = try await resultTask.value
                try Task.checkCancellation()
                return result.withLocale(localeIdentifier)
            } catch {
                resultTask.cancel()
                await analyzer.cancelAndFinishNow()
                _ = try? await resultTask.value
                throw error
            }
        }

        private func cleanup() {
            onFailure = nil
            audioRecorder?.discard()
            audioRecorder = nil
            analyzer = nil
            resultTask = nil
            resultError = nil
            transcriptState.reset()
            stableTranscriptState.reset()
            isFinishing = false
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private extension ModernSpeechTranscriber {
        static func preferred(for locale: Locale) async throws -> Self {
            let speechLocale: Locale? = if SpeechTranscriber.isAvailable {
                await SpeechTranscriber.supportedLocale(equivalentTo: locale)
            } else {
                nil
            }
            let dictationLocale = await DictationTranscriber.supportedLocale(equivalentTo: locale)

            if let speechLocale {
                return .speech(
                    SpeechTranscriber(
                        locale: speechLocale,
                        preset: .progressiveTranscription
                    )
                )
            }

            if let dictationLocale {
                return .dictation(
                    DictationTranscriber(
                        locale: dictationLocale,
                        preset: .progressiveLongDictation
                    )
                )
            }

            throw SpeechAnalyzerVoiceSessionError.unsupportedLanguage
        }

        static func accurate(for locale: Locale) async throws -> Self {
            if
                SpeechTranscriber.isAvailable,
                let speechLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
                return .speech(
                    SpeechTranscriber(
                        locale: speechLocale,
                        preset: .transcriptionWithAlternatives
                    )
                )
            }

            if let dictationLocale = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
                var preset = DictationTranscriber.Preset.longDictation
                preset.reportingOptions.insert(.alternativeTranscriptions)
                return .dictation(
                    DictationTranscriber(
                        locale: dictationLocale,
                        preset: preset
                    )
                )
            }

            throw SpeechAnalyzerVoiceSessionError.unsupportedLanguage
        }

        func collectedResult(
            liveTranscript: String,
            diagnosticID: String
        ) async throws -> VoiceRecognitionResult {
            var accumulator = VoiceRecognitionCandidateAccumulator()

            switch self {
            case let .speech(transcriber):
                for try await result in transcriber.results {
                    accumulator.append(
                        primary: String(result.text.characters),
                        alternatives: result.alternatives.map { String($0.characters) },
                        isFinal: result.isFinal
                    )
                }
            case let .dictation(transcriber):
                for try await result in transcriber.results {
                    accumulator.append(
                        primary: String(result.text.characters),
                        alternatives: result.alternatives.map { String($0.characters) },
                        isFinal: result.isFinal
                    )
                }
            }

            return accumulator.makeResult(
                liveTranscript: liveTranscript,
                diagnosticID: diagnosticID
            )
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private enum ModernSpeechTranscriber {
        case speech(SpeechTranscriber)
        case dictation(DictationTranscriber)

        package var module: any SpeechModule {
            switch self {
            case let .speech(transcriber):
                transcriber
            case let .dictation(transcriber):
                transcriber
            }
        }

        package var diagnosticName: String {
            switch self {
            case .speech:
                "SpeechTranscriber"
            case .dictation:
                "DictationTranscriber"
            }
        }

        package var selectedLocale: Locale {
            switch self {
            case let .speech(transcriber):
                transcriber.selectedLocales.first ?? .current
            case let .dictation(transcriber):
                transcriber.selectedLocales.first ?? .current
            }
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    final private class AnalyzerAudioBufferConverter: @unchecked Sendable {
        private let inputFormat: AVAudioFormat
        private let outputFormat: AVAudioFormat
        private let converter: AVAudioConverter?
        private let lock = NSLock()

        package init?(inputFormat: AVAudioFormat, outputFormat: AVAudioFormat) {
            self.inputFormat = inputFormat
            self.outputFormat = outputFormat

            if inputFormat == outputFormat {
                self.converter = nil
            } else {
                guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                    return nil
                }
                self.converter = converter
            }
        }

        package func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
            lock.withLock {
                guard let converter else { return buffer }

                let sampleRateRatio = outputFormat.sampleRate / inputFormat.sampleRate
                let frameCapacity = AVAudioFrameCount(
                    ceil(Double(buffer.frameLength) * sampleRateRatio) + 1
                )
                guard
                    let outputBuffer = AVAudioPCMBuffer(
                        pcmFormat: outputFormat,
                        frameCapacity: frameCapacity
                    ) else { return nil }

                var conversionError: NSError?
                var suppliedInput = false
                let status = converter.convert(
                    to: outputBuffer,
                    error: &conversionError
                ) { _, inputStatus in
                    guard !suppliedInput else {
                        inputStatus.pointee = .noDataNow
                        return nil
                    }
                    suppliedInput = true
                    inputStatus.pointee = .haveData
                    return buffer
                }

                guard
                    conversionError == nil,
                    status != .error,
                    outputBuffer.frameLength > 0
                else { return nil }

                return outputBuffer
            }
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    final private class VoiceAudioRecorder: @unchecked Sendable {
        private let url: URL
        private let lock = NSLock()
        private var audioFile: AVAudioFile?
        private var hasFailed = false

        package init(format: AVAudioFormat) throws {
            self.url = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-voice-\(UUID().uuidString).caf")
            self.audioFile = try AVAudioFile(forWriting: url, settings: format.settings)
        }

        package func append(_ buffer: AVAudioPCMBuffer) {
            lock.withLock {
                guard let audioFile, !hasFailed else { return }
                do {
                    try audioFile.write(from: buffer)
                } catch {
                    hasFailed = true
                    self.audioFile = nil
                }
            }
        }

        package func finish() -> URL? {
            lock.withLock {
                audioFile = nil
                return hasFailed ? nil : url
            }
        }

        package func discard() {
            let url = lock.withLock {
                audioFile = nil
                return self.url
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private enum SpeechAnalyzerVoiceSessionError: LocalizedError {
        case audioConverterUnavailable
        case compatibleAudioFormatUnavailable
        case microphoneUnavailable
        case unsupportedLanguage

        package var errorDescription: String? {
            switch self {
            case .audioConverterUnavailable:
                "Unable to convert microphone audio for speech recognition."
            case .compatibleAudioFormatUnavailable:
                "No compatible speech recognition audio format is available."
            case .microphoneUnavailable:
                "The microphone is unavailable."
            case .unsupportedLanguage:
                "Speech recognition does not support the current language."
            }
        }
    }
#endif
