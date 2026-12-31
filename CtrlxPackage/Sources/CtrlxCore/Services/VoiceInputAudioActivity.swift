#if os(iOS) || os(macOS)
    import AVFoundation
    import os.lock

    /// A running engine can still deliver no buffers or only zeroed microphone
    /// samples. Share this startup check with the tap without retaining audio.
    final package class VoiceInputAudioActivity: Sendable {
        private struct State {
            package var hasSignal = false
            package var silentDuration: TimeInterval = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        package init() { }

        package var hasSignal: Bool {
            state.withLock { $0.hasSignal }
        }

        package var hasSilentInput: Bool {
            state.withLock { !$0.hasSignal && $0.silentDuration >= 0.25 }
        }

        package func receive(_ buffer: AVAudioPCMBuffer) {
            guard buffer.frameLength > 0, !hasSignal else { return }
            for audio in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
                guard let data = audio.mData else { continue }
                let count = Int(buffer.frameLength) * Int(audio.mNumberChannels)
                let nonzero: Bool = switch buffer.format.commonFormat {
                case .pcmFormatFloat32: Self.containsSignal(data, count: count, type: Float.self)
                case .pcmFormatFloat64: Self.containsSignal(data, count: count, type: Double.self)
                case .pcmFormatInt16: Self.containsSignal(data, count: count, type: Int16.self)
                case .pcmFormatInt32: Self.containsSignal(data, count: count, type: Int32.self)
                default: Self.containsSignal(data, count: Int(audio.mDataByteSize), type: UInt8.self)
                }
                if nonzero {
                    state.withLock { $0.hasSignal = true }
                    return
                }
            }
            let duration = Double(buffer.frameLength) / buffer.format.sampleRate
            state.withLock { $0.silentDuration += duration }
        }

        private static func containsSignal<Sample: Numeric>(_ data: UnsafeMutableRawPointer, count: Int, type: Sample.Type) -> Bool {
            UnsafeBufferPointer(start: data.assumingMemoryBound(to: type), count: count).contains { $0 != 0 }
        }
    }
#endif
