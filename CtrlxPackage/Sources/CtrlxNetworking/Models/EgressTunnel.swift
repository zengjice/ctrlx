import Foundation

/// Shared constants for Relay v2 end-to-end encrypted egress tunneling.
public enum EgressLimits {
    /// Only HTTPS / TLS port 443 is allowed through egress tunnels.
    public static let allowedPort: UInt16 = 443

    /// Default per-frame payload chunk size (fits cleanly in one 16 KiB CXR2 chunk).
    public static let defaultChunkBytes = 16 * 1_024

    /// Larger per-frame chunk size used when peers negotiate expanded CXR2 chunks.
    public static let expandedChunkBytes = 32 * 1_024

    /// Per-stream initial credit window (subject to the unified pair-wide budget).
    public static let defaultStreamWindowBytes = 256 * 1_024

    /// Coalescing threshold before returning a `windowUpdate` frame.
    public static let windowUpdateThresholdBytes = 64 * 1_024

    /// Maximum simultaneous streams per pairing.
    /// Sized to accommodate multiple concurrent coding agents (`agy` / Codex / Claude)
    /// and Surge HTTP/2 + keep-alive connection pools while pair-wide byte/message budgets
    /// remain tightly bounded.
    public static let maxConcurrentStreams = 256

    /// Unified pair-wide cap on unacknowledged outbound bytes across all streams.
    /// Keeps total buffered tunnel bytes strictly below Relay's 8 MiB account cap.
    public static let maxPairInFlightBytes = 1 * 1_024 * 1_024

    /// Unified pair-wide cap on outbound data frames awaiting forwarding ACK.
    /// Prevents small-packet floods from saturating `RelayPeerTransport` or Relay queues.
    public static let maxPairInFlightMessages = 64

    /// Maximum concurrent in-flight `.open` / `.openAck` control sends per pairing.
    /// Keeps the steady-state primary gated egress budget (`64 data + 32 open/openAck + 16 batched control = 112`)
    /// well below `RelayPeerTransport`'s 224-job normal queue cap, leaving headroom for
    /// 64 KiB threshold `windowUpdate` sends, transient post-stop detached closes, and non-egress traffic.
    public static let maxInFlightOpenControls = 32

    /// Maximum concurrent in-flight control flush sends (`.close` / `.windowUpdate` / `.policyUpdate`)
    /// across distinct streams per pairing.
    public static let maxInFlightControlFlushes = 16

    /// Maximum pair-wide inbound messages queued between the WebSocket receive loop and
    /// the egress actor before failing closed with a protocol error (`8× maxConcurrentStreams`).
    public static let maxInboundQueuedMessages = 2_048

    /// Maximum outbound TCP write chunks queued per individual stream.
    public static let maxStreamWriteQueuedMessages = 256

    /// Maximum HTTP CONNECT request header block accepted by the local proxy.
    public static let maxControlHeaderBytes = 8 * 1_024

    /// Timeout for local client proxy handshake (HTTP CONNECT or SOCKS5).
    public static let clientHandshakeTimeoutSeconds: TimeInterval = 10

    /// Timeout waiting for remote Host A `openAck`.
    public static let openAckTimeoutSeconds: TimeInterval = 15

    /// Default starting localhost port allocated to the first enabled remote Host.
    public static let defaultLocalProxyStartPort: UInt16 = 17_891

    /// Fixed username for local HTTP/SOCKS5 proxy authentication.
    public static let localProxyUsername = "ctrlx"

    /// Default Surge HTTPS 204 health-check URL included in generated proxy snippets.
    public static let defaultSurgeTestURL = "https://www.googleapis.com/generate_204"
}

/// Structured rejection codes returned in `openAck(accepted: false, ...)`.
public enum EgressRejectReason: String, Codable, Sendable, Equatable, Error {
    case unauthorized
    case domainNotAllowed
    case portNotAllowed
    case ssrfBlocked
    case loopBlocked
    case upstreamUntrusted
    case pacUnsupported
    case streamLimitExceeded
    case dialFailed
    case unsupportedTransport
}

/// Structured stream termination reasons sent in `close(...)`.
public enum EgressCloseReason: String, Codable, Sendable, Equatable {
    case eof
    case reset
    case revoked
    case disconnected
    case protocolError
    case timeout
}

/// End-to-end encrypted tunnel control and data message transported over
/// Relay v2 (`CXR2` + `CXP3`). Never sent over legacy JSON framing.
public struct EgressTunnelMessage: Codable, Sendable, Equatable {
    public enum Operation: Codable, Sendable, Equatable {
        case open(streamID: UInt32, host: String, port: UInt16, initialWindowBytes: Int)
        case openAck(streamID: UInt32, accepted: Bool, initialWindowBytes: Int, rejectReason: EgressRejectReason?)
        case data(streamID: UInt32, payload: Data)
        case windowUpdate(streamID: UInt32, deltaBytes: Int)
        case close(streamID: UInt32, reason: EgressCloseReason)
        case policyUpdate(authorized: Bool)
    }

    public let operation: Operation

    public init(_ operation: Operation) {
        self.operation = operation
    }

    public var streamID: UInt32? {
        switch operation {
        case let .open(streamID, _, _, _),
             let .openAck(streamID, _, _, _),
             let .data(streamID, _),
             let .windowUpdate(streamID, _),
             let .close(streamID, _):
            streamID
        case .policyUpdate:
            nil
        }
    }

    public var dataBytes: Int? {
        guard case let .data(_, payload) = operation else { return nil }
        return payload.count
    }

    /// Detaches raw binary data payload for zero-Base64 `CXP3` attachment framing.
    public func detachingData() -> (message: Self, payload: Data)? {
        guard case let .data(streamID, payload) = operation, !payload.isEmpty else {
            return nil
        }
        return (Self(.data(streamID: streamID, payload: Data())), payload)
    }

    /// Reattaches raw binary data decoded from a `CXP3` envelope.
    public func attachingData(_ payload: Data) throws -> Self {
        guard case let .data(streamID, existing) = operation, existing.isEmpty else {
            throw RelayTransportError.invalidFrame
        }
        return Self(.data(streamID: streamID, payload: payload))
    }
}
