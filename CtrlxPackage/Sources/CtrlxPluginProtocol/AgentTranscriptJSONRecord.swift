import CtrlxNetworking
import Foundation

/// Bounded JSON projection that removes inline image data. Native verification
/// also drops archived context and unused tool results; history keeps their text.
public struct AgentTranscriptJSONRecord: Sendable {
    private struct Container: Sendable {
        let object: Bool
        var expectingKey = true
        var key: String?
    }

    private enum StringKind: Sendable { case key, text, image, imageURL, asciiPrefix, discardedText, nonBlankMarker }
    private let maximumRetainedBytes: Int
    private let retainArchivedContext: Bool
    private let retainToolResults: Bool
    /// 32 legal 20 MiB images, Base64 with every slash escaped, plus metadata.
    private var maximumRecordBytes: Int {
        maximumRetainedBytes + AgentWorkflowWire.maximumAttachments * ((20 * 1_024 * 1_024 + 2) / 3 * 8 + 1_024)
    }

    private let turnMetadataOnly: Bool
    private let retainSubmissionRejections: Bool
    private let retainSubmissionText: Bool
    private let retainTurnErrorPresence: Bool
    private var containers: [Container] = []
    private var stringKind: StringKind?
    private var keyBytes: [UInt8] = []
    private var urlPrefix: [UInt8] = []
    private var prefixBytes = 0
    private var escaped = false
    private var unicodeDigits = 0
    private var unicodeScalar: UInt32 = 0
    private var utf8Remaining = 0
    private var utf8Scalar: UInt32 = 0
    private var utf8Next: ClosedRange<UInt8> = 0x80...0xBF
    private var rawBytes = 0
    public private(set) var retained = Data()

    public init(turnMetadataOnly: Bool = false, retainSubmissionRejections: Bool = false, retainSubmissionText: Bool = false, retainTurnErrorPresence: Bool = false, maximumRetainedBytes: Int = 2 * 1_024 * 1_024, retainArchivedContext: Bool = false, retainToolResults: Bool = false) {
        self.maximumRetainedBytes = max(0, maximumRetainedBytes)
        self.retainArchivedContext = retainArchivedContext
        self.retainToolResults = retainToolResults
        self.turnMetadataOnly = turnMetadataOnly
        self.retainSubmissionRejections = retainSubmissionRejections
        self.retainSubmissionText = retainSubmissionText
        self.retainTurnErrorPresence = retainTurnErrorPresence
    }

