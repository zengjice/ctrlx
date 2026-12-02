import Foundation
#if canImport(Compression)
    import Compression
#endif

/// This header is inside authenticated encryption. Legacy JSON remains readable.
public enum RelayPlaintextCodec {
    private static let magic = Data([0x43, 0x58, 0x50, 0x32])
    public static let maximumBytes = RelayTransportFrame.maximumMessageBytes - 256

    public static func encode(_ data: Data, compress: Bool) throws -> Data {
        guard data.count <= maximumBytes else { throw RelayTransportError.overflow }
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
        var result = magic
        result.append(algorithm)
        for shift in stride(from: 24, through: 0, by: -8) {
            result.append(UInt8((data.count >> shift) & 255))
        }
        result.append(payload)
        return result
    }

    public static func decode(_ data: Data) throws -> Data {
        guard data.starts(with: magic) else {
            guard data.count <= RelayTransportFrame.maximumMessageBytes else { throw RelayTransportError.overflow }
            return data
        }
        guard data.count >= 9 else { throw RelayTransportError.invalidFrame }
        let header = Array(data.prefix(9))
        let size = header[5..<9].reduce(0) { ($0 << 8) | Int($1) }
        guard size <= maximumBytes else { throw RelayTransportError.overflow }
        let payload = Data(data.dropFirst(9))
        if header[4] == 0 {
            guard payload.count == size else { throw RelayTransportError.invalidFrame }
            return payload
        }
        #if canImport(Compression)
            if header[4] == 1, size > 0, !payload.isEmpty {
                // One extra byte detects a stream that expands beyond its declared size.
                var output = Data(count: size + 1)
                let decoded = output.withUnsafeMutableBytes { destination in
                    payload.withUnsafeBytes { source in
                        compression_decode_buffer(
                            destination.bindMemory(to: UInt8.self).baseAddress!,
                            size + 1,
                            source.bindMemory(to: UInt8.self).baseAddress!,
                            payload.count,
                            nil,
                            COMPRESSION_LZ4
                        )
                    }
                }
                guard decoded == size else { throw RelayTransportError.invalidFrame }
                return output.prefix(size)
            }
        #endif
        throw RelayTransportError.invalidFrame
    }
}
