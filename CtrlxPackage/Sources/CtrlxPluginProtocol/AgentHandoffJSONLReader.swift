import Crypto
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Bounded, streaming JSONL reader for native Agent transcripts.
///
/// Enforces regular-file checks, single-line memory bounds, streaming SHA-256
/// calculation, fail-closed rejection of incomplete trailing records, and
/// pre/post stat stability verification so concurrent writes cannot produce
/// torn exports.
public enum AgentHandoffJSONLReader {
    public static let defaultMaxLineBytes = 4 * 1_024 * 1_024
    private static let chunkBytes = 128 * 1_024
    private static let validationIntervalBytes: UInt64 = 4 * 1_024 * 1_024

    public struct Result: Equatable, Sendable {
        public let evidence: AgentHandoffFileEvidence
        public let totalLines: Int
        public let omittedOversizedLines: Int
    }

    /// The caller must discard its parser checkpoint and perform a full read.
    public struct PrefixChanged: Error, Sendable { }

    private struct FileStamp: Equatable {
        let device: UInt64
        let inode: UInt64
        let size: UInt64
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let ctimeSeconds: Int
        let ctimeNanoseconds: Int

        init(_ raw: stat) {
            self.device = UInt64(bitPattern: Int64(raw.st_dev))
            self.inode = UInt64(raw.st_ino)
            self.size = UInt64(max(0, raw.st_size))
            #if canImport(Darwin)
                self.mtimeSeconds = raw.st_mtimespec.tv_sec
                self.mtimeNanoseconds = raw.st_mtimespec.tv_nsec
                self.ctimeSeconds = raw.st_ctimespec.tv_sec
                self.ctimeNanoseconds = raw.st_ctimespec.tv_nsec
            #else
                self.mtimeSeconds = raw.st_mtim.tv_sec
                self.mtimeNanoseconds = raw.st_mtim.tv_nsec
                self.ctimeSeconds = raw.st_ctim.tv_sec
                self.ctimeNanoseconds = raw.st_ctim.tv_nsec
            #endif
        }

        var modifiedAt: Date {
            Date(timeIntervalSince1970: TimeInterval(mtimeSeconds) + TimeInterval(mtimeNanoseconds) / 1_000_000_000)
        }
    }

    /// Streams each complete newline-terminated record in `path` to `consume`.
    /// Empty lines are ignored; lines larger than `maxLineBytes` are skipped,
    /// counted in `omittedOversizedLines`, and optionally summarized via
    /// `onOversizedLine` using O(1)-memory top-level JSON metadata extraction.
    /// File size is not a context budget. Consumers retaining parsed history
    /// can bound that state with `validateRetainedState`, called periodically
    /// while scanning (including skipped rows) and once at EOF.
    /// Image-heavy rows can optionally be recovered by bounded projection. The
    /// callback reports their original size for conservative context accounting.
    /// Resuming verifies every byte of the old prefix, then delivers only new
    /// lines. Callers must retain parser state and use the same parsing limits.
    public static func read(
        path: String,
        resuming: Result? = nil,
        maxLineBytes: Int = defaultMaxLineBytes,
        maxFileBytes: UInt64? = nil,
        recoverOversizedImages: Bool = false,
        onRecoveredLine: ((_ lineNumber: Int, _ originalBytes: Int) throws -> Void)? = nil,
        onOversizedLine: ((_ lineNumber: Int, _ topLevelFields: [String: String]?) throws -> Void)? = nil,
        validateRetainedState: (() throws -> Void)? = nil,
        consume: (_ lineNumber: Int, _ lineData: Data) throws -> Void
    ) throws -> Result {
        guard path.hasPrefix("/") else {
            throw AgentHandoffExportError("Transcript path must be an absolute Host path.")
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw AgentHandoffExportError("The source conversation history cannot be a symbolic link.")
            }
            throw AgentHandoffExportError("Could not open the source conversation history at \(path).")
        }
        defer { close(fd) }

