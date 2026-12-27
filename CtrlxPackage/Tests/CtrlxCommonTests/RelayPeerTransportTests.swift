import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Bounded Relay sender", .timeLimit(.minutes(1))) @MainActor
struct RelayPeerTransportTests {
    @MainActor
    final private class Validity { var value = true }
    @Test
    func writtenInputPipelinesInOrderWithoutWaitingForEachRelayRoundTrip() async throws {
        let sender = RelayPeerTransport()
        var wire: [RelayTransportFrame] = []
        var completed = 0
        let producer = Task {
            for byte in UInt8(0)..<5 {
                let command = CommandMessage(paneId: "%0", command: .sendRawInput(.init(data: Data([byte]))))
                let sent = await sender.enqueue(.command(command), waitForForwarding: false, encode: {
                    EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key")
                }, send: { @MainActor in
                    guard let frame = try? RelayTransportFrame(decoding: $0) else { return false }
                    wire.append(frame)
                    return true
                }).value
                if sent {
                    completed += 1
                }
            }
        }
        defer { producer.cancel()
            Task { await sender.reset() }
        }
        try await wait { completed == 4 }
        #expect(wire.count == 4)
        #expect(await sender.inFlightChunks == 4)
        _ = try await sender.receive(wire[0].acknowledgement.encode())
        try await wait { completed == 5 }
        var assembler = RelayTransportReassembly()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for (index, frame) in wire.enumerated() {
            let assembled = try assembler.append(frame)
            let payload = try #require(assembled)
            let json = try RelayPlaintextCodec.decode(payload.ciphertext.dropLast(28))
            guard
                case let .command(command) = try decoder.decode(WebSocketMessage.self, from: json),
                case let .sendRawInput(input) = command.command else {
                Issue.record("Expected ordered raw input")
                return
            }
            #expect(input.data == Data([UInt8(index)]))
        }
        await producer.value
    }

