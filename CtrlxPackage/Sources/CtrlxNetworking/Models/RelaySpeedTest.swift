import Foundation

public struct RelaySpeedTestConfiguration: Codable, Equatable, Sendable {
    public static let maximumPayloadBytes = 4 * 1_024 * 1_024
    public static let maximumChunkBytes = 256 * 1_024
    public static let pingCount = 5

    public var version: Int
    public var payloadBytes: Int
    public var chunkBytes: Int

    public init(version: Int = 1, payloadBytes: Int = maximumPayloadBytes, chunkBytes: Int = maximumChunkBytes) {
        self.version = version
        self.payloadBytes = payloadBytes
        self.chunkBytes = chunkBytes
    }

    public var isSupported: Bool {
        version == 1 && (1...Self.maximumPayloadBytes).contains(payloadBytes)
            && (1...Self.maximumChunkBytes).contains(chunkBytes) && payloadBytes.isMultiple(of: chunkBytes)
    }
}

public enum RelaySpeedTestControl: String, Sendable {
    case ready = "ctrlx-speed-test/1"
    case ping, pong, upload, uploaded, download, finished

    public static let errorPrefix = "error:"
}
