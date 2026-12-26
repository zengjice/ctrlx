import CSQLite
import CtrlxPluginProtocol
import Darwin
import Foundation

/// Read-only, account-isolated native session title reader for Codex and Traex.
///
/// Resolution order (D5):
/// 1. `<dataRoot>/session_index.jsonl` (append-only log; latest matching `id`
///    wins). Explicitly distinguishes `.named`, `.cleared` (empty/null
///    `thread_name`), `.missing`, and `.unreadable` so a cleared name is never
///    resurrected from a stale `state_5.sqlite` row.
/// 2. `<dataRoot>/state_5.sqlite` `threads.name` (`PRAGMA query_only=ON`,
///    `PRAGMA data_version` gated), queried only when `session_index.jsonl` has
///    no record for `sessionID`. Never reads `threads.title` or `first_user_message`.
public actor CodexSessionTitleCache {
    public static let shared = CodexSessionTitleCache()

    public struct Metrics: Equatable, Sendable {
        public var indexReads = 0
        public var databaseOpens = 0
        public var sqliteQueries = 0
    }

    enum IndexEntryState: Equatable {
        case named(String)
        case cleared
    }

    enum LookupOutcome: Equatable {
        case named(String)
        case cleared
        case subagent
        case missing
        case unreadable
    }

    private enum FileProbe {
        case present(FileStamp)
        case missing
        case unreadable
    }

    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        static func probe(path: String) -> FileProbe {
            var info = stat()
            if stat(path, &info) == 0 {
                return .present(Self(
                    device: info.st_dev,
                    inode: info.st_ino,
                    size: info.st_size,
                    modifiedSeconds: info.st_mtimespec.tv_sec,
                    modifiedNanoseconds: info.st_mtimespec.tv_nsec
                ))
            }
            return (errno == ENOENT || errno == ENOTDIR) ? .missing : .unreadable
        }
    }

    private struct IndexCacheEntry {
        let stamp: FileStamp
        let entries: [String: (state: IndexEntryState, lineIndex: Int)]
        let lastMalformedLineIndex: Int?
        let unreadable: Bool

        func outcome(for sessionID: String) -> LookupOutcome {
            if unreadable {
                return .unreadable
            }
            if let entry = entries[sessionID] {
                if let malformed = lastMalformedLineIndex, malformed > entry.lineIndex {
                    return .unreadable
                }
                switch entry.state {
                case let .named(title): return .named(title)
                case .cleared: return .cleared
                }
            }
            if lastMalformedLineIndex != nil {
                return .unreadable
            }
            return .missing
        }
    }

    private struct SQLiteCacheKey: Hashable {
        let dataRoot: String
        let sessionID: String
    }

    private struct VersionedTitle {
        let handleToken: UUID
        let dataVersion: Int64
        let outcome: LookupOutcome
    }

    final private class StateDatabaseHandle {
        let token = UUID()
        let device: dev_t
        let inode: ino_t
        private var db: OpaquePointer?
        private var dataVersionStatement: OpaquePointer?
        private var nameStatement: OpaquePointer?
        private var includesSourceColumn = false

        init?(path: String, device: dev_t, inode: ino_t) {
            var connection: OpaquePointer?
            guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let connection else {
                if let connection { sqlite3_close(connection) }
                return nil
            }
            sqlite3_busy_timeout(connection, 50)
            guard sqlite3_exec(connection, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else {
                sqlite3_close(connection)
                return nil
            }
            var versionStmt: OpaquePointer?
            guard sqlite3_prepare_v2(connection, "PRAGMA data_version", -1, &versionStmt, nil) == SQLITE_OK, let versionStmt else {
                sqlite3_close(connection)
                return nil
            }
            var hasSource = false
            var hasThreadsTable = false
            var infoStmt: OpaquePointer?
            guard sqlite3_prepare_v2(connection, "PRAGMA table_info(threads)", -1, &infoStmt, nil) == SQLITE_OK, let infoStmt else {
                sqlite3_finalize(versionStmt)
                sqlite3_close(connection)
                return nil
            }
            while true {
                let rc = sqlite3_step(infoStmt)
                if rc == SQLITE_ROW {
                    hasThreadsTable = true
                    if let colPtr = sqlite3_column_text(infoStmt, 1), String(cString: colPtr) == "source" {
                        hasSource = true
                    }
                } else if rc == SQLITE_DONE {
                    break
                } else {
                    sqlite3_finalize(infoStmt)
                    sqlite3_finalize(versionStmt)
                    sqlite3_close(connection)
                    return nil
                }
            }
            sqlite3_finalize(infoStmt)
            guard hasThreadsTable else {
                sqlite3_finalize(versionStmt)
                sqlite3_close(connection)
                return nil
            }
            self.device = device
            self.inode = inode
            self.db = connection
            self.dataVersionStatement = versionStmt
            self.includesSourceColumn = hasSource
        }

        deinit {
            if let nameStatement { sqlite3_finalize(nameStatement) }
            if let dataVersionStatement { sqlite3_finalize(dataVersionStatement) }
            if let db { sqlite3_close(db) }
        }

        func dataVersion() -> Int64? {
            guard let statement = dataVersionStatement else { return nil }
            sqlite3_reset(statement)
            defer { sqlite3_reset(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return sqlite3_column_int64(statement, 0)
        }

        func queryName(sessionID: String) -> LookupOutcome {
            guard let statement = preparedNameStatement() else {
                return .unreadable
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            return sessionID.withCString { pointer in
                guard sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK else {
                    return .unreadable
                }
                let rc = sqlite3_step(statement)
                if rc == SQLITE_ROW {
                    if includesSourceColumn, let sourcePtr = sqlite3_column_text(statement, 1) {
                        let source = String(cString: sourcePtr).lowercased()
                        if source.contains("subagent") {
                            return .subagent
                        }
                    }
                    guard let namePtr = sqlite3_column_text(statement, 0) else {
                        return .cleared
                    }
                    let raw = String(cString: namePtr).trimmingCharacters(in: .whitespacesAndNewlines)
                    return raw.isEmpty ? .cleared : .named(raw)
                }
                return rc == SQLITE_DONE ? .missing : .unreadable
            }
        }

        private func preparedNameStatement() -> OpaquePointer? {
            if let nameStatement { return nameStatement }
            guard let db else { return nil }
            var statement: OpaquePointer?
            let sql = includesSourceColumn
                ? "SELECT name, source FROM threads WHERE lower(id) = ? LIMIT 1"
                : "SELECT name FROM threads WHERE lower(id) = ? LIMIT 1"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                return nil
            }
            nameStatement = statement
            return statement
        }
    }

    private static let maxCachedEntries = 128
    private static let maxIndexReadBytes = 8 * 1_024 * 1_024
    private static let maxIndexLineBytes = 64 * 1_024

    private var indexCache: [String: IndexCacheEntry] = [:]
    private var dbHandles: [String: StateDatabaseHandle] = [:]
    private var sqliteCache: [SQLiteCacheKey: VersionedTitle] = [:]
    private var metricsValue = Metrics()

    public init() {}

    public func metrics() -> Metrics {
        metricsValue
    }

    public func title(dataRoot: String, sessionID: String) -> String? {
        guard let uuid = UUID(uuidString: sessionID) else { return nil }
        let normalizedID = uuid.uuidString.lowercased()
        let standardizedRoot = URL(fileURLWithPath: dataRoot).standardizedFileURL.path

        switch readSessionIndex(dataRoot: standardizedRoot, sessionID: normalizedID) {
        case let .named(title):
            // Cross-check state_5.sqlite (gated by PRAGMA data_version) so a
            // subagent thread that also has a session_index.jsonl entry is excluded,
            // and fail closed whenever an existing database cannot be verified (R6).
            switch readSQLiteName(dataRoot: standardizedRoot, sessionID: normalizedID) {
            case .subagent, .unreadable:
                return nil
            case .named, .cleared, .missing:
                return title
            }
        case .cleared, .subagent, .unreadable:
            return nil
        case .missing:
            break
        }

        switch readSQLiteName(dataRoot: standardizedRoot, sessionID: normalizedID) {
        case let .named(title):
            return title
        case .cleared, .subagent, .missing, .unreadable:
            return nil
        }
    }

    private func readSessionIndex(dataRoot: String, sessionID: String) -> LookupOutcome {
        let path = URL(fileURLWithPath: dataRoot).appendingPathComponent("session_index.jsonl").path
        let stamp: FileStamp
        switch FileStamp.probe(path: path) {
        case let .present(value):
            stamp = value
        case .missing:
            indexCache.removeValue(forKey: dataRoot)
            return .missing
        case .unreadable:
            indexCache.removeValue(forKey: dataRoot)
            return .unreadable
        }
        if let cached = indexCache[dataRoot], cached.stamp == stamp {
            return cached.outcome(for: sessionID)
        }

        metricsValue.indexReads += 1
        let parsed = Self.parseSessionIndex(path: path, expectedSize: stamp.size)
        if indexCache.count >= Self.maxCachedEntries {
            indexCache.removeAll(keepingCapacity: true)
        }
        let cacheEntry = IndexCacheEntry(
            stamp: stamp,
            entries: parsed.entries,
            lastMalformedLineIndex: parsed.lastMalformedLineIndex,
            unreadable: parsed.unreadable
        )
        indexCache[dataRoot] = cacheEntry
        return cacheEntry.outcome(for: sessionID)
    }

    private static func parseSessionIndex(
        path: String,
        expectedSize: off_t
    ) -> (entries: [String: (state: IndexEntryState, lineIndex: Int)], lastMalformedLineIndex: Int?, unreadable: Bool) {
        guard expectedSize <= off_t(maxIndexReadBytes) else {
            return ([:], nil, true)
        }
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return ([:], nil, true)
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxIndexReadBytes + 1) else {
            return ([:], nil, true)
        }
        guard data.count <= maxIndexReadBytes else {
            return ([:], nil, true)
        }

        var entries: [String: (state: IndexEntryState, lineIndex: Int)] = [:]
        var lastMalformedLineIndex: Int?
        var lineIndex = 0
        var lineStart = data.startIndex
        while lineStart < data.endIndex {
            let lineEnd = data[lineStart...].firstIndex(of: 0x0A) ?? data.endIndex
            let lineSlice = data[lineStart..<lineEnd]
            lineStart = lineEnd < data.endIndex ? data.index(after: lineEnd) : data.endIndex
            let currentLine = lineIndex
            lineIndex += 1
            guard !lineSlice.isEmpty else { continue }
            guard lineSlice.count <= maxIndexLineBytes else {
                lastMalformedLineIndex = currentLine
                continue
            }
            guard let obj = try? JSONSerialization.jsonObject(with: lineSlice) as? [String: Any] else {
                lastMalformedLineIndex = currentLine
                continue
            }
            guard
                let rawID = obj["id"] as? String,
                let uuid = UUID(uuidString: rawID) else {
                continue
            }
            let key = uuid.uuidString.lowercased()
            guard obj.keys.contains("thread_name") else { continue }
            if let rawName = obj["thread_name"] as? String {
                let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                entries[key] = (trimmed.isEmpty ? .cleared : .named(trimmed), currentLine)
            } else {
                // Explicit null / cleared thread_name clears prior name.
                entries[key] = (.cleared, currentLine)
            }
        }
        return (entries, lastMalformedLineIndex, false)
    }

    private func readSQLiteName(dataRoot: String, sessionID: String) -> LookupOutcome {
        let dbPath = URL(fileURLWithPath: dataRoot).appendingPathComponent("state_5.sqlite").path
        let stamp: FileStamp
        switch FileStamp.probe(path: dbPath) {
        case let .present(value):
            stamp = value
        case .missing:
            invalidateDatabase(dataRoot)
            return .missing
        case .unreadable:
            invalidateDatabase(dataRoot)
            return .unreadable
        }
        let handle: StateDatabaseHandle
        if let existing = dbHandles[dataRoot], existing.device == stamp.device, existing.inode == stamp.inode {
            handle = existing
        } else {
            invalidateDatabase(dataRoot)
            metricsValue.databaseOpens += 1
            guard let opened = StateDatabaseHandle(path: dbPath, device: stamp.device, inode: stamp.inode) else {
                return .unreadable
            }
            dbHandles[dataRoot] = opened
            handle = opened
        }
        guard let version = handle.dataVersion() else {
            invalidateDatabase(dataRoot)
            return .unreadable
        }
        let key = SQLiteCacheKey(dataRoot: dataRoot, sessionID: sessionID)
        if let cached = sqliteCache[key], cached.handleToken == handle.token, cached.dataVersion == version {
            return cached.outcome
        }
        metricsValue.sqliteQueries += 1
        let outcome = handle.queryName(sessionID: sessionID)
        if outcome == .unreadable {
            invalidateDatabase(dataRoot)
            return .unreadable
        }
        if sqliteCache.count >= Self.maxCachedEntries {
            sqliteCache.removeAll(keepingCapacity: true)
        }
        sqliteCache[key] = VersionedTitle(handleToken: handle.token, dataVersion: version, outcome: outcome)
        return outcome
    }

    private func invalidateDatabase(_ dataRoot: String) {
        dbHandles.removeValue(forKey: dataRoot)
        sqliteCache = sqliteCache.filter { $0.key.dataRoot != dataRoot }
    }
}

extension CodexPluginCore: AgentSessionTitleProviding {
    public func nativeSessionTitle(for query: AgentSessionTitleQuery) async -> String? {
        guard UUID(uuidString: query.sessionID) != nil else { return nil }
        // Account isolation (D5): never guess a default home if process roots
        // could not be verified.
        guard let invocation = query.invocation else { return nil }
        let baseHome: URL
        if let override = invocation.configurationRoots[distribution.homeVariable] {
            guard override.hasPrefix("/"), !override.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            baseHome = URL(fileURLWithPath: override).standardizedFileURL
        } else {
            baseHome = distribution.defaultHome(environment: [:])
        }
        let dataRoot: URL = switch distribution {
        case .codex:
            baseHome
        case .traex:
            baseHome.appendingPathComponent("cli").standardizedFileURL
        }
        return await CodexSessionTitleCache.shared.title(dataRoot: dataRoot.path, sessionID: query.sessionID)
    }
}
