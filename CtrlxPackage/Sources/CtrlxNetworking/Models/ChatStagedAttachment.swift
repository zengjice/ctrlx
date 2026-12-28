import Foundation

public struct ChatStagedAttachment: Equatable, Hashable, Sendable {
    public let rawPath: String
    public let displayName: String
    public let isImage: Bool
    public let isTruncated: Bool

    public init(rawPath: String, displayName: String, isImage: Bool, isTruncated: Bool = false) {
        self.rawPath = rawPath
        self.displayName = displayName
        self.isImage = isImage
        self.isTruncated = isTruncated
    }
}

public enum ChatStagedAttachmentSegment: Equatable, Sendable {
    case text(String)
    case attachment(ChatStagedAttachment)
}

public enum ChatStagedAttachmentParser {
    public static let imageExtensions: Set = [
        "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif", "bmp", "svg",
    ]

    private static let shellEscapedCharacters: Set<Character> = [
        " ", "\t", "(", ")", "'", "\"", "$", "\\", "`", "!", ";",
        "&", "|", "*", "?", "[", "]", "<", ">", "#", "{", "}", "~",
    ]

    private static let truncatedTempPrefixes = [
        "/var/folders/",
        "/private/var/folders/",
        "/tmp/",
        "/private/tmp/",
    ]

    public struct Components: Equatable, Sendable {
        public let parentDirectoryPath: String
        public let directoryName: String
        public let filename: String
        public let isChatStaged: Bool
    }

    public static func isImageFilename(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return !ext.isEmpty && imageExtensions.contains(ext)
    }

    public static func displayName(for filename: String, isChatStaged: Bool) -> String {
        guard isChatStaged else { return filename }
        let scalars = filename.unicodeScalars
        guard let first = scalars.first, first >= "1", first <= "9" else { return filename }
        var index = scalars.startIndex
        while index < scalars.endIndex, scalars[index] >= "0", scalars[index] <= "9" {
            index = scalars.index(after: index)
        }
        guard index < scalars.endIndex, scalars[index] == "-" else { return filename }
        let afterDash = scalars.index(after: index)
        guard afterDash < scalars.endIndex else { return filename }
        return String(filename[afterDash...])
    }

    public static let maximumUploadFilenameBytes = 240

