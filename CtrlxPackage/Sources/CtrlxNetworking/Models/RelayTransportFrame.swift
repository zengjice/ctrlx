import CtrlxEncryption
import Foundation

/// Negotiated per-connection transport pacing window and chunk size.
/// Backward compatible with v2 (`CXR2`): absent on older Relays/peers, which
/// default to `legacyDefault` (4 × 16 KiB = 64 KiB).
public struct RelayTransportConfig: Codable, Sendable, Equatable {
    public static let defaultChunkBytes = RelayTransportFrame.chunkBytes
    public static let maximumChunkBytes = RelayTransportFrame.maximumChunkBytes
    public static let defaultInFlightChunks = RelayTransportFrame.maximumInFlightChunks
    public static let maximumInFlightChunks = 32
    public static let reservedInteractiveChunks = 4
    public static let maximumWindowBytes = 2 * 1_024 * 1_024
    public static let legacyDefault = Self(
        chunkBytes: defaultChunkBytes,
        maximumInFlightChunks: defaultInFlightChunks
    )

    public let chunkBytes: Int
    public let maximumInFlightChunks: Int

    public init(chunkBytes: Int, maximumInFlightChunks: Int) {
        let validChunk = Self.sanitizedChunkBytes(chunkBytes)
        let maxChunks = min(Self.maximumInFlightChunks, Self.maximumWindowBytes / validChunk)
        self.chunkBytes = validChunk
        self.maximumInFlightChunks = min(maxChunks, max(Self.defaultInFlightChunks, maximumInFlightChunks))
    }

    public var windowBytes: Int {
        chunkBytes * maximumInFlightChunks
    }

    public var isExpanded: Bool {
        maximumInFlightChunks > Self.defaultInFlightChunks || chunkBytes > Self.defaultChunkBytes
    }

    /// Maximum in-flight chunks available to lower-priority bulk traffic
    /// (`.state`, `.preview`, `.file`, `.background`). Expanded windows always
    /// keep `reservedInteractiveChunks` (4) credits free for `.interactive`,
    /// `.terminal`, and `.audio`.
    public var bulkInFlightChunks: Int {
        guard maximumInFlightChunks > Self.defaultInFlightChunks else {
            return maximumInFlightChunks
        }
        return max(1, maximumInFlightChunks - Self.reservedInteractiveChunks)
    }

    public static func sanitizedChunkBytes(_ requested: Int?) -> Int {
        guard let requested, requested >= defaultChunkBytes else { return defaultChunkBytes }
        let clamped = min(requested, maximumChunkBytes)
        return max(defaultChunkBytes, (clamped / defaultChunkBytes) * defaultChunkBytes)
    }

    /// Computes a Relay-side window recommendation from the account's rate limit.
    /// `nil` represents an open/unmetered Relay.
    public static func recommended(rateLimitBitsPerSecond: Int64?) -> Self {
        guard let bps = rateLimitBitsPerSecond else {
            return Self(chunkBytes: maximumChunkBytes, maximumInFlightChunks: maximumInFlightChunks)
        }
        guard bps > 2_500_000 else {
            return .legacyDefault
        }
        let bytesPerSecond = Double(bps) / 8.0
        let chunkBytes = bps >= 20_000_000 ? maximumChunkBytes : defaultChunkBytes
        // ~170 ms BDP reaches 2 MiB (32 × 64 KiB) at 100 Mbps while staying
        // strictly below the 8 MiB per-account Relay ingress budget.
        let targetBytes = min(Double(maximumWindowBytes), max(Double(8 * chunkBytes), bytesPerSecond * 0.17))
        let maxChunks = min(maximumInFlightChunks, maximumWindowBytes / chunkBytes)
        let chunks = min(maxChunks, max(8, Int((targetBytes / Double(chunkBytes)).rounded(.up))))
        return Self(chunkBytes: chunkBytes, maximumInFlightChunks: chunks)
    }