    @Test
    func forwardingFeedbackBoundsInflightAndLetsInputPassBulk() async throws {
        let sender = RelayPeerTransport()
        var wire: [RelayTransportFrame] = []
        let encode: @MainActor @Sendable (Data) async throws -> EncryptedPayload = { EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key") }
        let send: @MainActor @Sendable (Data) async -> Bool = { data in
            do { try wire.append(RelayTransportFrame(decoding: data))
                return true
            } catch { return false }
        }
        let bulk = await sender.enqueue(.commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/large", revision: "r", offset: 0, data: Data(count: 200_000))))), encode: encode, send: send)
        try await wait { wire.count == 4 }
        #expect(await sender.inFlightChunks == 4)
        try await Task.sleep(for: .milliseconds(30))
        #expect(wire.count == 4)
        let input = await sender.enqueue(.commandResponse(.success(for: UUID())), encode: encode, send: send)
        _ = try await sender.receive(wire[0].acknowledgement.encode())
        try await wait { wire.count == 5 }
        #expect(wire[4].total < 1_024)
        #expect(wire[4].id != wire[0].id)
        var index = 1
        while await sender.pendingBytes > 0 {
            try await wait { wire.count > index }
            _ = try await sender.receive(wire[index].acknowledgement.encode())
            index += 1
        }
        #expect(await bulk.value)
        #expect(await input.value)
        #expect(await sender.inFlightChunks == 0)
    }

    @Test
    func cancellationAndResetReleaseWaitersWithoutReplayingWrites() async throws {
        let sender = RelayPeerTransport()
        var wire: [RelayTransportFrame] = []
        let encode: @MainActor @Sendable (Data) async throws -> EncryptedPayload = { EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key") }
        let send: @MainActor @Sendable (Data) async -> Bool = { data in
            if let frame = try? RelayTransportFrame(decoding: data) {
                wire.append(frame)
                return true
            }
            return false
        }
        let body = WebSocketMessage.commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/f", revision: "r", offset: 0, data: Data(count: 200_000)))))
        let active = await sender.enqueue(body, encode: encode, send: send)
        try await wait { wire.count == 4 }
        let cancelled = await sender.enqueue(.commandResponse(.success(for: UUID())), encode: encode, send: send)
        cancelled.cancel()
        #expect(await cancelled.value == false)
        await sender.reset()
        #expect(await active.value == false)
        #expect(await sender.pendingBytes == 0)
        #expect(await sender.inFlightChunks == 0)
        #expect(try await sender.receive(wire[0].acknowledgement.encode()) == nil)
    }

    @Test
    func invalidatedQueuedCommandDoesNotTearDownAnUnrelatedTransfer() async throws {
        let sender = RelayPeerTransport()
        var wire: [RelayTransportFrame] = []
        let valid = Validity()
        var failed = false
        await sender.setOnFailure { @MainActor in failed = true }
        let encode: @MainActor @Sendable (Data) async throws -> EncryptedPayload = { EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key") }
        let send: @MainActor @Sendable (Data) async -> Bool = { data in
            if let frame = try? RelayTransportFrame(decoding: data) {
                wire.append(frame)
                return true
            }
            return false
        }
        let bulk = await sender.enqueue(.commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/f", revision: "r", offset: 0, data: Data(count: 120_000))))), encode: encode, send: send)
        try await wait { wire.count == 4 }
        let stale = await sender.enqueue(.commandResponse(.success(for: UUID())), isValid: { @MainActor in valid.value }, encode: encode, send: send)
        valid.value = false
        _ = try await sender.receive(wire[0].acknowledgement.encode())
        #expect(await stale.value == false)
        #expect(!failed)
        #expect(await sender.pendingBytes > 0)
        await sender.reset()
        #expect(await bulk.value == false)
    }

    @Test
    func cancellationDuringEncryptionNeverStartsTheRequest() async throws {
        let sender = RelayPeerTransport()
        let (gate, release) = AsyncStream<Void>.makeStream()
        var encoding = false
        var writes = 0
        let task = await sender.enqueue(.commandResponse(.success(for: UUID())), encode: { @MainActor data in
            encoding = true
            for await _ in gate {
                break
            }
            return EncryptedPayload(ciphertext: data + Data(count: 28), senderKeyId: "key")
        }, send: { @MainActor _ in writes += 1
            return true
        })
        try await wait { encoding }
        task.cancel()
        #expect(await task.value == false)
        try await wait { await sender.pendingBytes == 0 }
        release.yield()
        release.finish()
        try await Task.sleep(for: .milliseconds(20))
        #expect(writes == 0)
        await sender.reset()
    }

    @Test
    func expiredPartialReplyFinishesAndTerminalOverflowTriggersRecovery() async throws {
        let sender = RelayPeerTransport()
        let valid = Validity()
        var wire: [RelayTransportFrame] = []
        let encode: @MainActor @Sendable (Data) async throws -> EncryptedPayload = { EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key") }
        let send: @MainActor @Sendable (Data) async -> Bool = { data in
            if let frame = try? RelayTransportFrame(decoding: data) {
                wire.append(frame)
                return true
            }
            return false
        }
        let bulk = await sender.enqueue(.commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/f", revision: "r", offset: 0, data: Data(count: 120_000))))), isValid: { @MainActor in valid.value }, encode: encode, send: send)
        try await wait { wire.count == 4 }
        valid.value = false
        var index = 0
        while await sender.pendingBytes > 0 {
            try await wait { wire.count > index }
            _ = try await sender.receive(wire[index].acknowledgement.encode())
            index += 1
        }
        #expect(await bulk.value)
        var recovered = false
        await sender.setOnFailure { @MainActor in recovered = true }
        let bytes = Data(count: 64 * 1_024)
        var tasks: [Task<Bool, Never>] = []
        for _ in 0..<70 {
            tasks.append(await sender.enqueue(.terminalStream(.init(paneId: "%1", updateType: .dataChunk(.init(data: bytes)))), encode: encode, send: send))
        }
        try await wait { recovered }
        await sender.reset()
        for task in tasks {
            #expect(await task.value == false)
        }
    }

    @Test
    func inboxPreservesOrderAndBoundsSuspendedHandlers() async throws {
        let inbox = RelayMessageInbox()
        let (gate, release) = AsyncStream<Void>.makeStream()
        var order: [Int] = []
        #expect(inbox.enqueue(.ping, bytes: 1_048_576) { _ in
            order.append(1)
            for await _ in gate {
                break
            }
            order.append(2)
        })
        try await wait { order == [1] }
        #expect(inbox.enqueue(.pong, bytes: 1_048_576) { _ in order.append(3) })
        #expect(!inbox.enqueue(.pong, bytes: 3_000_000) { _ in Issue.record("Overflow must not execute") })
        release.yield()
        release.finish()
        try await wait { order == [1, 2, 3] }
        inbox.reset()
    }

    @Test
    func expandedWindowReservesInteractiveCreditsAndUsesCXP3WhenNegotiated() async throws {
        let sender = RelayPeerTransport()
        let receiver = RelayPeerTransport()
        let fast = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 100_000_000)
        await sender.configure(fast, binaryAttachments: true)
        await receiver.configure(fast, binaryAttachments: true)

        var wire: [RelayTransportFrame] = []
        let encode: @MainActor @Sendable (Data) async throws -> EncryptedPayload = {
            EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key")
        }
        let send: @MainActor @Sendable (Data) async -> Bool = { data in
            guard let frame = try? RelayTransportFrame(decoding: data, maxChunkBytes: RelayTransportConfig.maximumChunkBytes) else {
                return false
            }
            wire.append(frame)
            return true
        }

        let payload = Data((0..<(512 * 1_024)).map { UInt8($0 % 251) })
        var bulkTasks: [Task<Bool, Never>] = []
        for index in 0..<4 {
            let chunk = FileBrowserChunk(path: "/Host/large.dmg", revision: "r1", offset: index * payload.count, data: payload)
            bulkTasks.append(await sender.enqueue(
                .commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(chunk))),
                encode: encode,
                send: send
            ))
        }
        // Bulk traffic must stop at bulkInFlightChunks (28), keeping 4 credits for interactive/terminal traffic.
        try await wait { wire.count == fast.bulkInFlightChunks }
        try await Task.sleep(for: .milliseconds(25))
        #expect(wire.count == 28)
        #expect(await sender.inFlightChunks == 28)
        #expect(wire.first?.bytes.count == 65_536)
        // CXP3 keeps each 512 KiB chunk ~512 KiB total (well below Base64 ~683 KiB).
        #expect((wire.first?.total ?? Int.max) < 540_000)

        // All 4 reserved interactive credits transmit immediately without waiting for any bulk ACK.
        var interactiveTasks: [Task<Bool, Never>] = []
        for _ in 0..<4 {
            interactiveTasks.append(await sender.enqueue(
                .command(.init(paneId: "%0", command: .sendKeystroke([.text("a")]))),
                encode: encode,
                send: send
            ))
        }
        try await wait { wire.count == 32 }
        #expect(await sender.inFlightChunks == 32)
        for frame in wire[28..<32] {
            #expect(frame.total < 1_024)
        }

        // Drain ACKs and reassemble on receiver to verify end-to-end CXP3 decoding.
        var index = 0
        var receivedChunks: [FileBrowserChunk] = []
        while await sender.pendingBytes > 0 {
            try await wait { wire.count > index }
            let frame = wire[index]
            index += 1
            let rawFrame = try frame.encode()
            if let assembled = try await receiver.receive(rawFrame) {
                guard case let .encrypted(envelope) = assembled else { continue }
                let plaintext = envelope.payload.ciphertext.dropLast(28)
                let env = try RelayPlaintextCodec.decodeEnvelope(Data(plaintext))
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                var decoded = try decoder.decode(WebSocketMessage.self, from: env.json)
                if let attachment = env.attachment {
                    decoded = try decoded.attachingBinaryAttachment(attachment)
                }
                if case let .commandResponse(response) = decoded, case let .chunk(chunk) = response.fileBrowser {
                    receivedChunks.append(chunk)
                }
            }
            _ = try await sender.receive(frame.acknowledgement.encode())
        }
        for task in bulkTasks + interactiveTasks {
            #expect(await task.value)
        }
        #expect(receivedChunks.count == 4)
        #expect(receivedChunks.allSatisfy { $0.data == payload })
        #expect(await sender.inFlightChunks == 0)
    }

    @Test
    func directoryMetadataPreemptsQueuedDownloadChunksWhilePreservingInteractivePriority() async throws {
        let sender = RelayPeerTransport()
        var wire: [RelayTransportFrame] = []
        let encode: @MainActor @Sendable (Data) async throws -> EncryptedPayload = {
            EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key")
        }
        let send: @MainActor @Sendable (Data) async -> Bool = { data in
            guard let frame = try? RelayTransportFrame(decoding: data) else { return false }
            wire.append(frame)
            return true
        }

        // Fill legacy 4x16 KiB credits with 4 large download chunks (simulating 2.5 Mbps link).
        let chunkData = Data(repeating: 0xAB, count: 128 * 1_024)
        var downloads: [Task<Bool, Never>] = []
        for idx in 0..<4 {
            downloads.append(await sender.enqueue(
                .commandResponse(.init(
                    commandId: UUID(),
                    success: true,
                    fileBrowser: .chunk(.init(path: "/Host/large.dmg", revision: "r", offset: idx * chunkData.count, data: chunkData))
                )),
                encode: encode,
                send: send
            ))
        }
        try await wait { wire.count == 4 }

        // Enqueue a directory listing (priority 2) and an interactive reply (priority 0) behind the downloads.
        let listing = await sender.enqueue(
            .commandResponse(.init(
                commandId: UUID(),
                success: true,
                fileBrowser: .listing(.init(directory: "/Host", homeDirectory: "/Host", entries: [], nextOffset: nil, revision: "1"))
            )),
            encode: encode,
            send: send
        )
        let interactive = await sender.enqueue(
            .commandResponse(.success(for: UUID())),
            encode: encode,
            send: send
        )

        // First ACK admits interactive (priority 0); second ACK admits directory listing (priority 2)
        // long before the 4 download chunks finish.
        _ = try await sender.receive(wire[0].acknowledgement.encode())
        try await wait { wire.count == 5 }
        #expect(wire[4].total < 1_024)
        #expect(wire[4].id != wire[0].id)

        _ = try await sender.receive(wire[1].acknowledgement.encode())
        try await wait { wire.count == 6 }
        #expect(wire[5].total < 1_024)
        #expect(wire[5].id != wire[0].id && wire[5].id != wire[4].id)

        // Confirm interactive and directory listing finish immediately after their single-frame ACKs.
        _ = try await sender.receive(wire[4].acknowledgement.encode())
        _ = try await sender.receive(wire[5].acknowledgement.encode())
        #expect(await interactive.value)
        #expect(await listing.value)

        // Drain remaining download frames to confirm bulk transfers still complete cleanly.
        var cursor = 2
        while await sender.pendingBytes > 0 {
            if cursor == 4 || cursor == 5 {
                cursor += 1
                continue
            }
            try await wait { wire.count > cursor }
            _ = try await sender.receive(wire[cursor].acknowledgement.encode())
            cursor += 1
        }
        for download in downloads {
            #expect(await download.value)
        }
    }

    @Test
    func liveReconfigureUpgradesAndDowngradesMidTransferWithoutCorruptingFrames() async throws {
        let sender = RelayPeerTransport()
        let receiver = RelayPeerTransport()
        await sender.configure(.legacyDefault, binaryAttachments: true)
        await receiver.configure(.legacyDefault, binaryAttachments: true)

        var wire: [RelayTransportFrame] = []
        let encode: @MainActor @Sendable (Data) async throws -> EncryptedPayload = {
            EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key")
        }
        let send: @MainActor @Sendable (Data) async -> Bool = { data in
            guard let frame = try? RelayTransportFrame(decoding: data, maxChunkBytes: RelayTransportConfig.maximumChunkBytes) else {
                return false
            }
            wire.append(frame)
            return true
        }

        let payload = Data((0..<(512 * 1_024)).map { UInt8(($0 &* 7) & 0xFF) })
        let firstTask = await sender.enqueue(
            .commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/Host/a.dmg", revision: "r1", offset: 0, data: payload)))),
            encode: encode,
            send: send
        )
        // Starts at legacy 4 × 16 KiB.
        try await wait { wire.count == 4 }
        #expect(wire.allSatisfy { $0.bytes.count == 16_384 })

        // Upgrade mid-message to 32 × 64 KiB; remaining slices immediately expand without breaking reassembly.
        let fast = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 100_000_000)
        await sender.configure(fast, binaryAttachments: true)
        await receiver.configure(fast, binaryAttachments: true)
        try await wait { wire.count > 4 }
        #expect(wire.dropFirst(4).contains { $0.bytes.count == 65_536 })

        // Enqueue a second 512 KiB chunk, then downgrade back to 4 × 16 KiB mid-stream.
        let secondTask = await sender.enqueue(
            .commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/Host/a.dmg", revision: "r1", offset: payload.count, data: payload)))),
            encode: encode,
            send: send
        )
        await sender.configure(.legacyDefault, binaryAttachments: true)
        await receiver.configure(.legacyDefault, binaryAttachments: true)

        var index = 0
        var assembledPayloads: [Data] = []
        while await sender.pendingBytes > 0 {
            try await wait { wire.count > index }
            let frame = wire[index]
            index += 1
            if let assembled = try await receiver.receive(frame.encode()) {
                guard case let .encrypted(envelope) = assembled else { continue }
                let env = try RelayPlaintextCodec.decodeEnvelope(Data(envelope.payload.ciphertext.dropLast(28)))
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                var decoded = try decoder.decode(WebSocketMessage.self, from: env.json)
                if let attachment = env.attachment {
                    decoded = try decoded.attachingBinaryAttachment(attachment)
                }
                if case let .commandResponse(resp) = decoded, case let .chunk(chunk) = resp.fileBrowser {
                    assembledPayloads.append(chunk.data)
                }
            }
            _ = try await sender.receive(frame.acknowledgement.encode())
        }
        #expect(await firstTask.value)
        #expect(await secondTask.value)
        #expect(assembledPayloads == [payload, payload])
        #expect(wire.last?.bytes.count ?? 0 <= 16_384)
    }

    @Test("Legacy encryption trims unread completed workflows when Base64 expansion would exceed 1 MiB")
    func legacyEncryptionTrimsCompletedWorkflowsToPreserveSessionSync() async throws {
        try await withDependencies {
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let pairID = UUID().uuidString
            let hostE2EE = try await E2EEService()
            let viewerE2EE = try await E2EEService()
            try await hostE2EE.establishSession(
                partnerPublicKey: viewerE2EE.publicKey,
                partnerKeyId: viewerE2EE.keyId,
                pairId: pairID
            )
            try await viewerE2EE.establishSession(
                partnerPublicKey: hostE2EE.publicKey,
                partnerKeyId: hostE2EE.keyId,
                pairId: pairID
            )
            let senderKeyID = hostE2EE.keyId
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            let hostID = UUID()
            let longName = String(repeating: "w", count: AgentWorkflowWire.maximumNameBytes)
            let backlog = (0..<2_500).map { idx in
                AgentWorkflowCompletedAlert(
                    target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
                    name: longName,
                    round: idx + 1,
                    completedAt: Date(timeIntervalSince1970: 1_792_000_000 + Double(idx))
                )
            }

            // 1) Preserved path: small legacy snapshots keep all completion alerts untouched.
            let smallAlerts = Array(backlog.suffix(2))
            let smallState = SessionStateMessage(pairId: pairID, paneStates: ["%1": PaneState(paneId: "%1", sessionName: "work")])
                .fittingUnreadCompletedWorkflows(smallAlerts)
            let smallEncrypted = try await RelayPeerTransport.encryptLegacy(.sessionState(smallState), using: hostE2EE)
            let smallWire = try RelayPayloadLimits.encodeFrame(smallEncrypted)
            #expect(smallWire.count <= RelayPayloadLimits.maxWebSocketFrameBytes)
            if case let .encrypted(envelope) = smallEncrypted {
                let plain = try await viewerE2EE.decrypt(envelope.payload)
                let decoded = try decoder.decode(WebSocketMessage.self, from: plain)
                guard case let .sessionState(decodedState) = decoded else {
                    Issue.record("Expected sessionState")
                    return
                }
                #expect(decodedState.unreadCompletedWorkflows?.count == 2)
                #expect(decodedState.unreadCompletedWorkflowCount == nil)
            } else {
                Issue.record("Expected encrypted message")
            }

            // 2) ~780 KiB base snapshot fits on legacy Relay; adding 40x256B alerts overflows 1 MiB
            // after encryption + Base64, and encryptLegacy trims alerts while preserving panes & total count.
            let largeDescription = String(repeating: "p", count: 8_000)
            let legacyPanes = Dictionary(uniqueKeysWithValues: (0..<95).map { idx in
                ("%\(idx)", PaneState(paneId: "%\(idx)", sessionName: "work", customDescription: largeDescription))
            })
            let baseState = SessionStateMessage(pairId: pairID, paneStates: legacyPanes)
            let baseEncrypted = try await RelayPeerTransport.encryptLegacy(.sessionState(baseState), using: hostE2EE)
            #expect(try RelayPayloadLimits.encodeFrame(baseEncrypted).count <= RelayPayloadLimits.maxWebSocketFrameBytes)

            let oversizedForLegacy = baseState.fittingUnreadCompletedWorkflows(backlog)
            #expect(try RelayPayloadLimits.encryptedFrameBytes(.sessionState(oversizedForLegacy), senderKeyID: senderKeyID) > RelayPayloadLimits.maxWebSocketFrameBytes)

            let recoveredEncrypted = try await RelayPeerTransport.encryptLegacy(.sessionState(oversizedForLegacy), using: hostE2EE)
            let recoveredWire = try RelayPayloadLimits.encodeFrame(recoveredEncrypted)
            #expect(recoveredWire.count <= RelayPayloadLimits.maxWebSocketFrameBytes)
            if case let .encrypted(envelope) = recoveredEncrypted {
                let plain = try await viewerE2EE.decrypt(envelope.payload)
                let decoded = try decoder.decode(WebSocketMessage.self, from: plain)
                guard case let .sessionState(decodedState) = decoded else {
                    Issue.record("Expected sessionState")
                    return
                }
                #expect(decodedState.paneStates.count == legacyPanes.count)
                #expect(decodedState.unreadCompletedWorkflowCount == 2_500)
                #expect((decodedState.unreadCompletedWorkflows?.count ?? 0) < AgentWorkflowCompletedAlert.maximumSnapshotItems)
            } else {
                Issue.record("Expected encrypted message")
            }

            // 3) Tightest base snapshot where base fits, but base + scalar count exceeds 1 MiB:
            // encryptLegacy drops both optional completion fields so core pane sync still succeeds.
            var tightPanes = legacyPanes
            tightPanes["%pad"] = PaneState(paneId: "%pad", sessionName: "work", customDescription: "")
            let emptyPadBytes = try RelayPayloadLimits.encodeFrame(.sessionState(.init(pairId: pairID, paneStates: tightPanes))).count
            let paddingNeeded = max(0, 786_300 - emptyPadBytes)
            tightPanes["%pad"] = PaneState(paneId: "%pad", sessionName: "work", customDescription: String(repeating: "z", count: paddingNeeded))
            let tightBase = SessionStateMessage(pairId: pairID, paneStates: tightPanes)
            let tightBaseEncryptedSize = try RelayPayloadLimits.encryptedFrameBytes(.sessionState(tightBase), senderKeyID: senderKeyID)
            #expect(tightBaseEncryptedSize <= RelayPayloadLimits.maxWebSocketFrameBytes)
            let tightCountOnly = SessionStateMessage(pairId: pairID, paneStates: tightPanes, unreadCompletedWorkflowCount: 2_500)
            #expect(try RelayPayloadLimits.encryptedFrameBytes(.sessionState(tightCountOnly), senderKeyID: senderKeyID) > RelayPayloadLimits.maxWebSocketFrameBytes)

            let tightWithAlerts = tightBase.fittingUnreadCompletedWorkflows(backlog)
            let tightRecovered = try await RelayPeerTransport.encryptLegacy(.sessionState(tightWithAlerts), using: hostE2EE)
            let tightWire = try RelayPayloadLimits.encodeFrame(tightRecovered)
            #expect(tightWire.count <= RelayPayloadLimits.maxWebSocketFrameBytes)
            if case let .encrypted(envelope) = tightRecovered {
                let plain = try await viewerE2EE.decrypt(envelope.payload)
                let decoded = try decoder.decode(WebSocketMessage.self, from: plain)
                guard case let .sessionState(decodedState) = decoded else {
                    Issue.record("Expected sessionState")
                    return
                }
                #expect(decodedState.paneStates.count == tightPanes.count)
                #expect(decodedState.unreadCompletedWorkflows == nil)
                #expect(decodedState.unreadCompletedWorkflowCount == nil)
            } else {
                Issue.record("Expected encrypted message")
            }
        }
    }

    @Test
    func workflowAttachmentUploadDoesNotBlockInteractiveCommandsOrKeyboardInput() async throws {
        let sender = RelayPeerTransport()
        defer { Task { await sender.reset() } }
        var wire: [RelayTransportFrame] = []
        let encode: @MainActor @Sendable (Data) async throws -> EncryptedPayload = {
            EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key")
        }
        let send: @MainActor @Sendable (Data) async -> Bool = { data in
            guard let frame = try? RelayTransportFrame(decoding: data) else { return false }
            wire.append(frame)
            return true
        }

        let hostID = UUID()
        let uploadID = UUID()
        let runID = UUID()
        var lcg: UInt64 = 0x9E37_79B9_7F4A_7C15
        let chunkData = Data((0..<AgentWorkflowWire.attachmentChunkBytes).map { _ in
            lcg = lcg &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: lcg >> 56)
        })

        // Start a multi-frame workflow attachment upload so the legacy 4x16 KiB window fills up.
        let uploadFirst = await sender.enqueue(
            .command(.init(
                paneId: "",
                command: .manageAgentWorkflows(.init(.uploadAttachment(.append(id: uploadID, offset: 0, data: chunkData)), expectedHostID: hostID))
            )),
            encode: encode,
            send: send
        )
        let uploadSecond = await sender.enqueue(
            .command(.init(
                paneId: "",
                command: .manageAgentWorkflows(.init(.uploadAttachment(.append(id: uploadID, offset: chunkData.count, data: chunkData)), expectedHostID: hostID))
            )),
            encode: encode,
            send: send
        )
        try await wait { wire.count == 4 }
        let uploadFirstMessageID = wire[0].id
        #expect(wire[0].total > 4 * 16_384)

        // Enqueue interactive `.pause` and keyboard input on `"commands"` while the upload is still in flight.
        let pause = await sender.enqueue(
            .command(.init(
                paneId: "",
                command: .manageAgentWorkflows(.init(.pause(runID, expectedRevision: 1), expectedHostID: hostID))
            )),
            encode: encode,
            send: send
        )
        let keystroke = await sender.enqueue(
            .command(.init(paneId: "%1", command: .sendKeystroke([.text("ls\n")]))),
            encode: encode,
            send: send
        )

        // The very next ACK must admit `.pause` (priority 0 on `"commands"`), NOT wait for uploadFirst to finish.
        _ = try await sender.receive(wire[0].acknowledgement.encode())
        try await wait { wire.count == 5 }
        let pauseFrame = wire[4]
        try #require(pauseFrame.id != uploadFirstMessageID)
        try #require(pauseFrame.total < 2_048)

        // ACK pauseFrame so `"commands"` advances to the keyboard input immediately while uploadFirst is still unfinished.
        _ = try await sender.receive(pauseFrame.acknowledgement.encode())
        try await wait { wire.count == 6 }
        let keystrokeFrame = wire[5]
        try #require(keystrokeFrame.id != uploadFirstMessageID)
        try #require(keystrokeFrame.id != pauseFrame.id)
        try #require(keystrokeFrame.total < 2_048)

        _ = try await sender.receive(keystrokeFrame.acknowledgement.encode())
        #expect(try await awaitBounded(pause, onTimeout: { await sender.reset() }))
        #expect(try await awaitBounded(keystroke, onTimeout: { await sender.reset() }))

        // Drain the rest of both upload chunks and verify they still finish cleanly in order.
        var cursor = 1
        while await sender.pendingBytes > 0 {
            if cursor == 4 || cursor == 5 {
                cursor += 1
                continue
            }
            try await wait { wire.count > cursor }
            _ = try await sender.receive(wire[cursor].acknowledgement.encode())
            cursor += 1
        }
        #expect(try await awaitBounded(uploadFirst, onTimeout: { await sender.reset() }))
        #expect(try await awaitBounded(uploadSecond, onTimeout: { await sender.reset() }))
    }

    private func awaitBounded(
        _ task: Task<Bool, Never>,
        timeout: Duration = .seconds(3),
        onTimeout: @escaping @Sendable () async -> Void
    ) async throws -> Bool {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try await Task.sleep(for: timeout)
                await onTimeout()
                throw CancellationError()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await condition())
    }
}
