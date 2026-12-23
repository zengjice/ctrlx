import CtrlxEncryption
import Foundation
import Testing
@testable import CtrlxNetworking

@Suite("Relay binary transport")
struct RelayTransportProtocolTests {
    @Test(arguments: [28, 16_384, 120_000, 900_000])
    func roundTripAndInterleaving(size: Int) throws {
        let a = EncryptedPayload(ciphertext: Data(repeating: 7, count: size), senderKeyId: "a")
        let b = EncryptedPayload(ciphertext: Data(repeating: 9, count: size), senderKeyId: "b")
        let bodies = try [RelayTransportFrame.envelope(a), RelayTransportFrame.envelope(b)]
        let ids = [UUID(), UUID()]
        var assembler = RelayTransportReassembly()
        var results: [EncryptedPayload] = []
        for offset in stride(from: 0, to: bodies[0].count, by: RelayTransportFrame.chunkBytes) {
            for (index, body) in bodies.enumerated() {
                let frame = RelayTransportFrame(
                    id: ids[index],
                    offset: offset,
                    total: body.count,
                    bytes: body.subdata(in: offset..<min(offset + RelayTransportFrame.chunkBytes, body.count))
                )
                let decoded = try RelayTransportFrame(decoding: frame.encode())
                #expect(decoded == frame)
                #expect(try RelayTransportFrame(decoding: frame.acknowledgement.encode()) == frame.acknowledgement)
                if let result = try assembler.append(decoded) {
                    results.append(result)
                }
            }
        }
        #expect(results == [a, b])
    }

    @Test
    func rejectsMalformedAndUnboundedFragments() throws {
        #expect(throws: RelayTransportError.self) { try RelayTransportFrame(decoding: Data("CXR2".utf8)) }
        #expect(throws: RelayTransportError.self) { try RelayTransportFrame(id: UUID(), offset: 0, total: 1_048_577, bytes: Data()).encode() }
        #expect(throws: RelayTransportError.self) { try RelayTransportFrame(id: UUID(), offset: 1, total: 100, bytes: Data(count: 99)).encode() }
        var assembler = RelayTransportReassembly()
        let frame = RelayTransportFrame(id: UUID(), offset: 0, total: 20_000, bytes: Data(count: 16_384))
        #expect(try assembler.append(frame) == nil)
        #expect(throws: RelayTransportError.self) { try assembler.append(frame) }
        #expect(throws: RelayTransportError.self) { try assembler.append(.init(id: UUID(), offset: 16_384, total: 20_000, bytes: Data(count: 3_616))) }
        var full = RelayTransportReassembly()
        for _ in 0..<4 {
            _ = try full.append(.init(id: UUID(), offset: 0, total: 1_048_576, bytes: Data(count: 16_384)))
        }
        #expect(throws: RelayTransportError.self) { try full.append(.init(id: UUID(), offset: 0, total: 100, bytes: Data(count: 100))) }
    }

    @Test
    func compressionLegacyAndExpansionLimits() throws {
        let text = Data(String(repeating: "terminal content abcdef\n", count: 10_000).utf8)
        let encoded = try RelayPlaintextCodec.encode(text, compress: true)
        #expect(try RelayPlaintextCodec.decode(encoded) == text)
        #if canImport(Compression)
            #expect(encoded.count < text.count / 4)
        #endif
        #expect(try RelayPlaintextCodec.decode(text) == text)
        #expect(try RelayPlaintextCodec.encode(text, compress: false).count == text.count + 9)
        var bomb = Data([0x43, 0x58, 0x50, 0x32, 1, 0xFF, 0xFF, 0xFF, 0xFF])
        bomb.append(contentsOf: [0, 1, 2])
        #expect(throws: RelayTransportError.self) { try RelayPlaintextCodec.decode(bomb) }
        var wrongSize = encoded
        wrongSize[8] ^= 1
        #expect(throws: RelayTransportError.self) { try RelayPlaintextCodec.decode(wrongSize) }
    }

    @Test
    func legacyPeersDoNotAdvertiseTransport() throws {
        let decoder = JSONDecoder()
        #expect(try decoder.decode(HostRegisteredMessage.self, from: Data(#"{"success":true}"#.utf8)).relayTransportVersion == nil)
        #expect(try decoder.decode(ViewerRegisteredMessage.self, from: Data(#"{"success":true}"#.utf8)).relayTransportVersion == nil)
        #expect(try decoder.decode(PeerHelloMessage.self, from: Data(#"{"appVersion":"3","minRequiredPartnerVersion":"3"}"#.utf8)).relayTransportVersion == nil)
        #expect(try decoder.decode(ViewerConnectedMessage.self, from: Data(#"{"publicKey":"key","publicKeyId":"id"}"#.utf8)).connectionID == nil)
    }