    /// Combines the Relay's window recommendation with the peer's maximum
    /// supported chunk size so chunks > 16 KiB are only sent when Relay, Host,
    /// and Viewer all support them.
    public static func negotiate(relay: Self?, peerMaxChunkBytes: Int?) -> Self {
        guard let relay else { return .legacyDefault }
        let relayChunk = sanitizedChunkBytes(relay.chunkBytes)
        let relayWindow = min(maximumWindowBytes, max(defaultChunkBytes * defaultInFlightChunks, relayChunk * relay.maximumInFlightChunks))
        guard let peerMaxChunkBytes else {
            // Legacy peer only validates 16 KiB chunks and uses a 4 MiB reassembly buffer.
            let legacyChunks = min(16, max(defaultInFlightChunks, relayWindow / defaultChunkBytes))
            return Self(chunkBytes: defaultChunkBytes, maximumInFlightChunks: legacyChunks)
        }
        let chunkBytes = min(relayChunk, sanitizedChunkBytes(peerMaxChunkBytes))
        let maxChunks = min(maximumInFlightChunks, maximumWindowBytes / chunkBytes)
        let chunks = min(maxChunks, max(defaultInFlightChunks, relayWindow / chunkBytes))
        return Self(chunkBytes: chunkBytes, maximumInFlightChunks: chunks)
    }
}

/// Version 2 is opt-in at both peers and the Relay. Acknowledgements confirm
/// forwarding, never execution. Neither routing headers nor ACKs contain content.
public struct RelayTransportFrame: Sendable, Equatable {
    public static let version = 2
    public static let chunkBytes = 16 * 1_024
    public static let maximumChunkBytes = 64 * 1_024
    public static let headerBytes = 29
    public static let maximumMessageBytes = RelayPayloadLimits.maxWebSocketFrameBytes
    public static let maximumInFlightChunks = 4
    private static let magic = Data([0x43, 0x58, 0x52, 0x32])

    public let id: UUID
    public let offset: Int
    public let total: Int
    public let bytes: Data
    public let isAcknowledgement: Bool

    public init(id: UUID, offset: Int, total: Int, bytes: Data, isAcknowledgement: Bool = false) {
        self.id = id
        self.offset = offset
        self.total = total
        self.bytes = bytes
        self.isAcknowledgement = isAcknowledgement
    }

    public var acknowledgement: Self {
        Self(id: id, offset: offset, total: total, bytes: Data(), isAcknowledgement: true)
    }

    public static func recognizes(_ data: Data) -> Bool {
        data.starts(with: magic)
    }

    public func encode() throws -> Data {
        try validate(maxChunkBytes: Self.maximumChunkBytes)
        var data = Self.magic
        data.append(isAcknowledgement ? 2 : 1)
        var uuid = id.uuid
        withUnsafeBytes(of: &uuid) { data.append(contentsOf: $0) }
        data.appendUInt32(offset)
        data.appendUInt32(total)
        data.append(bytes)
        return data
    }

    public init(decoding data: Data, maxChunkBytes: Int = RelayTransportFrame.chunkBytes) throws {
        guard Self.recognizes(data), data.count >= Self.headerBytes else { throw RelayTransportError.invalidFrame }
        let data = Array(data)
        guard data[4] == 1 || data[4] == 2 else { throw RelayTransportError.invalidFrame }
        self.id = UUID(uuid: (
            data[5],
            data[6],
            data[7],
            data[8],
            data[9],
            data[10],
            data[11],
            data[12],
            data[13],
            data[14],
            data[15],
            data[16],
            data[17],
            data[18],
            data[19],
            data[20]
        ))
        self.offset = Self.number(data[21..<25])
        self.total = Self.number(data[25..<29])
        self.bytes = Data(data.dropFirst(Self.headerBytes))
        self.isAcknowledgement = data[4] == 2
        try validate(maxChunkBytes: maxChunkBytes)
    }