        var initialStat = stat()
        guard fstat(fd, &initialStat) == 0 else {
            throw AgentHandoffExportError("Could not inspect the source conversation history.")
        }
        guard (initialStat.st_mode & S_IFMT) == S_IFREG else {
            throw AgentHandoffExportError("The source conversation history is not a regular file.")
        }
        guard initialStat.st_uid == getuid() else {
            throw AgentHandoffExportError("The source conversation history is not owned by the current user.")
        }
        let before = FileStamp(initialStat)
        if let maxFileBytes, before.size > maxFileBytes {
            throw AgentHandoffExportError("The source conversation history exceeds the maximum supported size (\(maxFileBytes / (1_024 * 1_024)) MiB).")
        }

        var hasher = SHA256()
        var lineBuffer = Data()
        var droppingLine = false
        var oversizedScanner: JSONTopLevelMetadataScanner?
        var projection: AgentTranscriptJSONRecord?
        var oversizedBytes = 0
        var lineNumber = 0
        var omittedOversized = 0
        var totalBytesRead: UInt64 = 0
        var lastValidationBytes: UInt64 = 0
        var lastByte: UInt8?
        var lineStart: UInt64 = 0

        if let resuming {
            guard resuming.evidence.path == path, resuming.evidence.byteCount <= before.size else {
                throw PrefixChanged()
            }
            var bytes = [UInt8](repeating: 0, count: chunkBytes)
            while totalBytesRead < resuming.evidence.byteCount {
                try Task.checkCancellation()
                let wanted = Int(min(UInt64(chunkBytes), resuming.evidence.byteCount - totalBytesRead))
                let count = bytes.withUnsafeMutableBytes { buffer in
                    #if canImport(Darwin)
                        Darwin.read(fd, buffer.baseAddress, wanted)
                    #elseif canImport(Glibc)
                        Glibc.read(fd, buffer.baseAddress, wanted)
                    #endif
                }
                if count < 0, errno == EINTR {
                    continue
                }
                guard count > 0 else { throw PrefixChanged() }
                hasher.update(data: Data(bytes[..<count]))
                lastByte = bytes[count - 1]
                totalBytesRead += UInt64(count)
            }
            var prefixHasher = hasher
            guard
                prefixHasher.finalize().map({ String(format: "%02x", $0) }).joined() == resuming.evidence.contentSHA256,
                totalBytesRead == 0 || lastByte == 0x0A else {
                throw PrefixChanged()
            }
            lineNumber = resuming.totalLines
            omittedOversized = resuming.omittedOversizedLines
            lineStart = totalBytesRead
            lastValidationBytes = totalBytesRead
        }

        func oversizedMetadata() throws -> [String: String]? {
            guard recoverOversizedImages else { return oversizedScanner?.finish() }
            // Recovery normally succeeds. Only reread raw metadata on failure,
            // rather than scanning every large image twice on the common path.
            var scanner = JSONTopLevelMetadataScanner()
            var bytes = [UInt8](repeating: 0, count: chunkBytes)
            var offset = 0
            while offset < oversizedBytes {
                try Task.checkCancellation()
                let wanted = min(chunkBytes, oversizedBytes - offset)
                let count = bytes.withUnsafeMutableBytes { buffer -> Int in
                    guard let base = buffer.baseAddress else { return -1 }
                    #if canImport(Darwin)
                        return Darwin.pread(fd, base, wanted, off_t(lineStart + UInt64(offset)))
                    #elseif canImport(Glibc)
                        return Glibc.pread(fd, base, wanted, off_t(lineStart + UInt64(offset)))
                    #endif
                }
                if count < 0, errno == EINTR {
                    continue
                }
                guard count > 0 else { throw AgentHandoffExportError("The source conversation changed while recovering an oversized record.") }
                scanner.append(bytes[..<count])
                offset += count
            }
            return scanner.finish()
        }

        func deliver(_ data: Data) throws {
            #if canImport(ObjectiveC)
                try autoreleasepool { try consume(lineNumber, data) }
            #else
                try consume(lineNumber, data)
            #endif
        }

        func extendOversized(_ bytes: ArraySlice<UInt8>) {
            oversizedBytes += bytes.count
            oversizedScanner?.append(bytes)
            if projection != nil {
                do { try projection?.append(Data(bytes)[...]) }
                catch { projection = nil }
            }
        }

