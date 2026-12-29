import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing

@Suite("Egress Flow Controller and Relay v2 Transport")
struct EgressFlowControllerTests {
    @Test("Unified 1 MiB pair-wide budget caps 16 concurrent streams at 1 MiB total (no 4 MiB overflow)")
    func unifiedPairByteBudgetAcross16Streams() async {
        let flow = EgressFlowController(limits: EgressFlowLimits(
            maxConcurrentStreams: 16,
            maxPairInFlightBytes: 1 * 1_024 * 1_024,
            maxPairInFlightMessages: 64,
            defaultStreamWindowBytes: 256 * 1_024,
            windowUpdateThresholdBytes: 64 * 1_024
        ))
        let epoch = await flow.epoch

        // Open 16 streams, each advertising a 256 KiB per-stream window.
        for streamID in UInt32(1)...16 {
            let opened = await flow.openStream(streamID, initialPeerWindow: 256 * 1_024, expectedEpoch: epoch)
            #expect(opened)
        }
        // 17th stream must be rejected.
        #expect(await flow.openStream(17, initialPeerWindow: 256 * 1_024, expectedEpoch: epoch) == false)

        // First 4 streams consume 256 KiB each = 1 MiB total pair budget.
        for streamID in UInt32(1)...4 {
            let granted = await flow.acquireSendPermit(streamID: streamID, maxBytes: 256 * 1_024, expectedEpoch: epoch)
            #expect(granted == 256 * 1_024)
            await flow.didCompleteForwarding(streamID: streamID, bytes: granted, succeeded: true, expectedEpoch: epoch)
        }
        let diagAtLimit = await flow.diagnostics
        #expect(diagAtLimit.pairUnackedPeerBytes == 1 * 1_024 * 1_024)

        // Stream 5 has full 256 KiB stream credit, yet MUST block because pair budget is exhausted.
        let stream5Task = Task {
            await flow.acquireSendPermit(streamID: 5, maxBytes: 32 * 1_024, expectedEpoch: epoch)
        }
        try? await Task.sleep(for: .milliseconds(30))
        let waitingDiag = await flow.diagnostics
        #expect(waitingDiag.waitingReaderCount == 1)

        // Receiving a 64 KiB windowUpdate on stream 1 frees pair budget and wakes stream 5.
        await flow.receiveWindowUpdate(streamID: 1, deltaBytes: 64 * 1_024, expectedEpoch: epoch)
        let stream5Granted = await stream5Task.value
        #expect(stream5Granted == 32 * 1_024)

        let diagAfterWake = await flow.diagnostics
        #expect(diagAfterWake.pairUnackedPeerBytes <= 1 * 1_024 * 1_024)
    }

    @Test("Small-packet message-count cap pauses readers at 64 in-flight messages before overflowing Relay queue")
    func smallPacketMessageBudget() async {
        let flow = EgressFlowController(limits: EgressFlowLimits(
            maxConcurrentStreams: 16,
            maxPairInFlightBytes: 1 * 1_024 * 1_024,
            maxPairInFlightMessages: 64,
            defaultStreamWindowBytes: 256 * 1_024,
            windowUpdateThresholdBytes: 64 * 1_024
        ))
        let epoch = await flow.epoch
        #expect(await flow.openStream(1, initialPeerWindow: 256 * 1_024, expectedEpoch: epoch))

        // Reserve 64 tiny 64-byte messages (4 KiB << 1 MiB) without completing forwarding ACK.
        for _ in 0..<64 {
            let granted = await flow.acquireSendPermit(streamID: 1, maxBytes: 64, expectedEpoch: epoch)
            #expect(granted == 64)
        }
        let atCap = await flow.diagnostics
        #expect(atCap.pairInFlightMessages == 64)
        #expect(atCap.pairUnackedPeerBytes == 4_096)

        // 65th message must block even though byte budget is almost empty.
        let blockedTask = Task {
            await flow.acquireSendPermit(streamID: 1, maxBytes: 64, expectedEpoch: epoch)
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await flow.diagnostics.waitingReaderCount == 1)

        // Completing forwarding for one frame immediately unblocks the 65th.
        await flow.didCompleteForwarding(streamID: 1, bytes: 64, succeeded: true, expectedEpoch: epoch)
        let granted65 = await blockedTask.value
        #expect(granted65 == 64)
    }

