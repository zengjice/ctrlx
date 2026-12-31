#if os(iOS) || os(macOS)
    import AVFoundation
    import Dependencies
    import DependenciesMacros
    import Speech

    @DependencyClient
    package struct VoiceInputAuthorization {
        package var speech: @Sendable () async -> SFSpeechRecognizerAuthorizationStatus = { .denied }
        package var microphone: @Sendable () async -> Bool = { false }
    }

    extension VoiceInputAuthorization: DependencyKey {
        package static let testValue = Self()
        package static let liveValue = Self(
            speech: {
                // TCC completions are not MainActor callbacks.
                await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { status in
                        continuation.resume(returning: status)
                    }
                }
            },
            microphone: {
                await withCheckedContinuation { continuation in
                    AVAudioApplication.requestRecordPermission { granted in
                        continuation.resume(returning: granted)
                    }
                }
            }
        )
    }
#endif
