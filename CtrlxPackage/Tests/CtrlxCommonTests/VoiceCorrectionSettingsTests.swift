#if os(iOS) || os(macOS)
    import ConcurrencyExtras
    import CtrlxEncryption
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @Suite("Voice correction credential settings")
    @MainActor
    struct VoiceCorrectionSettingsTests {
        @Test("Stored keys and models do not imply permission to send transcripts")
        func providerConsentIsExplicitAndPersistent() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
            } operation: {
                let settings = VoiceCorrectionSettings()
                settings.modelID = "fixture-model"
                #expect(!settings.allowsProviderCorrection && settings.selection == nil)
                settings.allowsProviderCorrection = true
                #expect(settings.selection != nil)
                let restored = VoiceCorrectionSettings()
                #expect(restored.allowsProviderCorrection && restored.selection != nil)
                restored.allowsProviderCorrection = false
                #expect(VoiceCorrectionSettings().selection == nil)
            }
        }

        @Test("Secondary debug copy banner toggle defaults off, persists, and survives Debug Mode or language changes")
        func debugCopyBannerTogglePersists() {
            withDependencies {
                $0[PreferencesService.self] = .inMemory()
            } operation: {
                @Dependency(PreferencesService.self) var preferences
                let settings = VoiceCorrectionSettings()
                #expect(!settings.showsDebugCopyBanner)
                settings.showsDebugCopyBanner = true
                #expect(VoiceCorrectionSettings().showsDebugCopyBanner)
                preferences.setBool(false, "debugModeEnabled")
                settings.language = .english
                #expect(settings.showsDebugCopyBanner)
                #expect(VoiceCorrectionSettings().showsDebugCopyBanner)
                settings.showsDebugCopyBanner = false
                #expect(!VoiceCorrectionSettings().showsDebugCopyBanner)
            }
        }

        @Test("Revoking sharing during a Keychain lookup preserves local text without a provider request")
        func revocationDuringKeychainLookup() async throws {
            let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
            let requests = LockIsolated(0)
            let client = fixtureClient(requests)
            defer { entered.continuation.finish()
                release.continuation.finish()
            }
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                var secrets = SecretsService.inMemory()
                secrets.loadSecret = { _ in
                    entered.continuation.yield(())
                    for await _ in release.stream {
                        break
                    }
                    return "fixture-key"
                }
                $0[SecretsService.self] = secrets
                $0[VoiceCorrectionAvailabilityClient.self] = .init(onDevice: { _ in .unavailable("Fixture") })
            } operation: {
                let settings = VoiceCorrectionSettings()
                settings.modelID = "fixture-model"
                settings.allowsProviderCorrection = true
                let selection = try #require(settings.selection)
                let pending = Task { await VoiceTranscriptCorrector.correct("local transcript", contextualTerms: [], providerSelection: selection, providerClient: client) }
                for await _ in entered.stream {
                    break
                }
                settings.allowsProviderCorrection = false
                release.continuation.yield(())
                let result = await pending.value
                #expect(result.text == "local transcript")
                #expect(result.outcome == .unavailable && result.modelID == nil)
                #expect(result.unavailableReason == "provider=consent_revoked; on_device=unavailable")
                #expect(requests.value == 0)
            }
        }

        @Test("Explicit consent still permits a normal provider correction")
        func consentAllowsCorrection() async throws {
            let requests = LockIsolated(0), client = fixtureClient(requests)
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
            } operation: {
                let settings = VoiceCorrectionSettings()
                settings.modelID = "fixture-model"
                settings.allowsProviderCorrection = true
                @Dependency(SecretsService.self) var secrets
                try await secrets.storeSecret("fixture-key", VoiceCorrectionCredentials.apiKeyAccount(for: settings.provider))
                let result = await VoiceTranscriptCorrector.correct("local transcript", contextualTerms: [], providerSelection: settings.selection, providerClient: client)
                #expect(result.outcome == .accepted && result.text == "local transcript")
                #expect(requests.value == 1)
            }
        }

        private func fixtureClient(_ requests: LockIsolated<Int>) -> VoiceCorrectionProviderClient {
            VoiceCorrectionProviderClient(transport: { request in
                requests.withValue { $0 += 1 }
                let url = try #require(request.url)
                let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(#"{"output_text":"local transcript","status":"completed"}"#.utf8), response)
            })
        }

        @Test("Load the saved key without overwriting a draft on subsequent preparation")
        func savedKeyAndDraft() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
            } operation: {
                @Dependency(SecretsService.self) var secrets
                let settings = VoiceCorrectionSettings()
                let account = VoiceCorrectionCredentials.apiKeyAccount(for: settings.provider)
                try await secrets.storeSecret("saved-fixture-key", account)
                let model = VoiceCorrectionSettingsModel()

                await model.prepare(settings: settings)
                #expect(model.apiKeyDraft == "saved-fixture-key")
                #expect(model.hasStoredAPIKey)
                #expect(model.credentialStatus == .saved)
                #expect(model.credentialStatus.label.contains("not verified"))
                model.apiKeyDraft = "replacement-draft"
                await model.prepare(settings: settings)
                #expect(model.apiKeyDraft == "replacement-draft")
                #expect(try await secrets.loadSecret(account) == "saved-fixture-key")
            }
        }

        @Test("Saving and removing update both the displayed key and Keychain")
        func saveAndRemove() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
            } operation: {
                @Dependency(SecretsService.self) var secrets
                let settings = VoiceCorrectionSettings()
                let account = VoiceCorrectionCredentials.apiKeyAccount(for: settings.provider)
                let model = VoiceCorrectionSettingsModel()
                await model.prepare(settings: settings)

                #expect(model.apiKeyDraft.isEmpty)
                #expect(!model.hasStoredAPIKey)
                #expect(model.credentialStatus == .missing)
                model.apiKeyDraft = "  saved-fixture-key  "
                await model.saveAPIKey(settings: settings)
                #expect(model.apiKeyDraft == "saved-fixture-key")
                #expect(model.hasStoredAPIKey)
                #expect(model.credentialStatus == .saved)
                let savedKey = try await secrets.loadSecret(account)
                #expect(savedKey == "saved-fixture-key")

                await model.removeAPIKey(settings: settings)
                #expect(model.apiKeyDraft.isEmpty)
                #expect(!model.hasStoredAPIKey)
                #expect(model.credentialStatus == .missing)
                let removedKey = try await secrets.loadSecret(account)
                #expect(removedKey == nil)
            }
        }

        @Test("Settings refresh on-device availability and distinguish unreadable credentials from missing ones")
        func availabilityAndReadFailure() async {
            let status = LockIsolated(VoiceCorrectionAvailability.unavailable("Apple Intelligence is not enabled"))
            let readFails = LockIsolated(true)
            await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                var secrets = SecretsService.inMemory()
                secrets.loadSecret = { _ in
                    if readFails.value {
                        throw CocoaError(.fileReadNoPermission)
                    }
                    return "saved-fixture-key"
                }
                $0[SecretsService.self] = secrets
                $0[VoiceCorrectionAvailabilityClient.self] = .init(onDevice: { _ in status.value })
            } operation: {
                let settings = VoiceCorrectionSettings()
                let model = VoiceCorrectionSettingsModel()
                #expect(model.credentialStatus == .checking)
                await model.prepare(settings: settings)
                #expect(model.credentialStatus == .unreadable)
                #expect(!model.hasStoredAPIKey)
                #expect(model.onDeviceAvailability == status.value)
                status.setValue(.available)
                readFails.setValue(false)
                await model.prepare(settings: settings)
                #expect(model.onDeviceAvailability == .available)
                #expect(model.credentialStatus == .saved)
                #expect(model.errorMessage == nil)
            }
        }

        @Test("A selected model without a key and without Apple Intelligence returns an explicit uncorrected result")
        func missingKeyAndUnavailableDevice() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[VoiceCorrectionAvailabilityClient.self] = .init(onDevice: { _ in .unavailable("Device not supported") })
            } operation: {
                let settings = VoiceCorrectionSettings()
                let model = VoiceCorrectionSettingsModel()
                await model.prepare(settings: settings)
                #expect(settings.modelID.isEmpty)
                settings.modelID = try #require(model.models.first)
                settings.allowsProviderCorrection = true
                let selection = try #require(settings.selection)
                #expect(model.credentialStatus == .missing)
                #expect(model.onDeviceAvailability?.isAvailable == false)
                let result = await VoiceTranscriptCorrector.correct(
                    "绑定服用", contextualTerms: ["pane"],
                    terminalContext: .init(terminalText: "绑定 pane 复用"), providerSelection: selection
                )
                #expect(result.text == "绑定服用")
                #expect(result.outcome == .unavailable)
                #expect(result.modelID == nil)
                #expect(result.didFallback)
                #expect(result.unavailableReason == "provider=missing_api_key; on_device=device_not_supported")
                #expect(result.notice != nil)
            }
        }

        @Test("Empty model stays unselected across prepare, saveAPIKey and restoreRecommendedModels with clear warnings")
        func emptyModelStaysUnselectedUntilExplicitChoice() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[VoiceCorrectionAvailabilityClient.self] = .init(onDevice: { _ in .unavailable("Apple Intelligence is not enabled") })
            } operation: {
                let settings = VoiceCorrectionSettings()
                let model = VoiceCorrectionSettingsModel()

                await model.prepare(settings: settings)
                #expect(settings.modelID.isEmpty)
                #expect(settings.selection == nil)
                #expect(model.providerCorrectionStatus(for: settings).isWarning)
                #expect(model.transcriptionOnlyMessage(for: settings)?.contains("Save an API key") == true)

                model.apiKeyDraft = "fixture-key"
                await model.saveAPIKey(settings: settings)
                #expect(settings.modelID.isEmpty)
                #expect(!settings.allowsProviderCorrection)
                #expect(model.providerCorrectionStatus(for: settings).isWarning)
                #expect(model.providerCorrectionStatus(for: settings).label.contains("select a model"))
                #expect(model.transcriptionOnlyMessage(for: settings)?.contains("Select a model") == true)

                // Enabling consent without a model still warns and does not create a selection.
                settings.allowsProviderCorrection = true
                #expect(settings.selection == nil)
                #expect(model.providerCorrectionStatus(for: settings).isWarning)
                #expect(model.providerCorrectionStatus(for: settings).label.contains("select a model"))
                #expect(model.transcriptionOnlyMessage(for: settings)?.contains("Select a model") == true)

                // Selecting a model without consent warns about consent.
                settings.allowsProviderCorrection = false
                settings.modelID = try #require(model.models.first)
                #expect(settings.selection == nil)
                #expect(model.providerCorrectionStatus(for: settings).isWarning)
                #expect(model.providerCorrectionStatus(for: settings).label.contains("Allow Provider Text Correction"))
                #expect(model.transcriptionOnlyMessage(for: settings)?.contains("Allow Provider Text Correction") == true)

                // Both enabled clears the warning and banner.
                settings.allowsProviderCorrection = true
                #expect(settings.selection != nil)
                #expect(!model.providerCorrectionStatus(for: settings).isWarning)
                #expect(model.transcriptionOnlyMessage(for: settings) == nil)

                // A stale/unlisted saved model is cleared to unselected on restore instead of auto-selecting models.first.
                settings.saveTestedModelIDs(["custom-tested-model"], for: settings.provider)
                settings.modelID = "custom-tested-model"
                await model.prepare(settings: settings)
                #expect(settings.modelID == "custom-tested-model")

                model.restoreRecommendedModels(settings: settings)
                #expect(settings.modelID.isEmpty)
                #expect(settings.selection == nil)
                #expect(model.providerCorrectionStatus(for: settings).isWarning)
            }
        }

        @Test("Unavailable reasons distinguish consent disabled, missing model, unreadable key and request failure")
        func unavailableReasonsDistinguishAllFailureModes() async throws {
            // 1. Consent disabled vs missing model when selection is nil.
            await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[VoiceCorrectionAvailabilityClient.self] = .init(onDevice: { _ in .unavailable("Apple Intelligence is not enabled") })
            } operation: {
                let settings = VoiceCorrectionSettings()
                settings.modelID = "deepseek-v4-pro-ga-260813"
                let consentOff = await VoiceTranscriptCorrector.correct(
                    "检查日志", contextualTerms: [], providerSelection: settings.selection
                )
                #expect(consentOff.outcome == .unavailable)
                #expect(consentOff.unavailableReason == "provider=consent_disabled; on_device=apple_intelligence_disabled")

                settings.allowsProviderCorrection = true
                settings.modelID = ""
                let missingModel = await VoiceTranscriptCorrector.correct(
                    "检查日志", contextualTerms: [], providerSelection: settings.selection
                )
                #expect(missingModel.outcome == .unavailable)
                #expect(missingModel.unavailableReason == "provider=missing_model; on_device=apple_intelligence_disabled")
            }

            // 2. Unreadable Keychain secret vs provider HTTP error.
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                var secrets = SecretsService.inMemory()
                secrets.loadSecret = { _ in throw CocoaError(.fileReadNoPermission) }
                $0[SecretsService.self] = secrets
                $0[VoiceCorrectionAvailabilityClient.self] = .init(onDevice: { _ in .unavailable("Current language is not supported") })
            } operation: {
                let settings = VoiceCorrectionSettings()
                settings.allowsProviderCorrection = true
                settings.modelID = "fixture-model"
                let unreadable = await VoiceTranscriptCorrector.correct(
                    "检查日志", contextualTerms: [], providerSelection: settings.selection
                )
                #expect(unreadable.outcome == .unavailable)
                #expect(unreadable.unavailableReason == "provider=unreadable_api_key; on_device=unsupported_locale")
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[VoiceCorrectionAvailabilityClient.self] = .init(onDevice: { _ in .unavailable("Apple Intelligence model is not ready") })
            } operation: {
                let settings = VoiceCorrectionSettings()
                settings.allowsProviderCorrection = true
                settings.modelID = "fixture-model"
                @Dependency(SecretsService.self) var secrets
                try await secrets.storeSecret("fixture-key", VoiceCorrectionCredentials.apiKeyAccount(for: settings.provider))
                let failingClient = VoiceCorrectionProviderClient(transport: { request in
                    let url = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil))
                    return (Data(#"{"error":{"message":"server_error"}}"#.utf8), response)
                })
                let failed = await VoiceTranscriptCorrector.correct(
                    "检查日志", contextualTerms: [], providerSelection: settings.selection, providerClient: failingClient
                )
                #expect(failed.outcome == .unavailable)
                #expect(failed.didFallback)
                #expect(failed.unavailableReason == "provider=request_failed; on_device=model_not_ready")
            }
        }

        @Test("A cancelled read leaves the key hidden and can be retried when settings reopen")
        func cancelledReadCanReload() async {
            let entered = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let shouldWait = LockIsolated(true)
            await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                var secrets = SecretsService.inMemory()
                secrets.loadSecret = { _ in
                    let wait = shouldWait.withValue { value in
                        defer { value = false }
                        return value
                    }
                    if wait {
                        entered.continuation.yield(())
                        for await _ in release.stream {
                            break
                        }
                    }
                    return "saved-fixture-key"
                }
                $0[SecretsService.self] = secrets
            } operation: {
                let settings = VoiceCorrectionSettings()
                let model = VoiceCorrectionSettingsModel()
                let pending = Task { await model.prepare(settings: settings) }
                for await _ in entered.stream {
                    break
                }

                pending.cancel()
                await pending.value
                release.continuation.finish()
                #expect(model.apiKeyDraft.isEmpty)
                #expect(!model.hasStoredAPIKey)
                await model.prepare(settings: settings)
                #expect(model.apiKeyDraft == "saved-fixture-key")
                #expect(model.hasStoredAPIKey)
            }
        }

        @Test("Privacy policy covers both terminal and chat context in English and Chinese")
        func privacyPolicyMentionsTerminalAndChatContext() throws {
            let document = try PrivacyPolicyDocument.bundled()
            let enText = try #require(document.languages["en"]).sections.flatMap(\.paragraphs).joined(separator: "\n")
            let zhText = try #require(document.languages["zh"]).sections.flatMap(\.paragraphs).joined(separator: "\n")
            #expect(enText.contains("recent terminal or chat context"))
            #expect(zhText.contains("最近的终端或聊天上下文"))
        }
    }
#endif
