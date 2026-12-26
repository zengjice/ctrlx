import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import OpenCodePluginCore

private actor StubOpenCodeSidecar: PluginCore {
    var nextEvent: PluginEvent?

    init(nextEvent: PluginEvent? = nil) {
        self.nextEvent = nextEvent
    }

    func setNextEvent(_ event: PluginEvent?) {
        nextEvent = event
    }

    func initialize(_: PluginEnv, host _: any PluginHost) async throws {}
    func handleIngress(_: IngressFrame) async -> PluginEvent? { nextEvent }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async {}
    func refreshProjects() async {}
    func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
    func install(configRoot _: String?) async throws -> InstallResult { .installed(message: "ok") }
    func uninstall(configRoot _: String?) async throws {}
    func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "1.0") }
    func shutdown() async {}
    func applySettings(_: Data) async -> SettingsResult { .applied }
}

@Suite("OpenCode Session Title Reader")
struct OpenCodeSessionTitleReaderTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode-title-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeSessionDB(
        at path: String,
        rows: [(id: String, parentID: String?, title: String?)]
    ) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
        let schema = """
        CREATE TABLE IF NOT EXISTS session (
            id TEXT PRIMARY KEY,
            parent_id TEXT,
            title TEXT
        );
        """
        #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        for row in rows {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO session(id, parent_id, title) VALUES (?, ?, ?)", -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, (row.id as NSString).utf8String, -1, nil)
            if let parentID = row.parentID {
                sqlite3_bind_text(stmt, 2, (parentID as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 2)
            }
            if let title = row.title {
                sqlite3_bind_text(stmt, 3, (title as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }
    }

    @Test("Filters OpenCode default placeholders and excludes child sessions in SQLite with WAL cache invalidation")
    func sqliteFallbackFiltersPlaceholdersAndChildren() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("opencode.db").path
        let cache = OpenCodeSessionTitleCache()

        try writeSessionDB(at: dbPath, rows: [
            ("ses_root1", nil, "Implement Tab Titles"),
            ("ses_placeholder", nil, "New session - 2026-12-26T00:00:00.000Z"),
            ("ses_child1", "ses_root1", "Subagent Title"),
        ])

        #expect(await cache.title(dbPath: dbPath, sessionID: "ses_root1") == "Implement Tab Titles")
        #expect(await cache.title(dbPath: dbPath, sessionID: "ses_placeholder") == nil)
        #expect(await cache.title(dbPath: dbPath, sessionID: "ses_child1") == nil)

        let queries = await cache.metrics().sqliteQueries
        #expect(await cache.title(dbPath: dbPath, sessionID: "ses_root1") == "Implement Tab Titles")
        #expect(await cache.metrics().sqliteQueries == queries)

        // WAL update invalidates cached title immediately.
        try writeSessionDB(at: dbPath, rows: [("ses_root1", nil, "Implement Tab Titles v2")])
        #expect(await cache.title(dbPath: dbPath, sessionID: "ses_root1") == "Implement Tab Titles v2")
        #expect(await cache.metrics().sqliteQueries > queries)
    }

    @Test("Prefers live control socket, respects authoritative empty/notFound, and isolates cross-account DBs")
    func controlSocketAndCrossAccountIsolation() async throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        let dbA = dirA.appendingPathComponent("opencode.db").path
        let dbB = dirB.appendingPathComponent("opencode.db").path
        try writeSessionDB(at: dbA, rows: [("ses_same1", nil, "DB Account A")])
        try writeSessionDB(at: dbB, rows: [("ses_same1", nil, "DB Account B")])

        let core = OpenCodePluginCore(sidecar: StubOpenCodeSidecar())
        let invA = AgentResumeInvocation(executable: "/usr/bin/opencode", arguments: [], configurationRoots: ["OPENCODE_DB": dbA])
        let invB = AgentResumeInvocation(executable: "/usr/bin/opencode", arguments: [], configurationRoots: ["OPENCODE_DB": dbB])

        // 1. Live control socket wins over DB and filters placeholders.
        await withDependencies {
            $0[OpenCodeNativeControlClient.self].sessionTitle = { _, _, _, _ in .title("Live Socket Title") }
        } operation: {
            #expect(await core.nativeSessionTitle(for: .init(sessionID: "ses_same1", processID: "42", runtimeID: "rt", invocation: invA)) == "Live Socket Title")
        }

        await withDependencies {
            $0[OpenCodeNativeControlClient.self].sessionTitle = { _, _, _, _ in .title("New session - 2026-12-26") }
        } operation: {
            #expect(await core.nativeSessionTitle(for: .init(sessionID: "ses_same1", processID: "42", runtimeID: "rt", invocation: invA)) == nil)
        }

        // 2. Authoritative .emptyOrNotFound does NOT fall back to stale DB title.
        await withDependencies {
            $0[OpenCodeNativeControlClient.self].sessionTitle = { _, _, _, _ in .emptyOrNotFound }
        } operation: {
            #expect(await core.nativeSessionTitle(for: .init(sessionID: "ses_same1", processID: "42", runtimeID: "rt", invocation: invA)) == nil)
        }

        // 3. When control socket is unavailable, DB lookup isolates by account and fails closed on nil invocation.
        await withDependencies {
            $0[OpenCodeNativeControlClient.self].sessionTitle = { _, _, _, _ in .unavailable }
        } operation: {
            #expect(await core.nativeSessionTitle(for: .init(sessionID: "ses_same1", processID: "42", runtimeID: "rt", invocation: invA)) == "DB Account A")
            #expect(await core.nativeSessionTitle(for: .init(sessionID: "ses_same1", processID: "42", runtimeID: "rt", invocation: invB)) == "DB Account B")
            #expect(await core.nativeSessionTitle(for: .init(sessionID: "ses_same1", processID: "42", runtimeID: "rt", invocation: nil)) == nil)
        }
    }

    @Test("OpenCodePluginCore drops advisory title updates for retired or non-active root sessions")
    func handleIngressFiltersNonActiveRootTitleHints() async throws {
        let sidecar = StubOpenCodeSidecar()
        let core = OpenCodePluginCore(sidecar: sidecar)

        func makeFrame(type: String, sessionID: String, parentID: String? = nil) throws -> IngressFrame {
            var info: [String: Any] = ["id": sessionID, "title": "Updated"]
            if let parentID { info["parentID"] = parentID }
            let payload = try JSONSerialization.data(withJSONObject: [
                "type": type,
                "properties": ["sessionID": sessionID, "info": info],
            ])
            return IngressFrame(pluginID: "opencode", context: ["TMUX_PANE": "%1", "OPENCODE_RUN_ID": "r1"], payload: payload)
        }

        // Create root1, then switch to root2 (retiring root1).
        _ = await core.handleIngress(try makeFrame(type: "session.created", sessionID: "ses_root1"))
        _ = await core.handleIngress(try makeFrame(type: "session.created", sessionID: "ses_root2"))

        // Advisory event for retired root1 is suppressed by OpenCodePluginCore.
        await sidecar.setNextEvent(PluginEvent(pluginID: "opencode", sessionID: "ses_root1", tmuxPane: "%1", sessionTitleChanged: true))
        let retiredResult = await core.handleIngress(try makeFrame(type: "session.updated", sessionID: "ses_root1"))
        #expect(retiredResult == nil)

        // Advisory event for active root2 passes through.
        await sidecar.setNextEvent(PluginEvent(pluginID: "opencode", sessionID: "ses_root2", tmuxPane: "%1", sessionTitleChanged: true))
        let activeResult = await core.handleIngress(try makeFrame(type: "session.updated", sessionID: "ses_root2"))
        #expect(activeResult?.sessionID == "ses_root2")
        #expect(activeResult?.sessionTitleChanged == true)
    }
}
