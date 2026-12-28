import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Encodes project paths using Claude Code's exact `projects/` folder naming:
/// 1. Resolve symlinks (`resolvingSymlinksInPath()`).
/// 2. Replace every Unicode scalar outside ASCII `A-Za-z0-9` with `-`.
/// 3. If the sanitized name exceeds 200 characters, truncate to 200 characters
///    and append `-` plus the base-36 unsigned magnitude of the JavaScript
///    32-bit signed UTF-16 hash of the resolved path (`((h << 5) - h + c) | 0`).
public enum ClaudeProjectPathEncoder {
    private static let maxUnHashedLength = 200

    public static func encode(_ path: String) -> String {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return encodeResolvedPath(resolved)
    }

    public static func encodeResolvedPath(_ resolvedPath: String) -> String {
        var sanitized = String()
        sanitized.reserveCapacity(min(resolvedPath.count, maxUnHashedLength))
        for scalar in resolvedPath.unicodeScalars {
            let v = scalar.value
            let isASCIIAlnum = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
            sanitized.append(isASCIIAlnum ? Character(scalar) : "-")
        }
        guard sanitized.count > maxUnHashedLength else {
            return sanitized
        }
        var hash: Int32 = 0
        for unit in resolvedPath.utf16 {
            hash = ((hash &<< 5) &- hash &+ Int32(unit))
        }
        let suffix = String(abs(Int64(hash)), radix: 36)
        return String(sanitized.prefix(maxUnHashedLength)) + "-" + suffix
    }
}

public struct ClaudeForkCloneRequest: Sendable, Equatable {
    public let sourceSessionID: String
    public let sourceFilePath: String
    public let targetConfigRoot: String
    public let projectPath: String
    public let sourceWorkingDirectory: String?

    public init(
        sourceSessionID: String,
        sourceFilePath: String,
        targetConfigRoot: String,
        projectPath: String,
        sourceWorkingDirectory: String? = nil
    ) {
        self.sourceSessionID = sourceSessionID
        self.sourceFilePath = sourceFilePath
        self.targetConfigRoot = targetConfigRoot
        self.projectPath = projectPath
        self.sourceWorkingDirectory = sourceWorkingDirectory
    }
}

@DependencyClient
struct ClaudeForkCloneClient: Sendable {
    var cloneSession: @Sendable (_ request: ClaudeForkCloneRequest) async throws -> String
}

extension ClaudeForkCloneClient: DependencyKey {
    static let liveValue = Self(cloneSession: { request in
        try await Task.detached(priority: .userInitiated) {
            try ClaudeCrossAccountForkCloner.clone(request)
        }.value
    })
}

