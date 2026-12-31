#if os(macOS)
    @testable import CtrlxServerCore
    import CtrlxCore
    import CtrlxEncryption
    import CtrlxLoopbackTestSupport
    import CtrlxNetworking
    import Foundation
    import Testing

    /// Real E2EE with delayed or explicitly held forwarding ACKs; no production Relay required.
    @MainActor
    final class RelayStreamTestPeer {
        let crypto = E2EEService(keyPair: .generateNew())
        let transport = RelayPeerTransport()
        let version: Int?
        var sequences: [UInt64] = []
        var binaryFrames = 0
        var pendingAcknowledgements = 0
        var maximumPendingAcknowledgements = 0
        var messages: [WebSocketMessage] = []
        private(set) var helloExchanged = false
        private var socket: LoopbackWebSocket?
        private var acknowledgementDelay: Duration?
        private var heldAcknowledgements: [RelayTransportFrame] = []
        private var acknowledgements: [Task<Void, Never>] = []

        init(supportsTransport: Bool, acknowledgementDelay: Duration? = .milliseconds(100)) {
            self.acknowledgementDelay = acknowledgementDelay
            self.version = supportsTransport ? RelayTransportFrame.version : nil
        }

        func receive(_ data: Data, from socket: LoopbackWebSocket) async throws {
            let message: WebSocketMessage
            if RelayTransportFrame.recognizes(data) {
                let frame = try RelayTransportFrame(decoding: data)
                binaryFrames += 1
                pendingAcknowledgements += 1
                maximumPendingAcknowledgements = max(maximumPendingAcknowledgements, pendingAcknowledgements)
                if let acknowledgementDelay {
                    acknowledge(frame, to: socket, after: acknowledgementDelay)
                } else {
                    heldAcknowledgements.append(frame)
                }
                guard let assembled = try await transport.receive(data) else { return }
                message = try await transport.decrypt(assembled, using: crypto)
            } else {
                message = try await transport.decrypt(JSONDecoder().decode(WebSocketMessage.self, from: data), using: crypto)
            }
            switch message {
            case let .registerHost(registration):
                self.socket = socket
                try await crypto.establishSession(
                    partnerPublicKey: #require(Data(base64Encoded: registration.publicKey)),
                    partnerKeyId: registration.publicKeyId,
                    pairId: registration.pairId
                )
                try await send(.hostRegistered(.init(success: true, relayTransportVersion: version)), to: socket)
                try await send(.viewerConnected(.init(publicKey: crypto.publicKey.base64EncodedString(), publicKeyId: crypto.keyId)), to: socket)
            case .peerHello:
                let hello = WebSocketMessage.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "", relayTransportVersion: version))
                try await send(RelayPeerTransport.encryptLegacy(hello, using: crypto), to: socket)
                helloExchanged = true
            case let .browserAudio(audio):
                sequences.append(audio.sequence)
            case .terminalStream,
                 .commandResponse:
                messages.append(message)
            case .ping:
                try await send(.pong, to: socket)
            default:
                Issue.record("Unexpected stream fixture message: \(message.messageType)")
            }
        }

        func sendCommand(_ command: CommandMessage) async throws {
            try await send(RelayPeerTransport.encryptLegacy(.command(command), using: crypto), to: #require(socket))
        }

        func setViewerConnected(_ connected: Bool) async throws {
            let socket = try #require(socket)
            if connected {
                await transport.reset()
                try await send(.viewerConnected(.init(publicKey: crypto.publicKey.base64EncodedString(), publicKeyId: crypto.keyId, connectionID: UUID())), to: socket)
            } else {
                helloExchanged = false
                try await send(.viewerDisconnected, to: socket)
            }
        }

        func releaseAcknowledgements(after delay: Duration) throws {
            let socket = try #require(socket)
            acknowledgementDelay = delay
            for frame in heldAcknowledgements {
                acknowledge(frame, to: socket, after: delay)
            }
            heldAcknowledgements.removeAll()
        }

        private func acknowledge(_ frame: RelayTransportFrame, to socket: LoopbackWebSocket, after delay: Duration) {
            acknowledgements.append(Task {
                defer { pendingAcknowledgements -= 1 }
                do {
                    try await Task.sleep(for: delay)
                    try await socket.send(raw: frame.acknowledgement.encode(), opcode: .binary)
                } catch is CancellationError { }
                catch { Issue.record(error) }
            })
        }

        func cancelAcknowledgements() {
            for task in acknowledgements {
                task.cancel()
            }
        }

        private func send(_ message: WebSocketMessage, to socket: LoopbackWebSocket) async throws {
            try await socket.send(raw: RelayPayloadLimits.encodeFrame(message), opcode: .binary)
        }
    }
#endif