        func beginOversized(_ bytes: ArraySlice<UInt8>) {
            droppingLine = true
            oversizedBytes = lineBuffer.count
            if !recoverOversizedImages, onOversizedLine != nil {
                var scanner = JSONTopLevelMetadataScanner()
                scanner.append(lineBuffer)
                oversizedScanner = scanner
            }
            if recoverOversizedImages {
                projection = AgentTranscriptJSONRecord(maximumRetainedBytes: maxLineBytes, retainArchivedContext: true, retainToolResults: true)
                do { try projection?.append(lineBuffer[...]) }
                catch { projection = nil }
            }
            lineBuffer.removeAll(keepingCapacity: true)
            extendOversized(bytes)
        }

        func finishOversized() throws {
            defer {
                projection = nil
                oversizedScanner = nil
                oversizedBytes = 0
                droppingLine = false
            }
            if let data = try? projection?.finish() {
                let isValid: Bool
                #if canImport(ObjectiveC)
                    isValid = autoreleasepool { (try? JSONSerialization.jsonObject(with: data)) != nil }
                #else
                    isValid = (try? JSONSerialization.jsonObject(with: data)) != nil
                #endif
                if isValid {
                    try onRecoveredLine?(lineNumber, oversizedBytes)
                    try deliver(data)
                    return
                }
            }
            if let onOversizedLine {
                try onOversizedLine(lineNumber, oversizedMetadata())
            }
            omittedOversized += 1
        }

        var rawChunk = [UInt8](repeating: 0, count: chunkBytes)
        while true {
            try Task.checkCancellation()
            let count = rawChunk.withUnsafeMutableBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return -1 }
                #if canImport(Darwin)
                    return Darwin.read(fd, base, chunkBytes)
                #elseif canImport(Glibc)
                    return Glibc.read(fd, base, chunkBytes)
                #endif
            }
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                throw AgentHandoffExportError("Failed while reading the source conversation history.")
            }
            if count == 0 {
                break
            }
            totalBytesRead += UInt64(count)
            if let maxFileBytes, totalBytesRead > maxFileBytes {
                throw AgentHandoffExportError("The source conversation history grew beyond the maximum supported size while reading.")
            }
            guard totalBytesRead <= before.size else {
                throw AgentHandoffExportError("The source conversation changed while reading its history. Wait for the Agent to become idle and try again.")
            }
            let slice = rawChunk[..<count]
            lastByte = slice.last
            hasher.update(data: Data(slice))

            var start = 0
            while start < count {
                if let newline = slice[start..<count].firstIndex(of: 0x0A) {
                    lineNumber += 1
                    let segmentLength = newline - start
                    if droppingLine {
                        extendOversized(slice[start..<newline])
                        try finishOversized()
                    } else if lineBuffer.count + segmentLength > maxLineBytes {
                        beginOversized(slice[start..<newline])
                        try finishOversized()
                    } else {
                        if segmentLength > 0 {
                            lineBuffer.append(contentsOf: slice[start..<newline])
                        }
                        if lineBuffer.last == 0x0D {
                            lineBuffer.removeLast()
                        }
                        if !lineBuffer.isEmpty {
                            // JSONSerialization can create autoreleased Foundation
                            // objects. Release discarded payloads per row, not after
                            // an arbitrarily large transcript finishes scanning.
                            try deliver(lineBuffer)
                        }
                        lineBuffer.removeAll(keepingCapacity: true)
                    }
                    start = newline + 1
                    lineStart = totalBytesRead - UInt64(count) + UInt64(start)
                } else {
                    let segmentLength = count - start
                    if droppingLine {
                        extendOversized(slice[start..<count])
                    } else if lineBuffer.count + segmentLength > maxLineBytes {
                        beginOversized(slice[start..<count])
                    } else {
                        lineBuffer.append(contentsOf: slice[start..<count])
                    }
                    break
                }
            }
            if totalBytesRead - lastValidationBytes >= validationIntervalBytes {
                try validateRetainedState?()
                lastValidationBytes = totalBytesRead
            }
        }
        try validateRetainedState?()

        if totalBytesRead > 0, lastByte != 0x0A || !lineBuffer.isEmpty || droppingLine {
            throw AgentHandoffExportError("The source conversation transcript has an incomplete trailing record. Wait for the Agent to finish writing and try again.")
        }

        var finalStat = stat()
        guard fstat(fd, &finalStat) == 0 else {
            throw AgentHandoffExportError("Could not re-verify the source conversation history after reading.")
        }
        var pathStat = stat()
        guard lstat(path, &pathStat) == 0 else {
            throw AgentHandoffExportError("The source conversation history was moved or removed while reading.")
        }
        let afterDescriptor = FileStamp(finalStat)
        let afterPath = FileStamp(pathStat)
        guard before == afterDescriptor, before == afterPath, totalBytesRead == before.size else {
            throw AgentHandoffExportError("The source conversation changed while reading its history. Wait for the Agent to become idle and try again.")
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return Result(
            evidence: AgentHandoffFileEvidence(
                path: path,
                byteCount: totalBytesRead,
                modifiedAt: before.modifiedAt,
                contentSHA256: digest,
                cursor: lineNumber > 0 ? "line:\(lineNumber)" : nil
            ),
            totalLines: lineNumber,
            omittedOversizedLines: omittedOversized
        )
    }
}

