#if os(iOS) || os(macOS)
    import Dependencies
    import DependenciesMacros
    #if os(iOS)
        import CallKit
    #endif

    @DependencyClient
    struct VoiceInputAvailability {
        var callInProgress: @MainActor @Sendable () -> Bool = { false }
    }

    extension VoiceInputAvailability: DependencyKey {
        static let testValue = Self(callInProgress: { false })
        static let liveValue = Self(callInProgress: {
            #if os(iOS)
                // The getter synchronously retrieves the initial call list.
                CXCallObserver().calls.contains { !$0.hasEnded }
            #else
                false
            #endif
        })
    }
#endif
