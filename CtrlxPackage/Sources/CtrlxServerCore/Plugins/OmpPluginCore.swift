import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Foundation

/// Read-only, account-isolated native session title reader for OMP (oh-my-pi).
///
/// OMP writes a rewritable `{"type":"title","v":1,"title":"...","pad":"..."}`
/// record before the `{"type":"session","id":"<sessionID>","cwd":"..."}` header
/// inside `<OMP_AGENT_DIR>/sessions/<munged-cwd>/*.jsonl`, and may also append
/// `{"type":"session_info","name":"..."}` records on rename.
public actor OmpSessionTitleCache {
    public static let shared = OmpSessionTitleCache()

    public struct Metrics: Equatable, Sendable {
        public var fileReads = 0
        public var bytesRead: UInt64 = 0
    }

    private struct FileStamp: Equatable {
        package let device: dev_t
        package let inode: ino_t
        package let size: off_t
        package let modifiedSeconds: Int
        package let modifiedNanoseconds: Int

        package static func read(path: String) -> Self? {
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
        package let sessionsDirectory: String
        package let sessionID: String
    }

    private struct CacheEntry {
        package let filePath: String
        package let stamp: FileStamp
        package let committedOffset: UInt64?
        package let committedSessionInfo: String??
        package let coldScanExhausted: Bool
        package let title: String?
    }

    private enum ColdSessionInfoResult {
        case found(String?)
        case notFound
        case budgetExhausted
        case ioError
    }

    private struct ForwardScanResult {
        package let committedOffset: UInt64
        package let committedSessionInfo: String??
        package let outcome: String??
        package let bytesRead: UInt64
    }

    private static let maxCachedEntries = 128
    private static let headerScanLines = 12
    private static let headerFastReadBytes = 4 * 1_024
    private static let headerReadBytes = 64 * 1_024
    private static let reverseChunkBudget = 1_024 * 1_024
    public static let defaultMaxColdReverseScanBytes: UInt64 = 256 * 1_024 * 1_024
    private static let forwardChunkBytes = 64 * 1_024
    private static let maxFallbackScanFiles = 200

    private let maxColdReverseScanBytes: UInt64
    private var cache: [CacheKey: CacheEntry] = [:]
    private var metricsValue = Metrics()

    public init(maxColdReverseScanBytes: UInt64 = defaultMaxColdReverseScanBytes) {
        self.maxColdReverseScanBytes = maxColdReverseScanBytes
    }

    public func metrics() -> Metrics {
        metricsValue
    }

    package static func isValidSessionID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128, !id.hasPrefix("%"), !id.contains("/"), !id.contains("..") else {
            return false
        }
        return !id.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0)
        }
    }

    public func title(sessionsDirectory: String, sessionID: String) -> String? {
        guard Self.isValidSessionID(sessionID), sessionsDirectory.hasPrefix("/") else {
            return nil
        }
        let normalizedDir = URL(fileURLWithPath: sessionsDirectory).resolvingSymlinksInPath().path
        let key = CacheKey(sessionsDirectory: normalizedDir, sessionID: sessionID)

        if let cached = cache[key], let currentStamp = FileStamp.read(path: cached.filePath) {
            if currentStamp == cached.stamp {
                return cached.title
            }
            // Incremental fast path (R8, R9): same inode and non-shrinking size.
            // Re-reads only the bounded leading header (for OMP's in-place
            // rewritable `title` record) plus newly appended delta bytes.
            // On transient open/seek/read failure, return `nil` without updating
            // the cached stamp so recovery succeeds without another append.
            if
                currentStamp.device == cached.stamp.device,
                currentStamp.inode == cached.stamp.inode,
                currentStamp.size >= 0,
                let committedOffset = cached.committedOffset,
                UInt64(currentStamp.size) >= committedOffset {
                let fileURL = URL(fileURLWithPath: cached.filePath)
                let headerCheck = Self.readVerifiedHeader(file: fileURL, expectedID: sessionID)
                metricsValue.bytesRead += headerCheck.bytesRead
                if headerCheck.ioError {
                    return nil
                }
                if let header = headerCheck.header {
                    metricsValue.fileReads += 1
                    let newCommittedOffset: UInt64
                    let newCommittedSessionInfo: String??
                    let latestSessionInfo: String??
                    if UInt64(currentStamp.size) > committedOffset {
                        guard let delta = Self.scanForwardSessionInfo(
                            file: fileURL,
                            fromOffset: committedOffset,
                            initialSessionInfo: cached.committedSessionInfo
                        ) else {
                            return nil
                        }
                        metricsValue.bytesRead += delta.bytesRead
                        newCommittedOffset = delta.committedOffset
                        newCommittedSessionInfo = delta.committedSessionInfo
                        latestSessionInfo = delta.outcome
                    } else {
                        newCommittedOffset = committedOffset
                        newCommittedSessionInfo = cached.committedSessionInfo
                        latestSessionInfo = cached.committedSessionInfo
                    }
                    if cached.coldScanExhausted {
                        switch latestSessionInfo {
                        case let .some(sessionInfoName):
                            let stillExhausted = newCommittedSessionInfo == nil
                            cache[key] = CacheEntry(
                                filePath: cached.filePath,
                                stamp: currentStamp,
                                committedOffset: newCommittedOffset,
                                committedSessionInfo: newCommittedSessionInfo,
                                coldScanExhausted: stillExhausted,
                                title: sessionInfoName
                            )
                            return sessionInfoName
                        case .none:
                            cache[key] = CacheEntry(
                                filePath: cached.filePath,
                                stamp: currentStamp,
                                committedOffset: newCommittedOffset,
                                committedSessionInfo: .none,
                                coldScanExhausted: true,
                                title: nil
                            )
                            return nil
                        }
                    }
                    let resolvedTitle: String? = switch latestSessionInfo {
                    case let .some(sessionInfoName):
                        sessionInfoName
                    case .none:
                        header.headerTitle
                    }
                    cache[key] = CacheEntry(
                        filePath: cached.filePath,
                        stamp: currentStamp,
                        committedOffset: newCommittedOffset,
                        committedSessionInfo: newCommittedSessionInfo,
                        coldScanExhausted: false,
                        title: resolvedTitle
                    )
                    return resolvedTitle
                }
            }
        }

        guard let match = locateVerifiedSessionFile(id: sessionID, directory: normalizedDir) else {
            cache.removeValue(forKey: key)
            return nil
        }
        guard let stamp = FileStamp.read(path: match.url.path) else {
            cache.removeValue(forKey: key)
            return nil
        }
        if let cached = cache[key], cached.filePath == match.url.path, cached.stamp == stamp {
            return cached.title
        }

        metricsValue.fileReads += 1
        let cold = Self.readLatestSessionInfoNameCold(
            file: match.url,
            maxScanBytes: maxColdReverseScanBytes
        )
        metricsValue.bytesRead += cold.bytesRead
        // Prefer any later appended `session_info` override/clear over the
        // leading rewritable `title` record. Never fall back to `headerTitle`
        // when the cold scan could not prove completeness (R8, R9).
        let resolvedTitle: String?
        let committedSessionInfo: String??
        let coldScanExhausted: Bool
        switch cold.result {
        case let .found(sessionInfoName):
            resolvedTitle = sessionInfoName
            committedSessionInfo = .some(sessionInfoName)
            coldScanExhausted = false
        case .notFound:
            resolvedTitle = match.headerTitle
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
            filePath: match.url.path,
            stamp: stamp,
            committedOffset: cold.committedOffset,
            committedSessionInfo: committedSessionInfo,
            coldScanExhausted: coldScanExhausted,
            title: resolvedTitle
        )
        return resolvedTitle
    }

    private struct VerifiedHeader {
        package let url: URL
        package let headerTitle: String?
    }

    private func locateVerifiedSessionFile(id: String, directory: String) -> VerifiedHeader? {
        let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        let files = FileManager.default
        guard let projectEntries = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return nil
        }

        var directCandidates: [URL] = []
        var fallbackCandidates: [URL] = []
        for entry in projectEntries {
            let resolvedEntry = entry.resolvingSymlinksInPath()
            guard resolvedEntry.path.hasPrefix(root.path + "/") else { continue }
            guard (try? resolvedEntry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                // Also support flat `--session-dir` layouts where .jsonl sits directly under root.
                if resolvedEntry.pathExtension == "jsonl" {
                    if resolvedEntry.lastPathComponent.contains(id) {
                        directCandidates.append(resolvedEntry)
                    } else if fallbackCandidates.count < Self.maxFallbackScanFiles {
                        fallbackCandidates.append(resolvedEntry)
                    }
                }
                continue
            }
            guard let items = try? files.contentsOfDirectory(at: resolvedEntry, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            for item in items where item.pathExtension == "jsonl" {
                let resolvedFile = item.resolvingSymlinksInPath()
                guard
                    resolvedFile.path.hasPrefix(resolvedEntry.path + "/"),
                    (try? resolvedFile.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    continue
                }
                if resolvedFile.lastPathComponent.contains(id) {
                    directCandidates.append(resolvedFile)
                } else if fallbackCandidates.count < Self.maxFallbackScanFiles {
                    fallbackCandidates.append(resolvedFile)
                }
            }
        }

        let candidatesToCheck = directCandidates.isEmpty ? fallbackCandidates : directCandidates
        var matched: VerifiedHeader?
        for file in candidatesToCheck {
            let check = Self.readVerifiedHeader(file: file, expectedID: id)
            metricsValue.bytesRead += check.bytesRead
            guard let header = check.header else { continue }
            if matched != nil {
                // Ambiguous duplicate session inside root -> fail closed.
                return nil
            }
            matched = header
        }
        return matched
    }

    private static func readVerifiedHeader(
        file: URL,
        expectedID: String
    ) -> (header: VerifiedHeader?, bytesRead: UInt64, ioError: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return (nil, 0, true) }
        defer { try? handle.close() }
        let initialData: Data?
        do {
            initialData = try handle.read(upToCount: headerFastReadBytes)
        } catch {
            return (nil, 0, true)
        }
        guard var prefix = initialData, !prefix.isEmpty else {
            return (nil, 0, false)
        }
        var totalRead = UInt64(prefix.count)

        let fast = parseVerifiedHeader(prefix: prefix, file: file, expectedID: expectedID)
        if fast.complete || prefix.count < headerFastReadBytes {
            return (fast.header, totalRead, false)
        }
        let extraData: Data?
        do {
            extraData = try handle.read(upToCount: headerReadBytes - headerFastReadBytes)
        } catch {
            return (nil, totalRead, true)
        }
        if let extra = extraData, !extra.isEmpty {
            totalRead += UInt64(extra.count)
            prefix.append(extra)
        }
        return (parseVerifiedHeader(prefix: prefix, file: file, expectedID: expectedID).header, totalRead, false)
    }

    private static func parseVerifiedHeader(
        prefix: Data,
        file: URL,
        expectedID: String
    ) -> (header: VerifiedHeader?, complete: Bool) {
        var sawMatchingSessionHeader = false
        var latestHeaderTitle: String?
        var sawTitleRecord = false

        var lineStart = prefix.startIndex
        var lineCount = 0
        while lineStart < prefix.endIndex, lineCount < headerScanLines {
            let lineEnd = prefix[lineStart...].firstIndex(of: 0x0A) ?? prefix.endIndex
            let slice = prefix[lineStart..<lineEnd]
            lineStart = lineEnd < prefix.endIndex ? prefix.index(after: lineEnd) : prefix.endIndex
            lineCount += 1
            guard !slice.isEmpty else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: slice) as? [String: Any] else { continue }
            guard let type = obj["type"] as? String else { continue }
            if type == "title" {
                sawTitleRecord = true
                if let raw = obj["title"] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    latestHeaderTitle = trimmed.isEmpty ? nil : trimmed
                } else {
                    latestHeaderTitle = nil
                }
            } else if type == "session" {
                guard obj["id"] as? String == expectedID else { return (nil, true) }
                // Reject subagent headers if parent/subagent marker is present.
                if let parent = obj["parentSession"] as? String, !parent.isEmpty {
                    return (nil, true)
                }
                sawMatchingSessionHeader = true
                if sawTitleRecord {
                    break
                }
            }
        }
        guard sawMatchingSessionHeader else { return (nil, lineCount >= headerScanLines) }
        let complete = sawTitleRecord || lineCount >= headerScanLines
        return (VerifiedHeader(url: file, headerTitle: latestHeaderTitle), complete)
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
        var unterminatedMatched: String??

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
                        unterminatedMatched = parseSessionInfoLine(trailing, skipping: false, budget: budget, marker: marker)
                        chunk = Data(chunk[..<lastNewline])
                    } else {
                        committedOffset = 0
                        unterminatedMatched = parseSessionInfoLine(chunk[...], skipping: chunk.count > budget, budget: budget, marker: marker)
                        if let matched = unterminatedMatched {
                            return (.found(matched), nil, scannedBytes)
                        }
                        tail = chunk.count <= budget ? chunk : Data()
                        skipping = chunk.count > budget
                        continue
                    }
                } else if let lastNewline = chunk.lastIndex(of: 0x0A) {
                    chunk = Data(chunk[..<lastNewline])
                }
            } else {
                chunk.append(tail)
            }

            if let matched = unterminatedMatched {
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
            entry["type"] as? String == "session_info",
            entry.keys.contains("name") else {
            return nil
        }
        if let raw = entry["name"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return .some(trimmed.isEmpty ? nil : trimmed)
        }
        return .some(nil)
    }
}

