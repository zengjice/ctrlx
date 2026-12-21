import ConcurrencyExtras
import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

private actor StateObservationHost: PluginHost {
    let conversation = UUID().uuidString
    let pane = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
    var changedRuntime = false
    var origins = 0
    var events: [PluginEvent] = []
    let replaceDuringSnapshot: Bool
    let lines: [String]

    init(replaceDuringSnapshot: Bool, lines: [String] = ["Working on the private fixture"]) {
        self.replaceDuringSnapshot = replaceDuringSnapshot
        self.lines = lines
    }

    func eventOrigin(paneID: String) -> PluginEventOrigin? {
        origins += 1
        return .init(pluginID: "antigravity", paneID: paneID, workspacePane: pane, conversationID: conversation, processID: "123", runtimeID: changedRuntime ? "new" : "old")
    }

    func processInvocation(matching _: PluginEventOrigin) -> AgentResumeInvocation? {
        .init(executable: "/fixture/agy", arguments: ["--conversation", conversation])
    }

    func terminalSnapshot(paneID _: String) -> [String]? {
        if replaceDuringSnapshot {
            changedRuntime = true
        }
        return lines
    }

    func agentPanesIfAvailable() -> [String]? {
        ["%1"]
    }

    func emit(_ event: PluginEvent) {
        events.append(event)
    }

    func setProjects(_: [AgentProject]) { }
    func sendText(sessionID _: String, _: String) { }
    func sendKeys(sessionID _: String, _: [PluginTmuxKey]) { }
    func log(_: LogLine) { }
}

private extension AntigravityPluginCore {
    func startObservationFixture(_ host: any PluginHost) {
        self.host = host
        startNativeStateObservation()
    }

    func setObservationPermission(_ visible: Bool) {
        nativeForms["%1"] = visible ? .init(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: "run_command", permission: true, questions: .init(questions: [])) : nil
    }
}

