#if os(iOS) || os(macOS)
    #if os(macOS)
        import AppKit
    #endif
    import Dependencies
    import SwiftUI
    import UniformTypeIdentifiers

    public struct VoiceCorrectionSettingsSection: View {
        @Bindable private var settings: VoiceCorrectionSettings
        private let debugModeEnabled: Bool
        private let debugSectionID: AnyHashable?
        @State private var model = VoiceCorrectionSettingsModel()
        @Environment(\.scenePhase) private var scenePhase
        @State private var isAPIKeyVisible = false
        @State private var benchmarkRequest: UUID?
        @State private var isEvaluating = false

        public init(
            settings: VoiceCorrectionSettings,
            debugModeEnabled: Bool = false,
            debugSectionID: AnyHashable? = nil
        ) {
            self.settings = settings
            self.debugModeEnabled = debugModeEnabled
            self.debugSectionID = debugSectionID
        }

        public var body: some View {
            Section {
                Picker("Dictation Language", selection: $settings.language) {
                    ForEach(VoiceInputLanguage.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                .disabled(model.isBusy || isEvaluating)

                #if os(iOS)
                    correctionStatus
                #endif

                Picker("Provider", selection: $settings.provider) {
                    ForEach(VoiceCorrectionProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .disabled(model.isBusy || isEvaluating)

                #if os(macOS)
                    correctionStatus
                #endif

                Toggle("Allow Provider Text Correction", isOn: $settings.allowsProviderCorrection)
                    .accessibilityIdentifier("voice-correction-provider-consent")
                Text("When enabled, transcript candidates and recent terminal or chat context are sent to the selected provider for correction. Turn this off to keep future corrections on this device. Microphone audio is not sent to the provider.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                HStack {
                    Group {
                        if isAPIKeyVisible {
                            TextField("API key", text: $model.apiKeyDraft)
                        } else {
                            SecureField("API key", text: $model.apiKeyDraft)
                        }
                    }
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .textContentType(.password)
                    .privacySensitive()

                    Button {
                        isAPIKeyVisible.toggle()
                    } label: {
                        Label(
                            isAPIKeyVisible ? "Hide API Key" : "Show API Key",
                            symbol: isAPIKeyVisible ? .eyeSlash : .eye
                        )
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                }
                .disabled(model.isBusy || isEvaluating)

                Button {
                    isAPIKeyVisible = false
                    Task {
                        await model.saveAPIKey(settings: settings)
                    }
                } label: {
                    if model.isLoading {
                        HStack {
                            ProgressView()
                            Text("Saving")
                        }
                    } else {
                        Text("Save API Key")
                    }
                }
                .disabled(
                    model.isBusy
                        || isEvaluating
                        || model.apiKeyDraft
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                )

                LabeledContent("Model List") {
                    Text(model.hasTestedModels ? "Tested" : "Recommended")
                        .foregroundStyle(.secondary)
                }

                if !model.models.isEmpty {
                    Picker("Model", selection: $settings.modelID) {
                        Text("Select a Model").tag("")
                        ForEach(model.models, id: \.self) { modelID in
                            Text(modelID).tag(modelID)
                        }
                    }
                    .disabled(model.isBusy || isEvaluating)
                    .accessibilityIdentifier("voice-correction-model-picker")
                }

                #if os(macOS)
                    modelTestingControls
                #endif

                if model.hasStoredAPIKey {
                    Button("Remove API Key", role: .destructive) {
                        isAPIKeyVisible = false
                        Task {
                            await model.removeAPIKey(settings: settings)
                        }
                    }
                    .disabled(model.isBusy || isEvaluating)
                }

                if let errorMessage = model.errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                } else if let statusMessage = model.statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                #if os(iOS)
                    Text("API keys stay in this device’s Keychain. When enabled, provider correction sends transcript candidates and recent terminal or chat context directly to the provider; microphone audio is not uploaded.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    DisclosureGroup("Model Testing") {
                        Text("Test compatible models with bundled text transcripts. This uses API credits and measures text correction, not speech recognition. Only models passing every critical check can be saved. You can restore the recommendations at any time.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        modelTestingControls
                    }
                    .accessibilityIdentifier("voice-model-testing-disclosure")
                #endif
            } header: {
                Text("Voice Correction")
            } footer: {
                #if os(macOS)
                    Text(
                        "Each provider starts with five built-in recommended models. Testing fetches "
                            + "the current provider's compatible models and sends bundled text transcripts "
                            + "for correction, which uses API credits. These scores measure text correction. "
                            + "Only models passing every critical check can be saved. You can restore the recommendations at any time. API keys stay in this device’s Keychain. "
                            + "When enabled and configured, transcript candidates and recent terminal or chat context are sent directly "
                            + "to the selected provider for correction; microphone audio is not uploaded."
                    )
                #endif
            }
            .task(id: scenePhase == .active ? settings.provider.rawValue + settings.language.rawValue : nil) {
                if scenePhase == .active {
                    await model.prepare(settings: settings)
                }
            }
            .task(id: benchmarkRequest) {
                guard let request = benchmarkRequest else { return }
                await model.testModels(settings: settings)
                if benchmarkRequest == request {
                    benchmarkRequest = nil
                }
            }
            .onChange(of: settings.provider) {
                isAPIKeyVisible = false
            }
            .onChange(of: scenePhase) {
                if scenePhase != .active {
                    isAPIKeyVisible = false
                    benchmarkRequest = nil
                }
            }
            .onDisappear {
                isAPIKeyVisible = false
                benchmarkRequest = nil
            }
            if #available(iOS 26.0, macOS 26.0, *) {
                VoiceRecordingEvaluationSection(settings: settings, isModelTesting: model.isBusy, isEvaluating: $isEvaluating)
            }
            if let debugSectionID {
                VoiceDebugDiagnosticsSection(settings: settings, debugModeEnabled: debugModeEnabled)
                    .id(debugSectionID)
            } else {
                VoiceDebugDiagnosticsSection(settings: settings, debugModeEnabled: debugModeEnabled)
            }
        }

        @ViewBuilder
        private var correctionStatus: some View {
            let providerStatus = model.providerCorrectionStatus(for: settings)
            LabeledContent("Provider Correction") {
                Text(providerStatus.label)
                    .foregroundStyle(providerStatus.isWarning ? .orange : Color.secondary)
                    .accessibilityIdentifier("voice-provider-correction-status")
            }
            LabeledContent("On-Device Correction") {
                Text(model.onDeviceAvailability?.label ?? "Checking…")
                    .foregroundStyle(model.onDeviceAvailability?.isAvailable == true ? Color.secondary : .orange)
            }
            if let message = model.transcriptionOnlyMessage(for: settings) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("voice-correction-unavailable")
            }
        }

        @ViewBuilder
        private var modelTestingControls: some View {
            Button {
                benchmarkRequest = UUID()
            } label: {
                if model.isTesting {
                    HStack {
                        ProgressView()
                        Text(model.testProgressText)
                    }
                } else {
                    Label("Test Provider Models", symbol: .gaugeWithDotsNeedle50percent)
                }
            }
            .disabled(model.isBusy || isEvaluating || !model.hasStoredAPIKey)

            if model.isTesting {
                Button("Cancel Model Test", role: .cancel) { benchmarkRequest = nil }
            }

            if !model.testResults.isEmpty {
                ForEach(model.testResults) { result in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(result.modelID)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        HStack {
                            Text("Score \(result.score)/\(result.maximumScore)")
                            Spacer()
                            Text(
                                "\(result.averageElapsedSeconds, format: .number.precision(.fractionLength(2))) s/sample"
                            )
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        if !result.isEligible {
                            Text("Not eligible: \(result.failedCriticalSampleIDs.joined(separator: ", "))")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Stepper(
                    "Keep Top \(model.topModelCount) Models",
                    value: $model.topModelCount,
                    in: 1...max(1, model.eligibleResults.count)
                )

                Button("Save Top \(model.topModelCount) Models") {
                    model.saveTopModels(settings: settings)
                }
                .disabled(model.isBusy || isEvaluating || model.eligibleResults.isEmpty)
            }

            if model.hasTestedModels {
                Button("Restore Recommended Models") {
                    model.restoreRecommendedModels(settings: settings)
                }
                .disabled(model.isBusy || isEvaluating)
            }
        }
    }

    @MainActor
    private struct VoiceDebugDiagnosticsSection: View {
        @Bindable var settings: VoiceCorrectionSettings
        let debugModeEnabled: Bool
        @Dependency(VoiceInputDebugLogClient.self) private var debugLog
        @Dependency(ClipboardClient.self) private var clipboard
        @Environment(\.scenePhase) private var scenePhase
        @State private var summary: VoiceInputDebugLogSummary?
        @State private var isBusy = false
        @State private var statusMessage: String?
        @State private var errorMessage: String?

        private var logPath: String? {
            summary?.currentFileURL?.path ?? debugLog.currentFileURL()?.path
        }

        private var hasLogs: Bool {
            summary?.hasLogs == true
        }

        private var hasFiles: Bool {
            summary?.hasFiles == true
        }

        var body: some View {
            Section {
                Toggle("Show Copy Banner After Dictation", isOn: $settings.showsDebugCopyBanner)
                    .disabled(!debugModeEnabled)
                    .accessibilityIdentifier("voice-debug-copy-banner-toggle")

                Text(
                    debugModeEnabled
                        ? "Debug Mode automatically saves local voice input logs. Enable this toggle to also show a single-use copy banner after each insertion."
                        : "Turn on Debug Mode in Settings to automatically record voice input logs and enable the post-insertion copy banner. Existing logs stay until cleared."
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack {
                    LabeledContent("Saved Logs") {
                        if let summary {
                            if summary.hasLogs {
                                Text("\(summary.fileCount) \(summary.fileCount == 1 ? "file" : "files") · \(formattedBytes(summary.totalBytes))")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("No logs recorded yet")
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text("Checking…")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        Task { await refreshSummary() }
                    } label: {
                        Label("Refresh", symbol: .arrowClockwise)
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                    .accessibilityIdentifier("voice-debug-refresh-logs")
                }

                if let logPath {
                    Text(logPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("voice-debug-log-path")
                }

                HStack {
                    Button {
                        guard let logPath else { return }
                        clipboard.setString(logPath)
                        errorMessage = nil
                        statusMessage = "Copied log path."
                    } label: {
                        Label("Copy Path", symbol: .docOnDoc)
                    }
                    .disabled(logPath == nil)
                    .accessibilityIdentifier("voice-debug-copy-path")

                    #if os(macOS)
                        Button {
                            revealInFinder()
                        } label: {
                            Label("Show in Finder", symbol: .folder)
                        }
                        .disabled(!(summary?.currentFileExists == true || summary?.directoryExists == true))
                        .accessibilityIdentifier("voice-debug-reveal-logs")
                    #else
                        ShareLink(
                            item: VoiceDebugLogExport(load: { try await debugLog.exportData() }),
                            preview: SharePreview("CtrlX Voice Debug Logs", image: Symbols.docPlaintextFill.image)
                        ) {
                            Label("Share Logs", symbol: .squareAndArrowUp)
                        }
                        .disabled(isBusy || !hasLogs)
                        .accessibilityIdentifier("voice-debug-share-logs")
                    #endif

                    Spacer()

                    Button(role: .destructive) {
                        Task { await clearLogs() }
                    } label: {
                        Label("Clear Logs", symbol: .trash)
                    }
                    .disabled(isBusy || !hasFiles)
                    .accessibilityIdentifier("voice-debug-clear-logs")
                }
                #if os(iOS)
                .buttonStyle(.borderless)
                #endif

                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("voice-debug-status")
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("voice-debug-error")
                }
            } header: {
                Text("Debug Diagnostics")
            } footer: {
                Text(
                    "Logs stay on this device (excluded from iCloud Backup on iOS) and rotate up to 6 MB. "
                        + "They keep transcripts, corrections and recent terminal or chat context with best-effort credential redaction; "
                        + "unrecognized sensitive text may still appear. App API keys and raw microphone audio are never written."
                )
            }
            .task(id: "\(debugModeEnabled):\(scenePhase == .active)") {
                await refreshSummary()
            }
        }

        private func refreshSummary() async {
            guard !isBusy else { return }
            isBusy = true
            defer { isBusy = false }
            summary = await debugLog.summary()
        }

        private func clearLogs() async {
            guard !isBusy else { return }
            isBusy = true
            errorMessage = nil
            statusMessage = nil
            defer { isBusy = false }
            do {
                try await debugLog.clear()
                #if os(iOS)
                    VoiceInputDebugLogFileExporter.pruneStaleExports(olderThan: 0)
                #endif
                summary = await debugLog.summary()
                statusMessage = "Cleared voice debug logs."
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        #if os(macOS)
            private func revealInFinder() {
                guard let summary else { return }
                let target: URL? = if summary.currentFileExists, let fileURL = summary.currentFileURL {
                    fileURL
                } else if summary.directoryExists, let directoryURL = summary.directoryURL {
                    directoryURL
                } else {
                    nil
                }
                guard let target else { return }
                NSWorkspace.shared.activateFileViewerSelecting([target])
            }
        #endif

        private func formattedBytes(_ bytes: UInt64) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
        }
    }

    struct VoiceDebugLogExport: Transferable {
        let load: @Sendable () async throws -> Data

        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(exportedContentType: .plainText) { export in
                VoiceInputDebugLogFileExporter.pruneStaleExports()
                let data = try await export.load()
                let exported = try VoiceInputDebugLogFileExporter.writeExportFile(data: data)
                return SentTransferredFile(exported.fileURL)
            }
            .suggestedFileName(VoiceInputDebugLogFileExporter.fileName)
        }
    }
#endif