    @Test
    func presenceRefreshKeepsSocketIdentityButReplacementDoesNot() {
        let id = UUID()
        let initial = ViewerConnectedMessage(publicKey: "key", publicKeyId: "id", connectionID: id)
        #expect(ViewerConnectedMessage(publicKey: "key", publicKeyId: "id", deviceName: "renamed", connectionID: id).isSameConnection(as: initial))
        #expect(!ViewerConnectedMessage(publicKey: "key", publicKeyId: "id", connectionID: UUID()).isSameConnection(as: initial))
        #expect(!ViewerConnectedMessage(publicKey: "other", publicKeyId: "id", connectionID: id).isSameConnection(as: initial))
        #expect(!ViewerConnectedMessage(publicKey: "key", publicKeyId: "id").isSameConnection(as: initial))
    }

    @Test
    func measuredEncodingKeepsBinarySavingsIncludingForwardingAcks() throws {
        let key = "11111111-1111-1111-1111-111111111111"
        let message = WebSocketMessage.commandResponse(.init(
            commandId: UUID(),
            success: true,
            fileBrowser: .chunk(.init(path: "/fixture", revision: "r", offset: 0, data: Data(repeating: 255, count: 128 * 1_024)))
        ))
        let json = try RelayPayloadLimits.encodeFrame(message)
        let legacy = try RelayPayloadLimits.encodeFrame(.encrypted(.init(payload: .init(ciphertext: Data(count: json.count + 28), senderKeyId: key))))
        let encoded = try RelayPlaintextCodec.encode(json, compress: false)
        let binary = try RelayTransportFrame.envelope(.init(ciphertext: Data(count: encoded.count + 28), senderKeyId: key))
        let chunks = (binary.count + RelayTransportFrame.chunkBytes - 1) / RelayTransportFrame.chunkBytes
        let wire = binary.count + chunks * RelayTransportFrame.headerBytes * 2
        #expect(wire < legacy.count * 80 / 100)
        print("Relay fixture raw=131072 json=\(json.count) legacy=\(legacy.count) v2+ACK=\(wire)")
    }

    @Test
    func statePatchPreservesRemovalsAndRequiresMatchingBase() throws {
        var panes = Dictionary(uniqueKeysWithValues: (0..<40).map { ("%\($0)", PaneState(paneId: "%\($0)", currentPath: "/workspace/\($0)")) })
        let initial = try RelayPayloadLimits.encodeFrame(.sessionState(.init(pairId: "p", paneStates: panes)))
        var sender = SessionStateWireCache(), receiver = SessionStateWireCache()
        #expect(try sender.encodeSnapshot(initial) == initial)
        _ = try receiver.decode(initial)
        panes.removeValue(forKey: "%3")
        panes["%1"]?.windowName = "Changed"
        let updated = try RelayPayloadLimits.encodeFrame(.sessionState(.init(pairId: "p", paneStates: panes, homeDirectory: "/new")))
        let patch = try sender.encodeSnapshot(updated)
        #expect(patch.count < updated.count / 4)
        let restored = try receiver.decode(patch)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard case let .sessionState(state) = try decoder.decode(WebSocketMessage.self, from: restored) else { Issue.record("Missing state")
            return
        }
        #expect(state.paneStates["%3"] == nil)
        #expect(state.paneStates["%1"]?.windowName == "Changed")
        #expect(state.homeDirectory == "/new")
        var lost = SessionStateWireCache()
        #expect(throws: RelayTransportError.self) { try lost.decode(patch) }
        sender.reset()
        #expect(try sender.encodeSnapshot(updated) == updated)
        _ = try lost.decode(updated)
    }

    @Test
    func adaptiveTransportConfigRecommendedAndNegotiatedTiers() throws {
        #expect(RelayTransportConfig.recommended(rateLimitBitsPerSecond: 2_500_000) == .legacyDefault)
        #expect(RelayTransportConfig.legacyDefault.bulkInFlightChunks == 4)

        let fast = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 100_000_000)
        #expect(fast.chunkBytes == 65_536)
        #expect(fast.maximumInFlightChunks == 32)
        #expect(fast.windowBytes == 2 * 1_024 * 1_024)
        #expect(fast.bulkInFlightChunks == 28)
        #expect(fast.isExpanded)