struct AntigravityStateObservationTests {
    @Test(.timeLimit(.minutes(1)))
    func clearingAFormRestoresTheUnchangedNativeWorkingRevision() async throws {
        try await withDependencies {
            $0[AntigravityNativeStateClient.self].workingRevision = { _, _ in "4:fixture-time" }
        } operation: {
            let core = AntigravityPluginCore(sidecar: MockSidecarForObservation())
            let host = StateObservationHost(replaceDuringSnapshot: false)
            await core.startObservationFixture(host)
            for _ in 0..<100 {
                if await !host.events.isEmpty {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await host.events.count == 1)
            await core.setObservationPermission(true)
            try await Task.sleep(for: .milliseconds(600))
            #expect(await host.events.count == 1)
            await core.setObservationPermission(false)
            for _ in 0..<100 {
                if await host.events.count == 2 {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await host.events.count == 2)
            #expect(await host.events.last?.state == .working)
            await core.shutdown()
        }
    }

    @Test(arguments: ["idle", "working", "replaced", "changed", "unavailable", "form"])
    func idleReconciliationRequiresTheSameProcessAndNativeRevision(kind: String) async throws {
        let reads = LockIsolated(0)
        try await withDependencies {
            $0[AntigravityNativeStateClient.self].workingRevision = { _, _ in kind == "working" ? "4:working" : nil }
            $0[AntigravityNativeStateClient.self].idleRevision = { _, _ in
                let count = reads.withValue { $0 += 1
                    return $0
                }
                if kind == "unavailable" {
                    return nil
                }
                return kind == "changed" && count > 1 ? "4:new" : "4:idle"
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: MockSidecarForObservation())
            let host = StateObservationHost(replaceDuringSnapshot: kind == "replaced", lines: kind == "form" ? ["Requesting permission for:"] : [">", "? for shortcuts"])
            await core.startObservationFixture(host)
            for _ in 0..<100 {
                let events = await host.events, origins = await host.origins
                if !events.isEmpty || origins >= 2 || reads.value >= 2 {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            await core.shutdown()
            let events = await host.events
            if kind == "idle" || kind == "working" {
                #expect(events.count == 1)
                let event = try #require(events.first)
                #expect(event.state == (kind == "working" ? .working : .idle))
                #expect(event.workflow == nil)
                #expect(event.nativeStateRevision == 4)
            } else {
                #expect(events.isEmpty)
            }
        }
    }

    @Test("Resume with missing SessionStart still reports a verified active turn")
    func lostStartHook() async throws {
        try await withDependencies {
            $0[AntigravityNativeStateClient.self].workingRevision = { _, _ in "4:fixture-time" }
        } operation: {
            let core = AntigravityPluginCore(sidecar: MockSidecarForObservation())
            let host = StateObservationHost(replaceDuringSnapshot: false)
            await core.startObservationFixture(host)
            for _ in 0..<100 {
                if await !host.events.isEmpty {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            await core.shutdown()
            let events = await host.events
            #expect(events.count == 1)
            #expect(events.first?.state == .working)
            #expect(events.first?.nativeStateRevision == 4)
            #expect(events.first?.workflow == nil)
        }
    }

    @Test("A replaced process during observation cannot receive the old process state")
    func replacementDuringRead() async throws {
        try await withDependencies {
            $0[AntigravityNativeStateClient.self].workingRevision = { _, _ in "4:fixture-time" }
        } operation: {
            let core = AntigravityPluginCore(sidecar: MockSidecarForObservation())
            let host = StateObservationHost(replaceDuringSnapshot: true)
            await core.startObservationFixture(host)
            for _ in 0..<100 {
                if await host.origins >= 2 {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            await core.shutdown()
            #expect(await host.origins >= 2)
            #expect(await host.events.isEmpty)
        }
    }

    @Test("Native state cache skips unchanged files and detects live WAL, transcript, and inode updates")
    func nativeStateCacheSkipsUnchangedFilesAndTracksUpdates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-cache-\(UUID().uuidString)", isDirectory: true)
        let cli = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        let conversationID = UUID().uuidString
        let otherConversationID = UUID().uuidString
        let logs = cli.appendingPathComponent("brain/\(conversationID)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dbURL = cli.appendingPathComponent("conversation_summaries.db")
        let transcriptURL = logs.appendingPathComponent("transcript.jsonl")

        func execSQL(_ url: URL, _ sql: String) throws {
            var db: OpaquePointer?
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
                if let db {
                    sqlite3_close(db)
                }
                throw CocoaError(.fileWriteUnknown)
            }
            defer { sqlite3_close(db) }
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
        }

        try execSQL(dbURL, """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            status TEXT,
            not_fully_idle INTEGER,
            last_user_input_step_index INTEGER,
            last_user_input_time TEXT,
            step_count INTEGER,
            last_modified_time TEXT
        );
        INSERT INTO conversation_summaries VALUES (
            '\(conversationID)', 'CASCADE_RUN_STATUS_IDLE', 0, 2, '2026-01-01T00:00:00Z', 4, '2026-01-01T00:00:05Z'
        );
        """)

        let initialTranscript = """
        {"step_index":2,"type":"USER_INPUT","source":"USER_EXPLICIT"}
        {"step_index":3,"type":"PLANNER_RESPONSE"}
        """ + "\n"
        try Data(initialTranscript.utf8).write(to: transcriptURL, options: .atomic)

        let cache = AntigravityNativeStateCache()
        let client = AntigravityNativeStateClient.liveCached(cache: cache)

        // Five consecutive polls while idle must open SQLite once, run each statement once, and read transcript once.
        for _ in 0..<5 {
            #expect(try await client.workingRevision(root.path, conversationID) == nil)
            #expect(try await client.idleRevision(root.path, conversationID) == "2:4:2026-01-01T00:00:05Z")
        }
        let steady = await cache.metrics()
        #expect(steady.databaseOpens == 1)
        #expect(steady.summaryQueries == 2)
        #expect(steady.transcriptReads == 1)

        // Writing another conversation advances data_version: re-queries via the same handle
        // but still skips re-reading this conversation's unchanged transcript.
        try execSQL(dbURL, """
        INSERT INTO conversation_summaries VALUES (
            '\(otherConversationID)', 'CASCADE_RUN_STATUS_IDLE', 0, 0, '2026-01-01T00:01:00Z', 1, '2026-01-01T00:01:05Z'
        );
        """)
        #expect(try await client.workingRevision(root.path, conversationID) == nil)
        #expect(try await client.idleRevision(root.path, conversationID) == "2:4:2026-01-01T00:00:05Z")
        let afterOtherWrite = await cache.metrics()
        #expect(afterOtherWrite.databaseOpens == 1)
        #expect(afterOtherWrite.summaryQueries == 4)
        #expect(afterOtherWrite.transcriptReads == 1)

        // Transitioning this conversation to RUNNING is detected immediately on the reused handle.
        let runningTranscript = initialTranscript + """
        {"step_index":4,"type":"USER_INPUT","source":"USER_EXPLICIT"}
        """ + "\n"
        try Data(runningTranscript.utf8).write(to: transcriptURL, options: .atomic)
        try execSQL(dbURL, """
        UPDATE conversation_summaries
        SET status='CASCADE_RUN_STATUS_RUNNING', last_user_input_step_index=4, last_user_input_time='2026-01-01T00:02:00Z', step_count=5
        WHERE conversation_id='\(conversationID)';
        """)
        #expect(try await client.workingRevision(root.path, conversationID) == "4:2026-01-01T00:02:00Z")
        let afterRunning = await cache.metrics()
        #expect(afterRunning.databaseOpens == 1)
        #expect(afterRunning.summaryQueries == 5)
        #expect(afterRunning.transcriptReads == 2)

        // Replacing the SQLite database file (new inode) cleanly reopens and reads the new row.
        let replacementURL = cli.appendingPathComponent("conversation_summaries.new.db")
        try execSQL(replacementURL, """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            status TEXT,
            not_fully_idle INTEGER,
            last_user_input_step_index INTEGER,
            last_user_input_time TEXT,
            step_count INTEGER,
            last_modified_time TEXT
        );
        INSERT INTO conversation_summaries VALUES (
            '\(conversationID)', 'CASCADE_RUN_STATUS_IDLE', 0, 4, '2026-01-01T00:02:00Z', 5, '2026-01-01T00:03:00Z'
        );
        """)
        _ = try FileManager.default.replaceItemAt(dbURL, withItemAt: replacementURL)
        try? FileManager.default.removeItem(atPath: dbURL.path + "-wal")
        try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
        #expect(try await client.workingRevision(root.path, conversationID) == nil)
        #expect(try await client.idleRevision(root.path, conversationID) == "4:5:2026-01-01T00:03:00Z")
        let afterReplace = await cache.metrics()
        #expect(afterReplace.databaseOpens == 2)
    }

    @Test("Overlapping WAL commit and uncommitted error step never pin stale cache entries (R3)")
    func overlappingWALCommitAndUncommittedError() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-wal-\(UUID().uuidString)", isDirectory: true)
        let cli = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        let id = UUID().uuidString
        let logs = cli.appendingPathComponent("brain/\(id)/.system_generated/logs", isDirectory: true)
        let convDir = cli.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dbURL = cli.appendingPathComponent("conversation_summaries.db")
        let convDB = convDir.appendingPathComponent("\(id).db")
        let transcriptURL = logs.appendingPathComponent("transcript.jsonl")
        try Data("{\"step_index\":0,\"type\":\"USER_INPUT\",\"source\":\"USER_EXPLICIT\"}\n".utf8)
            .write(to: transcriptURL, options: .atomic)

        var writer: OpaquePointer?
        try #require(sqlite3_open_v2(dbURL.path, &writer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        try #require(sqlite3_exec(writer, """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            status TEXT,
            not_fully_idle INTEGER,
            last_user_input_step_index INTEGER,
            last_user_input_time TEXT,
            step_count INTEGER,
            last_modified_time TEXT
        );
        INSERT INTO conversation_summaries VALUES (
            '\(id)', 'CASCADE_RUN_STATUS_RUNNING', 0, 0, 'T', 1, 'T'
        );
        """, nil, nil, nil) == SQLITE_OK)

        let cache = AntigravityNativeStateCache()
        let client = AntigravityNativeStateClient.liveCached(cache: cache)
        #expect(try await client.workingRevision(root.path, id) == "0:T")
        #expect(try await client.idleRevision(root.path, id) == nil)

        // Start a write transaction that mutates WAL frames BEFORE committing,
        // poll while uncommitted, then commit with zero subsequent writes.
        try #require(sqlite3_exec(writer, """
        BEGIN IMMEDIATE;
        UPDATE conversation_summaries
        SET status='CASCADE_RUN_STATUS_IDLE', not_fully_idle=0, step_count=2, last_modified_time='I'
        WHERE conversation_id='\(id)';
        """, nil, nil, nil) == SQLITE_OK)

        // While uncommitted, reader still observes RUNNING.
        #expect(try await client.workingRevision(root.path, id) == "0:T")
        #expect(try await client.idleRevision(root.path, id) == nil)

        // Commit the transaction; next poll must immediately observe IDLE (no further writes).
        try #require(sqlite3_exec(writer, "COMMIT;", nil, nil, nil) == SQLITE_OK)

        // Also create the per-conversation DB with an uncommitted ERROR step (step_count=2, tail=0 -> error at idx=1).
        var convWriter: OpaquePointer?
        try #require(sqlite3_open_v2(convDB.path, &convWriter, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        defer { sqlite3_close(convWriter) }
        try #require(sqlite3_exec(convWriter, """
        PRAGMA journal_mode=WAL;
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER);
        BEGIN IMMEDIATE;
        INSERT INTO steps VALUES (1, 17, 3);
        """, nil, nil, nil) == SQLITE_OK)

        // Working is now nil, and Idle is nil while the ERROR step is uncommitted (must not cache `false`).
        #expect(try await client.workingRevision(root.path, id) == nil)
        #expect(try await client.idleRevision(root.path, id) == nil)

        // Commit the ERROR step with no further writes; next poll immediately settles Idle.
        try #require(sqlite3_exec(convWriter, "COMMIT;", nil, nil, nil) == SQLITE_OK)
        #expect(try await client.idleRevision(root.path, id) == "0:2:I")

        // Rewind in-place and reuse step index 1 for an unfinished ERROR (step_type=17, status=1):
        // reusing the same cache instance must never report stale Idle (R3).
        try #require(sqlite3_exec(writer, """
        UPDATE conversation_summaries
        SET status='CASCADE_RUN_STATUS_RUNNING', last_modified_time='r2'
        WHERE conversation_id='\(id)';
        """, nil, nil, nil) == SQLITE_OK)
        try #require(sqlite3_exec(convWriter, """
        DELETE FROM steps WHERE idx=1;
        INSERT INTO steps VALUES (1, 17, 1);
        """, nil, nil, nil) == SQLITE_OK)
        try #require(sqlite3_exec(writer, """
        UPDATE conversation_summaries
        SET status='CASCADE_RUN_STATUS_IDLE', not_fully_idle=0, step_count=2, last_modified_time='r3'
        WHERE conversation_id='\(id)';
        """, nil, nil, nil) == SQLITE_OK)
        #expect(try await client.idleRevision(root.path, id) == nil)
        #expect(try await client.idleRevision(root.path, id) == nil)

        // Once the reused ERROR step completes (status=3), Idle settles immediately.
        try #require(sqlite3_exec(convWriter, "UPDATE steps SET status=3 WHERE idx=1;", nil, nil, nil) == SQLITE_OK)
        #expect(try await client.idleRevision(root.path, id) == "0:2:r3")
    }

    @Test("Idle requires not_fully_idle = 0 and excludes NULL or 1, while Working ignores not_fully_idle (R5)")
    func idleExcludesNullAndOneFlags() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-null-\(UUID().uuidString)", isDirectory: true)
        let cli = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        let id = UUID().uuidString
        let logs = cli.appendingPathComponent("brain/\(id)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dbURL = cli.appendingPathComponent("conversation_summaries.db")
        let transcriptURL = logs.appendingPathComponent("transcript.jsonl")
        let transcript = """
        {"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT"}
        {"step_index":1,"type":"PLANNER_RESPONSE"}
        """ + "\n"
        try Data(transcript.utf8).write(to: transcriptURL, options: .atomic)

        var db: OpaquePointer?
        try #require(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            status TEXT,
            not_fully_idle INTEGER,
            last_user_input_step_index INTEGER,
            last_user_input_time TEXT,
            step_count INTEGER,
            last_modified_time TEXT
        );
        INSERT INTO conversation_summaries VALUES ('\(id)', 'CASCADE_RUN_STATUS_IDLE', NULL, 0, 'T', 2, 'I');
        """, nil, nil, nil) == SQLITE_OK)

        let client = AntigravityNativeStateClient.liveCached()
        #expect(try await client.idleRevision(root.path, id) == nil)

        try #require(sqlite3_exec(db, "UPDATE conversation_summaries SET not_fully_idle=1 WHERE conversation_id='\(id)'", nil, nil, nil) == SQLITE_OK)
        #expect(try await client.idleRevision(root.path, id) == nil)

        try #require(sqlite3_exec(db, "UPDATE conversation_summaries SET not_fully_idle=0 WHERE conversation_id='\(id)'", nil, nil, nil) == SQLITE_OK)
        #expect(try await client.idleRevision(root.path, id) == "0:2:I")

        try #require(sqlite3_exec(db, "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING', not_fully_idle=NULL WHERE conversation_id='\(id)'", nil, nil, nil) == SQLITE_OK)
        #expect(try await client.workingRevision(root.path, id) == "0:T")
    }
}

private actor MockSidecarForObservation: PluginCore {
    func initialize(_: PluginEnv, host _: any PluginHost) { }
    func handleIngress(_: IngressFrame) -> PluginEvent? {
        nil
    }

    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
    func refreshProjects() { }
    func commandForLaunch(projectPath _: String) -> LaunchCommand? {
        nil
    }

    func install(configRoot _: String?) -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) { }
    func installStatus(configRoot _: String?) -> PluginInstallStatus {
        .notInstalled
    }

    func applySettings(_: Data) -> SettingsResult {
        .applied
    }

    func shutdown() { }
}