/// O(1)-memory streaming extractor that captures small allowlisted top-level
/// and Codex `payload` metadata fields from oversized JSONL objects (e.g.,
/// Claude/Codex records containing multi-MiB base64 image blocks) while
/// discarding all large payloads.
private struct JSONTopLevelMetadataScanner {
    private static let allowedTopKeys: Set = [
        "uuid",
        "parentUuid",
        "logicalParentUuid",
        "sessionId",
        "type",
        "subtype",
        "isSidechain",
        "isCompactSummary",
        "promptId",
        "timestamp",
    ]
    private static let allowedPayloadKeys: Set = [
        "type",
        "role",
        "id",
        "call_id",
        "name",
        "turn_id",
    ]
    private static let maxCapturedStringBytes = 512
    private static let maxTextPrefixBytes = 128
    private static let maxDepth = 128

    private struct Frame {
        let isObject: Bool
        var expectingKey: Bool
        var awaitingColon = false
        var awaitingValue = false
        var key: String?
    }

    private enum StringCaptureTarget {
        case frameKey
        case untrackedKey
        case topValue(String)
        case payloadValue(String)
        case payloadContentBlockType
        case payloadTextPrefix
    }

    private var started = false
    private var completedRoot = false
    private var invalid = false
    private var frames: [Frame] = []

    private var inString = false
    private var captureTarget: StringCaptureTarget?
    private var stringOverflowed = false
    private var stringBytes: [UInt8] = []
    private var prefixBytes: [UInt8] = []
    private var prefixClosed = false
    private var escaped = false
    private var unicodeDigits = 0

    private var capturingPrimitive = false
    private var primitiveTargetKey: String?
    private var primitiveBytes: [UInt8] = []
    private var fields: [String: String] = [:]

