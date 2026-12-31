#if os(iOS) || os(macOS)
    import Dependencies
    import Foundation
    import Observation

    /// Device-local configuration shared by both clients. These keys deliberately
    /// match the original iOS settings; extracting the store must not reset them.
    @Observable
    @MainActor
    final public class VoiceCorrectionSettings {
        public var language: VoiceInputLanguage = .system {
            didSet { preferences.setString(language.rawValue, "voiceInputLanguage") }
        }

        public var provider: VoiceCorrectionProvider = .volcengineArk {
            didSet {
                preferences.setString(provider.rawValue, "voiceCorrectionProvider")
                if oldValue != provider {
                    allowsProviderCorrection = false
                }
            }
        }

        package static let providerConsentKey = "voiceCorrectionAllowsProviderText"
        public static let debugCopyBannerKey = "voiceInputDebugCopyBannerEnabled"

        public var allowsProviderCorrection = false {
            didSet { preferences.setString(allowsProviderCorrection ? provider.rawValue : nil, Self.providerConsentKey) }
        }

        public var showsDebugCopyBanner = false {
            didSet { preferences.setBool(showsDebugCopyBanner, Self.debugCopyBannerKey) }
        }

        public var modelID = "" {
            didSet { preferences.setString(modelID, "voiceCorrectionModelID") }
        }

        @ObservationIgnored
        @Dependency(PreferencesService.self) private var preferences
        private var testedModelIDsByProvider: [String: [String]] = [:]

        public init() {
            let approvedProvider = preferences.string(Self.providerConsentKey)
            self.language = VoiceInputLanguage(rawValue: preferences.string("voiceInputLanguage") ?? "") ?? .system
            self.provider = VoiceCorrectionProvider(
                rawValue: preferences.string("voiceCorrectionProvider") ?? ""
            ) ?? .volcengineArk
            self.modelID = preferences.string("voiceCorrectionModelID") ?? ""
            self.allowsProviderCorrection = approvedProvider == provider.rawValue
            self.showsDebugCopyBanner = preferences.optionalBool(Self.debugCopyBannerKey) ?? false
            if
                let data = preferences.data("voiceCorrectionTestedModelIDsByProvider"),
                let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
                self.testedModelIDsByProvider = decoded
            }
        }

        public var selection: VoiceCorrectionSelection? {
            guard allowsProviderCorrection else { return nil }
            return VoiceCorrectionSelection(provider: provider, modelID: modelID)
        }

        package static func providerSkipReason(preferences: PreferencesService) -> String {
            let provider = VoiceCorrectionProvider(
                rawValue: preferences.string("voiceCorrectionProvider") ?? ""
            ) ?? .volcengineArk
            guard preferences.string(providerConsentKey) == provider.rawValue else {
                return "consent_disabled"
            }
            let modelID = (preferences.string("voiceCorrectionModelID") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !modelID.isEmpty else {
                return "missing_model"
            }
            return "not_configured"
        }

        package func modelIDs(for provider: VoiceCorrectionProvider) -> [String] {
            guard let tested = testedModelIDsByProvider[provider.rawValue], !tested.isEmpty else {
                return provider.recommendedModelIDs
            }
            return tested
        }

        package func hasTestedModels(for provider: VoiceCorrectionProvider) -> Bool {
            testedModelIDsByProvider[provider.rawValue]?.isEmpty == false
        }

        package func saveTestedModelIDs(_ modelIDs: [String], for provider: VoiceCorrectionProvider) {
            var seen = Set<String>()
            let normalized = modelIDs.compactMap { modelID -> String? in
                let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && seen.insert(trimmed).inserted ? trimmed : nil
            }
            if normalized.isEmpty {
                testedModelIDsByProvider.removeValue(forKey: provider.rawValue)
            } else {
                testedModelIDsByProvider[provider.rawValue] = normalized
            }
            persistTestedModels()
        }

        package func resetTestedModels(for provider: VoiceCorrectionProvider) {
            testedModelIDsByProvider.removeValue(forKey: provider.rawValue)
            persistTestedModels()
        }

        private func persistTestedModels() {
            let data = try? JSONEncoder().encode(testedModelIDsByProvider)
            preferences.setData(data, "voiceCorrectionTestedModelIDsByProvider")
        }
    }
#endif