    @Test("Short read returns unused bytes and coalesced windowUpdate fires at 64 KiB threshold")
    func shortReadAndWindowUpdateCoalescing() async {
        let flow = EgressFlowController()
        let epoch = await flow.epoch
        #expect(await flow.openStream(1, initialPeerWindow: 65_536, expectedEpoch: epoch))

        let reserved = await flow.acquireSendPermit(streamID: 1, maxBytes: 32_768, expectedEpoch: epoch)
        #expect(reserved == 32_768)
        // Actual read only produced 1_000 bytes.
        await flow.returnUnusedBytes(streamID: 1, unusedBytes: 31_768, expectedEpoch: epoch)
        #expect(await flow.diagnostics.pairUnackedPeerBytes == 1_000)

        await flow.didCompleteForwarding(streamID: 1, bytes: 1_000, succeeded: true, expectedEpoch: epoch)
        #expect(await flow.diagnostics.pairInFlightMessages == 0)

        // Coalesced local write accounting stays quiet below 64 KiB and emits once >= 64 KiB.
        #expect(await flow.recordLocalWriteCompleted(streamID: 1, bytes: 32_768, expectedEpoch: epoch) == nil)
        #expect(await flow.recordLocalWriteCompleted(streamID: 1, bytes: 16_384, expectedEpoch: epoch) == nil)
        let delta = await flow.recordLocalWriteCompleted(streamID: 1, bytes: 16_384, expectedEpoch: epoch)
        #expect(delta == 65_536)
    }

    @Test("Reset wakes all blocked readers immediately with 0 within < 200 ms")
    func resetWakesBlockedReadersQuickly() async {
        let flow = EgressFlowController(limits: EgressFlowLimits(
            maxConcurrentStreams: 4,
            maxPairInFlightBytes: 1_024,
            maxPairInFlightMessages: 4,
            defaultStreamWindowBytes: 1_024,
            windowUpdateThresholdBytes: 512
        ))
        let epoch = await flow.epoch
        #expect(await flow.openStream(1, initialPeerWindow: 1_024, expectedEpoch: epoch))
        #expect(await flow.acquireSendPermit(streamID: 1, maxBytes: 1_024, expectedEpoch: epoch) == 1_024)

        let waiter = Task {
            await flow.acquireSendPermit(streamID: 1, maxBytes: 256, expectedEpoch: epoch)
        }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(await flow.diagnostics.waitingReaderCount == 1)

        let started = ContinuousClock.now
        let closed = await flow.reset()
        let result = await waiter.value
        let elapsed = started.duration(to: .now)

        #expect(closed == [1])
        #expect(result == 0)
        #expect(elapsed < .milliseconds(200))
        let diag = await flow.diagnostics
        #expect(diag.activeStreamCount == 0)
        #expect(diag.pairUnackedPeerBytes == 0)
        #expect(diag.pairInFlightMessages == 0)
    }

    @Test("Inbound bounded channel rejects overflow instead of silently dropping mid-stream TCP frames")
    func inboundChannelDetectsOverflow() async {
        let channel = EgressInboundChannel<Int>(capacity: 3)
        #expect(channel.enqueue(1))
        #expect(channel.enqueue(2))
        #expect(channel.enqueue(3))
        // 4th item overflows capacity and must return false so caller fails closed.
        #expect(channel.enqueue(4) == false)
        channel.finish()

        var received: [Int] = []
        for await item in channel.stream {
            received.append(item)
        }
        #expect(received == [1, 2, 3])
    }

