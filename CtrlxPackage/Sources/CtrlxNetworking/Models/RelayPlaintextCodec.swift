import Foundation
#if canImport(Compression)
    import Compression
#endif

/// This header is inside authenticated encryption. Legacy JSON remains readable.
public enum RelayPlaintextCodec {
    public struct DecodedEnvelope: Sendable, Equatable {
        public let json: Data
        public let attachment: Data?

        public init(json: Data, attachment: Data? = nil) {
            self.json = json
            self.attachment = attachment
        }
    }

    private static let magic = Data([0x43, 0x58, 0x50, 0x32]) // CXP2
    private static let binaryMagic = Data([0x43, 0x58, 0x50, 0x33]) // CXP3
    private static let binaryHeaderBytes = 17
    public static let maximumBytes = RelayTransportFrame.maximumMessageBytes - 256

    public static func encode(_ data: Data, compress: Bool) throws -> Data {
        guard data.count <= maximumBytes else { throw RelayTransportError.overflow }
        let (payload, algorithm) = encodePayload(data, compress: compress)
        var result = magic
        result.append(algorithm)
        appendUInt32(data.count, to: &result)
        result.append(payload)
        return result
    }

    /// Encodes a JSON metadata envelope plus a raw binary attachment without Base64
    /// inflation (`CXP3`). Only used when both peers advertise `supportsBinaryAttachments`.
    public static func encode(_ json: Data, attachment: Data, compress: Bool = false) throws -> Data {
        guard
            json.count <= maximumBytes,
            attachment.count <= maximumBytes,
            json.count + attachment.count <= maximumBytes
        else {
            throw RelayTransportError.overflow
        }
        let (metaPayload, algorithm) = encodePayload(json, compress: compress)
        guard binaryHeaderBytes + metaPayload.count + attachment.count <= RelayTransportFrame.maximumMessageBytes else {
            throw RelayTransportError.overflow
        }
        var result = Data(capacity: binaryHeaderBytes + metaPayload.count + attachment.count)
        result.append(binaryMagic)
        result.append(algorithm)
        appendUInt32(json.count, to: &result)
        appendUInt32(metaPayload.count, to: &result)
        appendUInt32(attachment.count, to: &result)
        result.append(metaPayload)
        result.append(attachment)
        return result
    }

    public static func decode(_ data: Data) throws -> Data {
        guard !data.starts(with: binaryMagic) else {
            throw RelayTransportError.invalidFrame
        }
        guard data.starts(with: magic) else {
            guard data.count <= RelayTransportFrame.maximumMessageBytes else { throw RelayTransportError.overflow }
            return data
        }
        guard data.count >= 9 else { throw RelayTransportError.invalidFrame }
        let header = Array(data.prefix(9))
        let size = readUInt32(header[5..<9])
        guard size <= maximumBytes else { throw RelayTransportError.overflow }
        let payload = Data(data.dropFirst(9))
        return try decodePayload(algorithm: header[4], rawSize: size, payload: payload)
    }

    public static func decodeEnvelope(_ data: Data) throws -> DecodedEnvelope {
        guard data.starts(with: binaryMagic) else {
            return try DecodedEnvelope(json: decode(data), attachment: nil)
        }
        guard data.count >= binaryHeaderBytes else { throw RelayTransportError.invalidFrame }
        let header = Array(data.prefix(binaryHeaderBytes))
        let algorithm = header[4]
        let metaUncompressedSize = readUInt32(header[5..<9])
        let metaEncodedSize = readUInt32(header[9..<13])
        let attachmentSize = readUInt32(header[13..<17])
        guard
            metaUncompressedSize <= maximumBytes,
            metaEncodedSize <= maximumBytes,
            attachmentSize <= maximumBytes,
            metaUncompressedSize + attachmentSize <= maximumBytes
        else {
            throw RelayTransportError.overflow
        }
        guard data.count == binaryHeaderBytes + metaEncodedSize + attachmentSize else {
            throw RelayTransportError.invalidFrame
        }
        let metaStart = data.index(data.startIndex, offsetBy: binaryHeaderBytes)
        let metaEnd = data.index(metaStart, offsetBy: metaEncodedSize)
        let metaPayload = Data(data[metaStart..<metaEnd])
        let attachment = Data(data[metaEnd..<data.endIndex])
        let json = try decodePayload(algorithm: algorithm, rawSize: metaUncompressedSize, payload: metaPayload)
        return DecodedEnvelope(json: json, attachment: attachment)
    }

    private static func encodePayload(_ data: Data, compress: Bool) -> (Data, UInt8) {
        var payload = data
        var algorithm: UInt8 = 0
        #if canImport(Compression)
            if compress, data.count >= 1_024 {
                var output = Data(count: data.count)
                let size = output.withUnsafeMutableBytes { destination in
                    data.withUnsafeBytes { source in
                        compression_encode_buffer(
                            destination.bindMemory(to: UInt8.self).baseAddress!,
                            data.count,
                            source.bindMemory(to: UInt8.self).baseAddress!,
                            data.count,
                            nil,
                            COMPRESSION_LZ4
                        )
                    }
                }
                if size > 0, size + 32 < data.count {
                    payload = output.prefix(size)
                    algorithm = 1
                }
            }
        #endif
        return (payload, algorithm)
    }

    private static func decodePayload(algorithm: UInt8, rawSize: Int, payload: Data) throws -> Data {
        if algorithm == 0 {
            guard payload.count == rawSize else { throw RelayTransportError.invalidFrame }
            return payload
        }
        #if canImport(Compression)
            if algorithm == 1, rawSize > 0, !payload.isEmpty {
                // One extra byte detects a stream that expands beyond its declared size.
                var output = Data(count: rawSize + 1)
                let decoded = output.withUnsafeMutableBytes { destination in
                    payload.withUnsafeBytes { source in
                        compression_decode_buffer(
                            destination.bindMemory(to: UInt8.self).baseAddress!,
                            rawSize + 1,
                            source.bindMemory(to: UInt8.self).baseAddress!,
                            payload.count,
                            nil,
                            COMPRESSION_LZ4
                        )
                    }
                }
                guard decoded == rawSize else { throw RelayTransportError.invalidFrame }
                return output.prefix(rawSize)
            }
        #endif
        throw RelayTransportError.invalidFrame
    }

    private static func appendUInt32(_ value: Int, to data: inout Data) {
        for shift in stride(from: 24, through: 0, by: -8) {
            data.append(UInt8((value >> shift) & 255))
        }
    }

    private static func readUInt32(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reduce(0) { ($0 << 8) | Int($1) }
    }
}
