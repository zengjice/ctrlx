import CtrlxNetworking
import Foundation
import Testing

@Suite("Egress Tunnel Wire Protocol")
struct EgressTunnelWireTests {
    @Test("All EgressTunnelMessage operations round-trip through WebSocketMessage JSON")
    func roundTripAllOperations() throws {
        let payloadBytes = Data((0..<256).map { UInt8($0 & 0xFF) })
        let messages: [EgressTunnelMessage] = [
            EgressTunnelMessage(.open(streamID: 7, host: "api.openai.com", port: 443, initialWindowBytes: 262_144)),
            EgressTunnelMessage(.openAck(streamID: 7, accepted: true, initialWindowBytes: 262_144, rejectReason: nil)),
            EgressTunnelMessage(.openAck(streamID: 8, accepted: false, initialWindowBytes: 0, rejectReason: .upstreamUntrusted)),
            EgressTunnelMessage(.data(streamID: 7, payload: payloadBytes)),
            EgressTunnelMessage(.windowUpdate(streamID: 7, deltaBytes: 65_536)),
            EgressTunnelMessage(.close(streamID: 7, reason: .revoked)),
            EgressTunnelMessage(.policyUpdate(authorized: true)),
            EgressTunnelMessage(.policyUpdate(authorized: false)),
        ]

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for original in messages {
            let wrapped = WebSocketMessage.egressTunnel(original)
            #expect(wrapped.shouldEncrypt)
            #expect(wrapped.messageType == "egressTunnel")

            let encoded = try encoder.encode(wrapped)
            let decoded = try decoder.decode(WebSocketMessage.self, from: encoded)
            guard case let .egressTunnel(restored) = decoded else {
                Issue.record("Expected egressTunnel, got \(decoded.messageType)")
                continue
            }
            #expect(restored == original)
        }
    }

    @Test("Egress data uses CXP3 binary attachment without Base64 expansion or LZ4 compression")
    func binaryAttachmentCXP3RoundTrip() throws {
        // High-entropy simulated TLS ciphertext (16 KiB).
        let rawCiphertext = Data((0..<16_384).map { UInt8(($0 &* 131 &+ 17) & 0xFF) })
        let message = WebSocketMessage.egressTunnel(
            EgressTunnelMessage(.data(streamID: 42, payload: rawCiphertext))
        )

        let detached = try #require(message.detachingBinaryAttachment())
        #expect(detached.attachment == rawCiphertext)

        let metaJSON = try RelayPayloadLimits.encodeFrame(detached.message)
        // Metadata JSON should be tiny (no Base64 payload inside JSON).
        #expect(metaJSON.count < 256)

        let envelope = try RelayPlaintextCodec.encode(metaJSON, attachment: detached.attachment, compress: false)
        // Verify CXP3 magic (`0x43 0x58 0x50 0x33`) and algorithm byte `0` (uncompressed).
        #expect(Array(envelope.prefix(5)) == [0x43, 0x58, 0x50, 0x33, 0x00])
        // Total wire overhead is strictly below 2% of raw 16 KiB payload.
        #expect(envelope.count < rawCiphertext.count + 256)

        let decodedEnvelope = try RelayPlaintextCodec.decodeEnvelope(envelope)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let placeholder = try decoder.decode(WebSocketMessage.self, from: decodedEnvelope.json)
        let attachment = try #require(decodedEnvelope.attachment)
        let restored = try placeholder.attachingBinaryAttachment(attachment)

        guard case let .egressTunnel(egress) = restored, case let .data(streamID, restoredBytes) = egress.operation else {
            Issue.record("Expected restored egress data message")
            return
        }
        #expect(streamID == 42)
        #expect(restoredBytes == rawCiphertext)
    }

    @Test("Non-data egress messages do not detach attachments and malformed attach throws")
    func nonDataAttachmentGuards() {
        let openMsg = WebSocketMessage.egressTunnel(
            EgressTunnelMessage(.open(streamID: 1, host: "chatgpt.com", port: 443, initialWindowBytes: 65_536))
        )
        #expect(openMsg.detachingBinaryAttachment() == nil)
        #expect(throws: RelayTransportError.self) {
            _ = try openMsg.attachingBinaryAttachment(Data([1, 2, 3]))
        }

        let nonEmptyDataMsg = WebSocketMessage.egressTunnel(
            EgressTunnelMessage(.data(streamID: 1, payload: Data([9])))
        )
        #expect(throws: RelayTransportError.self) {
            _ = try nonEmptyDataMsg.attachingBinaryAttachment(Data([1, 2, 3]))
        }
    }

    @Test("Traffic class priority and per-stream ordering keys isolate egress streams from keyboard input")
    func trafficClassAndOrderingKeys() {
        let dataStream1 = WebSocketMessage.egressTunnel(EgressTunnelMessage(.data(streamID: 1, payload: Data(repeating: 0xAA, count: 1_024))))
        let dataStream2 = WebSocketMessage.egressTunnel(EgressTunnelMessage(.data(streamID: 2, payload: Data(repeating: 0xBB, count: 512))))
        let policy = WebSocketMessage.egressTunnel(EgressTunnelMessage(.policyUpdate(authorized: true)))

        #expect(dataStream1.trafficClass == .egress)
        #expect(RelayTrafficClass.egress.priority == 2)
        #expect(RelayTrafficClass.interactive.priority < RelayTrafficClass.egress.priority)
        #expect(RelayTrafficClass.terminal.priority < RelayTrafficClass.egress.priority)
        #expect(RelayTrafficClass.egress.priority < RelayTrafficClass.file.priority)
        #expect(RelayTrafficClass.egress.priority < RelayTrafficClass.preview.priority)

        #expect(dataStream1.rawContentBytes == 1_024)
        #expect(policy.rawContentBytes == nil)

        #expect(dataStream1.transportOrderingKey == "egress:1")
        #expect(dataStream2.transportOrderingKey == "egress:2")
        #expect(policy.transportOrderingKey == "egress:control")
    }

    @Test("PeerHelloMessage preserves legacy decoding and negotiates capabilities only")
    func peerHelloBackwardCompatibility() throws {
        let legacyJSON = Data("""
        {
            "appVersion": "3.1.55",
            "minRequiredPartnerVersion": "3.1.51",
            "relayTransportVersion": 2,
            "supportsBinaryAttachments": true
        }
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(PeerHelloMessage.self, from: legacyJSON)
        #expect(decodedLegacy.supportsEgressGateway == nil)
        #expect(decodedLegacy.supportsEgressClient == nil)

        let modern = PeerHelloMessage(
            appVersion: "3.1.61",
            minRequiredPartnerVersion: "3.1.51",
            supportsEgressGateway: true,
            supportsEgressClient: false
        )
        let encoded = try JSONEncoder().encode(modern)
        let decodedModern = try JSONDecoder().decode(PeerHelloMessage.self, from: encoded)
        #expect(decodedModern.supportsEgressGateway == true)
        #expect(decodedModern.supportsEgressClient == false)
    }
}
