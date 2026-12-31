import CtrlxServerCore
import CryptoKit
import CSQLite
import CtrlxPluginProtocol
import Darwin
import Foundation

/// One disposable database per verified source. The owning ChatIndexSession
/// serializes every statement, including the cursor update in each transaction.
final package class AgentChatDatabase {
    package struct Failure: Error {
        package let code: Int32

        package var corrupt: Bool {
            code == SQLITE_CORRUPT || code == SQLITE_NOTADB
        }
    }

    package enum Value {
        case integer(Int64)
        case text(String)
        case blob(Data)
        case null
    }

    package struct Row {
        package let statement: OpaquePointer

        package func integer(_ index: Int32) -> Int64 {
            sqlite3_column_int64(statement, index)
        }

        package func text(_ index: Int32) -> String? {
            sqlite3_column_text(statement, index).map { String(cString: $0) }
        }

        package func data(_ index: Int32) -> Data? {
            sqlite3_column_blob(statement, index).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, index))) }
        }
    }

    private var handle: OpaquePointer?
    package let temporary: Bool

    package init(url: URL?) throws {
        self.temporary = url == nil
        if let url {
            let folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var info = stat()
            guard
                lstat(folder.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
                info.st_mode & 0o077 == 0 else { throw Failure(code: SQLITE_PERM) }
            let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
            guard fd >= 0 else { throw Failure(code: SQLITE_CANTOPEN) }
            defer { close(fd) }
            guard
                fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
                info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw Failure(code: SQLITE_PERM) }
            // Expiry follows use even when the native conversation is read-only.
            if info.st_size > 0, time(nil) - info.st_mtimespec.tv_sec > 3_600 {
                _ = futimens(fd, nil)
            }
        }
        let path = try url.map { try ChatLogFile.physicalDirectory($0.deletingLastPathComponent().path) + "/" + $0.lastPathComponent } ?? ":memory:"
        let result = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil)
        guard result == SQLITE_OK else { throw Failure(code: result) }
        try run("PRAGMA trusted_schema=OFF")
        try run("PRAGMA temp_store=MEMORY")
        try run("PRAGMA page_size=4096")
        try run("PRAGMA cache_size=-2048")
        try run("PRAGMA max_page_count=\(temporary ? 2_048 : 16_384)")
        try run("CREATE TABLE IF NOT EXISTS checkpoint(id INTEGER PRIMARY KEY, value BLOB NOT NULL)")
        try run("""
        CREATE TABLE IF NOT EXISTS events (
          pos INTEGER PRIMARY KEY, end INTEGER NOT NULL, message TEXT, prompt BLOB,
          turn TEXT, step TEXT, damaged INTEGER NOT NULL, digest BLOB NOT NULL, body BLOB
        )
        """)
        try run("CREATE INDEX IF NOT EXISTS messages ON events(pos) WHERE message IS NOT NULL")
        try run("CREATE INDEX IF NOT EXISTS identity ON events(message) WHERE message IS NOT NULL")
        try run("CREATE INDEX IF NOT EXISTS ledger ON events(prompt) WHERE prompt IS NOT NULL")
        try run("CREATE INDEX IF NOT EXISTS turns ON events(pos) WHERE turn IS NOT NULL")
        try run("CREATE INDEX IF NOT EXISTS gaps ON events(pos) WHERE damaged=1")
        try run("CREATE TABLE IF NOT EXISTS recovery(step TEXT PRIMARY KEY, pos INTEGER, end INTEGER, digest BLOB, prompt BLOB)")
    }

    deinit { sqlite3_close(handle) }

    package func transaction(_ work: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try work()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    package func run(_ sql: String, _ values: [Value] = [], row: (Row) throws -> Void = { _ in }) throws {
        var raw: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &raw, nil) == SQLITE_OK, let raw else {
            throw Failure(code: sqlite3_errcode(handle))
        }
        defer { sqlite3_finalize(raw) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let slot = Int32(index + 1)
            let result: Int32 = switch value {
            case let .integer(n): sqlite3_bind_int64(raw, slot, n)
            case let .text(text): sqlite3_bind_text(raw, slot, text, -1, transient)
            case let .blob(data): data.withUnsafeBytes { sqlite3_bind_blob(raw, slot, $0.baseAddress, Int32($0.count), transient) }
            case .null: sqlite3_bind_null(raw, slot)
            }
            guard result == SQLITE_OK else { throw Failure(code: result) }
        }
        while true {
            switch sqlite3_step(raw) {
            case SQLITE_ROW: try row(.init(statement: raw))
            case SQLITE_DONE: return
            default: throw Failure(code: sqlite3_errcode(handle))
            }
        }
    }

    package func number(_ sql: String, _ values: [Value] = []) throws -> Int64? {
        var value: Int64?
        try run(sql, values) { value = $0.integer(0) }
        return value
    }

    /// Keep room for live appends even when a large history fills the cache.
    package func hasBackfillSpace() throws -> Bool {
        let limit = try number("PRAGMA max_page_count") ?? 0
        let used = try number("PRAGMA page_count") ?? limit
        let reusable = try number("PRAGMA freelist_count") ?? 0
        return limit - used + reusable > 512
    }

    package func reset() throws {
        try run("DELETE FROM events")
        try run("DELETE FROM recovery")
        try run("DELETE FROM checkpoint")
    }

    package func checkpoint() throws -> ChatIndexProgress? {
        var saved: ChatIndexProgress?
        try run("SELECT value FROM checkpoint WHERE id=1") { row in
            guard let data = row.data(0) else { return }
            saved = try? JSONDecoder().decode(ChatIndexProgress.self, from: data)
        }
        return saved
    }

    package func save(_ progress: ChatIndexProgress) throws {
        try run("INSERT OR REPLACE INTO checkpoint VALUES(1,?)", [.blob(JSONEncoder().encode(progress))])
    }

    package static func digest(_ text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    package func insert(_ line: ChatLogScanner.Line, id: UUID?, file: ChatLogFile) throws {
        let record = line.record
        guard record.input != nil || record.turnID != nil || !record.parts.isEmpty || record.barrier || record.truncated else { return }
        // Never cache an orphaned result body. Its call may be private, or
        // still outside the covered window during reverse backfill.
        var publicRecord = record
        publicRecord.parts = record.parts.map { part in
            if case let .result(id, name, exit, _) = part {
                return .result(id: id, name: name, exit: exit, text: nil)
            }
            return part
        }
        let data = try JSONEncoder().encode(publicRecord)
        // Antigravity output is displayable only inside an explicit turn.
        let verifyStep = record.stepKey != nil && record.input == nil && !record.parts.isEmpty
        // Keep short projections inline. Large tool output is only needed
        // when reading its own page, never to locate the next message.
        let inlineLimit = record.input == nil ? 512 : 4_096
        let indirect = data.count > inlineLimit || verifyStep
        try run("INSERT OR REPLACE INTO events VALUES(?,?,?,?,?,?,?,?,?)", [
            .integer(line.range.lowerBound), .integer(line.range.upperBound),
            id.map { .text($0.uuidString) } ?? .null, record.input.map { .blob(Self.digest($0)) } ?? .null,
            record.turnID.map(Value.text) ?? .null, record.stepKey.map(Value.text) ?? .null, .integer(record.truncated ? 1 : 0),
            .blob(file.signature(line.range)), indirect ? .null : .blob(data),
        ])
    }
}
