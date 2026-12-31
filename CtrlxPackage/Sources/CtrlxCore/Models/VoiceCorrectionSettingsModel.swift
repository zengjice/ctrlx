#if os(iOS) || os(macOS)
    import CtrlxEncryption
    import Dependencies
    import Foundation
    import Observation

    @Observable
    @MainActor
    final package class VoiceCorrectionSettingsModel {
        package enum CredentialStatus: Equatable {
            case checking
            case missing
            case saved
            case unreadable

            package var label: String {
                switch self {
                case .checking: "Checking API key…"
                case .missing: "Not configured — save an API key on this device"
                case .saved: "Configured — API key saved, access not verified"
                case .unreadable: "Unavailable — could not read API key"
                }
            }
        }

        package var apiKeyDraft = ""
        package var topModelCount = 5
        package private(set) var models: [String] = []
        package private(set) var testResults: [VoiceCorrectionModelTestResult] = []
        package private(set) var credentialStatus: CredentialStatus = .checking
        package private(set) var onDeviceAvailability: VoiceCorrectionAvailability?
        package var hasStoredAPIKey: Bool {
            credentialStatus == .saved
        }

        package private(set) var hasTestedModels = false
        package private(set) var isLoading = false
        package private(set) var isTesting = false
        package private(set) var testedModelCount = 0
        package private(set) var totalModelCount = 0
        package private(set) var statusMessage: String?
        package private(set) var errorMessage: String?

        @ObservationIgnored
        @Dependency(SecretsService.self) private var secrets
        @ObservationIgnored
        @Dependency(VoiceCorrectionAvailabilityClient.self) private var availability

        @ObservationIgnored private let client: VoiceCorrectionProviderClient

        @ObservationIgnored private var preparedProvider: VoiceCorrectionProvider?

        package var isBusy: Bool {
            isLoading || isTesting
        }

        package func providerCorrectionStatus(for settings: VoiceCorrectionSettings) -> (label: String, isWarning: Bool) {
            switch credentialStatus {
            case .checking,
                 .missing,
                 .unreadable:
                return (credentialStatus.label, true)
            case .saved:
                let hasModel = !settings.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                switch (settings.allowsProviderCorrection, hasModel) {
                case (true, true):
                    return (credentialStatus.label, false)
                case (false, false):
                    return ("API key saved — select a model and enable Allow Provider Text Correction", true)
                case (false, true):
                    return ("API key saved — enable Allow Provider Text Correction to use it", true)
                case (true, false):
                    return ("API key saved — select a model to enable provider correction", true)
                }
            }
        }

        package func transcriptionOnlyMessage(for settings: VoiceCorrectionSettings) -> String? {
            guard credentialStatus != .checking, onDeviceAvailability?.isAvailable == false else {
                return nil
            }
            if !hasStoredAPIKey {
                return credentialStatus == .unreadable
                    ? "Only speech transcription is available. Resolve the API key issue to enable context-aware correction."
                    : "Only speech transcription is available. Save an API key to enable context-aware correction."
            }
            guard settings.selection == nil else { return nil }
            let hasModel = !settings.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            switch (settings.allowsProviderCorrection, hasModel) {
            case (false, false):
                return "Only speech transcription is available. Select a model and enable Allow Provider Text Correction."
            case (false, true):
                return "Only speech transcription is available. Turn on Allow Provider Text Correction to enable context-aware correction."
            case (true, false):
                return "Only speech transcription is available. Select a model to enable context-aware correction."
            case (true, true):
                return nil
            }
        }

        package var eligibleResults: [VoiceCorrectionModelTestResult] {
            testResults.filter(\.isEligible)
        }

        package var testProgressText: String {
            guard totalModelCount > 0 else { return "Testing Models" }
            return "Testing \(testedModelCount) of \(totalModelCount)"
        }

        package init(client: VoiceCorrectionProviderClient = VoiceCorrectionProviderClient()) {
            self.client = client
        }

        package func prepare(settings: VoiceCorrectionSettings) async {
            guard !isBusy else { return }
            onDeviceAvailability = availability.onDevice(settings.language.localeIdentifier)
            let provider = settings.provider
            let providerChanged = preparedProvider != provider
            if providerChanged {
                apiKeyDraft = ""
                credentialStatus = .checking
                clearMessages()
                testResults = []
                testedModelCount = 0
                totalModelCount = 0
                topModelCount = provider.recommendedModelIDs.count
            }
            applySavedOrRecommendedModels(settings: settings)
            let account = VoiceCorrectionCredentials.apiKeyAccount(
                for: provider
            )
            do {
                let savedKey = try await secrets.loadSecret(account)
                guard !Task.isCancelled, settings.provider == provider else { return }
                if credentialStatus == .unreadable {
                    errorMessage = nil
                }
                credentialStatus = savedKey?.isEmpty == false ? .saved : .missing
                if providerChanged, apiKeyDraft.isEmpty {
                    apiKeyDraft = savedKey ?? ""
                }
                preparedProvider = provider
            } catch {
                guard !Task.isCancelled, settings.provider == provider else { return }
                credentialStatus = .unreadable
                errorMessage = error.localizedDescription
            }
        }

        package func saveAPIKey(settings: VoiceCorrectionSettings) async {
            guard !isLoading else { return }
            clearMessages()
            isLoading = true
            defer { isLoading = false }

            let provider = settings.provider
            let account = VoiceCorrectionCredentials.apiKeyAccount(
                for: provider
            )
            do {
                let keyDraft = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !keyDraft.isEmpty else {
                    errorMessage = "Enter an API key first."
                    return
                }

                try await secrets.storeSecret(keyDraft, account)
                apiKeyDraft = keyDraft
                credentialStatus = .saved
                applySavedOrRecommendedModels(settings: settings)
                statusMessage = "API key saved."
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        package func testModels(settings: VoiceCorrectionSettings) async {
            guard !isBusy else { return }
            clearMessages()
            isTesting = true
            testedModelCount = 0
            totalModelCount = 0
            testResults = []
            defer {
                isTesting = false
                if Task.isCancelled {
                    statusMessage = "Model test cancelled."
                }
            }

            let provider = settings.provider
            let account = VoiceCorrectionCredentials.apiKeyAccount(for: provider)
            do {
                guard let apiKey = try await secrets.loadSecret(account), !apiKey.isEmpty else {
                    credentialStatus = .missing
                    errorMessage = "Save an API key before testing models."
                    return
                }

                try Task.checkCancellation()
                let availableModelIDs = try await client.fetchModels(
                    provider: provider,
                    apiKey: apiKey
                )
                try Task.checkCancellation()
                let candidateModelIDs = VoiceCorrectionBenchmark.candidateModelIDs(
                    for: provider,
                    from: availableModelIDs,
                    selectedModelID: settings.modelID
                )
                guard !candidateModelIDs.isEmpty else {
                    errorMessage = "No supported text models are available for this provider."
                    return
                }

                totalModelCount = candidateModelIDs.count
                var completedResults: [VoiceCorrectionModelTestResult] = []
                var failedModelCount = 0
                for modelID in candidateModelIDs {
                    guard !Task.isCancelled else {
                        statusMessage = "Model test cancelled."
                        return
                    }
                    do {
                        let result = try await VoiceCorrectionBenchmark.evaluate(
                            modelID: modelID,
                            provider: provider,
                            apiKey: apiKey,
                            client: client
                        )
                        try Task.checkCancellation()
                        completedResults.append(result)
                        testResults = VoiceCorrectionBenchmark.ranked(completedResults)
                    } catch {
                        if Task.isCancelled {
                            return
                        }
                        failedModelCount += 1
                    }
                    testedModelCount += 1
                }

                guard !testResults.isEmpty else {
                    errorMessage = "Every model test failed. Check the API key and try again."
                    return
                }
                topModelCount = max(1, min(provider.recommendedModelIDs.count, eligibleResults.count))
                statusMessage = failedModelCount == 0
                    ? "Tested \(testResults.count) models; \(eligibleResults.count) passed every critical check."
                    : "Tested \(totalModelCount) models; \(failedModelCount) failed."
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }

        package func saveTopModels(settings: VoiceCorrectionSettings) {
            clearMessages()
            guard !isBusy, !eligibleResults.isEmpty else { return }
            let count = min(max(1, topModelCount), eligibleResults.count)
            let modelIDs = eligibleResults.prefix(count).map(\.modelID)
            settings.saveTestedModelIDs(
                modelIDs,
                for: settings.provider
            )
            models = modelIDs
            hasTestedModels = true
            settings.modelID = modelIDs[0]
            statusMessage = "Saved the top \(count) tested models."
        }

        package func restoreRecommendedModels(settings: VoiceCorrectionSettings) {
            clearMessages()
            settings.resetTestedModels(for: settings.provider)
            applySavedOrRecommendedModels(settings: settings)
            statusMessage = "Restored the built-in recommended models."
        }

        package func removeAPIKey(settings: VoiceCorrectionSettings) async {
            guard !isLoading else { return }
            clearMessages()
            isLoading = true
            defer { isLoading = false }

            let account = VoiceCorrectionCredentials.apiKeyAccount(
                for: settings.provider
            )
            do {
                try await secrets.deleteSecret(account)
                settings.allowsProviderCorrection = false
                apiKeyDraft = ""
                credentialStatus = .missing
                statusMessage = "API key removed."
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        private func clearMessages() {
            statusMessage = nil
            errorMessage = nil
        }

        private func applySavedOrRecommendedModels(settings: VoiceCorrectionSettings) {
            let provider = settings.provider
            models = settings.modelIDs(for: provider)
            hasTestedModels = settings.hasTestedModels(for: provider)
            let trimmed = settings.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || !models.contains(trimmed) {
                if !settings.modelID.isEmpty {
                    settings.modelID = ""
                }
            } else if settings.modelID != trimmed {
                settings.modelID = trimmed
            }
        }
    }
#endif