    public static func isValidFilename(_ filename: String) -> Bool {
        // POSIX NAME_MAX (255 bytes) covers 240-byte uploads plus `16-` chat prefix and terminal drop suffixes.
        guard !filename.isEmpty, filename.utf8.count <= 255, filename != ".", filename != ".." else { return false }
        guard !filename.contains("/"), !filename.contains("\0") else { return false }
        return !filename.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// Validates a user-selected attachment name before uploading to the Host, matching
    /// `AgentChatAttachmentStore` so invalid or >240-byte names fail locally before any side effects.
    public static func isValidUploadFilename(_ name: String) -> Bool {
        let rawName = (name as NSString).lastPathComponent
        guard !rawName.isEmpty, rawName.utf8.count <= maximumUploadFilenameBytes, rawName != ".", rawName != ".." else {
            return false
        }
        return !rawName.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    public static func isStrictUUID(_ value: String) -> Bool {
        guard value.utf8.count == 36 else { return false }
        return UUID(uuidString: value) != nil
    }

    /// Parses a single POSIX path into staged directory + filename components if and only if
    /// it matches `/.../ctrlx-drop-chat-<UUID>/<filename>` or `/.../ctrlx-drop-<UUID>/<filename>`.
    public static func components(for path: String) -> Components? {
        guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("\n"), !path.contains("\r") else { return nil }
        guard let lastSlash = path.lastIndex(of: "/") else { return nil }
        let filenameStart = path.index(after: lastSlash)
        let filename = String(path[filenameStart...])
        guard isValidFilename(filename) else { return nil }

        let dirPath = String(path[..<lastSlash])
        guard let dirSlash = dirPath.lastIndex(of: "/") else { return nil }
        let dirNameStart = dirPath.index(after: dirSlash)
        let dirName = String(dirPath[dirNameStart...])
        let parentDir = dirSlash == dirPath.startIndex ? "/" : String(dirPath[..<dirSlash])

        // Reject lexical traversal in ancestor path segments.
        let ancestorParts = parentDir.split(separator: "/")
        guard !ancestorParts.contains(".."), !ancestorParts.contains(".") else { return nil }

        if dirName.hasPrefix("ctrlx-drop-chat-") {
            let suffix = String(dirName.dropFirst("ctrlx-drop-chat-".count))
            guard isStrictUUID(suffix) else { return nil }
            return Components(parentDirectoryPath: parentDir, directoryName: dirName, filename: filename, isChatStaged: true)
        }
        if dirName.hasPrefix("ctrlx-drop-") {
            let suffix = String(dirName.dropFirst("ctrlx-drop-".count))
            guard isStrictUUID(suffix) else { return nil }
            return Components(parentDirectoryPath: parentDir, directoryName: dirName, filename: filename, isChatStaged: false)
        }
        return nil
    }

    public static func attachment(for path: String) -> ChatStagedAttachment? {
        guard let parts = components(for: path) else { return nil }
        return ChatStagedAttachment(
            rawPath: path,
            displayName: displayName(for: parts.filename, isChatStaged: parts.isChatStaged),
            isImage: isImageFilename(parts.filename),
            isTruncated: false
        )
    }

    /// Lexical check verifying a requested path targets a single file inside a staged
    /// drop subdirectory of `temporaryDirectory` (comparing both raw and symlink-resolved
    /// temporary directory paths for `/var` vs `/private/var`).
    public static func isAllowedStagedPath(_ path: String, temporaryDirectory: URL) -> Bool {
        guard let parts = components(for: path) else { return false }
        let rawTmp = temporaryDirectory.standardizedFileURL.path.trimmingTrailingSlashes()
        let canonicalTmp = temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path.trimmingTrailingSlashes()
        let parent = parts.parentDirectoryPath.trimmingTrailingSlashes()
        return parent == rawTmp || parent == canonicalTmp
    }

    public static func extractAttachments(from text: String, isTruncatedPreview: Bool = false) -> [ChatStagedAttachment] {
        parse(text, isTruncatedPreview: isTruncatedPreview).compactMap { segment in
            if case let .attachment(item) = segment, !item.isTruncated {
                return item
            }
            return nil
        }
    }

    public static func displayText(for text: String, isTruncatedPreview: Bool = false) -> String {
        let segments = parse(text, isTruncatedPreview: isTruncatedPreview)
        guard
            segments.contains(where: {
                if case .attachment = $0 {
                    return true
                }
                return false
            }) else {
            return text
        }
        var output = ""
        for segment in segments {
            switch segment {
            case let .text(chunk):
                output.append(chunk)
            case let .attachment(item):
                output.append("[\(item.displayName)]")
            }
        }
        return output
    }

    public static func parse(_ text: String, isTruncatedPreview: Bool = false) -> [ChatStagedAttachmentSegment] {
        guard !text.isEmpty else { return [] }
        let lines = splitLinesPreservingEndings(text)
        var result: [ChatStagedAttachmentSegment] = []
        var plainBuffer = ""
        var fence: (character: Character, length: Int)?

        func flushPlain(atEndOfText: Bool) {
            guard !plainBuffer.isEmpty else { return }
            appendParsedPlain(plainBuffer, isTruncatedTail: isTruncatedPreview && atEndOfText, atEndOfText: atEndOfText, into: &result)
            plainBuffer = ""
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            let nextFence = updatedFence(line: line, current: fence)
            if fence != nil || nextFence != nil {
                flushPlain(atEndOfText: false)
                appendText(line, into: &result)
                fence = nextFence
                index += 1
                continue
            }
            if let skillEnd = matchSkillBlock(lines: lines, start: index, allowTruncated: isTruncatedPreview) {
                flushPlain(atEndOfText: false)
                let block = lines[index...skillEnd].joined()
                appendText(block, into: &result)
                index = skillEnd + 1
                continue
            }
            plainBuffer.append(line)
            index += 1
        }
        flushPlain(atEndOfText: true)
        return result
    }

    private static func splitLinesPreservingEndings(_ text: String) -> [String] {
        var lines: [String] = []
        var lineStart = text.startIndex
        var cursor = text.startIndex
        while cursor < text.endIndex {
            if text[cursor] == "\n" {
                let next = text.index(after: cursor)
                lines.append(String(text[lineStart..<next]))
                lineStart = next
                cursor = next
            } else {
                cursor = text.index(after: cursor)
            }
        }
        if lineStart < text.endIndex {
            lines.append(String(text[lineStart..<text.endIndex]))
        }
        return lines
    }

    private static func updatedFence(line: String, current: (character: Character, length: Int)?) -> (character: Character, length: Int)? {
        let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        var cursor = trimmed.startIndex
        var spaces = 0
        while cursor < trimmed.endIndex, trimmed[cursor] == " ", spaces < 3 {
            spaces += 1
            cursor = trimmed.index(after: cursor)
        }
        guard cursor < trimmed.endIndex, trimmed[cursor] == "`" || trimmed[cursor] == "~" else {
            return current
        }
        let marker = trimmed[cursor]
        var count = 0
        while cursor < trimmed.endIndex, trimmed[cursor] == marker {
            count += 1
            cursor = trimmed.index(after: cursor)
        }
        guard count >= 3 else { return current }
        let trailing = trimmed[cursor...].trimmingCharacters(in: .whitespaces)
        if let current {
            if marker == current.character, count >= current.length, trailing.isEmpty {
                return nil
            }
            return current
        }
        return (marker, count)
    }

    private static func matchSkillBlock(lines: [String], start: Int, allowTruncated: Bool) -> Int? {
        guard isTagLine(lines[start], tag: "<skill>") else { return nil }
        guard start + 2 < lines.count else { return nil }
        guard
            hasSingleLineTag(lines[start + 1], open: "<name>", close: "</name>"),
            hasSingleLineTag(lines[start + 2], open: "<path>", close: "</path>") else { return nil }
        var end = start + 3
        var bodyFence: (character: Character, length: Int)?
        while end < lines.count {
            if bodyFence == nil, isTagLine(lines[end], tag: "</skill>") {
                return end
            }
            bodyFence = updatedFence(line: lines[end], current: bodyFence)
            end += 1
        }
        return allowTruncated ? lines.count - 1 : nil
    }

    private static func isTagLine(_ line: String, tag: String) -> Bool {
        let stripped = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        return stripped == tag && line.hasPrefix(tag)
    }

    private static func hasSingleLineTag(_ line: String, open: String, close: String) -> Bool {
        let stripped = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        guard stripped.hasPrefix(open), stripped.hasSuffix(close) else { return false }
        let inner = stripped.dropFirst(open.count).dropLast(close.count)
        return !inner.trimmingCharacters(in: .whitespaces).isEmpty && !inner.contains("<") && !inner.contains(">")
    }

    private static func appendText(_ text: String, into segments: inout [ChatStagedAttachmentSegment]) {
        guard !text.isEmpty else { return }
        if case let .text(existing) = segments.last {
            segments[segments.count - 1] = .text(existing + text)
        } else {
            segments.append(.text(text))
        }
    }

    private static func isWhitespace(_ character: Character) -> Bool {
        character == " " || character == "\t" || character == "\n" || character == "\r"
    }

    private static func appendParsedPlain(
        _ text: String,
        isTruncatedTail: Bool,
        atEndOfText: Bool,
        into segments: inout [ChatStagedAttachmentSegment]
    ) {
        var cursor = text.startIndex
        var literalStart = cursor

        func flushLiteral(upTo end: String.Index) {
            if literalStart < end {
                appendText(String(text[literalStart..<end]), into: &segments)
            }
        }

        while cursor < text.endIndex {
            let ch = text[cursor]

            // Skip inline backtick code spans verbatim.
            if ch == "`" {
                var tickEnd = cursor
                while tickEnd < text.endIndex, text[tickEnd] == "`" {
                    tickEnd = text.index(after: tickEnd)
                }
                let runLength = text.distance(from: cursor, to: tickEnd)
                if let closingEnd = findClosingBackticks(in: text, from: tickEnd, length: runLength) {
                    cursor = closingEnd
                    continue
                }
                cursor = tickEnd
                continue
            }

            // Format 1 (or angle-bracketed Format 2): </.../ctrlx-drop-(chat-)?<UUID>/<file>>
            if ch == "<" {
                let pathStart = text.index(after: cursor)
                if pathStart < text.endIndex, text[pathStart] == "/" {
                    var scan = pathStart
                    var closedAt: String.Index?
                    while scan < text.endIndex {
                        let c = text[scan]
                        if c == ">" {
                            closedAt = scan
                            break
                        }
                        if c == "\n" || c == "\r" {
                            break
                        }
                        if c == "<" {
                            let next = text.index(after: scan)
                            if next < text.endIndex, text[next] == "/" {
                                break
                            }
                        }
                        scan = text.index(after: scan)
                    }
                    if var chosenClose = closedAt {
                        // Legacy/old-Host filenames containing `>` inside `<path>` (e.g. `1-A>B.png>` or `1-A> B.png>`):
                        // only extend past the first `>` when the initial segment has no file extension yet,
                        // never cross `<` or `/`, and require the outer `>` to sit at a true closing boundary
                        // with a file-extension filename so adjacent prose (`，若x>0`) or `<repo:...>` is never swallowed (P2-6).
                        let firstCandidate = String(text[pathStart..<chosenClose])
                        if let firstParts = components(for: firstCandidate), !hasFileExtension(firstParts.filename) {
                            var lookahead = text.index(after: chosenClose)
                            var extendedClose: String.Index?
                            while lookahead < text.endIndex {
                                let c = text[lookahead]
                                if c == "\n" || c == "\r" || c == "<" || c == "/" {
                                    break
                                }
                                if c == ">", isAngleCloseBoundary(in: text, after: lookahead) {
                                    let candidate = String(text[pathStart..<lookahead])
                                    if let parts = components(for: candidate), hasFileExtension(parts.filename) {
                                        extendedClose = lookahead
                                    }
                                }
                                lookahead = text.index(after: lookahead)
                            }
                            if let extendedClose {
                                chosenClose = extendedClose
                            }
                        }
                        let candidate = String(text[pathStart..<chosenClose])
                        if let parsed = attachment(for: candidate) {
                            flushLiteral(upTo: cursor)
                            segments.append(.attachment(parsed))
                            cursor = text.index(after: chosenClose)
                            literalStart = cursor
                            continue
                        }
                    } else if atEndOfText, scan == text.endIndex, isTruncatedTail {
                        let candidate = String(text[pathStart..<text.endIndex])
                        if let truncated = truncatedAttachment(for: candidate, isBracketed: true, isTruncatedPreview: isTruncatedTail) {
                            flushLiteral(upTo: cursor)
                            segments.append(.attachment(truncated))
                            cursor = text.endIndex
                            literalStart = cursor
                            break
                        }
                    }
                }
                cursor = text.index(after: cursor)
                continue
            }

            // Format 2: bare /.../ctrlx-drop-<UUID>/<file> at start or whitespace boundary
            if ch == "/", cursor == text.startIndex || isWhitespace(text[text.index(before: cursor)]) {
                let (unescaped, tokenEnd) = consumeShellEscapedToken(in: text, from: cursor)
                if atEndOfText, tokenEnd == text.endIndex, isTruncatedTail {
                    // Without a closing delimiter, a bare path reaching the exact truncation boundary
                    // may be a cut prefix (e.g. `photo.jpg.txt` -> `photo.jpg`); keep it as a non-loading
                    // placeholder until full text loads (P2-1).
                    if let truncated = truncatedAttachment(for: unescaped, isBracketed: false, isTruncatedPreview: true) {
                        flushLiteral(upTo: cursor)
                        segments.append(.attachment(truncated))
                        cursor = tokenEnd
                        literalStart = cursor
                        break
                    }
                } else if let parsed = attachment(for: unescaped) {
                    flushLiteral(upTo: cursor)
                    segments.append(.attachment(parsed))
                    cursor = tokenEnd
                    literalStart = cursor
                    continue
                }
                cursor = tokenEnd
                continue
            }

            cursor = text.index(after: cursor)
        }
        flushLiteral(upTo: text.endIndex)
    }

    private static func findClosingBackticks(in text: String, from start: String.Index, length: Int) -> String.Index? {
        var cursor = start
        while cursor < text.endIndex {
            if text[cursor] == "`" {
                var end = cursor
                while end < text.endIndex, text[end] == "`" {
                    end = text.index(after: end)
                }
                if text.distance(from: cursor, to: end) == length {
                    return end
                }
                cursor = end
            } else {
                cursor = text.index(after: cursor)
            }
        }
        return nil
    }

    private static func consumeShellEscapedToken(in text: String, from start: String.Index) -> (unescaped: String, end: String.Index) {
        var out = ""
        var cursor = start
        while cursor < text.endIndex {
            let ch = text[cursor]
            if isWhitespace(ch) {
                break
            }
            if ch == "\\" {
                let next = text.index(after: cursor)
                if next < text.endIndex, shellEscapedCharacters.contains(text[next]) {
                    out.append(text[next])
                    cursor = text.index(after: next)
                    continue
                }
            }
            out.append(ch)
            cursor = text.index(after: cursor)
        }
        return (out, cursor)
    }

    private static func hasFileExtension(_ filename: String) -> Bool {
        guard let dot = filename.lastIndex(of: "."), dot > filename.startIndex else { return false }
        let ext = filename[filename.index(after: dot)...]
        guard (1...10).contains(ext.count) else { return false }
        return ext.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
        }
    }

    private static func isAngleCloseBoundary(in text: String, after closeIndex: String.Index) -> Bool {
        let next = text.index(after: closeIndex)
        guard next < text.endIndex else { return true }
        let ch = text[next]
        if isWhitespace(ch) {
            return true
        }
        if ch == "<" {
            let afterLT = text.index(after: next)
            return afterLT < text.endIndex && text[afterLT] == "/"
        }
        return false
    }

    private static func hasTraversalSegments(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    private static func matchesTruncatedTempDirectory(_ candidate: String, isBracketed: Bool) -> Bool {
        // Bracketed Chat `<path>` truncated right inside the temp root prefix (e.g. `</var/f`, `</tmp/`).
        if isBracketed, candidate.count >= 5 {
            if truncatedTempPrefixes.contains(where: { $0.hasPrefix(candidate) }) {
                return true
            }
        }
        // macOS per-user temp directory layout: `/(private/)?var/folders/<bucket>/<hash>/T/<optional ctrlx-drop...>`
        for prefix in ["/var/folders/", "/private/var/folders/"] where candidate.hasPrefix(prefix) {
            let rest = String(candidate.dropFirst(prefix.count))
            let trailingSlash = rest.hasSuffix("/")
            let parts = rest.split(separator: "/").map(String.init)
            switch parts.count {
            case 0,
                 1,
                 2:
                return true
            case 3:
                return parts[2] == "T"
            case 4:
                return parts[2] == "T" && !trailingSlash && "ctrlx-drop-chat-".hasPrefix(parts[3])
            default:
                return false
            }
        }
        // Generic `/tmp/` or `/private/tmp/` temp directory truncated before `ctrlx-drop-` finishes.
        for prefix in ["/tmp/", "/private/tmp/"] where candidate.hasPrefix(prefix) {
            let rest = String(candidate.dropFirst(prefix.count))
            guard !rest.contains("/") else { return false }
            if rest.isEmpty {
                return isBracketed
            }
            let minLen = isBracketed ? 1 : 5
            return rest.count >= minLen && "ctrlx-drop-chat-".hasPrefix(rest)
        }
        return false
    }

    private static func truncatedAttachment(for candidate: String, isBracketed: Bool, isTruncatedPreview: Bool) -> ChatStagedAttachment? {
        guard
            isTruncatedPreview,
            candidate.hasPrefix("/"),
            !candidate.contains("\0"),
            !candidate.contains("\n"),
            !candidate.contains("\r"),
            !candidate.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        if let markerRange = candidate.range(of: "/ctrlx-drop-") {
            // Check lexical traversal only on ancestor directories before `/ctrlx-drop-` so a dotfile
            // truncated to `/.` (e.g. `.env`) still hides the temp path instead of leaking it (P2-1).
            let ancestor = String(candidate[..<markerRange.lowerBound])
            guard !hasTraversalSegments(ancestor) else { return nil }
            let afterMarker = String(candidate[markerRange.upperBound...])
            guard !afterMarker.hasPrefix("buf-") else { return nil }
            let isChatStaged = afterMarker.hasPrefix("chat-")
            let afterPrefix = isChatStaged ? String(afterMarker.dropFirst("chat-".count)) : afterMarker
            if let slash = afterPrefix.firstIndex(of: "/") {
                let uuid = String(afterPrefix[..<slash])
                guard isStrictUUID(uuid) else { return nil }
                let partialName = String(afterPrefix[afterPrefix.index(after: slash)...])
                guard !partialName.contains("/"), partialName.utf8.count <= 255 else {
                    return nil
                }
                if partialName.isEmpty || partialName == "." || partialName == ".." {
                    return ChatStagedAttachment(rawPath: candidate, displayName: "Attachment…", isImage: false, isTruncated: true)
                }
                let cleaned = displayName(for: partialName, isChatStaged: isChatStaged)
                if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
                    return ChatStagedAttachment(rawPath: candidate, displayName: "Attachment…", isImage: false, isTruncated: true)
                }
                return ChatStagedAttachment(rawPath: candidate, displayName: cleaned + "…", isImage: isImageFilename(partialName), isTruncated: true)
            }
            if "chat-".hasPrefix(afterMarker) {
                return ChatStagedAttachment(rawPath: candidate, displayName: "Attachment…", isImage: false, isTruncated: true)
            }
            guard isPartialUUID(afterPrefix) else { return nil }
            return ChatStagedAttachment(rawPath: candidate, displayName: "Attachment…", isImage: false, isTruncated: true)
        }

        guard !hasTraversalSegments(candidate) else { return nil }
        // Handle preview truncation before `/ctrlx-drop-` finishes (both bracketed Chat and bare terminal drops).
        if matchesTruncatedTempDirectory(candidate, isBracketed: isBracketed) {
            return ChatStagedAttachment(rawPath: candidate, displayName: "Attachment…", isImage: false, isTruncated: true)
        }
        if let lastSlash = candidate.lastIndex(of: "/") {
            let tail = String(candidate[candidate.index(after: lastSlash)...])
            if tail.count >= 6, "ctrlx-drop-chat-".hasPrefix(tail) {
                return ChatStagedAttachment(rawPath: candidate, displayName: "Attachment…", isImage: false, isTruncated: true)
            }
        }
        return nil
    }

    private static func isPartialUUID(_ value: String) -> Bool {
        guard value.utf8.count <= 36 else { return false }
        let hyphenOffsets: Set = [8, 13, 18, 23]
        for (offset, char) in value.enumerated() {
            if hyphenOffsets.contains(offset) {
                guard char == "-" else { return false }
            } else {
                guard char.isASCII, char.isHexDigit else { return false }
            }
        }
        return true
    }
}

private extension String {
    func trimmingTrailingSlashes() -> String {
        var result = self
        while result.count > 1, result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}