/// Lightweight native adapter around the OMP sidecar core so `PluginRegistry`
/// exposes `AgentSessionTitleProviding` for `"omp"` (D5).
public actor OmpPluginCore: PluginCore, AgentSessionTitleProviding {
    public static let pluginID = "omp"
    public nonisolated let sidecar: any PluginCore

    public init(sidecar: any PluginCore) {
        self.sidecar = sidecar
    }

    public func initialize(_ env: PluginEnv, host: any PluginHost) async throws {
        try await sidecar.initialize(env, host: host)
    }

    public func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        await sidecar.handleIngress(frame)
    }

    public func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async {
        await sidecar.deliverResponse(sessionID: sessionID, requestID: requestID, response)
    }

    public func refreshProjects() async {
        await sidecar.refreshProjects()
    }

    public func commandForLaunch(projectPath: String) async -> LaunchCommand? {
        await sidecar.commandForLaunch(projectPath: projectPath)
    }

    public func install(configRoot: String?) async throws -> InstallResult {
        try await sidecar.install(configRoot: configRoot)
    }

    public func uninstall(configRoot: String?) async throws {
        try await sidecar.uninstall(configRoot: configRoot)
    }

    public func installStatus(configRoot: String?) async -> PluginInstallStatus {
        await sidecar.installStatus(configRoot: configRoot)
    }

    public func shutdown() async {
        await sidecar.shutdown()
    }

    public func applySettings(_ raw: Data) async -> SettingsResult {
        await sidecar.applySettings(raw)
    }

    public func nativeSessionTitle(for query: AgentSessionTitleQuery) async -> String? {
        guard OmpSessionTitleCache.isValidSessionID(query.sessionID) else { return nil }
        // Account/profile isolation (D5): require verified process roots.
        guard let invocation = query.invocation else { return nil }
        let sessionsDirectory: String
        if let explicitSessionDir = invocation.configurationRoots["OMP_SESSION_DIR"] {
            guard explicitSessionDir.hasPrefix("/"), !explicitSessionDir.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            sessionsDirectory = explicitSessionDir
        } else {
            let agentDir: String
            if let explicitAgentDir = invocation.configurationRoots["OMP_AGENT_DIR"] {
                guard explicitAgentDir.hasPrefix("/"), !explicitAgentDir.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    return nil
                }
                agentDir = explicitAgentDir
            } else {
                agentDir = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".omp/agent")
                    .path
            }
            sessionsDirectory = URL(fileURLWithPath: agentDir).appendingPathComponent("sessions").path
        }
        return await OmpSessionTitleCache.shared.title(
            sessionsDirectory: sessionsDirectory,
            sessionID: query.sessionID
        )
    }
}
