import AVFoundation
import ConcurrencyExtras
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
@Suite("Voice input preparation and interruption")
struct VoiceInputReliabilityTests {
    @Test("An active call is reported synchronously before permission or model work, and permits retry")
    func activeCallBeforePreparation() async {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let call = LockIsolated(true)
        let permissions = LockIsolated(0)
        let recorder = Recorder()
        let ownership = VoiceInputRecordingOwnership()
        await withDependencies {
            $0[VoiceInputAvailability.self] = .init(callInProgress: { call.value })
            $0[VoiceInputAuthorization.self] = .init(speech: {
                permissions.withValue { $0 += 1 }
                return .authorized
            }, microphone: { true })
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let voice = VoiceInputController(ownership: ownership, makeSession: { _, _ in recorder })
            voice.toggleRecording(context: nil, correctionSelection: nil)
            #expect(voice.phase == .idle)
            #expect(voice.errorMessage == VoiceInputStartError.audioInUse.localizedDescription)
            #expect(!voice.isAwaitingAuthorization)
            #expect(!recorder.preparing)
            #expect(permissions.value == 0)
            #expect(voice.takeCompletedTranscript() == nil)

            call.setValue(false)
            voice.toggleRecording(context: nil, correctionSelection: nil)
            await wait { voice.phase == .recording }
            #expect(voice.errorMessage == nil)
            #expect(recorder.startedAudio)
            #expect(permissions.value == 1)
            voice.cancel()
            await wait { recorder.cancelled }
            #expect(ownership.acquire() != nil)
        }
    }

    @Test("A call starting during authorization is rejected before recognition starts")
    func callDuringAuthorization() async {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let call = LockIsolated(false)
        let recorder = Recorder()
        let ownership = VoiceInputRecordingOwnership()
        await withDependencies {
            $0[VoiceInputAvailability.self] = .init(callInProgress: { call.value })
            $0[VoiceInputAuthorization.self] = .init(speech: {
                call.setValue(true)
                return .authorized
            }, microphone: { true })
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let voice = VoiceInputController(ownership: ownership, makeSession: { _, _ in recorder })
            voice.toggleRecording(context: nil, correctionSelection: nil)
            await wait { voice.phase == .idle }
            #expect(voice.errorMessage == VoiceInputStartError.audioInUse.localizedDescription)
            #expect(!recorder.preparing)
            #expect(ownership.acquire() != nil)
        }
    }

    @Test("Audio owned by a call or Siri produces an actionable error and permits retry", arguments: [561_017_449, 1_936_290_409])
    func audioInUseAtStartup(code: Int) async {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let recorder = Recorder()
        recorder.startupError = NSError(domain: NSOSStatusErrorDomain, code: code)
        let ownership = VoiceInputRecordingOwnership()
        await withDependencies {
            $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let voice = VoiceInputController(ownership: ownership, makeSession: { _, _ in recorder })
            voice.toggleRecording(context: nil, correctionSelection: nil)
            await wait { voice.phase == .idle }
            #expect(voice.errorMessage == "The microphone is in use by another app or a call. End the call or stop the other app's recording, then try voice input again.")
            #expect(!recorder.startedAudio)
            #expect(recorder.cancelled)
            #expect(voice.takeCompletedTranscript() == nil)

            recorder.startupError = nil
            recorder.cancelled = false
            voice.toggleRecording(context: nil, correctionSelection: nil)
            await wait { voice.phase == .recording }
            #expect(voice.errorMessage == nil)
            #expect(recorder.startedAudio)
            voice.cancel()
            await wait { recorder.cancelled }
            #expect(ownership.acquire() != nil)
        }
    }

    @Test("Revalidate the target after asynchronous preparation, before starting audio")
    func preparationTargetChanged() async {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let recorder = Recorder()
        recorder.holdPreparation = true
        let ownership = VoiceInputRecordingOwnership()
        await withDependencies {
            $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let voice = VoiceInputController(ownership: ownership, makeSession: { _, _ in recorder })
            let active = LockIsolated(true)
            voice.toggleRecording(context: nil, correctionSelection: nil, canStart: { active.value })
            await wait { recorder.preparing }
            #expect(!voice.isAwaitingAuthorization)
            active.setValue(false)
            recorder.holdPreparation = false
            await wait { voice.phase == .idle }
            #expect(!recorder.startedAudio)
            #expect(voice.errorMessage == VoiceInputStartError.targetChanged.localizedDescription)
            #expect(voice.completedTranscript == nil)
            #expect(ownership.acquire() != nil)
        }
    }

