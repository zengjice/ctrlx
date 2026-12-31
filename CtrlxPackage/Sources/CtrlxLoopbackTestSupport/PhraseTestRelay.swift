import CtrlxNetworking
import Foundation

/// A deliberately content-blind relay: only registration and encrypted envelopes
/// are understood. It cannot decode a quickPhraseSync payload or execute input.
package actor PhraseTestRelay {
    package var host: LoopbackWebSocket?
    package var viewer: LoopbackWebSocket?
    package var hostKey: ViewerConnectedMessage?
    package var viewerKey: ViewerConnectedMessage?
    package private(set) var encryptedFrames = 0
    package private(set) var pushes: [EncryptedPushPayload] = []
    package private(set) var unexpectedTypes: [String] = []
    package private(set) var errors: [String] = []

    package init() { }

    package func receive(_ data: Data, from ws: LoopbackWebSocket) async {
        do {
            let message = try JSONDecoder().decode(WebSocketMessage.self, from: data)
            switch message {
            case let .registerHost(value):
                host = ws
                hostKey = .init(publicKey: value.publicKey, publicKeyId: value.publicKeyId)
                try await send(.hostRegistered(.init(success: true)), to: ws)
                try await notifyPeers()
            case let .registerViewer(value):
                viewer = ws
                viewerKey = .init(publicKey: value.publicKey, publicKeyId: value.publicKeyId)
                try await send(.viewerRegistered(.init(success: true)), to: ws)
                try await notifyPeers()
            case .encrypted:
                encryptedFrames += 1
                if let target = ws === host ? viewer : host {
                    try await target.send(raw: data, opcode: .binary)
                }
            case let .encryptedPush(payload):
                pushes.append(payload)
            case .requestSessionState:
                if ws === viewer, let host {
                    try await host.send(raw: data, opcode: .binary)
                }
            case .ping:
                try await send(.pong, to: ws)
            default:
                unexpectedTypes.append(message.messageType)
            }
        } catch { errors.append(error.localizedDescription) }
    }

    package func closed(_ ws: LoopbackWebSocket) async {
        do {
            if ws === viewer {
                viewer = nil
                if let host, !host.isClosed {
                    try await send(.viewerDisconnected, to: host)
                }
            } else if ws === host {
                host = nil
                if let viewer, !viewer.isClosed {
                    try await send(.hostDisconnected, to: viewer)
                }
            }
        } catch { errors.append(error.localizedDescription) }
    }

    private func notifyPeers() async throws {
        guard let host, let viewer, let hostKey, let viewerKey else { return }
        try await send(.hostConnected(hostKey), to: viewer)
        try await send(.viewerConnected(viewerKey), to: host)
    }

    package func sendToHost(_ message: WebSocketMessage) async throws {
        guard let host else { throw CocoaError(.fileNoSuchFile) }
        try await send(message, to: host)
    }

    private func send(_ message: WebSocketMessage, to ws: LoopbackWebSocket) async throws {
        try await ws.send(raw: JSONEncoder().encode(message), opcode: .binary)
    }
}
