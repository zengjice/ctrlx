import CSQLite
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CodexPluginCore

@Suite("Codex & Traex Session Title Reader")
struct CodexSessionTitleReaderTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-title-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func createThreadsDB(
        at path: String,
        rows: [(id: String, name: String?, title: String?, firstUserMessage: String?, source: String?)]
    ) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
        let schema = """
        CREATE TABLE IF NOT EXISTS threads (
            id TEXT PRIMARY KEY,
            name TEXT,
            title TEXT,
            first_user_message TEXT,
            source TEXT
        );
        """
        #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        for row in rows {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO threads(id, name, title, first_user_message, source) VALUES (?, ?, ?, ?, ?)", -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, (row.id as NSString).utf8String, -1, nil)
            if let name = row.name {
                sqlite3_bind_text(stmt, 2, (name as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 2)
            }
            if let title = row.title {
                sqlite3_bind_text(stmt, 3, (title as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            if let prompt = row.firstUserMessage {
                sqlite3_bind_text(stmt, 4, (prompt as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            if let source = row.source {
                sqlite3_bind_text(stmt, 5, (source as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 5)
            }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }
    }

    private func writeIndex(_ lines: [String], to root: URL) throws {
        let content = lines.joined(separator: "\n") + "\n"
        try content.write(to: root.appendingPathComponent("session_index.jsonl"), atomically: true, encoding: .utf8)
    }

    @Test("Reads latest append-only session_index entry and honors explicit clear over stale SQLite")
    func sessionIndexAppendAndExplicitClear() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = UUID().uuidString.lowercased()
        let cache = CodexSessionTitleCache()

        try createThreadsDB(at: root.appendingPathComponent("state_5.sqlite").path, rows: [
            (sid, "Stale SQLite Title", "Very long raw prompt text", "Very long raw prompt text", "cli"),
        ])
        try writeIndex([
            #"{"id":"\#(sid)","thread_name":"Initial Title","updated_at":"2026-12-26T00:00:00Z"}"#,
            #"{"id":"\#(sid)","thread_name":"Refined Title","updated_at":"2026-12-26T00:01:00Z"}"#,
        ], to: root)

        let first = await cache.title(dataRoot: root.path, sessionID: sid)
        #expect(first == "Refined Title")
        let m1 = await cache.metrics()
        #expect(m1.indexReads == 1)

        // Cached repeat read does not re-parse unchanged index.
        let cachedRepeat = await cache.title(dataRoot: root.path, sessionID: sid)
        #expect(cachedRepeat == "Refined Title")
        #expect(await cache.metrics().indexReads == 1)

        // Explicitly clearing thread_name must return nil and NOT resurrect Stale SQLite Title.
        try writeIndex([
            #"{"id":"\#(sid)","thread_name":"Initial Title","updated_at":"2026-12-26T00:00:00Z"}"#,
            #"{"id":"\#(sid)","thread_name":"Refined Title","updated_at":"2026-12-26T00:01:00Z"}"#,
            #"{"id":"\#(sid)","thread_name":"","updated_at":"2026-12-26T00:02:00Z"}"#,
        ], to: root)

        let cleared = await cache.title(dataRoot: root.path, sessionID: sid)
        #expect(cleared == nil)
        #expect(await cache.metrics().indexReads == 2)
    }

    @Test("Malformed trailing session_index record fails closed instead of falling back to stale SQLite")
    func malformedTrailingIndexFailsClosed() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = UUID().uuidString.lowercased()
        let cache = CodexSessionTitleCache()

        try createThreadsDB(at: root.appendingPathComponent("state_5.sqlite").path, rows: [
            (sid, "Stale SQLite Name", "Raw prompt", "Raw prompt", "cli"),
        ])
        try writeIndex([
            #"{"id":"\#(sid)","thread_name":"Named"}"#,
            #"{corrupt trailing line"#,
        ], to: root)

        #expect(await cache.title(dataRoot: root.path, sessionID: sid) == nil)
    }

    @Test("Falls back to state_5.sqlite threads.name only; never reads threads.title or subagent rows; invalidates on WAL commit")
    func sqliteFallbackExcludesPromptAndSubagentAndInvalidates() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let namedID = UUID().uuidString.lowercased()
        let promptOnlyID = UUID().uuidString.lowercased()
        let subagentID = UUID().uuidString.lowercased()
        let dbPath = root.appendingPathComponent("state_5.sqlite").path
        let cache = CodexSessionTitleCache()

        try createThreadsDB(at: dbPath, rows: [
            (namedID, "Fix OAuth refresh", "Please fix OAuth refresh...", "Please fix OAuth refresh...", "cli"),
            (promptOnlyID, nil, "Raw user prompt must never become title", "Raw user prompt must never become title", "cli"),
            (subagentID, "Subagent worker", "Subagent prompt", "Subagent prompt", #"{"subagent":"review"}"#),
        ])

        #expect(await cache.title(dataRoot: root.path, sessionID: namedID) == "Fix OAuth refresh")
        #expect(await cache.title(dataRoot: root.path, sessionID: promptOnlyID) == nil)
        #expect(await cache.title(dataRoot: root.path, sessionID: subagentID) == nil)

        let beforeRepeat = await cache.metrics().sqliteQueries
        #expect(await cache.title(dataRoot: root.path, sessionID: namedID) == "Fix OAuth refresh")
        #expect(await cache.metrics().sqliteQueries == beforeRepeat)

        // Update threads.name via a separate WAL connection -> PRAGMA data_version advances.
        try createThreadsDB(at: dbPath, rows: [
            (namedID, "Fix OAuth refresh v2", "Please fix OAuth refresh...", "Please fix OAuth refresh...", "cli"),
        ])
        #expect(await cache.title(dataRoot: root.path, sessionID: namedID) == "Fix OAuth refresh v2")
        #expect(await cache.metrics().sqliteQueries > beforeRepeat)
    }

    @Test("Cross-account isolation with identical sessionID for Codex and Traex; nil invocation fails closed")
    func crossAccountIsolationForCodexAndTraex() async throws {
        let rootA = try makeTempDir()
        let rootB = try makeTempDir()
        let traeRoot = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
            try? FileManager.default.removeItem(at: traeRoot)
        }
        let sid = UUID().uuidString.lowercased()

        try writeIndex([#"{"id":"\#(sid)","thread_name":"Account A Session"}"#], to: rootA)
        try writeIndex([#"{"id":"\#(sid)","thread_name":"Account B Session"}"#], to: rootB)

        let traeCLI = traeRoot.appendingPathComponent("cli", isDirectory: true)
        try FileManager.default.createDirectory(at: traeCLI, withIntermediateDirectories: true)
        try writeIndex([#"{"id":"\#(sid)","thread_name":"Traex Session"}"#], to: traeCLI)

        let codex = CodexPluginCore(distribution: .codex)
        let traex = CodexPluginCore(distribution: .traex)

        let invA = AgentResumeInvocation(executable: "/usr/bin/codex", arguments: [], configurationRoots: ["CODEX_HOME": rootA.path])
        let invB = AgentResumeInvocation(executable: "/usr/bin/codex", arguments: [], configurationRoots: ["CODEX_HOME": rootB.path])
        let invTrae = AgentResumeInvocation(executable: "/usr/bin/traex", arguments: [], configurationRoots: ["TRAE_HOME": traeRoot.path])

        #expect(await codex.nativeSessionTitle(for: .init(sessionID: sid, invocation: invA)) == "Account A Session")
        #expect(await codex.nativeSessionTitle(for: .init(sessionID: sid, invocation: invB)) == "Account B Session")
        #expect(await codex.nativeSessionTitle(for: .init(sessionID: sid, invocation: nil)) == nil)
        #expect(await traex.nativeSessionTitle(for: .init(sessionID: sid, invocation: invTrae)) == "Traex Session")
        #expect(await traex.nativeSessionTitle(for: .init(sessionID: sid, invocation: nil)) == nil)
    }

    @Test("R6: Excludes subagent threads even when session_index.jsonl has a non-empty thread_name, while preserving index-only and normal CLI sessions")
    func subagentExcludedAcrossSessionIndexAndSQLite() async throws {
        let rootWithDB = try makeTempDir()
        let rootIndexOnly = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: rootWithDB)
            try? FileManager.default.removeItem(at: rootIndexOnly)
        }

        let subagentID = UUID().uuidString.lowercased()
        let normalID = UUID().uuidString.lowercased()
        let indexOnlyID = UUID().uuidString.lowercased()
        let clearedID = UUID().uuidString.lowercased()
        let cache = CodexSessionTitleCache()

        try createThreadsDB(at: rootWithDB.appendingPathComponent("state_5.sqlite").path, rows: [
            (subagentID, "Subagent SQLite", "Prompt", "Prompt", #"{"subagent":"explorer"}"#),
            (normalID, "Older SQLite Name", "Prompt", "Prompt", "cli"),
            (clearedID, "Stale SQLite Name", "Prompt", "Prompt", "cli"),
        ])
        try writeIndex([
            #"{"id":"\#(subagentID)","thread_name":"Subagent Indexed Title"}"#,
            #"{"id":"\#(normalID)","thread_name":"Newer Index Title"}"#,
            #"{"id":"\#(clearedID)","thread_name":""}"#,
        ], to: rootWithDB)

        try writeIndex([
            #"{"id":"\#(indexOnlyID)","thread_name":"Index Only Session"}"#,
        ], to: rootIndexOnly)

        // Subagent row in state_5.sqlite blocks session_index.jsonl title.
        #expect(await cache.title(dataRoot: rootWithDB.path, sessionID: subagentID) == nil)
        // Normal CLI session still prefers newer session_index.jsonl title.
        #expect(await cache.title(dataRoot: rootWithDB.path, sessionID: normalID) == "Newer Index Title")
        // Explicit clear still returns nil (does not resurrect SQLite).
        #expect(await cache.title(dataRoot: rootWithDB.path, sessionID: clearedID) == nil)
        // Index-only root (no state_5.sqlite) still resolves cleanly.
        #expect(await cache.title(dataRoot: rootIndexOnly.path, sessionID: indexOnlyID) == "Index Only Session")
    }

    @Test("R6: Fails closed when session_index.jsonl hits but existing state_5.sqlite is corrupt or missing threads schema, while keeping ENOENT index-only compatible")
    func corruptOrIncompleteSQLiteFailsClosedOnIndexHit() async throws {
        let corruptRoot = try makeTempDir()
        let missingTableRoot = try makeTempDir()
        let indexOnlyRoot = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: corruptRoot)
            try? FileManager.default.removeItem(at: missingTableRoot)
            try? FileManager.default.removeItem(at: indexOnlyRoot)
        }

        let sid = UUID().uuidString.lowercased()
        let indexLine = [#"{"id":"\#(sid)","thread_name":"Indexed Title"}"#]
        try writeIndex(indexLine, to: corruptRoot)
        try writeIndex(indexLine, to: missingTableRoot)
        try writeIndex(indexLine, to: indexOnlyRoot)

        // 1. Corrupt non-SQLite bytes in state_5.sqlite -> fail closed (nil).
        try Data("not-a-valid-sqlite-database".utf8)
            .write(to: corruptRoot.appendingPathComponent("state_5.sqlite"))

        // 2. Valid SQLite file without the `threads` table -> fail closed (nil).
        var db: OpaquePointer?
        #expect(sqlite3_open(missingTableRoot.appendingPathComponent("state_5.sqlite").path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TABLE other (id TEXT PRIMARY KEY);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let cache = CodexSessionTitleCache()
        #expect(await cache.title(dataRoot: corruptRoot.path, sessionID: sid) == nil)
        #expect(await cache.title(dataRoot: missingTableRoot.path, sessionID: sid) == nil)
        // Truly absent state_5.sqlite (ENOENT) still honors index-only compatibility.
        #expect(await cache.title(dataRoot: indexOnlyRoot.path, sessionID: sid) == "Indexed Title")
    }
}
