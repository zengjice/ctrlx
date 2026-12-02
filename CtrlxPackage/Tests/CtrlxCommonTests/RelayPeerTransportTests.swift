import CtrlxEncryption
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Bounded Relay sender", .timeLimit(.minutes(1))) @MainActor
struct RelayPeerTransportTests {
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
                }, send: {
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
            sender.reset()
        }
        try await wait { completed == 4 }
        #expect(wire.count == 4 && sender.inFlightChunks == 4)
        _ = try sender.receive(wire[0].acknowledgement.encode())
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
        let encode: @MainActor (Data) async throws -> EncryptedPayload = { EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key") }
        let send: @MainActor (Data) async -> Bool = { data in
            do { try wire.append(RelayTransportFrame(decoding: data))
                return true
            } catch { return false }
        }
        let bulk = sender.enqueue(.commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/large", revision: "r", offset: 0, data: Data(count: 200_000))))), encode: encode, send: send)
        try await wait { wire.count == 4 }
        #expect(sender.inFlightChunks == 4)
        try await Task.sleep(for: .milliseconds(30))
        #expect(wire.count == 4)
        let input = sender.enqueue(.commandResponse(.success(for: UUID())), encode: encode, send: send)
        _ = try sender.receive(wire[0].acknowledgement.encode())
        try await wait { wire.count == 5 }
        #expect(wire[4].total < 1_024)
        #expect(wire[4].id != wire[0].id)
        var index = 1
        while sender.pendingBytes > 0 {
            try await wait { wire.count > index }
            _ = try sender.receive(wire[index].acknowledgement.encode())
            index += 1
        }
        #expect(await bulk.value)
        #expect(await input.value)
        #expect(sender.inFlightChunks == 0)
    }

    @Test
    func cancellationAndResetReleaseWaitersWithoutReplayingWrites() async throws {
        let sender = RelayPeerTransport()
        var wire: [RelayTransportFrame] = []
        let encode: @MainActor (Data) async throws -> EncryptedPayload = { EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key") }
        let send: @MainActor (Data) async -> Bool = { data in
            if let frame = try? RelayTransportFrame(decoding: data) {
                wire.append(frame)
                return true
            }
            return false
        }
        let body = WebSocketMessage.commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/f", revision: "r", offset: 0, data: Data(count: 200_000)))))
        let active = sender.enqueue(body, encode: encode, send: send)
        try await wait { wire.count == 4 }
        let cancelled = sender.enqueue(.commandResponse(.success(for: UUID())), encode: encode, send: send)
        cancelled.cancel()
        #expect(await cancelled.value == false)
        sender.reset()
        #expect(await active.value == false)
        #expect(sender.pendingBytes == 0 && sender.inFlightChunks == 0)
        #expect(try sender.receive(wire[0].acknowledgement.encode()) == nil)
    }

    @Test
    func invalidatedQueuedCommandDoesNotTearDownAnUnrelatedTransfer() async throws {
        let sender = RelayPeerTransport()
        var wire: [RelayTransportFrame] = []
        let valid = Validity()
        var failed = false
        sender.onFailure = { failed = true }
        let encode: @MainActor (Data) async throws -> EncryptedPayload = { EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key") }
        let send: @MainActor (Data) async -> Bool = { data in
            if let frame = try? RelayTransportFrame(decoding: data) {
                wire.append(frame)
                return true
            }
            return false
        }
        let bulk = sender.enqueue(.commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/f", revision: "r", offset: 0, data: Data(count: 120_000))))), encode: encode, send: send)
        try await wait { wire.count == 4 }
        let stale = sender.enqueue(.commandResponse(.success(for: UUID())), isValid: { valid.value }, encode: encode, send: send)
        valid.value = false
        _ = try sender.receive(wire[0].acknowledgement.encode())
        #expect(await stale.value == false)
        #expect(!failed)
        #expect(sender.pendingBytes > 0)
        sender.reset()
        #expect(await bulk.value == false)
    }

    @Test
    func cancellationDuringEncryptionNeverStartsTheRequest() async throws {
        let sender = RelayPeerTransport()
        let (gate, release) = AsyncStream<Void>.makeStream()
        var encoding = false
        var writes = 0
        let task = sender.enqueue(.commandResponse(.success(for: UUID())), encode: { data in
            encoding = true
            for await _ in gate {
                break
            }
            return EncryptedPayload(ciphertext: data + Data(count: 28), senderKeyId: "key")
        }, send: { _ in writes += 1
            return true
        })
        try await wait { encoding }
        task.cancel()
        #expect(await task.value == false)
        try await wait { sender.pendingBytes == 0 }
        release.yield()
        release.finish()
        try await Task.sleep(for: .milliseconds(20))
        #expect(writes == 0)
        sender.reset()
    }

    @Test
    func expiredPartialReplyFinishesAndTerminalOverflowTriggersRecovery() async throws {
        let sender = RelayPeerTransport()
        let valid = Validity()
        var wire: [RelayTransportFrame] = []
        let encode: @MainActor (Data) async throws -> EncryptedPayload = { EncryptedPayload(ciphertext: $0 + Data(count: 28), senderKeyId: "key") }
        let send: @MainActor (Data) async -> Bool = { data in
            if let frame = try? RelayTransportFrame(decoding: data) {
                wire.append(frame)
                return true
            }
            return false
        }
        let bulk = sender.enqueue(.commandResponse(.init(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/f", revision: "r", offset: 0, data: Data(count: 120_000))))), isValid: { valid.value }, encode: encode, send: send)
        try await wait { wire.count == 4 }
        valid.value = false
        var index = 0
        while sender.pendingBytes > 0 {
            try await wait { wire.count > index }
            _ = try sender.receive(wire[index].acknowledgement.encode())
            index += 1
        }
        #expect(await bulk.value)
        var recovered = false
        sender.onFailure = { recovered = true }
        let bytes = Data(count: 64 * 1_024)
        var tasks: [Task<Bool, Never>] = []
        for _ in 0..<70 {
            tasks.append(sender.enqueue(.terminalStream(.init(paneId: "%1", updateType: .dataChunk(.init(data: bytes)))), encode: encode, send: send))
        }
        try await wait { recovered }
        sender.reset()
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

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }
}