enum ClaudeCrossAccountForkCloner {
    static func clone(
        _ request: ClaudeForkCloneRequest,
        newSessionID: String = UUID().uuidString.lowercased(),
        beforeCompanionCopy: (() throws -> Void)? = nil
    ) throws -> String {
        let fm = FileManager.default
        let sourceFileURL = URL(fileURLWithPath: request.sourceFilePath).resolvingSymlinksInPath()
        let sourceProjectDir = sourceFileURL.deletingLastPathComponent()

        guard fm.fileExists(atPath: sourceFileURL.path),
              let sourceHandle = FileHandle(forReadingAtPath: sourceFileURL.path) else {
            throw AgentForkError("Could not read the source Claude Code transcript.")
        }
        defer { try? sourceHandle.close() }

        let targetRootURL = URL(fileURLWithPath: request.targetConfigRoot).resolvingSymlinksInPath()
        let encodedTargetDirName = resolveTargetProjectDirectoryName(
            sourceProjectDirName: sourceProjectDir.lastPathComponent,
            projectPath: request.projectPath,
            sourceWorkingDirectory: request.sourceWorkingDirectory
        )
        let targetProjectsRoot = targetRootURL.appendingPathComponent("projects", isDirectory: true)
        let targetProjectDir = targetProjectsRoot.appendingPathComponent(encodedTargetDirName, isDirectory: true)
        let targetProjectDirExisted = (try? fm.attributesOfItem(atPath: targetProjectDir.path)) != nil

        try ensureContainedTargetDirectory(
            targetProjectsRoot: targetProjectsRoot,
            targetProjectDir: targetProjectDir,
            targetRootURL: targetRootURL,
            sourceProjectDir: sourceProjectDir
        )

        let tempFileURL = targetProjectDir.appendingPathComponent(".fork-\(newSessionID).jsonl.tmp")
        let finalFileURL = targetProjectDir.appendingPathComponent("\(newSessionID).jsonl")
        let tempCompanionURL = targetProjectDir.appendingPathComponent(".fork-\(newSessionID).dir.tmp", isDirectory: true)
        let finalCompanionURL = targetProjectDir.appendingPathComponent(newSessionID, isDirectory: true)
        let forkPaths = [tempFileURL, finalFileURL, tempCompanionURL, finalCompanionURL]
        for pathURL in forkPaths where (try? fm.attributesOfItem(atPath: pathURL.path)) != nil {
            throw AgentForkError("Refusing to overwrite an existing Claude Code session path in the target account.")
        }

        var committed = false
        defer {
            if !committed {
                try? fm.removeItem(at: tempFileURL)
                try? fm.removeItem(at: finalFileURL)
                try? fm.removeItem(at: tempCompanionURL)
                try? fm.removeItem(at: finalCompanionURL)
                if !targetProjectDirExisted {
                    // R10: Atomic `rmdir` fails safely with ENOTEMPTY if a concurrent
                    // Fork wrote into the newly created shared project directory.
                    _ = rmdir(targetProjectDir.path)
                }
            }
        }

        // Stream-rewrite transcript directly to temp file with 0600 permissions
        // to avoid holding 2-3x transcript bytes in memory or re-serializing via JSONSerialization.
        guard fm.createFile(atPath: tempFileURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw AgentForkError("Could not create the target Claude Code transcript file.")
        }
        let outHandle = try FileHandle(forWritingTo: tempFileURL)
        do {
            try rewriteJSONLStream(
                from: sourceHandle,
                to: outHandle,
                fromSessionID: request.sourceSessionID,
                toSessionID: newSessionID,
                requireNonEmpty: true
            )
            try outHandle.close()
        } catch {
            try? outHandle.close()
            throw error
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempFileURL.path)

        // Clone optional companion `<sourceSessionID>/` directory (subagents / tool-results)
        // if present alongside the source transcript.
        let sourceCompanionURL = sourceProjectDir.appendingPathComponent(request.sourceSessionID, isDirectory: true)
        var hasCompanion = false
        if let attrs = try? fm.attributesOfItem(atPath: sourceCompanionURL.path),
           let fileType = attrs[.type] as? FileAttributeType,
           fileType == .typeDirectory {
            let resolvedCompanion = sourceCompanionURL.resolvingSymlinksInPath()
            let resolvedParentPrefix = sourceProjectDir.resolvingSymlinksInPath().path + "/"
            guard resolvedCompanion.path.hasPrefix(resolvedParentPrefix) else {
                throw AgentForkError("The source Claude Code session companion directory points outside its project folder.")
            }
            if let beforeCompanionCopy {
                try beforeCompanionCopy()
            }
            try copyCompanionDirectory(
                from: resolvedCompanion,
                to: tempCompanionURL,
                fromSessionID: request.sourceSessionID,
                toSessionID: newSessionID
            )
            hasCompanion = true
        }

        // Commit companion dir first, then final transcript so if companion move fails
        // the transcript is never visible as an incomplete session.
        if hasCompanion {
            try fm.moveItem(at: tempCompanionURL, to: finalCompanionURL)
        }
        try fm.moveItem(at: tempFileURL, to: finalFileURL)
        committed = true
        return newSessionID
    }

