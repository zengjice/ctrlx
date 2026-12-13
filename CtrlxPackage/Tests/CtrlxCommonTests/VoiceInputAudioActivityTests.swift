import AVFoundation
import Clocks
import ConcurrencyExtras
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
@Suite("Voice input microphone delivery")
struct VoiceInputAudioActivityTests {
    @Test("Quiet PCM is accepted without requiring any speech", arguments: [
        AVAudioCommonFormat.pcmFormatFloat32, .pcmFormatFloat64, .pcmFormatInt16, .pcmFormatInt32,
    ], [false, true])
    func quietPCM(format: AVAudioCommonFormat, interleaved: Bool) throws {
        let activity = VoiceInputAudioActivity()
        let buffer = try makeBuffer(format: format, interleaved: interleaved)
        activity.receive(buffer)
        #expect(!activity.hasSignal)
        let last = try #require(UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList).last)
        let data = try #require(last.mData)
        let index = Int(buffer.frameLength) * Int(last.mNumberChannels) - 1
        switch format {
        case .pcmFormatFloat32: data.assumingMemoryBound(to: Float.self)[index] = 0.0_000_001
        case .pcmFormatFloat64: data.assumingMemoryBound(to: Double.self)[index] = 0.0_000_001
        case .pcmFormatInt16: data.assumingMemoryBound(to: Int16.self)[index] = 1
        case .pcmFormatInt32: data.assumingMemoryBound(to: Int32.self)[index] = 1
        default: Issue.record("Unexpected test format")
        }
        activity.receive(buffer)
        #expect(activity.hasSignal)
        try activity.receive(makeBuffer(format: format, interleaved: interleaved))
        #expect(activity.hasSignal, "Later silence must not invalidate a successful startup")
    }

    @Test("Empty buffers and signed floating-point zero do not prove microphone access")
    func zeroedPCM() throws {
        let activity = VoiceInputAudioActivity()
        let buffer = try makeBuffer()
        buffer.frameLength = 0
        activity.receive(buffer)
        #expect(!activity.hasSignal)
        buffer.frameLength = 8
        for audio in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            let data = try #require(audio.mData).assumingMemoryBound(to: Float.self)
            for index in 0..<Int(buffer.frameLength) {
                data[index] = -Float.zero
            }
        }
        activity.receive(buffer)
        #expect(!activity.hasSignal)
    }

    @Test("No callbacks or only zeroed PCM produces an actionable startup failure", arguments: [false, true])
    func missingMicrophone(zeroedBuffers: Bool) async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            let buffer = try makeBuffer()
            await withDependencies { $0.continuousClock = clock } operation: {
                let monitor = VoiceInputAudioMonitor()
                let activity = VoiceInputAudioActivity()
                var failures: [String] = []
                monitor.start(engine: AVAudioEngine(), inputActivity: activity) { failures.append($0) }
                defer { monitor.stop() }
                await Task.megaYield()
                if zeroedBuffers {
                    activity.receive(buffer)
                }
                await clock.advance(by: .seconds(2))
                #expect(failures.isEmpty)
                await clock.advance(by: .seconds(1))
                #expect(failures == [VoiceInputStartError.audioInputUnavailable.localizedDescription])
                await clock.advance(by: .seconds(10))
                #expect(failures.count == 1)
            }
        }
    }

    @Test("A quiet working microphone does not need a transcript to pass startup")
    func workingMicrophone() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            let buffer = try makeBuffer()
            let data = try #require(buffer.floatChannelData)
            data[0][0] = 0.0_000_001
            await withDependencies { $0.continuousClock = clock } operation: {
                let monitor = VoiceInputAudioMonitor()
                let activity = VoiceInputAudioActivity()
                var failures: [String] = []
                monitor.start(engine: AVAudioEngine(), inputActivity: activity) { failures.append($0) }
                defer { monitor.stop() }
                await Task.megaYield()
                await clock.advance(by: .seconds(2))
                activity.receive(buffer)
                await clock.advance(by: .seconds(20))
                #expect(failures.isEmpty)
            }
        }
    }

    @Test("Sustained zeroed PCM fails after warmup without waiting three seconds")
    func silencedMicrophone() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            let buffer = try makeBuffer(frameCount: 24_000)
            await withDependencies { $0.continuousClock = clock } operation: {
                let monitor = VoiceInputAudioMonitor()
                let activity = VoiceInputAudioActivity()
                var failures: [String] = []
                monitor.start(engine: AVAudioEngine(), inputActivity: activity) { failures.append($0) }
                defer { monitor.stop() }
                await Task.megaYield()
                activity.receive(buffer)
                #expect(activity.hasSilentInput)
                await clock.advance(by: .milliseconds(499))
                #expect(failures.isEmpty)
                await clock.advance(by: .milliseconds(1))
                #expect(failures == [VoiceInputStartError.audioInputUnavailable.localizedDescription])
            }
        }
    }

    @Test("Zeroed warmup followed by quiet microphone input is accepted")
    func hardwareWarmup() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            let zeroed = try makeBuffer(frameCount: 24_000)
            let quiet = try makeBuffer()
            let samples = try #require(quiet.floatChannelData)
            samples[0][0] = 0.0_000_001
            await withDependencies { $0.continuousClock = clock } operation: {
                let monitor = VoiceInputAudioMonitor()
                let activity = VoiceInputAudioActivity()
                var failures: [String] = []
                monitor.start(engine: AVAudioEngine(), inputActivity: activity) { failures.append($0) }
                defer { monitor.stop() }
                await Task.megaYield()
                activity.receive(zeroed)
                await clock.advance(by: .milliseconds(400))
                activity.receive(quiet)
                #expect(!activity.hasSilentInput)
                await clock.advance(by: .seconds(4))
                #expect(failures.isEmpty)
            }
        }
    }

    @Test("Stop and restart cancel the old deadline and isolate late tap callbacks")
    func recordingLifetime() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            let buffer = try makeBuffer()
            let data = try #require(buffer.floatChannelData)
            data[0][0] = 1
            await withDependencies { $0.continuousClock = clock } operation: {
                let monitor = VoiceInputAudioMonitor()
                let old = VoiceInputAudioActivity()
                var failures: [String] = []
                monitor.start(engine: AVAudioEngine(), inputActivity: old) { failures.append("old: \($0)") }
                await Task.megaYield()
                await clock.advance(by: .seconds(2))
                monitor.stop()
                await clock.advance(by: .seconds(10))
                #expect(failures.isEmpty)
                monitor.start(engine: AVAudioEngine(), inputActivity: .init()) { failures.append($0) }
                defer { monitor.stop() }
                await Task.megaYield()
                old.receive(buffer)
                await clock.advance(by: .seconds(3))
                #expect(failures == [VoiceInputStartError.audioInputUnavailable.localizedDescription])
            }
        }
    }

    private func makeBuffer(format: AVAudioCommonFormat = .pcmFormatFloat32, interleaved: Bool = false, frameCount: AVAudioFrameCount = 8) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(commonFormat: format, sampleRate: 48_000, channels: 2, interleaved: interleaved))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        for audio in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            let data = try #require(audio.mData)
            data.initializeMemory(as: UInt8.self, repeating: 0, count: Int(audio.mDataByteSize))
        }
        return buffer
    }
}
