import Foundation

/// Stateful microphone/analyzer lifetime, injectable without touching real audio.
@MainActor
package protocol VoiceInputRecognitionSession: AnyObject {
    func start(
        localeIdentifier: String,
        canStart: @escaping @MainActor @Sendable () -> Bool,
        onFailure: @escaping @MainActor @Sendable (String) -> Void,
        onUpdate: @escaping @MainActor @Sendable (String) -> Void
    ) async throws
    func finish(onStage: (VoiceInputStage) -> Void) async throws -> VoiceRecognitionResult
    func cancel() async
}

package enum VoiceInputStartError: LocalizedError {
    case targetChanged
    case audioInUse
    case audioInputUnavailable

    package var errorDescription: String? {
        switch self {
        case .targetChanged:
            "The input window is no longer active. Record again in the intended window."
        case .audioInUse:
            "The microphone is in use by another app or a call. End the call or stop the other app's recording, then try voice input again."
        case .audioInputUnavailable:
            "CtrlX is not receiving microphone audio. A call or another app may be using the microphone. End the call or stop the other app's recording, then try voice input again."
        }
    }

    package static func message(for error: any Error) -> String {
        let audioError = error as NSError
        guard audioError.domain == NSOSStatusErrorDomain else { return error.localizedDescription }
        // AVAudioSession OSStatus values: insufficientPriority ('!pri') and siriIsRecording ('siri').
        // Keep this mapping independent of the iOS-only AVAudioSession type.
        switch audioError.code {
        case 561_017_449,
             1_936_290_409:
            return Self.audioInUse.localizedDescription
        default:
            return error.localizedDescription
        }
    }
}
