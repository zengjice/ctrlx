import CtrlxPluginProtocol
import Darwin
import Foundation

/// Read-only, account-isolated native session title reader for Claude Code.
///
/// Priority:
/// 1. `<CLAUDE_CONFIG_DIR>/projects/<encoded>/<sessionID>.jsonl`:
///    latest `custom-title` (`customTitle`) > `ai-title` (`aiTitle`) > `summary` (`summary`).
/// 2. `<projectDir>/sessions-index.json` (in the same verified root only):
///    matching entry `customTitle` > `summary` (excluding sidechains).
/// Never falls back to `firstPrompt` or user message text.
public actor ClaudeCodeSessionTitleCache {
    public static let shared = ClaudeCodeSessionTitleCache()

    public struct Metrics: Equatable, Sendable {
        public var jsonlReads = 0
        public var indexReads = 0
        public var bytesRead: UInt64 = 0
    }

    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        static func read(path: String) -> Self? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return Self(
                device: info.st_dev,
                inode: info.st_ino,
                size: info.st_size,
                modifiedSeconds: info.st_mtimespec.tv_sec,
                modifiedNanoseconds: info.st_mtimespec.tv_nsec
            )
        }
    }

    private enum JSONLParseOutcome: Equatable {
        case named(String)
        case cleared
        case sidechain
        case absent
        case unreadable
    }

    private struct IncrementalJSONLState {
        var sawNonSidechain = false
        var sawSidechain = false
        var hasCustomTitle = false
        var latestCustomTitle: String?
        var latestAITitle: String?
        var latestSummary: String?

        mutating func apply(_ line: Data, sessionID: String) {
            guard !line.isEmpty, line.count <= ClaudeCodeSessionTitleCache.maxLineBytes else { return }
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
            if let recordSID = obj["sessionId"] as? String, !recordSID.isEmpty, recordSID.lowercased() != sessionID {
                return
            }
            if let isSidechain = obj["isSidechain"] as? Bool {
                if isSidechain {
                    sawSidechain = true
                    return
                }
                sawNonSidechain = true
            }
            guard let type = obj["type"] as? String else { return }
            switch type {
            case "custom-title":
                hasCustomTitle = true
                if let raw = obj["customTitle"] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    latestCustomTitle = trimmed.isEmpty ? nil : trimmed
                } else {
                    latestCustomTitle = nil
                }
            case "ai-title":
                if let raw = obj["aiTitle"] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        latestAITitle = trimmed
                    }
                }
            case "summary":
                if let raw = obj["summary"] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        latestSummary = trimmed
                    }
                }
            default:
                break
            }
        }

        var outcome: JSONLParseOutcome {
            if sawSidechain, !sawNonSidechain {
                return .sidechain
            }
            if hasCustomTitle {
                if let latestCustomTitle {
                    return .named(latestCustomTitle)
                }
                return .cleared
            }
            if let latestAITitle {
                return .named(latestAITitle)
            }
            if let latestSummary {
                return .named(latestSummary)
            }
            return .absent
        }
    }

    private struct JSONLCacheEntry {
        let stamp: FileStamp
        let committedOffset: UInt64
        let committedState: IncrementalJSONLState
        let outcome: JSONLParseOutcome
    }

    private struct IndexEntry: Equatable {
        let title: String?
        let isSidechain: Bool
    }

    private struct IndexCacheEntry {
        let stamp: FileStamp
        let entries: [String: IndexEntry]
    }

    private static let maxCachedEntries = 128
    private static let maxLineBytes = 64 * 1_024
    private static let chunkBytes = 64 * 1_024
    private static let maxIndexBytes = 8 * 1_024 * 1_024

    private var jsonlCache: [String: JSONLCacheEntry] = [:]
    private var indexCache: [String: IndexCacheEntry] = [:]
    private var metricsValue = Metrics()

    public init() {}

    public func metrics() -> Metrics {
        metricsValue
    }

    public func title(configRoot: String, sessionID: String, projectPath: String?) -> String? {
        guard let uuid = UUID(uuidString: sessionID) else { return nil }
        let normalizedID = uuid.uuidString.lowercased()
        let projectsRoot = URL(fileURLWithPath: configRoot)
            .appendingPathComponent("projects")
            .resolvingSymlinksInPath()

        guard FileManager.default.fileExists(atPath: projectsRoot.path) else {
            return nil
        }

        if let sessionFile = locateSessionFile(projectsRoot: projectsRoot, sessionID: normalizedID, projectPath: projectPath) {
            let outcome = readJSONLTitle(path: sessionFile.path, sessionID: normalizedID)
            switch outcome {
            case let .named(title):
                return title
            case .cleared, .sidechain, .unreadable:
                return nil
            case .absent:
                let indexURL = sessionFile.deletingLastPathComponent().appendingPathComponent("sessions-index.json")
                return readSessionsIndexTitle(indexPath: indexURL.path, sessionID: normalizedID)
            }
        }

        // If the JSONL hasn't appeared yet (or only sessions-index.json exists
        // in the encoded project directory), check the exact encoded project dir.
        if let projectPath, !projectPath.isEmpty {
            let encodedDir = projectsRoot.appendingPathComponent(Self.encodeProjectPath(projectPath)).resolvingSymlinksInPath()
            if encodedDir.path.hasPrefix(projectsRoot.path + "/") {
                let indexURL = encodedDir.appendingPathComponent("sessions-index.json")
                return readSessionsIndexTitle(indexPath: indexURL.path, sessionID: normalizedID)
            }
        }
        return nil
    }

    static func encodeProjectPath(_ path: String) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        return String(standardized.unicodeScalars.map { scalar -> Character in
            let isAlphaNum = (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
            return isAlphaNum ? Character(scalar) : "-"
        })
    }

    private func locateSessionFile(projectsRoot: URL, sessionID: String, projectPath: String?) -> URL? {
        let files = FileManager.default
        let targetName = "\(sessionID).jsonl"

        // Fast path: check encoded projectPath directly before scanning.
        if let projectPath, projectPath.hasPrefix("/") {
            for candidatePath in [projectPath, URL(fileURLWithPath: projectPath).resolvingSymlinksInPath().path] {
                let encoded = Self.encodeProjectPath(candidatePath)
                let candidate = projectsRoot
                    .appendingPathComponent(encoded)
                    .appendingPathComponent(targetName)
                    .resolvingSymlinksInPath()
                if
                    candidate.path.hasPrefix(projectsRoot.path + "/"),
                    !candidate.path.contains("/subagents/"),
                    (try? candidate.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    return candidate
                }
            }
        }

        // Fallback: enumerate only top-level project folders inside this single root.
        guard let projectDirs = try? files.contentsOfDirectory(at: projectsRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        var match: URL?
        for dir in projectDirs {
            let resolvedDir = dir.resolvingSymlinksInPath()
            guard resolvedDir.path.hasPrefix(projectsRoot.path + "/") else { continue }
            let candidate = resolvedDir.appendingPathComponent(targetName).resolvingSymlinksInPath()
            guard
                candidate.path.hasPrefix(resolvedDir.path + "/"),
                !candidate.path.contains("/subagents/"),
                (try? candidate.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                continue
            }
            if match != nil {
                // Ambiguous duplicate inside root -> fail closed.
                return nil
            }
            match = candidate
        }
        return match
    }

    private func readJSONLTitle(path: String, sessionID: String) -> JSONLParseOutcome {
        guard let stamp = FileStamp.read(path: path) else {
            jsonlCache.removeValue(forKey: path)
            return .absent
        }
        let existing = jsonlCache[path]
        if let existing, existing.stamp == stamp {
            return existing.outcome
        }
        let canContinue = existing.map {
            $0.stamp.device == stamp.device
                && $0.stamp.inode == stamp.inode
                && stamp.size >= 0
                && UInt64(stamp.size) >= $0.committedOffset
        } ?? false
        let startOffset: UInt64 = canContinue ? (existing?.committedOffset ?? 0) : 0
        let initialState = canContinue ? (existing?.committedState ?? IncrementalJSONLState()) : IncrementalJSONLState()

        metricsValue.jsonlReads += 1
        guard let parsed = Self.parseJSONL(
            path: path,
            sessionID: sessionID,
            fromOffset: startOffset,
            initialState: initialState
        ) else {
            return .unreadable
        }
        metricsValue.bytesRead += parsed.bytesRead
        if jsonlCache.count >= Self.maxCachedEntries {
            jsonlCache.removeAll(keepingCapacity: true)
        }
        jsonlCache[path] = JSONLCacheEntry(
            stamp: stamp,
            committedOffset: parsed.committedOffset,
            committedState: parsed.committedState,
            outcome: parsed.outcome
        )
        return parsed.outcome
    }

    private static func parseJSONL(
        path: String,
        sessionID: String,
        fromOffset: UInt64,
        initialState: IncrementalJSONLState
    ) -> (committedOffset: UInt64, committedState: IncrementalJSONLState, outcome: JSONLParseOutcome, bytesRead: UInt64)? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }

        var state = initialState
        var cursor: UInt64 = fromOffset
        var committedOffset: UInt64 = fromOffset
        if fromOffset > 0 {
            do {
                try handle.seek(toOffset: fromOffset)
            } catch {
                // File shrunk or became unseekable after stat; rescan from byte 0
                // or fail closed if seeking back to 0 also fails (R8).
                state = IncrementalJSONLState()
                cursor = 0
                committedOffset = 0
                guard (try? handle.seek(toOffset: 0)) != nil else {
                    return nil
                }
            }
        }

        var buffer = Data()
        var skippingOversizedLine = false
        var bytesRead: UInt64 = 0

        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: chunkBytes)
            } catch {
                return nil
            }
            guard let chunk, !chunk.isEmpty else {
                break
            }
            bytesRead += UInt64(chunk.count)
            var sliceStart = chunk.startIndex
            while sliceStart < chunk.endIndex {
                if let newline = chunk[sliceStart...].firstIndex(of: 0x0A) {
                    if !skippingOversizedLine {
                        let segment = chunk[sliceStart..<newline]
                        if buffer.count + segment.count <= maxLineBytes {
                            buffer.append(segment)
                            state.apply(buffer, sessionID: sessionID)
                        }
                    }
                    buffer.removeAll(keepingCapacity: true)
                    skippingOversizedLine = false
                    committedOffset = cursor + UInt64(newline - chunk.startIndex) + 1
                    sliceStart = chunk.index(after: newline)
                } else {
                    let tail = chunk[sliceStart..<chunk.endIndex]
                    if !skippingOversizedLine {
                        if buffer.count + tail.count <= maxLineBytes {
                            buffer.append(tail)
                        } else {
                            buffer.removeAll(keepingCapacity: true)
                            skippingOversizedLine = true
                        }
                    }
                    break
                }
            }
            cursor += UInt64(chunk.count)
        }

        var finalState = state
        if !skippingOversizedLine, !buffer.isEmpty {
            finalState.apply(buffer, sessionID: sessionID)
        }
        return (committedOffset, state, finalState.outcome, bytesRead)
    }

    private func readSessionsIndexTitle(indexPath: String, sessionID: String) -> String? {
        guard let stamp = FileStamp.read(path: indexPath) else {
            indexCache.removeValue(forKey: indexPath)
            return nil
        }
        if let cached = indexCache[indexPath], cached.stamp == stamp {
            guard let entry = cached.entries[sessionID], !entry.isSidechain else { return nil }
            return entry.title
        }
        metricsValue.indexReads += 1
        let entries = Self.parseSessionsIndex(path: indexPath, expectedSize: stamp.size)
        if indexCache.count >= Self.maxCachedEntries {
            indexCache.removeAll(keepingCapacity: true)
        }
        indexCache[indexPath] = IndexCacheEntry(stamp: stamp, entries: entries)
        guard let entry = entries[sessionID], !entry.isSidechain else { return nil }
        return entry.title
    }

    private static func parseSessionsIndex(path: String, expectedSize: off_t) -> [String: IndexEntry] {
        guard expectedSize <= off_t(maxIndexBytes) else { return [:] }
        guard
            let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)),
            let data = try? handle.read(upToCount: maxIndexBytes + 1),
            data.count <= maxIndexBytes,
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rawEntries = root["entries"] as? [[String: Any]] else {
            return [:]
        }
        var result: [String: IndexEntry] = [:]
        for item in rawEntries {
            guard
                let rawID = item["sessionId"] as? String,
                let uuid = UUID(uuidString: rawID) else {
                continue
            }
            let key = uuid.uuidString.lowercased()
            let isSidechain = item["isSidechain"] as? Bool ?? false
            let custom = (item["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (item["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title: String? = if let custom, !custom.isEmpty {
                custom
            } else if let summary, !summary.isEmpty {
                summary
            } else {
                nil
            }
            result[key] = IndexEntry(title: title, isSidechain: isSidechain)
        }
        return result
    }
}

extension ClaudeCodePluginCore: AgentSessionTitleProviding {
    public func nativeSessionTitle(for query: AgentSessionTitleQuery) async -> String? {
        guard UUID(uuidString: query.sessionID) != nil else { return nil }
        // Account isolation (D5): never guess across additionalConfigFolders.
        guard let invocation = query.invocation else { return nil }
        let configRoot: String
        if let override = invocation.configurationRoots["CLAUDE_CONFIG_DIR"] {
            guard override.hasPrefix("/"), !override.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            configRoot = URL(fileURLWithPath: override).standardizedFileURL.path
        } else {
            configRoot = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude")
                .standardizedFileURL
                .path
        }
        return await ClaudeCodeSessionTitleCache.shared.title(
            configRoot: configRoot,
            sessionID: query.sessionID,
            projectPath: query.projectPath
        )
    }
}
