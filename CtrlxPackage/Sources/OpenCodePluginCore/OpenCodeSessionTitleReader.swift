import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Dependencies
import Foundation

/// Read-only, account-isolated SQLite cache for OpenCode root session titles
/// (`opencode.db`), used when the live OpenCode control socket is unavailable.
public actor OpenCodeSessionTitleCache {
    public static let shared = OpenCodeSessionTitleCache()

    public struct Metrics: Equatable, Sendable {
        public var databaseOpens = 0
        public var sqliteQueries = 0
    }

    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t

        static func read(path: String) -> Self? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return Self(device: info.st_dev, inode: info.st_ino)
        }
    }

    private struct CacheKey: Hashable {
        let dbPath: String
        let sessionID: String
    }

    private struct VersionedTitle {
        let handleToken: UUID
        let dataVersion: Int64
        let title: String?
    }

    private enum QueryOutcome {
        case title(String)
        case missing
        case error
    }

    final private class SessionDatabaseHandle {
        let token = UUID()
        let device: dev_t
        let inode: ino_t
        private var db: OpaquePointer?
        private var dataVersionStatement: OpaquePointer?
        private var titleStatement: OpaquePointer?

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
            self.device = device
            self.inode = inode
            self.db = connection
            self.dataVersionStatement = versionStmt
        }

        deinit {
            if let titleStatement { sqlite3_finalize(titleStatement) }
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

        func queryTitle(sessionID: String) -> QueryOutcome {
            guard let statement = preparedTitleStatement() else {
                return .missing
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            return sessionID.withCString { pointer in
                guard sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK else {
                    return .error
                }
                let rc = sqlite3_step(statement)
                if rc == SQLITE_ROW {
                    guard let titlePtr = sqlite3_column_text(statement, 0) else {
                        return .missing
                    }
                    let title = String(cString: titlePtr).trimmingCharacters(in: .whitespacesAndNewlines)
                    return title.isEmpty ? .missing : .title(title)
                }
                return rc == SQLITE_DONE ? .missing : .error
            }
        }

        private func preparedTitleStatement() -> OpaquePointer? {
            if let titleStatement { return titleStatement }
            guard let db else { return nil }
            var statement: OpaquePointer?
            let sql = "SELECT title FROM session WHERE id = ? AND (parent_id IS NULL OR parent_id = '') LIMIT 1"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                return nil
            }
            titleStatement = statement
            return statement
        }
    }

    private static let maxCachedEntries = 128

    private var handles: [String: SessionDatabaseHandle] = [:]
    private var cache: [CacheKey: VersionedTitle] = [:]
    private var metricsValue = Metrics()

    public init() {}

    public func metrics() -> Metrics {
        metricsValue
    }

    public static func isPlaceholderTitle(_ raw: String) -> Bool {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty {
            return true
        }
        return normalized == "new session"
            || normalized.hasPrefix("new session -")
            || normalized == "child session"
            || normalized.hasPrefix("child session -")
    }

    public func title(dbPath: String, sessionID: String) -> String? {
        guard AgentForkSource.isValidSessionID(sessionID, pluginID: OpenCodePluginCore.pluginID) else {
            return nil
        }
        let standardizedPath = URL(fileURLWithPath: dbPath).standardizedFileURL.path
        guard let stamp = FileStamp.read(path: standardizedPath) else {
            invalidate(dbPath: standardizedPath)
            return nil
        }
        let handle: SessionDatabaseHandle
        if let existing = handles[standardizedPath], existing.device == stamp.device, existing.inode == stamp.inode {
            handle = existing
        } else {
            invalidate(dbPath: standardizedPath)
            metricsValue.databaseOpens += 1
            guard let opened = SessionDatabaseHandle(path: standardizedPath, device: stamp.device, inode: stamp.inode) else {
                return nil
            }
            handles[standardizedPath] = opened
            handle = opened
        }
        guard let version = handle.dataVersion() else {
            invalidate(dbPath: standardizedPath)
            return nil
        }
        let key = CacheKey(dbPath: standardizedPath, sessionID: sessionID)
        if let cached = cache[key], cached.handleToken == handle.token, cached.dataVersion == version {
            return cached.title
        }
        metricsValue.sqliteQueries += 1
        switch handle.queryTitle(sessionID: sessionID) {
        case let .title(raw):
            let resolved = Self.isPlaceholderTitle(raw) ? nil : raw
            store(key: key, token: handle.token, version: version, title: resolved)
            return resolved
        case .missing:
            store(key: key, token: handle.token, version: version, title: nil)
            return nil
        case .error:
            invalidate(dbPath: standardizedPath)
            return nil
        }
    }

    private func store(key: CacheKey, token: UUID, version: Int64, title: String?) {
        if cache.count >= Self.maxCachedEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = VersionedTitle(handleToken: token, dataVersion: version, title: title)
    }

    private func invalidate(dbPath: String) {
        handles.removeValue(forKey: dbPath)
        cache = cache.filter { $0.key.dbPath != dbPath }
    }
}

extension OpenCodePluginCore: AgentSessionTitleProviding {
    public func nativeSessionTitle(for query: AgentSessionTitleQuery) async -> String? {
        guard AgentForkSource.isValidSessionID(query.sessionID, pluginID: Self.pluginID) else {
            return nil
        }

        // Primary live source: kernel-authenticated private control socket bound to this PID.
        if let pidString = query.processID, let pid = Int32(pidString), let runtimeID = query.runtimeID {
            @Dependency(OpenCodeNativeControlClient.self) var control
            switch await control.sessionTitle(pid, runtimeID, query.sessionID, 1.5) {
            case let .title(raw):
                return OpenCodeSessionTitleCache.isPlaceholderTitle(raw) ? nil : raw
            case .emptyOrNotFound:
                return nil
            case .unavailable:
                break
            }
        }

        // Fallback: account-isolated read-only SQLite lookup when process roots are verified.
        guard let invocation = query.invocation else { return nil }
        let dbPath: String
        if let explicitDB = invocation.configurationRoots["OPENCODE_DB"] {
            guard explicitDB.hasPrefix("/"), !explicitDB.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            dbPath = explicitDB
        } else if let xdgData = invocation.configurationRoots["XDG_DATA_HOME"] {
            guard xdgData.hasPrefix("/"), !xdgData.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            dbPath = URL(fileURLWithPath: xdgData).appendingPathComponent("opencode/opencode.db").path
        } else {
            dbPath = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".local/share/opencode/opencode.db")
                .path
        }
        return await OpenCodeSessionTitleCache.shared.title(dbPath: dbPath, sessionID: query.sessionID)
    }
}
