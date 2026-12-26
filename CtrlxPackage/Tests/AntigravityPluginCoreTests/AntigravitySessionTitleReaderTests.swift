import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

private actor StubAntigravitySidecar: PluginCore {
    func initialize(_: PluginEnv, host _: any PluginHost) async throws {}
    func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async {}
    func refreshProjects() async {}
    func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
    func install(configRoot _: String?) async throws -> InstallResult { .installed(message: "ok") }
    func uninstall(configRoot _: String?) async throws {}
    func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "1.0") }
    func shutdown() async {}
    func applySettings(_: Data) async -> SettingsResult { .applied }
}

@Suite("Antigravity Session Title Reader")
struct AntigravitySessionTitleReaderTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-title-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("antigravity-cli", isDirectory: true),
            withIntermediateDirectories: true
        )
        return root
    }

    private func writeSummariesDB(
        root: URL,
        rows: [(id: String, title: String, nonTopLevel: Int)]
    ) throws {
        let path = root.appendingPathComponent("antigravity-cli/conversation_summaries.db").path
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
        let schema = """
        CREATE TABLE IF NOT EXISTS conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            non_top_level NUMERIC NOT NULL DEFAULT 0,
            status TEXT NOT NULL DEFAULT 'CASCADE_RUN_STATUS_IDLE',
            not_fully_idle INTEGER NOT NULL DEFAULT 0,
            last_user_input_step_index INTEGER NOT NULL DEFAULT 0,
            last_user_input_time TEXT NOT NULL DEFAULT '',
            step_count INTEGER NOT NULL DEFAULT 1,
            last_modified_time TEXT NOT NULL DEFAULT ''
        );
        """
        #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        for row in rows {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO conversation_summaries(conversation_id, title, non_top_level) VALUES (?, ?, ?)", -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, (row.id as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (row.title as NSString).utf8String, -1, nil)
            sqlite3_bind_int(stmt, 3, Int32(row.nonTopLevel))
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }
    }

    @Test("Reads top-level title, excludes non_top_level subagents, handles clear/corrupt DB, and invalidates via data_version")
    func readsTopLevelExcludesSubagentsAndInvalidatesCache() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let topID = UUID().uuidString.lowercased()
        let subID = UUID().uuidString.lowercased()
        let emptyID = UUID().uuidString.lowercased()
        let cache = AntigravityNativeStateCache()

        try writeSummariesDB(root: root, rows: [
            (topID, "Debug Workflow Handoff", 0),
            (subID, "Subagent Explorer", 1),
            (emptyID, "   ", 0),
        ])

        #expect(await cache.title(root: root.path, conversationID: topID) == "Debug Workflow Handoff")
        #expect(await cache.title(root: root.path, conversationID: subID) == nil)
        #expect(await cache.title(root: root.path, conversationID: emptyID) == nil)

        let queriesBefore = await cache.metrics().summaryQueries
        #expect(await cache.title(root: root.path, conversationID: topID) == "Debug Workflow Handoff")
        #expect(await cache.metrics().summaryQueries == queriesBefore)

        // WAL update advances PRAGMA data_version and invalidates cache.
        try writeSummariesDB(root: root, rows: [(topID, "Debug Workflow Handoff v2", 0)])
        #expect(await cache.title(root: root.path, conversationID: topID) == "Debug Workflow Handoff v2")
        #expect(await cache.metrics().summaryQueries > queriesBefore)

        // Clearing title returns nil.
        try writeSummariesDB(root: root, rows: [(topID, "", 0)])
        #expect(await cache.title(root: root.path, conversationID: topID) == nil)
    }

    @Test("Cross-account isolation with identical conversationID; nil invocation fails closed; corrupt DB fails safely")
    func crossAccountIsolationAndCorruptDB() async throws {
        let rootA = try makeRoot()
        let rootB = try makeRoot()
        let corruptRoot = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
            try? FileManager.default.removeItem(at: corruptRoot)
        }
        let cid = UUID().uuidString.lowercased()

        try writeSummariesDB(root: rootA, rows: [(cid, "AGY Account A", 0)])
        try writeSummariesDB(root: rootB, rows: [(cid, "AGY Account B", 0)])
        try Data("not-a-sqlite-db".utf8).write(to: corruptRoot.appendingPathComponent("antigravity-cli/conversation_summaries.db"))

        let liveCache = AntigravityNativeStateCache()
        let core = AntigravityPluginCore(sidecar: StubAntigravitySidecar())

        await withDependencies {
            $0[AntigravityNativeStateClient.self] = .liveCached(cache: liveCache)
        } operation: {
            let invA = AgentResumeInvocation(executable: "/usr/bin/agy", arguments: [], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": rootA.path])
            let invB = AgentResumeInvocation(executable: "/usr/bin/agy", arguments: [], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": rootB.path])
            let invCorrupt = AgentResumeInvocation(executable: "/usr/bin/agy", arguments: [], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": corruptRoot.path])

            #expect(await core.nativeSessionTitle(for: .init(sessionID: cid, invocation: invA)) == "AGY Account A")
            #expect(await core.nativeSessionTitle(for: .init(sessionID: cid, invocation: invB)) == "AGY Account B")
            #expect(await core.nativeSessionTitle(for: .init(sessionID: cid, invocation: invCorrupt)) == nil)
            #expect(await core.nativeSessionTitle(for: .init(sessionID: cid, invocation: nil)) == nil)

            // R5: Custom ANTIGRAVITY_APP_DATA_DIR must fail closed even when
            // ANTIGRAVITY_GEMINI_DIR (or default ~/.gemini) has a matching DB.
            let invRelocated = AgentResumeInvocation(
                executable: "/usr/bin/agy",
                arguments: [],
                configurationRoots: [
                    "ANTIGRAVITY_GEMINI_DIR": rootA.path,
                    "ANTIGRAVITY_APP_DATA_DIR": "/tmp/custom-agy-app-data",
                ]
            )
            #expect(await core.nativeSessionTitle(for: .init(sessionID: cid, invocation: invRelocated)) == nil)
        }
    }
}