    mutating func append(_ bytes: some Sequence<UInt8>) {
        guard !invalid else { return }
        for byte in bytes {
            if invalid {
                return
            }
            if inString {
                consumeStringByte(byte)
                continue
            }
            if capturingPrimitive {
                if byte == 0x2C || byte == 0x7D || byte == 0x5D || isWhitespace(byte) {
                    finishPrimitive()
                } else {
                    if primitiveBytes.count < 16 {
                        primitiveBytes.append(byte)
                    }
                    continue
                }
            }
            if isWhitespace(byte) {
                continue
            }
            if completedRoot {
                invalid = true
                return
            }
            if !started {
                guard byte == 0x7B else { // '{'
                    invalid = true
                    return
                }
                started = true
                frames.append(Frame(isObject: true, expectingKey: true))
                continue
            }

            switch byte {
            case 0x22: // '"'
                beginString()

            case 0x7B: // '{'
                guard frames.count < Self.maxDepth else {
                    invalid = true
                    return
                }
                if !frames.isEmpty, frames[frames.count - 1].isObject {
                    frames[frames.count - 1].awaitingValue = false
                }
                frames.append(Frame(isObject: true, expectingKey: true))

            case 0x5B: // '['
                guard frames.count < Self.maxDepth else {
                    invalid = true
                    return
                }
                if !frames.isEmpty, frames[frames.count - 1].isObject {
                    frames[frames.count - 1].awaitingValue = false
                }
                frames.append(Frame(isObject: false, expectingKey: false))

            case 0x7D: // '}'
                guard frames.last?.isObject == true else {
                    invalid = true
                    return
                }
                frames.removeLast()
                if frames.isEmpty {
                    completedRoot = true
                }

            case 0x5D: // ']'
                guard frames.last?.isObject == false else {
                    invalid = true
                    return
                }
                frames.removeLast()

            case 0x3A: // ':'
                guard !frames.isEmpty, frames[frames.count - 1].isObject else {
                    invalid = true
                    return
                }
                guard frames[frames.count - 1].awaitingColon else {
                    invalid = true
                    return
                }
                frames[frames.count - 1].awaitingColon = false
                frames[frames.count - 1].awaitingValue = true

            case 0x2C: // ','
                if !frames.isEmpty, frames[frames.count - 1].isObject {
                    frames[frames.count - 1].expectingKey = true
                    frames[frames.count - 1].awaitingColon = false
                    frames[frames.count - 1].awaitingValue = false
                    frames[frames.count - 1].key = nil
                }

            default:
                if !frames.isEmpty, frames[frames.count - 1].isObject, frames[frames.count - 1].awaitingValue {
                    frames[frames.count - 1].awaitingValue = false
                    if frames.count == 1, let key = frames[0].key, Self.allowedTopKeys.contains(key) {
                        capturingPrimitive = true
                        primitiveTargetKey = key
                        primitiveBytes = [byte]
                    } else if
                        frames.count == 2,
                        frames[0].key == "payload",
                        let key = frames[1].key,
                        Self.allowedPayloadKeys.contains(key) {
                        capturingPrimitive = true
                        primitiveTargetKey = "payload.\(key)"
                        primitiveBytes = [byte]
                    }
                }
            }
        }
    }

    mutating func finish() -> [String: String]? {
        if capturingPrimitive {
            finishPrimitive()
        }
        guard !invalid, completedRoot, !inString, frames.isEmpty else {
            return nil
        }
        return fields
    }

    private mutating func beginString() {
        inString = true
        escaped = false
        unicodeDigits = 0
        stringOverflowed = false
        prefixClosed = false
        stringBytes.removeAll(keepingCapacity: true)
        prefixBytes.removeAll(keepingCapacity: true)

        guard !frames.isEmpty else {
            captureTarget = nil
            return
        }
        let topIndex = frames.count - 1
        if frames[topIndex].isObject, frames[topIndex].expectingKey {
            frames[topIndex].expectingKey = false
            // Track keys only at depths we inspect (root, payload, payload.content[i]).
            let tracksKey = frames.count == 1
                || (frames.count == 2 && frames[0].key == "payload")
                || (frames.count == 4 && frames[0].key == "payload" && frames[1].key == "content" && !frames[2].isObject)
            if tracksKey {
                captureTarget = .frameKey
                stringBytes = [0x22]
            } else {
                captureTarget = .untrackedKey
            }
            return
        }

        if frames[topIndex].isObject, frames[topIndex].awaitingValue {
            frames[topIndex].awaitingValue = false
            let key = frames[topIndex].key
            if frames.count == 1, let key, Self.allowedTopKeys.contains(key) {
                captureTarget = .topValue(key)
                stringBytes = [0x22]
            } else if frames.count == 2, frames[0].key == "payload", let key {
                if Self.allowedPayloadKeys.contains(key) {
                    captureTarget = .payloadValue(key)
                    stringBytes = [0x22]
                } else if key == "content", fields["payload.text_prefix"] == nil {
                    captureTarget = .payloadTextPrefix
                } else {
                    captureTarget = nil
                }
            } else if
                frames.count == 4,
                frames[0].key == "payload",
                frames[1].key == "content",
                !frames[2].isObject,
                let key {
                if key == "type" {
                    captureTarget = .payloadContentBlockType
                    stringBytes = [0x22]
                } else if key == "text", fields["payload.text_prefix"] == nil {
                    captureTarget = .payloadTextPrefix
                } else {
                    captureTarget = nil
                }
            } else {
                captureTarget = nil
            }
            return
        }

        captureTarget = nil
    }