    public mutating func append(_ bytes: Data.SubSequence) throws {
        rawBytes += bytes.count
        guard rawBytes <= maximumRecordBytes else { throw tooLarge() }
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if stringKind == .image || stringKind == .discardedText, !escaped, unicodeDigits == 0, utf8Remaining == 0 {
                // Skip discarded ASCII in bulk. Quotes, escapes and non-ASCII
                // bytes still pass through string validation.
                let offset = index - bytes.startIndex
                index = bytes.withUnsafeBytes { raw in
                    let buffer = raw.bindMemory(to: UInt8.self)
                    let next = buffer[offset...].firstIndex { $0 < 32 || $0 >= 128 || $0 == 34 || $0 == 92 } ?? buffer.endIndex
                    return bytes.startIndex + next
                }
                guard index < bytes.endIndex else { break }
            }
            let byte = bytes[index]
            index += 1
            if let kind = stringKind {
                let closing = byte == 34 && !escaped && unicodeDigits == 0
                // Native control messages have an ASCII prefix. Stop before an
                // escape or non-ASCII byte so truncation cannot split JSON text.
                if kind == .asciiPrefix, prefixBytes >= 256 || byte == 92 || byte >= 128 {
                    stringKind = .discardedText
                }
                if kind == .key, keyBytes.count <= 128 {
                    keyBytes.append(byte)
                }
                if kind == .imageURL {
                    // Probe only the fixed prefix. Ordinary URLs remain intact.
                    urlPrefix.append(byte)
                    let prefix = Array("data:image".utf8)
                    if !prefix.starts(with: urlPrefix) || closing {
                        retained.append(contentsOf: urlPrefix)
                        urlPrefix.removeAll(keepingCapacity: true)
                        stringKind = .text
                    } else if urlPrefix.count == prefix.count {
                        urlPrefix.removeAll(keepingCapacity: true)
                        stringKind = .image
                    }
                } else if (kind != .image && stringKind != .discardedText && stringKind != .nonBlankMarker) || closing {
                    retained.append(byte)
                    if kind == .asciiPrefix {
                        prefixBytes += 1
                    }
                }
                if kind == .image, byte >= 128 {
                    throw invalidString()
                }
                if kind == .discardedText || kind == .asciiPrefix || kind == .nonBlankMarker, byte >= 128 || utf8Remaining != 0 {
                    try validateUTF8(byte)
                    if kind == .nonBlankMarker, utf8Remaining == 0, Self.isNonWhitespaceScalar(utf8Scalar) {
                        retained.append(UInt8(ascii: "x"))
                        stringKind = .discardedText
                    }
                }
                // Even discarded payloads must be well-formed JSON strings.
                if unicodeDigits > 0 {
                    guard let nibble = Self.hexValue(byte) else { throw invalidString() }
                    unicodeScalar = (unicodeScalar << 4) | nibble
                    unicodeDigits -= 1
                    if kind == .nonBlankMarker, unicodeDigits == 0, Self.isNonWhitespaceScalar(unicodeScalar) {
                        retained.append(UInt8(ascii: "x"))
                        stringKind = .discardedText
                    }
                } else if escaped {
                    guard [34, 92, 47, 98, 102, 110, 114, 116, 117].contains(byte) else { throw invalidString() }
                    if byte == 117 {
                        unicodeDigits = 4
                        unicodeScalar = 0
                    } else if kind == .nonBlankMarker, ![102, 110, 114, 116].contains(byte) {
                        retained.append(UInt8(ascii: "x"))
                        stringKind = .discardedText
                    }
                    escaped = false
                } else if byte == 92 {
                    escaped = true
                } else if byte < 32 {
                    throw invalidString()
                } else if closing {
                    if kind == .key, keyBytes.count <= 128 {
                        containers[containers.count - 1].key = try JSONDecoder().decode(String.self, from: Data(keyBytes))
                    }
                    stringKind = nil
                } else if kind == .nonBlankMarker, byte < 128, byte != 32 {
                    retained.append(UInt8(ascii: "x"))
                    stringKind = .discardedText
                }
            } else {
                retained.append(byte)
                switch byte {
                case 34:
                    if containers.last?.object == true, containers.last?.expectingKey == true {
                        stringKind = .key
                        keyBytes = [34]
                    } else {
                        let key = containers.last?.key
                        let parentKey = containers.dropLast().last?.key
                        // Compaction archives can contain several MiB of old
                        // tools and messages. Neither submission nor result
                        // verification reads them. Match their path rather than
                        // the record type, which may follow payload in JSON.
                        let isArchivedContext = containers.count >= 2 && containers[0].key == "payload"
                            && ["guardian_history", "replacement_history", "retained_context"].contains(containers[1].key ?? "")
                        // Codex Extension results may contain raw Base64 without
                        // a data URL. Turn verification uses the item's identity
                        // and status, never this tool output, regardless of key order.
                        let isToolResult = containers.count == 3 && containers[0].key == "payload"
                            && containers[1].key == "item" && key == "result"
                        if (isArchivedContext && !retainArchivedContext) || (isToolResult && !retainToolResults) {
                            stringKind = .discardedText
                        } else if turnMetadataOnly {
                            let isRecordField = containers.count == 1 && (key == "type" || key == "id" || key == "parentId" || key == "sessionId" || key == "promptId" || key == "timestamp" || key == "uuid" || key == "parentUuid" || key == "source" || key == "status" || key == "created_at")
                            let isTurnField = containers.count == 2 && parentKey == "payload" && (key == "type" || key == "turn_id" || key == "id" || key == "role")
                            let isTurnError = retainTurnErrorPresence && (
                                (containers.count == 2 && parentKey == "payload" && key == "error")
                                    || (containers.count == 3 && containers[0].key == "payload" && parentKey == "error" && key == "message")
                            )
                            let isMessageRole = containers.count == 2 && parentKey == "message" && key == "role"
                            let isMessageContent = containers.count >= 2 && (containers[0].key == "message" || (retainSubmissionText && containers[0].key == "payload")) && containers[1].key == "content"
                            let isContentKind = isMessageContent && containers.count == 4 && key == "type"
                            let isContentText = isMessageContent && (containers.count == 2 || (containers.count == 4 && key == "text"))
                            let isRejectionField = retainSubmissionRejections && (
                                (containers.count == 1 && (key == "subtype" || key == "timestamp" || key == "uuid" || key == "content"))
                                    || (containers.count == 3 && parentKey == "ending" && key == "kind")
                            )
                            if isContentText || (containers.count == 1 && key == "content" && !isRejectionField) {
                                stringKind = retainSubmissionText ? .text : .asciiPrefix
                                prefixBytes = 0
                            } else if isTurnError {
                                stringKind = .nonBlankMarker
                            } else {
                                stringKind = isRecordField || isTurnField || isMessageRole || isRejectionField || isContentKind ? .text : .discardedText
                            }
                        } else if key == "data", parentKey == "source" {
                            stringKind = .image
                        } else if
                            key == "image_url" || (key == "url" && parentKey == "image_url")
                            || (containers.last?.object == false && parentKey == "images") {
                            stringKind = .imageURL
                        } else {
                            stringKind = .text
                        }
                    }
                case 123,
                     91:
                    guard containers.count < 128 else { throw tooLarge() }
                    containers.append(.init(object: byte == 123))
                case 125,
                     93:
                    if !containers.isEmpty {
                        containers.removeLast()
                    }
                case 58:
                    if containers.last?.object == true {
                        containers[containers.count - 1].expectingKey = false
                    }
                case 44:
                    if containers.last?.object == true {
                        containers[containers.count - 1].expectingKey = true
                        containers[containers.count - 1].key = nil
                    }
                default: break
                }
            }
            guard retained.count <= maximumRetainedBytes else { throw tooLarge() }
        }
    }

    public func finish() throws -> Data {
        guard stringKind == nil else { throw invalidString() }
        return retained
    }

    /// A discarded string still has to contain valid UTF-8, including across reads.
    private mutating func validateUTF8(_ byte: UInt8) throws {
        if utf8Remaining > 0 {
            guard utf8Next.contains(byte) else { throw invalidString() }
            utf8Scalar = (utf8Scalar << 6) | UInt32(byte & 0x3F)
            utf8Remaining -= 1
            utf8Next = 0x80...0xBF
            return
        }
        switch byte {
        case 0xC2...0xDF:
            utf8Remaining = 1
            utf8Scalar = UInt32(byte & 0x1F)
        case 0xE0:
            (utf8Remaining, utf8Next) = (2, 0xA0...0xBF)
            utf8Scalar = UInt32(byte & 0x0F)
        case 0xE1...0xEC,
             0xEE...0xEF:
            utf8Remaining = 2
            utf8Scalar = UInt32(byte & 0x0F)
        case 0xED:
            (utf8Remaining, utf8Next) = (2, 0x80...0x9F)
            utf8Scalar = UInt32(byte & 0x0F)
        case 0xF0:
            (utf8Remaining, utf8Next) = (3, 0x90...0xBF)
            utf8Scalar = UInt32(byte & 0x07)
        case 0xF1...0xF3:
            utf8Remaining = 3
            utf8Scalar = UInt32(byte & 0x07)
        case 0xF4:
            (utf8Remaining, utf8Next) = (3, 0x80...0x8F)
            utf8Scalar = UInt32(byte & 0x07)
        default: throw invalidString()
        }
    }

    private static func hexValue(_ byte: UInt8) -> UInt32? {
        switch byte {
        case 48...57: UInt32(byte - 48)
        case 65...70: UInt32(byte - 55)
        case 97...102: UInt32(byte - 87)
        default: nil
        }
    }

    private static func isNonWhitespaceScalar(_ value: UInt32) -> Bool {
        Unicode.Scalar(value).map { !CharacterSet.whitespacesAndNewlines.contains($0) } ?? true
    }

    private func tooLarge() -> AgentWorkflowError {
        AgentWorkflowError("A native transcript record exceeds the verification limit.")
    }

    private func invalidString() -> AgentWorkflowError {
        AgentWorkflowError("A native transcript contains an invalid JSON string.")
    }
}