        #expect(RelayTransportConfig.recommended(rateLimitBitsPerSecond: nil) == fast)
        #expect(RelayTransportConfig.negotiate(relay: nil, peerMaxChunkBytes: 65_536) == .legacyDefault)
        let legacyPeer = RelayTransportConfig.negotiate(relay: fast, peerMaxChunkBytes: nil)
        #expect(legacyPeer.chunkBytes == RelayTransportFrame.chunkBytes)
        #expect(legacyPeer.maximumInFlightChunks == 16)
        #expect(RelayTransportConfig.negotiate(relay: fast, peerMaxChunkBytes: 65_536) == fast)

        // Expanded reassembly accepts up to 8 MiB across concurrent messages; default stays 4 MiB.
        var expanded = RelayTransportReassembly()
        expanded.configure(for: fast)
        for _ in 0..<6 {
            _ = try expanded.append(.init(id: UUID(), offset: 0, total: 1_048_576, bytes: Data(count: 65_536)))
        }
        // Decoding a 64 KiB frame succeeds when explicitly allowed, and rejects under default 16 KiB cap.
        let largeWire = try RelayTransportFrame(id: UUID(), offset: 0, total: 65_536, bytes: Data(count: 65_536)).encode()
        #expect(throws: RelayTransportError.self) { try RelayTransportFrame(decoding: largeWire) }
        #expect(try RelayTransportFrame(decoding: largeWire, maxChunkBytes: 65_536).bytes.count == 65_536)
    }

    @Test
    func binaryAttachmentFramingCXP3RoundTripSavingsAndValidation() throws {
        let raw = Data((0..<(512 * 1_024)).map { UInt8($0 & 0xFF) })
        let downloadMsg = WebSocketMessage.commandResponse(.init(
            commandId: UUID(),
            success: true,
            fileBrowser: .chunk(.init(path: "/Host/app.dmg", revision: "rev-1", offset: 512 * 1_024, data: raw))
        ))
        let jsonBaseline = try RelayPayloadLimits.encodeFrame(downloadMsg)
        let detached = try #require(downloadMsg.detachingBinaryAttachment())
        let metaJSON = try RelayPayloadLimits.encodeFrame(detached.message)
        let cxp3 = try RelayPlaintextCodec.encode(metaJSON, attachment: detached.attachment, compress: false)
        // Binary attachment avoids +33.3% Base64 expansion (~25% wire reduction).
        #expect(cxp3.count < jsonBaseline.count * 76 / 100)
        #expect(throws: RelayTransportError.self) { try RelayPlaintextCodec.decode(cxp3) }

        let decodedEnvelope = try RelayPlaintextCodec.decodeEnvelope(cxp3)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let stripped = try decoder.decode(WebSocketMessage.self, from: decodedEnvelope.json)
        let restored = try stripped.attachingBinaryAttachment(#require(decodedEnvelope.attachment))
        guard case let .commandResponse(resp) = restored, case let .chunk(chunk) = resp.fileBrowser else {
            Issue.record("Expected restored FileBrowserChunk")
            return
        }
        #expect(chunk.path == "/Host/app.dmg" && chunk.offset == 512 * 1_024 && chunk.data == raw)

        // Upload append round-trip.
        let uploadID = UUID()
        let uploadMsg = WebSocketMessage.command(.init(
            paneId: "",
            command: .browseFiles(.init(.upload(.append(id: uploadID, offset: 0, data: raw))))
        ))
        let detachedUpload = try #require(uploadMsg.detachingBinaryAttachment())
        let uploadCXP3 = try RelayPlaintextCodec.encode(RelayPayloadLimits.encodeFrame(detachedUpload.message), attachment: detachedUpload.attachment)
        let uploadEnv = try RelayPlaintextCodec.decodeEnvelope(uploadCXP3)
        let restoredUpload = try decoder.decode(WebSocketMessage.self, from: uploadEnv.json)
            .attachingBinaryAttachment(#require(uploadEnv.attachment))
        guard
            case let .command(cmd) = restoredUpload,
            case let .browseFiles(spec) = cmd.command,
            case let .upload(.append(restoredID, restoredOffset, restoredData)) = spec.operation else {
            Issue.record("Expected restored upload append")
            return
        }
        #expect(restoredID == uploadID && restoredOffset == 0 && restoredData == raw)

        // Malformed CXP3 frames and invalid attachment targets are rejected.
        #expect(throws: RelayTransportError.self) { try RelayPlaintextCodec.decodeEnvelope(Data([0x43, 0x58, 0x50, 0x33, 0])) }
        #expect(throws: RelayTransportError.self) { try RelayPlaintextCodec.decodeEnvelope(cxp3 + Data([0])) }
        #expect(throws: RelayTransportError.self) { try downloadMsg.attachingBinaryAttachment(raw) }
        #expect(throws: RelayTransportError.self) { try WebSocketMessage.ping.attachingBinaryAttachment(raw) }
    }
}
