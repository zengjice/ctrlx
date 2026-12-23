import CtrlxEncryption
import CtrlxNetworking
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

    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await condition())
    }
}
