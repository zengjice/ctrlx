import CSQLite
import Darwin
import Foundation
import Synchronization

/// Version-gated persistent read-only SQLite handle pool for
/// `AntigravityPluginCore.summaryMarksNonTopLevel(databasePath:conversationID:)`.
///
/// Reuses WAL-compatible read-only connections, caches `PRAGMA table_info` columns
/// per `PRAGMA schema_version`, and gates per-conversation lookup results on
/// `(handleToken, PRAGMA data_version)`. Drops connections immediately on file
/// replacement (`dev`/`ino` change), lock contention, or SQLite errors.
final class AntigravitySummaryHierarchyCache: Sendable {
    static let shared = AntigravitySummaryHierarchyCache()

    struct Metrics: Equatable, Sendable {
        var databaseOpens = 0
        var schemaReads = 0
        var queries = 0
    }

    private struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        static func readRegularLstat(path: String) -> Self? {
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            return Self(device: info.st_dev, inode: info.st_ino)
        }
    }

    private struct ResultKey: Hashable, Sendable {
        let path: String
        let lowerConversationID: String
    }

    private struct CachedResult: Sendable {
        let handleToken: UUID
        let dataVersion: Int64
        let isNonTopLevel: Bool
    }

    private enum QueryOutcome {
        case resolved(Bool)
        case transientError
    }

    final private class HierarchyHandle: @unchecked Sendable {
        private static let candidateColumns: Set = [
            "parent_conversation_id",
            "spawner_conversation_id",
            "nesting_depth",
            "non_top_level",
            "battle_id",
        ]

        let token = UUID()
        let path: String
        let identity: FileIdentity
        let connection: OpaquePointer
        var lastUsed: ContinuousClock.Instant
        private var dataVersionStmt: OpaquePointer?
        private var schemaVersionStmt: OpaquePointer?
        private var cachedSchemaVersion: Int64?
        private var availableColumns: [String] = []
        private var queryStmt: OpaquePointer?

        init?(path: String, identity: FileIdentity, now: ContinuousClock.Instant) {
            var handle: OpaquePointer?
            var openStatus = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
            if openStatus != SQLITE_OK {
                if let handle {
                    sqlite3_close(handle)
                }
                handle = nil
                if AntigravityNativeReplyReader.isTransientSQLiteCode(openStatus) {
                    return nil
                }
                openStatus = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
            }
            guard openStatus == SQLITE_OK, let handle else {
                if let handle {
                    sqlite3_close(handle)
                }
                return nil
            }
            sqlite3_busy_timeout(handle, 50)
            guard sqlite3_exec(handle, "PRAGMA query_only = ON; PRAGMA trusted_schema = OFF;", nil, nil, nil) == SQLITE_OK else {
                sqlite3_close(handle)
                return nil
            }
            var dataStmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "PRAGMA data_version", -1, &dataStmt, nil) == SQLITE_OK, let dataStmt else {
                sqlite3_close(handle)
                return nil
            }
            var schemaStmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "PRAGMA schema_version", -1, &schemaStmt, nil) == SQLITE_OK, let schemaStmt else {
                sqlite3_finalize(dataStmt)
                sqlite3_close(handle)
                return nil
            }
            self.path = path
            self.identity = identity
            self.connection = handle
            self.lastUsed = now
            self.dataVersionStmt = dataStmt
            self.schemaVersionStmt = schemaStmt
        }

        deinit {
            if let queryStmt {
                sqlite3_finalize(queryStmt)
            }
            if let schemaVersionStmt {
                sqlite3_finalize(schemaVersionStmt)
            }
            if let dataVersionStmt {
                sqlite3_finalize(dataVersionStmt)
            }
            sqlite3_close(connection)
        }

        func readVersions() -> (dataVersion: Int64, schemaVersion: Int64)? {
            guard let dataVersionStmt, let schemaVersionStmt else { return nil }
            sqlite3_reset(dataVersionStmt)
            defer { sqlite3_reset(dataVersionStmt) }
            guard sqlite3_step(dataVersionStmt) == SQLITE_ROW else { return nil }
            let dataVersion = sqlite3_column_int64(dataVersionStmt, 0)

            sqlite3_reset(schemaVersionStmt)
            defer { sqlite3_reset(schemaVersionStmt) }
            guard sqlite3_step(schemaVersionStmt) == SQLITE_ROW else { return nil }
            let schemaVersion = sqlite3_column_int64(schemaVersionStmt, 0)
            return (dataVersion, schemaVersion)
        }

        func ensureSchema(schemaVersion: Int64, didReadSchema: inout Bool) -> Bool {
            if cachedSchemaVersion == schemaVersion {
                return true
            }
            didReadSchema = true
            if let queryStmt {
                sqlite3_finalize(queryStmt)
                self.queryStmt = nil
            }
            availableColumns = []
            var infoStmt: OpaquePointer?
            guard sqlite3_prepare_v2(connection, "PRAGMA table_info(conversation_summaries);", -1, &infoStmt, nil) == SQLITE_OK, let infoStmt else {
                return false
            }
            defer { sqlite3_finalize(infoStmt) }
            var found: [String] = []
            while true {
                let rc = sqlite3_step(infoStmt)
                if rc == SQLITE_ROW {
                    if let namePtr = sqlite3_column_text(infoStmt, 1) {
                        let name = String(cString: namePtr)
                        if Self.candidateColumns.contains(name) {
                            found.append(name)
                        }
                    }
                } else if rc == SQLITE_DONE {
                    break
                } else {
                    return false
                }
            }
            if !found.isEmpty {
                let sql = "SELECT \(found.joined(separator: ", ")) FROM conversation_summaries WHERE LOWER(conversation_id) = LOWER(?)"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(connection, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    return false
                }
                queryStmt = stmt
            }
            availableColumns = found
            cachedSchemaVersion = schemaVersion
            return true
        }

        func queryIsNonTopLevel(conversationID: String) -> QueryOutcome {
            guard !availableColumns.isEmpty else { return .resolved(false) }
            guard let stmt = queryStmt else { return .transientError }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            defer {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
            }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard conversationID.withCString({ sqlite3_bind_text(stmt, 1, $0, -1, transient) }) == SQLITE_OK else {
                return .transientError
            }
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE {
                return .resolved(false)
            }
            guard rc == SQLITE_ROW else {
                return .transientError
            }

            for (index, column) in availableColumns.enumerated() {
                let col = Int32(index)
                let type = sqlite3_column_type(stmt, col)
                guard type != SQLITE_NULL else { continue }
                switch column {
                case "parent_conversation_id",
                     "spawner_conversation_id",
                     "battle_id":
                    if let ptr = sqlite3_column_text(stmt, col) {
                        let value = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !value.isEmpty {
                            return .resolved(true)
                        }
                    }
                default:
                    if type == SQLITE_INTEGER {
                        if sqlite3_column_int64(stmt, col) > 0 {
                            return .resolved(true)
                        }
                    } else if type == SQLITE_FLOAT {
                        if sqlite3_column_double(stmt, col) > 0 {
                            return .resolved(true)
                        }
                    } else if let ptr = sqlite3_column_text(stmt, col) {
                        let value = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if value == "true" || value == "yes" || (Int(value) ?? 0) > 0 {
                            return .resolved(true)
                        }
                    }
                }
            }
            return .resolved(false)
        }
    }

    private struct State {
        var generation: UInt64 = 0
        var handles: [String: HierarchyHandle] = [:]
        var results: [ResultKey: CachedResult] = [:]
        var metrics = Metrics()
    }

    private static let maxCachedHandles = 8
    private static let maxCachedResults = 128

    private let idleTTL: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let state = Mutex(State())

    /// `idleTTL` performs lazy eviction on subsequent accesses (no background
    /// timer); `clear()` actively releases all cached handles and results
    /// (called from `AntigravityPluginCore.shutdown()`).
    init(
        idleTTL: Duration = .seconds(30),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.idleTTL = idleTTL
        self.now = now
    }

    func metrics() -> Metrics {
        state.withLock { $0.metrics }
    }

    func clear() {
        state.withLock { s in
            s.generation &+= 1
            s.handles.removeAll()
            s.results.removeAll()
        }
    }

    func isNonTopLevel(
        databasePath: String,
        conversationID: String,
        beforeCommit: (() -> Void)? = nil
    ) -> Bool {
        guard let identity = FileIdentity.readRegularLstat(path: databasePath) else {
            invalidateDatabase(databasePath)
            return false
        }

        let currentTime = now()
        let checkout: (reused: HierarchyHandle?, generation: UInt64) = state.withLock { s in
            pruneIdleHandles(&s, now: currentTime)
            let generation = s.generation
            guard let existing = s.handles.removeValue(forKey: databasePath) else { return (nil, generation) }
            if existing.identity == identity {
                existing.lastUsed = currentTime
                return (existing, generation)
            }
            s.results = s.results.filter { $0.key.path != databasePath }
            return (nil, generation)
        }
        let cacheGeneration = checkout.generation

        let handle: HierarchyHandle
        if let checkedOut = checkout.reused {
            handle = checkedOut
        } else {
            state.withLock { $0.metrics.databaseOpens += 1 }
            guard let opened = HierarchyHandle(path: databasePath, identity: identity, now: currentTime) else {
                invalidateDatabase(databasePath)
                return false
            }
            handle = opened
        }

        var healthy = true
        defer {
            if healthy {
                checkinHandle(handle, generation: cacheGeneration)
            } else {
                invalidateDatabase(databasePath)
            }
        }

        guard let versions = handle.readVersions() else {
            healthy = false
            return false
        }

        let resultKey = ResultKey(path: databasePath, lowerConversationID: conversationID.lowercased())
        let cachedHit: Bool? = state.withLock { s in
            guard
                let cached = s.results[resultKey],
                cached.handleToken == handle.token,
                cached.dataVersion == versions.dataVersion else { return nil }
            return cached.isNonTopLevel
        }
        if let cachedHit {
            beforeCommit?()
            return cachedHit
        }

        var didReadSchema = false
        guard handle.ensureSchema(schemaVersion: versions.schemaVersion, didReadSchema: &didReadSchema) else {
            if didReadSchema {
                state.withLock { $0.metrics.schemaReads += 1 }
            }
            healthy = false
            return false
        }
        if didReadSchema {
            state.withLock { $0.metrics.schemaReads += 1 }
        }

        state.withLock { $0.metrics.queries += 1 }
        switch handle.queryIsNonTopLevel(conversationID: conversationID) {
        case let .resolved(value):
            beforeCommit?()
            state.withLock { s in
                guard s.generation == cacheGeneration else { return }
                if s.results.count >= Self.maxCachedResults, s.results[resultKey] == nil {
                    s.results.removeAll(keepingCapacity: true)
                }
                s.results[resultKey] = CachedResult(
                    handleToken: handle.token,
                    dataVersion: versions.dataVersion,
                    isNonTopLevel: value
                )
            }
            return value
        case .transientError:
            healthy = false
            return false
        }
    }

    private func checkinHandle(_ handle: HierarchyHandle, generation: UInt64) {
        let currentTime = now()
        handle.lastUsed = currentTime
        state.withLock { s in
            guard s.generation == generation else { return }
            pruneIdleHandles(&s, now: currentTime)
            guard s.handles[handle.path] == nil else { return }
            while s.handles.count >= Self.maxCachedHandles {
                guard let oldest = s.handles.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key else { break }
                s.handles.removeValue(forKey: oldest)
                s.results = s.results.filter { $0.key.path != oldest }
            }
            s.handles[handle.path] = handle
        }
    }

    private func invalidateDatabase(_ path: String) {
        state.withLock { s in
            s.handles.removeValue(forKey: path)
            s.results = s.results.filter { $0.key.path != path }
        }
    }

    private func pruneIdleHandles(_ s: inout State, now: ContinuousClock.Instant) {
        let expired = s.handles.compactMap { path, handle in
            handle.lastUsed.duration(to: now) >= idleTTL ? path : nil
        }
        for path in expired {
            s.handles.removeValue(forKey: path)
            s.results = s.results.filter { $0.key.path != path }
        }
    }
}
