import CtrlxPluginProtocol
import Darwin
import Foundation

/// Read-only, account-isolated native session title reader for Pi.
///
/// Locates the unique verified session `.jsonl` under the resolved Pi sessions
/// directory (validating header `type == "session"`, `version == 3`, and exact
/// `id == sessionID`), then reverse-scans with a bounded line budget for the
/// latest `type == "session_info"` record's `name`.
public actor PiSessionTitleCache {
    public static let shared = PiSessionTitleCache()

    public struct Metrics: Equatable, Sendable {
        public var fileReads = 0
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

    private struct CacheKey: Hashable {
        let sessionsDirectory: String
        let sessionID: String
    }

    private struct CacheEntry {
        let filePath: String
        let stamp: FileStamp
        let committedOffset: UInt64?
        let committedSessionInfo: String??
        let coldScanExhausted: Bool
        let title: String?
    }

    private enum ColdSessionInfoResult {
        case found(String?)
        case notFound
        case budgetExhausted
        case ioError
    }

    private struct ForwardScanResult {
        let committedOffset: UInt64
        let committedSessionInfo: String??
        let outcome: String??
        let bytesRead: UInt64
    }

    private static let maxCachedEntries = 128
    private static let reverseChunkBudget = 1_024 * 1_024
    public static let defaultMaxColdReverseScanBytes: UInt64 = 256 * 1_024 * 1_024
    private static let forwardChunkBytes = 64 * 1_024

    private let maxColdReverseScanBytes: UInt64
    private var cache: [CacheKey: CacheEntry] = [:]
    private var metricsValue = Metrics()

    public init(maxColdReverseScanBytes: UInt64 = defaultMaxColdReverseScanBytes) {
        self.maxColdReverseScanBytes = maxColdReverseScanBytes
    }

    public func metrics() -> Metrics {
        metricsValue
    }

    public func title(sessionsDirectory: String, sessionID: String) -> String? {
        guard UUID(uuidString: sessionID) != nil, sessionsDirectory.hasPrefix("/") else {
            return nil
        }
        let normalizedDir = URL(fileURLWithPath: sessionsDirectory).resolvingSymlinksInPath().path
        let key = CacheKey(sessionsDirectory: normalizedDir, sessionID: sessionID)

        if let cached = cache[key], let currentStamp = FileStamp.read(path: cached.filePath) {
            if currentStamp == cached.stamp {
                return cached.title
            }
            // Pure-append incremental fast path (R8, R9): same inode and non-shrinking
            // size scans only the newly appended delta bytes. On read failure, fail
            // closed without committing the new stamp so recovery succeeds cleanly.
            if
                currentStamp.device == cached.stamp.device,
                currentStamp.inode == cached.stamp.inode,
                currentStamp.size >= 0,
                let committedOffset = cached.committedOffset,
                UInt64(currentStamp.size) >= committedOffset {
                metricsValue.fileReads += 1
                guard let delta = Self.scanForwardSessionInfo(
                    file: URL(fileURLWithPath: cached.filePath),
                    fromOffset: committedOffset,
                    initialSessionInfo: cached.committedSessionInfo
                ) else {
                    return nil
                }
                metricsValue.bytesRead += delta.bytesRead
                if cached.coldScanExhausted {
                    switch delta.outcome {
                    case let .some(newSessionInfo):
                        let stillExhausted = delta.committedSessionInfo == nil
                        cache[key] = CacheEntry(
                            filePath: cached.filePath,
                            stamp: currentStamp,
                            committedOffset: delta.committedOffset,
                            committedSessionInfo: delta.committedSessionInfo,
                            coldScanExhausted: stillExhausted,
                            title: newSessionInfo
                        )
                        return newSessionInfo
                    case .none:
                        cache[key] = CacheEntry(
                            filePath: cached.filePath,
                            stamp: currentStamp,
                            committedOffset: delta.committedOffset,
                            committedSessionInfo: nil,
                            coldScanExhausted: true,
                            title: nil
                        )
                        return nil
                    }
                }
                let resolvedTitle = delta.outcome ?? nil
                cache[key] = CacheEntry(
                    filePath: cached.filePath,
                    stamp: currentStamp,
                    committedOffset: delta.committedOffset,
                    committedSessionInfo: delta.committedSessionInfo,
                    coldScanExhausted: false,
                    title: resolvedTitle
                )
                return resolvedTitle
            }
        }

        guard let fileURL = locateVerifiedSessionFile(id: sessionID, directory: normalizedDir) else {
            cache.removeValue(forKey: key)
            return nil
        }
        guard let stamp = FileStamp.read(path: fileURL.path) else {
            cache.removeValue(forKey: key)
            return nil
        }
        if let cached = cache[key], cached.filePath == fileURL.path, cached.stamp == stamp {
            return cached.title
        }

        metricsValue.fileReads += 1
        let cold = Self.readLatestSessionInfoNameCold(
            file: fileURL,
            maxScanBytes: maxColdReverseScanBytes
        )
        metricsValue.bytesRead += cold.bytesRead
        let resolvedTitle: String?
        let committedSessionInfo: String??
        let coldScanExhausted: Bool
        switch cold.result {
        case let .found(sessionInfoName):
            resolvedTitle = sessionInfoName
            committedSessionInfo = .some(sessionInfoName)
            coldScanExhausted = false
        case .notFound:
            resolvedTitle = nil
            committedSessionInfo = .none
            coldScanExhausted = false
        case .budgetExhausted:
            resolvedTitle = nil
            committedSessionInfo = .none
            coldScanExhausted = true
        case .ioError:
            return nil
        }

        if cache.count >= Self.maxCachedEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = CacheEntry(
            filePath: fileURL.path,
            stamp: stamp,
            committedOffset: cold.committedOffset,
            committedSessionInfo: committedSessionInfo,
            coldScanExhausted: coldScanExhausted,
            title: resolvedTitle
        )
        return resolvedTitle
    }

    private func locateVerifiedSessionFile(id: String, directory: String) -> URL? {
        let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: root.path) else { return nil }
        guard
            let files = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
            return nil
        }
        var found: URL?
        for case let file as URL in files {
            guard
                file.pathExtension == "jsonl",
                file.lastPathComponent.contains(id) else {
                continue
            }
            let resolved = file.resolvingSymlinksInPath()
            guard
                resolved.path.hasPrefix(root.path + "/"),
                (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                Self.verifyHeader(file: resolved, expectedID: id) else {
                continue
            }
            if found != nil {
                // Ambiguous duplicate session inside root -> fail closed.
                return nil
            }
            found = resolved
        }
        return found
    }

    private static func verifyHeader(file: URL, expectedID: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard
            let prefix = try? handle.read(upToCount: 64 * 1_024),
            !prefix.isEmpty else {
            return false
        }
        let firstLine = prefix.firstIndex(of: 0x0A).map { prefix[..<$0] } ?? prefix[...]
        guard
            let header = try? JSONSerialization.jsonObject(with: firstLine) as? [String: Any],
            header["type"] as? String == "session",
            header["version"] as? Int == 3,
            header["id"] as? String == expectedID,
            let cwd = header["cwd"] as? String,
            cwd.hasPrefix("/") else {
            return false
        }
        return true
    }

    private static func readLatestSessionInfoNameCold(
        file: URL,
        maxScanBytes: UInt64
    ) -> (result: ColdSessionInfoResult, committedOffset: UInt64?, bytesRead: UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return (.ioError, nil, 0)
        }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd() else {
            return (.ioError, nil, 0)
        }
        guard fileSize > 0 else {
            return (.notFound, 0, 0)
        }
        let budget = reverseChunkBudget
        var offset = fileSize
        var scannedBytes: UInt64 = 0
        var tail = Data()
        var skipping = false
        let marker = Data("\"session_info\"".utf8)

        var committedOffset: UInt64 = fileSize
        var isFirstChunk = true
        var unterminatedMatchedTitle: String??

        while offset > 0, scannedBytes < maxScanBytes {
            if Task.isCancelled {
                return (.ioError, nil, scannedBytes)
            }
            let remainingBudget = maxScanBytes - scannedBytes
            let count = min(UInt64(budget), min(offset, remainingBudget))
            offset -= count
            guard (try? handle.seek(toOffset: offset)) != nil else {
                return (.ioError, nil, scannedBytes)
            }
            guard var chunk = try? handle.read(upToCount: Int(count)), chunk.count == Int(count) else {
                return (.ioError, nil, scannedBytes)
            }
            scannedBytes += UInt64(chunk.count)
            if isFirstChunk {
                isFirstChunk = false
                if let lastByte = chunk.last, lastByte != 0x0A {
                    if let lastNewline = chunk.lastIndex(of: 0x0A) {
                        let trailing = chunk[chunk.index(after: lastNewline)..<chunk.endIndex]
                        committedOffset = offset + UInt64(lastNewline - chunk.startIndex) + 1
                        unterminatedMatchedTitle = parseSessionInfoLine(trailing, skipping: false, budget: budget, marker: marker)
                        chunk = Data(chunk[..<lastNewline])
                    } else {
                        // Entire first chunk has no newline; cannot advance committedOffset.
                        committedOffset = 0
                        unterminatedMatchedTitle = parseSessionInfoLine(chunk[...], skipping: chunk.count > budget, budget: budget, marker: marker)
                        if let matched = unterminatedMatchedTitle {
                            return (.found(matched), nil, scannedBytes)
                        }
                        tail = chunk.count <= budget ? chunk : Data()
                        skipping = chunk.count > budget
                        continue
                    }
                } else if let lastNewline = chunk.lastIndex(of: 0x0A) {
                    // Strip trailing newline at EOF so reverse loop sees complete lines cleanly.
                    chunk = Data(chunk[..<lastNewline])
                }
            } else {
                chunk.append(tail)
            }

            if let matched = unterminatedMatchedTitle {
                return (.found(matched), nil, scannedBytes)
            }

            var end = chunk.endIndex
            while let newline = chunk[..<end].lastIndex(of: 0x0A) {
                let line = chunk[chunk.index(after: newline)..<end]
                if let resolved = parseSessionInfoLine(line, skipping: skipping, budget: budget, marker: marker) {
                    return (.found(resolved), committedOffset, scannedBytes)
                }
                skipping = false
                end = newline
            }
            skipping = skipping || end > budget
            tail = skipping ? Data() : Data(chunk[..<end])
        }

        guard offset == 0 else {
            return (.budgetExhausted, committedOffset > 0 ? committedOffset : nil, scannedBytes)
        }
        if let resolved = parseSessionInfoLine(tail[...], skipping: skipping, budget: budget, marker: marker) {
            return (.found(resolved), committedOffset, scannedBytes)
        }
        return (.notFound, committedOffset, scannedBytes)
    }

    private static func scanForwardSessionInfo(
        file: URL,
        fromOffset: UInt64,
        initialSessionInfo: String??
    ) -> ForwardScanResult? {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return nil
        }
        defer { try? handle.close() }
        if fromOffset > 0 {
            guard (try? handle.seek(toOffset: fromOffset)) != nil else {
                return nil
            }
        }

        let budget = reverseChunkBudget
        let marker = Data("\"session_info\"".utf8)
        var committedInfo = initialSessionInfo
        var cursor = fromOffset
        var committedOffset = fromOffset
        var buffer = Data()
        var skipping = false
        var bytesRead: UInt64 = 0

        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: forwardChunkBytes)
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
                    if !skipping {
                        let segment = chunk[sliceStart..<newline]
                        if buffer.count + segment.count <= budget {
                            buffer.append(segment)
                            if let parsed = parseSessionInfoLine(buffer[...], skipping: false, budget: budget, marker: marker) {
                                committedInfo = parsed
                            }
                        }
                    }
                    buffer.removeAll(keepingCapacity: true)
                    skipping = false
                    committedOffset = cursor + UInt64(newline - chunk.startIndex) + 1
                    sliceStart = chunk.index(after: newline)
                } else {
                    let tail = chunk[sliceStart..<chunk.endIndex]
                    if !skipping {
                        if buffer.count + tail.count <= budget {
                            buffer.append(tail)
                        } else {
                            buffer.removeAll(keepingCapacity: true)
                            skipping = true
                        }
                    }
                    break
                }
            }
            cursor += UInt64(chunk.count)
        }

        var outcome = committedInfo
        if !skipping, !buffer.isEmpty, let parsed = parseSessionInfoLine(buffer[...], skipping: false, budget: budget, marker: marker) {
            outcome = parsed
        }
        return ForwardScanResult(
            committedOffset: committedOffset,
            committedSessionInfo: committedInfo,
            outcome: outcome,
            bytesRead: bytesRead
        )
    }

    /// Returns `.some(title)` if a valid `session_info` record was found (with
    /// `nil` inside `String?` meaning explicitly cleared), or `.none` to keep scanning.
    private static func parseSessionInfoLine(
        _ line: Data.SubSequence,
        skipping: Bool,
        budget: Int,
        marker: Data
    ) -> String?? {
        guard
            !skipping,
            !line.isEmpty,
            line.count <= budget,
            line.range(of: marker) != nil,
            let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            entry["type"] as? String == "session_info" else {
            return nil
        }
        guard entry.keys.contains("name") else { return nil }
        if let raw = entry["name"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return .some(trimmed.isEmpty ? nil : trimmed)
        }
        return .some(nil)
    }
}

extension PiPluginCore: AgentSessionTitleProviding {
    public func nativeSessionTitle(for query: AgentSessionTitleQuery) async -> String? {
        guard UUID(uuidString: query.sessionID) != nil else { return nil }
        // Account isolation (D5): never guess default root if process env/argv unavailable.
        guard let invocation = query.invocation else { return nil }
        let sessionsDirectory: String
        if let explicitSessionDir = invocation.configurationRoots["PI_CODING_AGENT_SESSION_DIR"] {
            guard explicitSessionDir.hasPrefix("/"), !explicitSessionDir.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            sessionsDirectory = explicitSessionDir
        } else {
            let agentDir: String
            if let explicitAgentDir = invocation.configurationRoots["PI_CODING_AGENT_DIR"] {
                guard explicitAgentDir.hasPrefix("/"), !explicitAgentDir.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    return nil
                }
                agentDir = explicitAgentDir
            } else {
                agentDir = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".pi/agent")
                    .path
            }
            sessionsDirectory = URL(fileURLWithPath: agentDir).appendingPathComponent("sessions").path
        }
        return await PiSessionTitleCache.shared.title(
            sessionsDirectory: sessionsDirectory,
            sessionID: query.sessionID
        )
    }
}
