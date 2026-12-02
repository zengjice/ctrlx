import CtrlxEncryption
import Foundation

/// Version 2 is opt-in at both peers and the Relay. Acknowledgements confirm
/// forwarding, never execution. Neither routing headers nor ACKs contain content.
public struct RelayTransportFrame: Sendable, Equatable {
    public static let version = 2
    public static let chunkBytes = 16 * 1_024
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
        try validate()
        var data = Self.magic
        data.append(isAcknowledgement ? 2 : 1)
        var uuid = id.uuid
        withUnsafeBytes(of: &uuid) { data.append(contentsOf: $0) }
        data.appendUInt32(offset)
        data.appendUInt32(total)
        data.append(bytes)
        return data
    }

    public init(decoding data: Data) throws {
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
        try validate()
    }

    private func validate() throws {
        guard
            total > 0, total <= Self.maximumMessageBytes, offset >= 0, offset < total,
            offset.isMultiple(of: Self.chunkBytes),
            isAcknowledgement ? bytes.isEmpty : bytes.count == min(Self.chunkBytes, total - offset)
        else { throw RelayTransportError.invalidFrame }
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
    public init() { }

    public mutating func append(_ frame: RelayTransportFrame) throws -> EncryptedPayload? {
        guard !frame.isAcknowledgement else { throw RelayTransportError.invalidFrame }
        if frame.offset == 0 {
            guard
                partials[frame.id] == nil, partials.count < 8,
                reservedBytes + frame.total <= 4 * RelayTransportFrame.maximumMessageBytes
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
