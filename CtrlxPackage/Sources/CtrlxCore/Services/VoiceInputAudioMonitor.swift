#if os(iOS) || os(macOS)
    import AVFoundation
    import Dependencies
    import Foundation

    /// Engine notifications can arrive on an audio thread. Never tear down audio
    /// there, and ignore already queued notifications after normal stop/restart.
    @MainActor
    final package class VoiceInputAudioMonitor {
        private let center: NotificationCenter
        private var observers: [NSObjectProtocol] = []
        private var generation: UUID?
        private var inputTask: Task<Void, Never>?
        @Dependency(\.continuousClock) private var clock

        package init(center: NotificationCenter = .default) {
            self.center = center
        }

        package func start(engine: AVAudioEngine, inputActivity: VoiceInputAudioActivity? = nil, onFailure: @escaping @MainActor @Sendable (String) -> Void) {
            stop()
            let id = UUID()
            generation = id
            if let inputActivity {
                inputTask = Task { [weak self, clock] in
                    for check in 0...50 {
                        do { try await clock.sleep(for: .milliseconds(check == 0 ? 500 : 50)) }
                        catch { return }
                        guard let self, generation == id, !inputActivity.hasSignal else { return }
                        // Allow initial hardware warmup. Sustained zeroed PCM is
                        // different from waiting for the first audio callback.
                        if inputActivity.hasSilentInput || check == 50 {
                            stop()
                            onFailure(VoiceInputStartError.audioInputUnavailable.localizedDescription)
                            return
                        }
                    }
                }
            }
            observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self, weak engine] _ in
                Task { @MainActor in
                    guard let self, self.generation == id, let engine, !engine.isRunning else { return }
                    self.stop()
                    #if os(iOS)
                        onFailure("The audio input changed and recording stopped. If a call or another app is using audio, stop it before trying voice input again.")
                    #else
                        onFailure("The audio device changed and recording stopped. Please record again.")
                    #endif
                }
            })
            #if os(iOS)
                observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] notification in
                    guard
                        let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                        type == AVAudioSession.InterruptionType.began.rawValue else { return }
                    Task { @MainActor in
                        guard let self, self.generation == id else { return }
                        self.stop()
                        onFailure("Voice input was interrupted. A call or another app may be using audio. End the call or stop the other audio activity, then try again.")
                    }
                })
            #endif
        }

        package func stop() {
            generation = nil
            inputTask?.cancel()
            inputTask = nil
            for observer in observers {
                center.removeObserver(observer)
            }
            observers.removeAll()
        }
    }
#endif