    private static func ensureContainedTargetDirectory(
        targetProjectsRoot: URL,
        targetProjectDir: URL,
        targetRootURL: URL,
        sourceProjectDir: URL
    ) throws {
        let fm = FileManager.default
        let resolvedTargetRoot = targetRootURL.resolvingSymlinksInPath().path
        let targetPrefix = resolvedTargetRoot.hasSuffix("/") ? resolvedTargetRoot : resolvedTargetRoot + "/"
        let resolvedSourceProject = sourceProjectDir.resolvingSymlinksInPath().path
        let resolvedSourceParent = sourceProjectDir.deletingLastPathComponent().resolvingSymlinksInPath().path

        func validateExisting(_ candidate: URL, label: String) throws {
            guard let attrs = try? fm.attributesOfItem(atPath: candidate.path) else { return }
            let fileType = attrs[.type] as? FileAttributeType
            if fileType == .typeSymbolicLink {
                throw AgentForkError("Refusing to write into symlinked Claude Code target \(label).")
            }
            guard fileType == .typeDirectory else {
                throw AgentForkError("Expected Claude Code target \(label) to be a directory.")
            }
            let resolved = candidate.resolvingSymlinksInPath().path
            guard resolved.hasPrefix(targetPrefix) else {
                throw AgentForkError("Claude Code target \(label) resolves outside the target account directory.")
            }
            guard resolved != resolvedSourceProject && resolved != resolvedSourceParent else {
                throw AgentForkError("Claude Code target \(label) overlaps the source account directory.")
            }
        }

        try validateExisting(targetProjectsRoot, label: "projects directory")
        try validateExisting(targetProjectDir, label: "project history directory")

        try fm.createDirectory(
            at: targetProjectDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        try validateExisting(targetProjectsRoot, label: "projects directory")
        try validateExisting(targetProjectDir, label: "project history directory")
        let finalResolved = targetProjectDir.resolvingSymlinksInPath().path
        let sourcePrefix = resolvedSourceProject.hasSuffix("/") ? resolvedSourceProject : resolvedSourceProject + "/"
        guard finalResolved.hasPrefix(targetPrefix),
              finalResolved != resolvedSourceProject,
              !finalResolved.hasPrefix(sourcePrefix) else {
            throw AgentForkError("Claude Code target project directory resolves outside the isolated target account root.")
        }
    }

    static func resolveTargetProjectDirectoryName(
        sourceProjectDirName: String,
        projectPath: String,
        sourceWorkingDirectory: String?
    ) -> String {
        if let sourceWorkingDirectory, !sourceWorkingDirectory.isEmpty {
            let resolvedSource = URL(fileURLWithPath: sourceWorkingDirectory).resolvingSymlinksInPath().path
            let resolvedTarget = URL(fileURLWithPath: projectPath).resolvingSymlinksInPath().path
            if resolvedSource == resolvedTarget {
                return sourceProjectDirName
            }
        }
        let encoded = ClaudeProjectPathEncoder.encode(projectPath)
        if encoded == sourceProjectDirName {
            return sourceProjectDirName
        }
        return encoded
    }

    /// Rewrites top-level `"sessionId"` matching `fromSessionID` to `toSessionID`.
    /// Tolerates a single incomplete trailing line when the live source session is
    /// mid-append (no trailing newline), while rejecting corrupted non-final lines.
    static func rewriteJSONLTranscript(
        _ data: Data,
        fromSessionID: String,
        toSessionID: String,
        requireNonEmpty: Bool
    ) throws -> Data {
        var output = Data()
        output.reserveCapacity(data.count)
        let context = JSONLRewriteContext(fromSessionID: fromSessionID, toSessionID: toSessionID)
        var counts = JSONLRewriteCounts()

        var cursor = data.startIndex
        while cursor < data.endIndex {
            if let nl = data[cursor...].firstIndex(of: 0x0A) {
                try processJSONLLine(
                    data[cursor..<nl],
                    isTrailingWithoutNewline: false,
                    context: context,
                    counts: &counts,
                    into: &output
                )
                cursor = data.index(after: nl)
            } else {
                try processJSONLLine(
                    data[cursor..<data.endIndex],
                    isTrailingWithoutNewline: true,
                    context: context,
                    counts: &counts,
                    into: &output
                )
                break
            }
        }

        try validateRewriteCounts(counts, requireNonEmpty: requireNonEmpty)
        return output
    }

    private static func rewriteJSONLStream(
        from inHandle: FileHandle,
        to outHandle: FileHandle,
        fromSessionID: String,
        toSessionID: String,
        requireNonEmpty: Bool
    ) throws {
        let context = JSONLRewriteContext(fromSessionID: fromSessionID, toSessionID: toSessionID)
        var counts = JSONLRewriteCounts()
        let readChunkSize = 256 * 1_024
        let writeFlushThreshold = 512 * 1_024
        var readBuffer = Data()
        readBuffer.reserveCapacity(readChunkSize * 2)
        var writeBuffer = Data()
        writeBuffer.reserveCapacity(writeFlushThreshold + 64 * 1_024)
        // R12: Track already-scanned offset so multi-chunk single lines stay O(N).
        var scanOffset = 0

        while true {
            let chunk = try inHandle.read(upToCount: readChunkSize) ?? Data()
            if chunk.isEmpty {
                if !readBuffer.isEmpty {
                    try processJSONLLine(
                        readBuffer[readBuffer.startIndex..<readBuffer.endIndex],
                        isTrailingWithoutNewline: true,
                        context: context,
                        counts: &counts,
                        into: &writeBuffer
                    )
                }
                break
            }
            readBuffer.append(chunk)
            var cursor = readBuffer.startIndex
            var searchStart = readBuffer.index(readBuffer.startIndex, offsetBy: scanOffset)
            while let nl = readBuffer[searchStart...].firstIndex(of: 0x0A) {
                try processJSONLLine(
                    readBuffer[cursor..<nl],
                    isTrailingWithoutNewline: false,
                    context: context,
                    counts: &counts,
                    into: &writeBuffer
                )
                cursor = readBuffer.index(after: nl)
                searchStart = cursor
                if writeBuffer.count >= writeFlushThreshold {
                    try outHandle.write(contentsOf: writeBuffer)
                    writeBuffer.removeAll(keepingCapacity: true)
                }
            }
            if cursor > readBuffer.startIndex {
                if cursor == readBuffer.endIndex {
                    readBuffer.removeAll(keepingCapacity: true)
                } else {
                    readBuffer.removeSubrange(readBuffer.startIndex..<cursor)
                }
            }
            scanOffset = readBuffer.count
        }

        if !writeBuffer.isEmpty {
            try outHandle.write(contentsOf: writeBuffer)
            writeBuffer.removeAll(keepingCapacity: false)
        }
        try validateRewriteCounts(counts, requireNonEmpty: requireNonEmpty)
    }

    private struct JSONLRewriteCounts {
        var validRecordCount = 0
        var matchedSessionRecordCount = 0
    }

    private struct JSONLRewriteContext {
        let fromSessionID: String
        let toSessionID: String
        let fromLowerASCII: [UInt8]?
        let toRawJSONBytes: [UInt8]?

        init(fromSessionID: String, toSessionID: String) {
            self.fromSessionID = fromSessionID
            self.toSessionID = toSessionID
            let fromBytes = Array(fromSessionID.utf8)
            if fromBytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F && $0 != 0x22 && $0 != 0x5C }) {
                self.fromLowerASCII = fromBytes.map { ($0 >= 0x41 && $0 <= 0x5A) ? ($0 + 32) : $0 }
            } else {
                self.fromLowerASCII = nil
            }
            let toBytes = Array(toSessionID.utf8)
            if toBytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F && $0 != 0x22 && $0 != 0x5C }) {
                self.toRawJSONBytes = toBytes
            } else {
                self.toRawJSONBytes = nil
            }
        }
    }

    private enum FastJSONScanResult {
        case valid(sessionIDValueRange: Range<Int>?)
        case invalidJSON
        case fallbackToFoundation
    }

    private static let sessionIDKeyBytes: [UInt8] = Array("sessionId".utf8)

    private static func validateRewriteCounts(_ counts: JSONLRewriteCounts, requireNonEmpty: Bool) throws {
        if requireNonEmpty {
            guard counts.validRecordCount > 0 else {
                throw AgentForkError("The source Claude Code transcript has no valid conversation records to fork.")
            }
            guard counts.matchedSessionRecordCount > 0 else {
                throw AgentForkError("The source Claude Code transcript does not contain any records belonging to the source session.")
            }
        }
    }

    private static func processJSONLLine(
        _ rawSlice: Data.SubSequence,
        isTrailingWithoutNewline: Bool,
        context: JSONLRewriteContext,
        counts: inout JSONLRewriteCounts,
        into output: inout Data
    ) throws {
        var end = rawSlice.endIndex
        if end > rawSlice.startIndex, rawSlice[rawSlice.index(before: end)] == 0x0D {
            end = rawSlice.index(before: end)
        }
        let lineSlice = rawSlice[rawSlice.startIndex..<end]
        let isBlankLine = lineSlice.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
        if isBlankLine {
            return
        }

        // Strict RFC 3629 UTF-8 validation directly over the line bytes (zero allocation).
        let utf8Valid = lineSlice.withUnsafeBytes { raw -> Bool in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return true }
            return isValidUTF8(ptr, count: raw.count)
        }
        guard utf8Valid else {
            if isTrailingWithoutNewline {
                return
            }
            throw AgentForkError("The source Claude Code transcript contains invalid UTF-8 bytes and cannot be forked safely.")
        }

        if let fromLower = context.fromLowerASCII, let toRaw = context.toRawJSONBytes {
            let scanResult = lineSlice.withUnsafeBytes { raw -> FastJSONScanResult in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return .invalidJSON }
                return scanRFC8259Line(ptr, count: raw.count)
            }
            switch scanResult {
            case let .valid(valueRange):
                counts.validRecordCount += 1
                if let range = valueRange {
                    let matches = lineSlice.withUnsafeBytes { raw -> Bool in
                        guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                        let len = range.upperBound - range.lowerBound
                        guard len == fromLower.count else { return false }
                        for i in 0..<len {
                            let b = ptr[range.lowerBound + i]
                            let lower = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
                            if lower != fromLower[i] { return false }
                        }
                        return true
                    }
                    if matches {
                        counts.matchedSessionRecordCount += 1
                        let start = lineSlice.startIndex
                        output.append(lineSlice[start..<lineSlice.index(start, offsetBy: range.lowerBound)])
                        output.append(contentsOf: toRaw)
                        output.append(lineSlice[lineSlice.index(start, offsetBy: range.upperBound)..<lineSlice.endIndex])
                        output.append(0x0A)
                        return
                    }
                }
                output.append(lineSlice)
                output.append(0x0A)
                return
            case .invalidJSON:
                if isTrailingWithoutNewline {
                    return
                }
                throw AgentForkError("The source Claude Code transcript contains a corrupted JSON record and cannot be forked safely.")
            case .fallbackToFoundation:
                break
            }
        }

        // Fallback path for escaped top-level keys, escaped/duplicate `sessionId`,
        // `\u` surrogate edge cases, or non-ASCII session IDs.
        try autoreleasepool {
            let lineData = Data(lineSlice)
            let parsedObject: Any
            do {
                parsedObject = try JSONSerialization.jsonObject(with: lineData)
            } catch {
                if isTrailingWithoutNewline {
                    return
                }
                throw AgentForkError("The source Claude Code transcript contains a corrupted JSON record and cannot be forked safely.")
            }

            counts.validRecordCount += 1
            if var dict = parsedObject as? [String: Any],
               let existingID = dict["sessionId"] as? String,
               existingID.caseInsensitiveCompare(context.fromSessionID) == .orderedSame {
                counts.matchedSessionRecordCount += 1
                dict["sessionId"] = context.toSessionID
                let rewritten = try JSONSerialization.data(
                    withJSONObject: dict,
                    options: [.withoutEscapingSlashes]
                )
                output.append(rewritten)
            } else {
                output.append(lineData)
            }
            output.append(0x0A)
        }
    }

    private static func isValidUTF8(_ bytes: UnsafePointer<UInt8>, count: Int) -> Bool {
        var i = 0
        while i < count {
            let b0 = bytes[i]
            if b0 < 0x80 {
                i += 1
                continue
            }
            if b0 >= 0xC2, b0 <= 0xDF {
                guard i + 1 < count, (bytes[i + 1] & 0xC0) == 0x80 else { return false }
                i += 2
            } else if b0 >= 0xE0, b0 <= 0xEF {
                guard i + 2 < count else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                if b0 == 0xE0, b1 < 0xA0 { return false } // overlong
                if b0 == 0xED, b1 >= 0xA0 { return false } // UTF-16 surrogates U+D800..U+DFFF
                i += 3
            } else if b0 >= 0xF0, b0 <= 0xF4 {
                guard i + 3 < count else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                let b3 = bytes[i + 3]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                if b0 == 0xF0, b1 < 0x90 { return false } // overlong
                if b0 == 0xF4, b1 > 0x8F { return false } // > U+10FFFF
                i += 4
            } else {
                return false
            }
        }
        return true
    }

    /// Strict single-pass RFC 8259 JSON validator that also captures the exact
    /// unescaped string byte range of a top-level `"sessionId"` property.
    /// Returns `.fallbackToFoundation` for any `\u` escape inside a top-level key
    /// or `"sessionId"` value, duplicate top-level `"sessionId"` keys, surrogate
    /// escapes, or extreme nesting so `JSONSerialization` remains the authority.
    private static func scanRFC8259Line(_ bytes: UnsafePointer<UInt8>, count: Int) -> FastJSONScanResult {
        var idx = 0
        var sessionIDRange: Range<Int>?
        var needsFallback = false

        func skipWS() {
            while idx < count {
                let b = bytes[idx]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    idx += 1
                } else {
                    break
                }
            }
        }

        @inline(__always)
        func isHexDigit(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }

        func hexValue(_ b: UInt8) -> UInt16 {
            if b >= 0x30 && b <= 0x39 { return UInt16(b - 0x30) }
            if b >= 0x41 && b <= 0x46 { return UInt16(b - 0x41 + 10) }
            return UInt16(b - 0x61 + 10)
        }

        // Returns (contentRange, hadEscape) or nil on invalid JSON string.
        func parseString() -> (range: Range<Int>, hadEscape: Bool)? {
            guard idx < count, bytes[idx] == 0x22 else { return nil }
            idx += 1
            let start = idx
            var hadEscape = false
            while idx < count {
                let b = bytes[idx]
                if b == 0x22 {
                    let end = idx
                    idx += 1
                    return (start..<end, hadEscape)
                }
                if b < 0x20 {
                    return nil
                }
                if b == 0x5C {
                    hadEscape = true
                    idx += 1
                    guard idx < count else { return nil }
                    let esc = bytes[idx]
                    switch esc {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                        idx += 1
                    case 0x75: // \uXXXX
                        guard idx + 4 < count else { return nil }
                        let h0 = bytes[idx + 1]
                        let h1 = bytes[idx + 2]
                        let h2 = bytes[idx + 3]
                        let h3 = bytes[idx + 4]
                        guard isHexDigit(h0), isHexDigit(h1), isHexDigit(h2), isHexDigit(h3) else {
                            return nil
                        }
                        let codeUnit = (hexValue(h0) << 12) | (hexValue(h1) << 8) | (hexValue(h2) << 4) | hexValue(h3)
                        idx += 5
                        if codeUnit >= 0xD800 && codeUnit <= 0xDFFF {
                            // Let Foundation handle UTF-16 surrogate pair semantics identically.
                            needsFallback = true
                        }
                    default:
                        return nil
                    }
                    continue
                }
                idx += 1
            }
            return nil
        }

        func parseNumber() -> Bool {
            if idx < count, bytes[idx] == 0x2D { // '-'
                idx += 1
            }
            guard idx < count else { return false }
            let first = bytes[idx]
            if first == 0x30 { // '0'
                idx += 1
            } else if first >= 0x31 && first <= 0x39 { // '1'..'9'
                idx += 1
                while idx < count, bytes[idx] >= 0x30 && bytes[idx] <= 0x39 {
                    idx += 1
                }
            } else {
                return false
            }
            if idx < count, bytes[idx] == 0x2E { // '.'
                idx += 1
                guard idx < count, bytes[idx] >= 0x30 && bytes[idx] <= 0x39 else { return false }
                while idx < count, bytes[idx] >= 0x30 && bytes[idx] <= 0x39 {
                    idx += 1
                }
            }
            if idx < count, bytes[idx] == 0x65 || bytes[idx] == 0x45 { // 'e' / 'E'
                idx += 1
                if idx < count, bytes[idx] == 0x2B || bytes[idx] == 0x2D {
                    idx += 1
                }
                guard idx < count, bytes[idx] >= 0x30 && bytes[idx] <= 0x39 else { return false }
                while idx < count, bytes[idx] >= 0x30 && bytes[idx] <= 0x39 {
                    idx += 1
                }
            }
            return true
        }

        func parseValue(depth: Int) -> Bool {
            if depth > 256 {
                needsFallback = true
                return false
            }
            skipWS()
            guard idx < count else { return false }
            switch bytes[idx] {
            case 0x7B: // '{'
                idx += 1
                skipWS()
                if idx < count, bytes[idx] == 0x7D {
                    idx += 1
                    return true
                }
                let isTopLevelObject = (depth == 0)
                while true {
                    skipWS()
                    guard let key = parseString() else { return false }
                    var isSessionIDKey = false
                    if isTopLevelObject {
                        if key.hadEscape {
                            needsFallback = true
                            return false
                        }
                        if key.range.count == sessionIDKeyBytes.count {
                            isSessionIDKey = sessionIDKeyBytes.withUnsafeBufferPointer { keyBuf in
                                memcmp(bytes.advanced(by: key.range.lowerBound), keyBuf.baseAddress, sessionIDKeyBytes.count) == 0
                            }
                        }
                    }
                    skipWS()
                    guard idx < count, bytes[idx] == 0x3A else { return false } // ':'
                    idx += 1
                    skipWS()
                    if isSessionIDKey {
                        if sessionIDRange != nil {
                            needsFallback = true
                            return false
                        }
                        if idx < count, bytes[idx] == 0x22 {
                            guard let val = parseString() else { return false }
                            if val.hadEscape {
                                needsFallback = true
                                return false
                            }
                            sessionIDRange = val.range
                        } else {
                            guard parseValue(depth: depth + 1) else { return false }
                        }
                    } else {
                        guard parseValue(depth: depth + 1) else { return false }
                    }
                    skipWS()
                    guard idx < count else { return false }
                    if bytes[idx] == 0x2C { // ','
                        idx += 1
                        continue
                    }
                    if bytes[idx] == 0x7D { // '}'
                        idx += 1
                        return true
                    }
                    return false
                }
            case 0x5B: // '['
                idx += 1
                skipWS()
                if idx < count, bytes[idx] == 0x5D {
                    idx += 1
                    return true
                }
                while true {
                    guard parseValue(depth: depth + 1) else { return false }
                    skipWS()
                    guard idx < count else { return false }
                    if bytes[idx] == 0x2C {
                        idx += 1
                        continue
                    }
                    if bytes[idx] == 0x5D {
                        idx += 1
                        return true
                    }
                    return false
                }
            case 0x22: // '"'
                return parseString() != nil
            case 0x74: // true
                guard idx + 4 <= count,
                      bytes[idx + 1] == 0x72, bytes[idx + 2] == 0x75, bytes[idx + 3] == 0x65 else { return false }
                idx += 4
                return true
            case 0x66: // false
                guard idx + 5 <= count,
                      bytes[idx + 1] == 0x61, bytes[idx + 2] == 0x6C, bytes[idx + 3] == 0x73, bytes[idx + 4] == 0x65 else { return false }
                idx += 5
                return true
            case 0x6E: // null
                guard idx + 4 <= count,
                      bytes[idx + 1] == 0x75, bytes[idx + 2] == 0x6C, bytes[idx + 3] == 0x6C else { return false }
                idx += 4
                return true
            case 0x2D, 0x30...0x39:
                return parseNumber()
            default:
                return false
            }
        }

        let ok = parseValue(depth: 0)
        if needsFallback {
            return .fallbackToFoundation
        }
        guard ok else { return .invalidJSON }
        skipWS()
        guard idx == count else { return .invalidJSON }
        return .valid(sessionIDValueRange: sessionIDRange)
    }

    private static func copyCompanionDirectory(
        from sourceDir: URL,
        to destinationDir: URL,
        fromSessionID: String,
        toSessionID: String
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: destinationDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let sourceRootPath = sourceDir.resolvingSymlinksInPath().path
        let sourcePrefix = sourceRootPath.hasSuffix("/") ? sourceRootPath : sourceRootPath + "/"
        var enumerationError: (any Error)?
        guard let enumerator = fm.enumerator(
            at: sourceDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw AgentForkError("Could not inspect the source Claude Code session companion directory.")
        }

        let resolvedDestinationRoot = destinationDir.resolvingSymlinksInPath().path
        let destinationPrefix = resolvedDestinationRoot.hasSuffix("/") ? resolvedDestinationRoot : resolvedDestinationRoot + "/"
        for case let itemURL as URL in enumerator {
            let values = try itemURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                let resolved = itemURL.resolvingSymlinksInPath()
                guard resolved.path.hasPrefix(sourcePrefix) else {
                    throw AgentForkError("Refusing to clone a symlink outside the source Claude Code session directory.")
                }
            }
            let itemPath = itemURL.resolvingSymlinksInPath().path
            guard itemPath.hasPrefix(sourcePrefix) else { continue }
            let relativePath = String(itemPath.dropFirst(sourcePrefix.count))
            let targetURL = destinationDir.appendingPathComponent(relativePath)
            let resolvedParent = targetURL.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard resolvedParent == resolvedDestinationRoot || resolvedParent.hasPrefix(destinationPrefix) else {
                throw AgentForkError("Refusing to write companion file outside the target Claude Code session directory.")
            }
            if values.isDirectory == true {
                try fm.createDirectory(
                    at: targetURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } else if values.isRegularFile == true {
                try fm.createDirectory(
                    at: targetURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                if itemURL.pathExtension.lowercased() == "jsonl" {
                    // R12: Stream companion `.jsonl` files too instead of loading entire files into memory.
                    guard let companionIn = FileHandle(forReadingAtPath: itemURL.path) else {
                        throw AgentForkError("Could not read source Claude Code companion transcript.")
                    }
                    defer { try? companionIn.close() }
                    guard fm.createFile(atPath: targetURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                        throw AgentForkError("Could not create target Claude Code companion transcript.")
                    }
                    let companionOut = try FileHandle(forWritingTo: targetURL)
                    do {
                        try rewriteJSONLStream(
                            from: companionIn,
                            to: companionOut,
                            fromSessionID: fromSessionID,
                            toSessionID: toSessionID,
                            requireNonEmpty: false
                        )
                        try companionOut.close()
                    } catch {
                        try? companionOut.close()
                        throw error
                    }
                } else {
                    try fm.copyItem(at: itemURL, to: targetURL)
                }
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
            }
        }
        if let enumerationError {
            throw AgentForkError("Could not copy the source Claude Code session companion directory: \(enumerationError.localizedDescription)")
        }
    }
}
