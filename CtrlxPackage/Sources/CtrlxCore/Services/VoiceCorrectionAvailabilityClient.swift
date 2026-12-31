#if os(iOS) || os(macOS)
    import Dependencies
    import DependenciesMacros
    import Foundation
    #if canImport(FoundationModels)
        import FoundationModels
    #endif

    package enum VoiceCorrectionAvailability: Equatable, Sendable {
        case available
        case unavailable(String)

        package var isAvailable: Bool {
            self == .available
        }

        package var label: String {
            switch self {
            case .available: "Available"
            case let .unavailable(reason): reason
            }
        }

        package var reasonCode: String {
            switch self {
            case .available:
                "available"
            case let .unavailable(reason):
                switch reason {
                case "Current language is not supported":
                    "unsupported_locale"
                case "Apple Intelligence is not supported on this device",
                     "Device not supported":
                    "device_not_supported"
                case "Apple Intelligence is not enabled":
                    "apple_intelligence_disabled"
                case "Apple Intelligence model is not ready":
                    "model_not_ready"
                case "Requires iOS 26 or macOS 26 and Apple Intelligence":
                    "unsupported_os"
                default:
                    "unavailable"
                }
            }
        }
    }

    @DependencyClient
    package struct VoiceCorrectionAvailabilityClient {
        package var onDevice: @Sendable (_ localeIdentifier: String) -> VoiceCorrectionAvailability = { _ in .unavailable("Not checked") }
    }

    extension VoiceCorrectionAvailabilityClient: DependencyKey {
        package static let testValue = Self(onDevice: { _ in .unavailable("Unavailable in tests") })
        package static let liveValue = Self(onDevice: { localeIdentifier in
            #if canImport(FoundationModels)
                if #available(iOS 26.0, macOS 26.0, *) {
                    let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
                    switch model.availability {
                    case .available:
                        let locale = Locale(identifier: localeIdentifier)
                        return model.supportsLocale(locale)
                            ? .available : .unavailable("Current language is not supported")
                    case let .unavailable(reason):
                        switch reason {
                        case .deviceNotEligible: return .unavailable("Apple Intelligence is not supported on this device")
                        case .appleIntelligenceNotEnabled: return .unavailable("Apple Intelligence is not enabled")
                        case .modelNotReady: return .unavailable("Apple Intelligence model is not ready")
                        @unknown default: return .unavailable("Apple Intelligence is unavailable")
                        }
                    }
                }
            #endif
            return .unavailable("Requires iOS 26 or macOS 26 and Apple Intelligence")
        })
    }
#endif