    @Test("Unrelated startup errors keep their original explanation", arguments: [
        NSError(domain: NSOSStatusErrorDomain, code: 561_145_203, userInfo: [NSLocalizedDescriptionKey: "No audio input is available"]),
        NSError(domain: NSOSStatusErrorDomain, code: 560_557_684, userInfo: [NSLocalizedDescriptionKey: "Cannot activate audio in the background"]),
        NSError(domain: NSOSStatusErrorDomain, code: 560_030_580, userInfo: [NSLocalizedDescriptionKey: "Audio is still stopping"]),
        NSError(domain: "SpeechRecognition", code: 561_017_449, userInfo: [NSLocalizedDescriptionKey: "Recognizer unavailable"]),
    ])
    func unrelatedStartupError(error: NSError) {
        #expect(VoiceInputStartError.message(for: error) == error.localizedDescription)
        #expect(VoiceInputStartError.message(for: VoiceInputStartError.targetChanged) == VoiceInputStartError.targetChanged.localizedDescription)
    }

    @Test("Runtime audio or recognition failure cancels and cannot deliver partial input", arguments: [
        "Microphone disconnected",
        "Voice input was interrupted. A call or another app may be using audio. End the call or stop the other audio activity, then try again.",
        VoiceInputStartError.audioInputUnavailable.localizedDescription,
    ])
    func interruptedRecording(message: String) async {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let recorder = Recorder()
        let ownership = VoiceInputRecordingOwnership()
        await withDependencies {
            $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let voice = VoiceInputController(ownership: ownership, makeSession: { _, _ in recorder })
            voice.toggleRecording(context: nil, correctionSelection: nil)
            await wait { voice.phase == .recording }
            recorder.onFailure?(message)
            await wait { recorder.cancelled }
            #expect(voice.phase == .idle)
            #expect(voice.errorMessage == message)
            #expect(voice.takeCompletedTranscript() == nil)
            #expect(ownership.acquire() != nil)
            recorder.onFailure?("Stale failure")
            #expect(voice.errorMessage == message)
        }
    }

    @Test("Language is captured once and shared with recognition and correction")
    func languageSnapshot() async {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let recorder = Recorder()
        let preferences = PreferencesService.inMemory()
        preferences.setString("zh-Hans-CN", "voiceInputLanguage")
        await withDependencies {
            $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            $0[PreferencesService.self] = preferences
        } operation: {
            var correctionLocale: String?
            let voice = VoiceInputController(ownership: .init(), makeSession: { _, _ in recorder }, correct: { result, _, _, _, _ in
                correctionLocale = result.localeIdentifier
                return .init(text: result.bestAvailableTranscript, outcome: .accepted)
            })
            voice.toggleRecording(context: nil, correctionSelection: nil)
            await wait { voice.phase == .recording }
            preferences.setString("en-US", "voiceInputLanguage")
            voice.toggleRecording(context: nil, correctionSelection: nil)
            await wait { voice.phase == .idle }
            #expect(recorder.locale == "zh-Hans-CN")
            #expect(correctionLocale == "zh-Hans-CN")
        }
    }

    @Test("Audio notifications after normal stop do not cancel a later recording")
    func audioMonitorLifetime() async {
        let center = NotificationCenter()
        let monitor = VoiceInputAudioMonitor(center: center)
        let engine = AVAudioEngine()
        var failures = 0
        monitor.start(engine: engine) { _ in failures += 1 }
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)
        monitor.stop()
        monitor.start(engine: engine) { _ in failures += 1 }
        for _ in 0..<10 {
            await Task.yield()
        }
        #expect(failures == 0)
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)
        await wait { failures == 1 }
        #expect(failures == 1)
        monitor.stop()
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() {
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for voice state")
    }

    final private class Recorder: VoiceInputRecognitionSession {
        var holdPreparation = false
        var preparing = false
        var startedAudio = false
        var cancelled = false
        var locale: String?
        var startupError: (any Error)?
        var onFailure: (@MainActor @Sendable (String) -> Void)?

        func start(
            localeIdentifier: String,
            canStart: @escaping @MainActor @Sendable () -> Bool,
            onFailure: @escaping @MainActor @Sendable (String) -> Void,
            onUpdate: @escaping @MainActor @Sendable (String) -> Void
        ) async throws {
            preparing = true
            locale = localeIdentifier
            self.onFailure = onFailure
            while holdPreparation {
                try await Task.sleep(for: .milliseconds(5))
            }
            try Task.checkCancellation()
            guard canStart() else { throw VoiceInputStartError.targetChanged }
            if let startupError {
                throw startupError
            }
            startedAudio = true
            onUpdate("只检查，不要提交。")
        }

        func finish(onStage: (VoiceInputStage) -> Void) async throws -> VoiceRecognitionResult {
            .init(primaryTranscript: "只检查，不要提交。")
        }

        func cancel() async {
            cancelled = true
        }
    }
}
