import CtrlxNetworking
import Foundation
import Vapor

/// Represents an active WebSocket connection
struct Connection: Sendable {
    let id = UUID()

    /// The pair this connection belongs to
    let pairId: String

    /// Type of device (host or viewer)
    let deviceType: DeviceType

    /// Unique identifier for the device
    let deviceId: String

    /// The WebSocket connection
    let webSocket: WebSocket

    var relayTransportVersion: Int? = nil
    var maxTransportChunkBytes: Int = RelayTransportFrame.chunkBytes
    var advertisedAdaptiveTransport = false
    var lastSentTransportConfig: RelayTransportConfig? = nil
    var principal: RelayPrincipal? = nil

    /// Stop and discard the old inbound FIFO when a reconnect replaces it.
    var stopReceiving: (@Sendable () -> Void)?

    func close() {
        stopReceiving?()
        webSocket.close(code: .goingAway, promise: nil)
    }
}