    @Test("Default 4-credit RelayPeerTransport schedules interactive input ahead of queued egress chunks and preserves CXP3")
    func relayPeerTransportInteractivePreemptionAndCXP3() async throws {
        try await withDependencies {
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let keyA = StoredKeyPair.generateNew()
            let keyB = StoredKeyPair.generateNew()
            let senderCrypto = E2EEService(keyPair: keyA)
            let receiverCrypto = E2EEService(keyPair: keyB)
            try await senderCrypto.establishSession(partnerPublicKey: keyB.publicKeyData, partnerKeyId: keyB.keyId, pairId: "pair-1")
            try await receiverCrypto.establishSession(partnerPublicKey: keyA.publicKeyData, partnerKeyId: keyA.keyId, pairId: "pair-1")

            let sender = RelayPeerTransport()
            let receiver = RelayPeerTransport()
            // Default 4 × 16 KiB credit window with CXP3 binary attachments enabled.
            await sender.configure(.legacyDefault, binaryAttachments: true)
            await receiver.configure(.legacyDefault, binaryAttachments: true)

            final class FrameRecorder: @unchecked Sendable {
                private let lock = NSLock()
                var wireFrames: [Data] = []
                func append(_ data: Data) {
                    lock.withLock { wireFrames.append(data) }
                }

                func snapshot() -> [Data] {
                    lock.withLock { wireFrames }
                }
            }
            let recorder = FrameRecorder()

            let egressChunk = Data(repeating: 0x5A, count: 16_000)
            let egressTasks = (1...6).map { index in
                Task {
                    await sender.enqueue(
                        .egressTunnel(EgressTunnelMessage(.data(streamID: UInt32(index), payload: egressChunk))),
                        waitForForwarding: true,
                        encode: { try await senderCrypto.encrypt($0) },
                        send: { data in
                            recorder.append(data)
                            return true
                        }
                    ).value
                }
            }

            // Wait until the 4 credits are saturated.
            for _ in 0..<50 where await sender.inFlightChunks < 4 {
                try? await Task.sleep(for: .milliseconds(5))
            }
            #expect(await sender.inFlightChunks == 4)

            // Enqueue an interactive keyboard command while all 4 default credits are occupied by egress frames.
            let keystrokeCommand = CommandMessage(paneId: "%1", command: .sendRawInput(data: Data("ls\n".utf8)))
            let keystrokeTask = Task {
                await sender.enqueue(
                    .command(keystrokeCommand),
                    waitForForwarding: false,
                    encode: { try await senderCrypto.encrypt($0) },
                    send: { data in
                        recorder.append(data)
                        return true
                    }
                ).value
            }

            // Acknowledge frames one by one and collect decoded messages in wire arrival order.
            var decodedTypes: [String] = []
            var cursor = 0
            for _ in 0..<200 {
                let frames = recorder.snapshot()
                while cursor < frames.count {
                    let raw = frames[cursor]
                    cursor += 1
                    let frame = try RelayTransportFrame(decoding: raw, maxChunkBytes: RelayTransportConfig.maximumChunkBytes)
                    let ack = try frame.acknowledgement.encode()
                    _ = try await sender.receive(ack)
                    if let assembled = try await receiver.receive(raw) {
                        let decrypted = try await receiver.decrypt(assembled, using: receiverCrypto)
                        decodedTypes.append(decrypted.messageType)
                    }
                }
                if decodedTypes.count == 7 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(5))
            }

            let keystrokeSent = await keystrokeTask.value
            #expect(keystrokeSent)
            for task in egressTasks {
                #expect(await task.value)
            }
            #expect(decodedTypes.count == 7)
            // Interactive keyboard command MUST preempt remaining queued egress chunks (arrives before the last egress chunk).
            let keystrokeIndex = try #require(decodedTypes.firstIndex(of: "command"))
            #expect(keystrokeIndex < decodedTypes.count - 1)
        }
    }

    @Test("Multi-Host concurrent egress transfers preserve low-latency interactive input on every transport")
    func multiHostConcurrentEgressInteractiveLatency() async throws {
        try await withDependencies {
            $0[SecretsService.self] = .inMemory()
        } operation: {
            func runHostPair(pairID: String) async throws -> (keystrokeLatency: Duration, keystrokeIndex: Int, totalCount: Int) {
                let keyA = StoredKeyPair.generateNew()
                let keyB = StoredKeyPair.generateNew()
                let senderCrypto = E2EEService(keyPair: keyA)
                let receiverCrypto = E2EEService(keyPair: keyB)
                try await senderCrypto.establishSession(partnerPublicKey: keyB.publicKeyData, partnerKeyId: keyB.keyId, pairId: pairID)
                try await receiverCrypto.establishSession(partnerPublicKey: keyA.publicKeyData, partnerKeyId: keyA.keyId, pairId: pairID)

                let sender = RelayPeerTransport()
                let receiver = RelayPeerTransport()
                await sender.configure(.legacyDefault, binaryAttachments: true)
                await receiver.configure(.legacyDefault, binaryAttachments: true)

                final class Box: @unchecked Sendable {
                    private let lock = NSLock()
                    var frames: [Data] = []
                    func append(_ d: Data) {
                        lock.withLock { frames.append(d) }
                    }

                    func snapshot() -> [Data] {
                        lock.withLock { frames }
                    }
                }
                let box = Box()

                let payload = Data(repeating: 0x3C, count: 16_000)
                let egressTasks = (1...8).map { i in
                    Task {
                        await sender.enqueue(
                            .egressTunnel(EgressTunnelMessage(.data(streamID: UInt32(i), payload: payload))),
                            waitForForwarding: true,
                            encode: { try await senderCrypto.encrypt($0) },
                            send: { data in
                                box.append(data)
                                return true
                            }
                        ).value
                    }
                }

                for _ in 0..<50 where await sender.inFlightChunks < 4 {
                    try? await Task.sleep(for: .milliseconds(2))
                }

                let inputStart = ContinuousClock.now
                let inputCmd = CommandMessage(paneId: "%1", command: .sendRawInput(data: Data("pwd\n".utf8)))
                let inputTask = Task {
                    await sender.enqueue(
                        .command(inputCmd),
                        waitForForwarding: false,
                        encode: { try await senderCrypto.encrypt($0) },
                        send: { data in
                            box.append(data)
                            return true
                        }
                    ).value
                }

                var decoded: [String] = []
                var inputReceivedAt: ContinuousClock.Instant?
                var cursor = 0
                for _ in 0..<250 {
                    let frames = box.snapshot()
                    while cursor < frames.count {
                        let raw = frames[cursor]
                        cursor += 1
                        let frame = try RelayTransportFrame(decoding: raw, maxChunkBytes: RelayTransportConfig.maximumChunkBytes)
                        let ack = try frame.acknowledgement.encode()
                        _ = try await sender.receive(ack)
                        if let assembled = try await receiver.receive(raw) {
                            let decrypted = try await receiver.decrypt(assembled, using: receiverCrypto)
                            if decrypted.messageType == "command", inputReceivedAt == nil {
                                inputReceivedAt = .now
                            }
                            decoded.append(decrypted.messageType)
                        }
                    }
                    if decoded.count == 9 {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(2))
                }

                #expect(await inputTask.value)
                for task in egressTasks {
                    #expect(await task.value)
                }
                let latency = inputStart.duration(to: inputReceivedAt ?? .now)
                let idx = try #require(decoded.firstIndex(of: "command"))
                return (latency, idx, decoded.count)
            }

            async let hostA = runHostPair(pairID: "pair-host-a")
            async let hostB = runHostPair(pairID: "pair-host-b")
            let (resA, resB) = try await (hostA, hostB)

            #expect(resA.totalCount == 9)
            #expect(resB.totalCount == 9)
            #expect(resA.keystrokeIndex < resA.totalCount - 1)
            #expect(resB.keystrokeIndex < resB.totalCount - 1)
            #expect(resA.keystrokeLatency < .milliseconds(200))
            #expect(resB.keystrokeLatency < .milliseconds(200))
        }
    }

    @Test("15 idle streams with 63 KiB sub-threshold reads flush credit cleanly without starving the 16th stream")
    func idleStreamsFlushAndWaitForReadWindowWithoutBudgetStarvation() async {
        let flow = EgressFlowController(limits: EgressFlowLimits(
            maxConcurrentStreams: 16,
            maxPairInFlightBytes: 1 * 1_024 * 1_024,
            maxPairInFlightMessages: 64,
            defaultStreamWindowBytes: 256 * 1_024,
            windowUpdateThresholdBytes: 64 * 1_024
        ))
        let epoch = await flow.epoch

        // Open 15 streams and simulate 13 streams each sending 63 KiB (< 64 KiB threshold) then going idle.
        for streamID in UInt32(1)...15 {
            #expect(await flow.openStream(streamID, initialPeerWindow: 256 * 1_024, expectedEpoch: epoch))
        }
        for streamID in UInt32(1)...13 {
            let granted = await flow.acquireSendPermit(streamID: streamID, maxBytes: 63 * 1_024, expectedEpoch: epoch)
            #expect(granted == 63 * 1_024)
            await flow.didCompleteForwarding(streamID: streamID, bytes: granted, succeeded: true, expectedEpoch: epoch)
            // Receiver side wrote 63 KiB (below 64 KiB threshold).
            #expect(await flow.recordLocalWriteCompleted(streamID: streamID, bytes: 63 * 1_024, expectedEpoch: epoch) == nil)
        }

        // All 15 idle streams call `waitForReadWindow(maxBytes: 32 KiB)` -> MUST hold 0 extra bytes and 0 messages!
        let bytesBeforeReadWait = await flow.diagnostics.pairUnackedPeerBytes
        for streamID in UInt32(1)...15 {
            let limit = await flow.waitForReadWindow(streamID: streamID, maxBytes: 32 * 1_024, expectedEpoch: epoch)
            #expect(limit == 32 * 1_024)
        }
        #expect(await flow.diagnostics.pairUnackedPeerBytes == bytesBeforeReadWait)
        #expect(await flow.diagnostics.pairInFlightMessages == 0)

        // Idle flush returns each stream's 63 KiB credit so the 16th stream has the full pair budget.
        for streamID in UInt32(1)...13 {
            let flushed = await flow.flushLocalConsumedBytes(streamID: streamID, expectedEpoch: epoch)
            #expect(flushed == 63 * 1_024)
            await flow.receiveWindowUpdate(streamID: streamID, deltaBytes: flushed ?? 0, expectedEpoch: epoch)
        }
        #expect(await flow.diagnostics.pairUnackedPeerBytes == 0)

        #expect(await flow.openStream(16, initialPeerWindow: 256 * 1_024, expectedEpoch: epoch))
        let granted16 = await flow.acquireSendPermit(streamID: 16, maxBytes: 32 * 1_024, expectedEpoch: epoch)
        #expect(granted16 == 32 * 1_024)
    }

    @Test("ViewerRelayClient refuses egressTunnel frames without negotiated v2 + CXP3 + egress capability (no legacy downgrade)")
    @MainActor
    func viewerRelayClientRefusesDowngradedEgressSend() async {
        let client = ViewerRelayClient()
        #expect(client.canUseEgressTunnelTransport == false)
        let sent = await client.sendEgressTunnel(
            EgressTunnelMessage(.open(streamID: 1, host: "chatgpt.com", port: 443, initialWindowBytes: 65_536)),
            expectedHostConnectionEpoch: client.currentHostConnectionEpoch
        )
        #expect(sent == false)
    }
}