    private func validate(maxChunkBytes: Int) throws {
        let limit = min(max(maxChunkBytes, Self.chunkBytes), Self.maximumChunkBytes)
        guard
            total > 0, total <= Self.maximumMessageBytes, offset >= 0, offset < total,
            offset.isMultiple(of: Self.chunkBytes)
        else { throw RelayTransportError.invalidFrame }
        if isAcknowledgement {
            guard bytes.isEmpty else { throw RelayTransportError.invalidFrame }
        } else {
            let remaining = total - offset
            guard
                !bytes.isEmpty, bytes.count <= min(limit, remaining),
                bytes.count == remaining || bytes.count.isMultiple(of: Self.chunkBytes)
            else { throw RelayTransportError.invalidFrame }
        }
    }

    private static func number(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reduce(0) { ($0 << 8) | Int($1) }
    }

    public static func envelope(_ payload: EncryptedPayload) throws -> Data {
        let key = Data(payload.senderKeyId.utf8)
        guard
            payload.version == encryptionProtocolVersion, !key.isEmpty, key.count <= 128,
            payload.ciphertext.count >= 28 else { throw RelayTransportError.invalidFrame }
        var data = Data([UInt8(payload.version), UInt8(key.count)])
        data.append(key)
        data.append(payload.ciphertext)
        guard data.count <= maximumMessageBytes else { throw RelayTransportError.overflow }
        return data
    }

    public static func payload(_ envelope: Data) throws -> EncryptedPayload {
        let data = Array(envelope)
        guard
            data.count >= 2, data[0] == encryptionProtocolVersion, data[1] > 0, data[1] <= 128,
            data.count >= 2 + Int(data[1]) + 28, data.count <= maximumMessageBytes,
            let key = String(bytes: data[2..<(2 + Int(data[1]))], encoding: .utf8)
        else { throw RelayTransportError.invalidFrame }
        return EncryptedPayload(ciphertext: Data(data.dropFirst(2 + Int(data[1]))), senderKeyId: key)
    }
}

public enum RelayTransportError: Error, Sendable {
    case invalidFrame
    case overflow
    case missingBase
    case disconnected
}

private extension Data {
    mutating func appendUInt32(_ value: Int) {
        for shift in stride(from: 24, through: 0, by: -8) {
            append(UInt8((value >> shift) & 255))
        }
    }
}

public struct RelayTransportReassembly: Sendable {
    private struct Partial: Sendable { var data: Data
        let total: Int
    }

    private var partials: [UUID: Partial] = [:]
    private var reservedBytes = 0
    private var maximumPartials: Int
    private var maximumReservedBytes: Int

    public init(
        maximumPartials: Int = 8,
        maximumReservedBytes: Int = 4 * RelayTransportFrame.maximumMessageBytes
    ) {
        self.maximumPartials = maximumPartials
        self.maximumReservedBytes = maximumReservedBytes
    }

    public mutating func configure(for config: RelayTransportConfig) {
        if config.isExpanded {
            maximumPartials = 16
            maximumReservedBytes = 8 * RelayTransportFrame.maximumMessageBytes
        } else {
            maximumPartials = 8
            maximumReservedBytes = 4 * RelayTransportFrame.maximumMessageBytes
        }
    }

    public mutating func append(_ frame: RelayTransportFrame) throws -> EncryptedPayload? {
        guard !frame.isAcknowledgement else { throw RelayTransportError.invalidFrame }
        if frame.offset == 0 {
            guard
                partials[frame.id] == nil, partials.count < maximumPartials,
                reservedBytes + frame.total <= maximumReservedBytes
            else { throw RelayTransportError.overflow }
            partials[frame.id] = Partial(data: Data(), total: frame.total)
            reservedBytes += frame.total
        }
        guard var partial = partials[frame.id], partial.total == frame.total, partial.data.count == frame.offset
        else { throw RelayTransportError.invalidFrame }
        partial.data.append(frame.bytes)
        if partial.data.count == partial.total {
            partials.removeValue(forKey: frame.id)
            reservedBytes -= partial.total
            return try RelayTransportFrame.payload(partial.data)
        }
        partials[frame.id] = partial
        return nil
    }
}
