import CtrlxEncryption
import Foundation

/// Wire-size limits shared by Relay clients and the Relay server.
public enum RelayPayloadLimits {
    /// Maximum WebSocket frame accepted by the Relay.
    public static let maxWebSocketFrameBytes = 1 << 20

    /// Maximum raw bytes in one dropped-files command.
    ///
    /// File bytes are Base64-encoded inside the command, then the complete
    /// command is encrypted and Base64-encoded again. 512 KiB keeps the final
    /// encrypted JSON frame safely below the 1 MiB transport limit.
    public static let maxDroppedFilesRawBytes = 512 * 1_024

    public static func encodeFrame(_ message: WebSocketMessage) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(message)
    }

    /// With unescaped Base64, ciphertext contents do not change the encoded size.
    public static func encryptedFrameBytes(plaintextBytes: Int, senderKeyID: String) throws -> Int {
        let payload = EncryptedPayload(ciphertext: Data(count: plaintextBytes + 28), senderKeyId: senderKeyID)
        return try encodeFrame(.encrypted(.init(payload: payload))).count
    }

    /// With unescaped Base64, ciphertext contents do not change the encoded size.
    public static func encryptedFrameBytes(_ message: WebSocketMessage, senderKeyID: String) throws -> Int {
        try encryptedFrameBytes(plaintextBytes: encodeFrame(message).count, senderKeyID: senderKeyID)
    }
}