    private mutating func consumeStringByte(_ byte: UInt8) {
        if unicodeDigits > 0 {
            guard (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte) else {
                invalid = true
                return
            }
            appendToStringIfNeeded(byte)
            unicodeDigits -= 1
            return
        }
        if escaped {
            guard [0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74, 0x75].contains(byte) else {
                invalid = true
                return
            }
            appendToStringIfNeeded(byte)
            if byte == 0x75 { // \uXXXX
                unicodeDigits = 4
            }
            escaped = false
            return
        }
        if byte == 0x5C { // '\'
            escaped = true
            prefixClosed = true
            appendToStringIfNeeded(byte)
            return
        }
        if byte < 0x20 {
            invalid = true
            return
        }
        if byte == 0x22 { // closing '"'
            inString = false
            finishString()
            return
        }
        appendToStringIfNeeded(byte)
    }

    private mutating func appendToStringIfNeeded(_ byte: UInt8) {
        guard let target = captureTarget else { return }
        switch target {
        case .untrackedKey:
            return
        case .payloadTextPrefix:
            if !prefixClosed, prefixBytes.count < Self.maxTextPrefixBytes, byte >= 0x20, byte < 0x80 {
                prefixBytes.append(byte)
            } else {
                prefixClosed = true
            }
        case .frameKey,
             .topValue,
             .payloadValue,
             .payloadContentBlockType:
            guard !stringOverflowed else { return }
            if stringBytes.count >= Self.maxCapturedStringBytes {
                stringOverflowed = true
                return
            }
            stringBytes.append(byte)
        }
    }

    private mutating func finishString() {
        defer {
            captureTarget = nil
            stringBytes.removeAll(keepingCapacity: true)
            prefixBytes.removeAll(keepingCapacity: true)
        }
        guard let target = captureTarget else { return }
        switch target {
        case .untrackedKey:
            if !frames.isEmpty {
                frames[frames.count - 1].awaitingColon = true
                frames[frames.count - 1].key = nil
            }
        case .frameKey:
            let topIndex = frames.count - 1
            frames[topIndex].awaitingColon = true
            if !stringOverflowed {
                stringBytes.append(0x22)
                if let decoded = try? JSONDecoder().decode(String.self, from: Data(stringBytes)) {
                    frames[topIndex].key = decoded
                } else {
                    invalid = true
                }
            } else {
                frames[topIndex].key = nil
            }
        case let .topValue(key):
            guard !stringOverflowed else { return }
            stringBytes.append(0x22)
            if let decoded = try? JSONDecoder().decode(String.self, from: Data(stringBytes)) {
                fields[key] = decoded
            } else {
                invalid = true
            }
        case let .payloadValue(key):
            guard !stringOverflowed else { return }
            stringBytes.append(0x22)
            if let decoded = try? JSONDecoder().decode(String.self, from: Data(stringBytes)) {
                fields["payload.\(key)"] = decoded
            } else {
                invalid = true
            }
        case .payloadContentBlockType:
            guard !stringOverflowed else { return }
            stringBytes.append(0x22)
            if let decoded = try? JSONDecoder().decode(String.self, from: Data(stringBytes)) {
                if decoded == "input_image" {
                    fields["payload.has_image"] = "true"
                }
            } else {
                invalid = true
            }
        case .payloadTextPrefix:
            if !prefixBytes.isEmpty {
                fields["payload.text_prefix"] = String(decoding: prefixBytes, as: UTF8.self)
            }
        }
    }

    private mutating func finishPrimitive() {
        capturingPrimitive = false
        if let key = primitiveTargetKey {
            let literal = String(decoding: primitiveBytes, as: UTF8.self)
            if literal == "true" || literal == "false" {
                fields[key] = literal
            }
            primitiveTargetKey = nil
        }
        primitiveBytes.removeAll(keepingCapacity: true)
    }

    private func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }
}
