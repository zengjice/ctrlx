import ConcurrencyExtras
import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import AntigravityPluginCore

@Suite("Antigravity SQLite handle and parse caches")
struct AntigravitySQLiteCacheTests {
    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "sqlite error"
            throw NSError(domain: "AntigravitySQLiteCacheTests", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func insertPermissionStep(
        db: OpaquePointer,
        idx: Int,
        status: Int,
        payload: Data
    ) throws {
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "INSERT INTO steps VALUES(?,132,?,0,?)", -1, &stmt, nil) == SQLITE_OK)
        let statement = try #require(stmt)
        defer { sqlite3_finalize(statement) }
        #expect(sqlite3_bind_int64(statement, 1, Int64(idx)) == SQLITE_OK)
        #expect(sqlite3_bind_int64(statement, 2, Int64(status)) == SQLITE_OK)
        payload.withUnsafeBytes { bytes in
            #expect(sqlite3_bind_blob(statement, 3, bytes.baseAddress, Int32(bytes.count), nil) == SQLITE_OK)
            #expect(sqlite3_step(statement) == SQLITE_DONE)
        }
    }

    @Test("AntigravityNativePermissionClient inspect reads stepState and isAutoReview in one SQLite open and never blocks WAL exclusive locks")
    func nativePermissionSingleOpenAndExclusiveLockCoexistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-perm-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = AntigravityNativePermissionFixtures.conversationID
        let artifact = root.appendingPathComponent("brain/\(id)")
        let context = try #require(AntigravityNativePermissionContext(
            payload: ["conversationId": id, "artifactDirectoryPath": artifact.path, "stepIdx": 2],
            callID: AntigravityNativePermissionFixtures.callID
        ))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        let reviewedPayload = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.reviewed))
        let unreviewedPayload = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.explicitAsk))

        var writerConn: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &writerConn) == SQLITE_OK)
        let writer = try #require(writerConn)
        try exec(writer, "PRAGMA journal_mode=WAL;")
        try exec(writer, "CREATE TABLE steps(idx INTEGER,step_type INTEGER,status INTEGER,step_format INTEGER,step_payload BLOB);")
        try insertPermissionStep(db: writer, idx: 2, status: 9, payload: reviewedPayload)

        let opens = LockIsolated(0)
        let client = AntigravityNativePermissionClient.liveMeasured {
            opens.withValue { $0 += 1 }
        }
        let inspect = try #require(client.inspect)

        // Single inspect evaluates both stepState and isAutoReview in 1 DB open.
        let first = await inspect(context, AntigravityNativePermissionFixtures.reviewedLines)
        #expect(first.stepState == .pending(generation: 0, visiblePrompt: .matched))
        #expect(first.isAutoReview == true)
        #expect(opens.value == 1)

        // Mismatched visible lines fail auto-review freshly.
        let mismatched = await inspect(context, ["  Run command", "  rm -rf /tmp/other"])
        #expect(mismatched.isAutoReview == false)

        // Concurrent WAL commit adding a second pending permission makes solePendingPermission false.
        try insertPermissionStep(db: writer, idx: 3, status: 9, payload: unreviewedPayload)
        let withSecondPending = await inspect(context, AntigravityNativePermissionFixtures.reviewedLines)
        #expect(withSecondPending.isAutoReview == false)
        try exec(writer, "DELETE FROM steps WHERE idx=3;")
        sqlite3_close(writer)

        // Immediately after inspect returns, another connection can acquire WAL locking_mode=EXCLUSIVE without SQLITE_BUSY.
        var lockerConn: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &lockerConn) == SQLITE_OK)
        let locker = try #require(lockerConn)
        try exec(locker, "PRAGMA locking_mode=EXCLUSIVE;")
        try exec(locker, "BEGIN EXCLUSIVE;")
        try exec(locker, "UPDATE steps SET status=status WHERE idx=2;")
        let whileLocked = await inspect(context, AntigravityNativePermissionFixtures.reviewedLines)
        #expect(whileLocked.stepState == nil)
        #expect(whileLocked.isAutoReview == false)
        try exec(locker, "ROLLBACK;")
        sqlite3_close(locker)

        // Atomic DB file replacement reflects new row cleanly.
        let replacement = context.database.deletingLastPathComponent().appendingPathComponent("replacement.db")
        var replConn: OpaquePointer?
        #expect(sqlite3_open(replacement.path, &replConn) == SQLITE_OK)
        let repl = try #require(replConn)
        try exec(repl, "PRAGMA journal_mode=WAL;")
        try exec(repl, "CREATE TABLE steps(idx INTEGER,step_type INTEGER,status INTEGER,step_format INTEGER,step_payload BLOB);")
        try insertPermissionStep(db: repl, idx: 2, status: 9, payload: unreviewedPayload)
        sqlite3_close(repl)
        _ = try FileManager.default.replaceItemAt(context.database, withItemAt: replacement)

        let afterReplace = await inspect(context, AntigravityNativePermissionFixtures.reviewedLines)
        #expect(afterReplace.isAutoReview == false)
    }

    @Test("AntigravityNativeReplyCache reuses summary handle and parsed transcript, while observing live WAL commits, transcript edits, and DB replacement")
    func nativeReplyCacheLifecycle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-reply-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)

        let initialTranscript =
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Task"}"# + "\n"
                + #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"Answer 1","tool_calls":[]}"# + "\n"
        try Data(initialTranscript.utf8).write(to: log)

        let summaryDB = root.appendingPathComponent("conversation_summaries.db")
        var writerConn: OpaquePointer?
        #expect(sqlite3_open(summaryDB.path, &writerConn) == SQLITE_OK)
        let writer = try #require(writerConn)
        try exec(writer, "PRAGMA journal_mode=WAL;")
        try exec(
            writer,
            "CREATE TABLE conversation_summaries(conversation_id TEXT,status TEXT,not_fully_idle INTEGER,step_count INTEGER,last_modified_time TEXT);"
                + "INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',0,2,'r1');"
        )

        let cache = AntigravityNativeReplyCache()

        // First read opens summary DB and parses transcript once.
        let first = try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: cache)
        #expect(first?.answer == "Answer 1")
        let m1 = cache.metrics()
        #expect(m1.summaryDatabaseOpens == 1)
        #expect(m1.transcriptReads == 1)

        // Repeated read on unchanged DB + transcript reuses both handle and parsed transcript.
        let second = try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: cache)
        #expect(second?.answer == "Answer 1")
        #expect(cache.metrics() == m1)

        // Live WAL commit changing status is observed immediately without reopening DB.
        try exec(writer, "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING',last_modified_time='r2' WHERE conversation_id='\(id)';")
        let whileRunning = try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, allowActive: false, cache: cache)
        #expect(whileRunning == nil)
        let allowActiveRunning = try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, allowActive: true, cache: cache)
        #expect(allowActiveRunning?.isRunning == true)
        #expect(cache.metrics().summaryDatabaseOpens == 1)
        #expect(cache.metrics().transcriptReads == 1)

        // Updating transcript invalidates transcript cache and reads the new answer.
        let updatedTranscript = initialTranscript
            + #"{"step_index":2,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Follow-up"}"# + "\n"
            + #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Answer 2","tool_calls":[]}"# + "\n"
        try Data(updatedTranscript.utf8).write(to: log)
        try exec(writer, "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE',step_count=4,last_modified_time='r3' WHERE conversation_id='\(id)';")

        let third = try AntigravityNativeReplyReader.read(id: id, turn: "step-2", path: log.path, cache: cache)
        #expect(third?.answer == "Answer 2")
        #expect(cache.metrics().summaryDatabaseOpens == 1)
        #expect(cache.metrics().transcriptReads == 2)

        // Atomic replacement of conversation_summaries.db (checkpointed/closed cleanly) invalidates old handle and reflects new status.
        sqlite3_close(writer)
        try? FileManager.default.removeItem(atPath: summaryDB.path + "-wal")
        try? FileManager.default.removeItem(atPath: summaryDB.path + "-shm")
        let replacementDB = root.appendingPathComponent("conversation_summaries_new.db")
        var replConn: OpaquePointer?
        #expect(sqlite3_open(replacementDB.path, &replConn) == SQLITE_OK)
        let repl = try #require(replConn)
        try exec(repl, "PRAGMA journal_mode=WAL;")
        try exec(
            repl,
            "CREATE TABLE conversation_summaries(conversation_id TEXT,status TEXT,not_fully_idle INTEGER,step_count INTEGER,last_modified_time TEXT);"
                + "INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',1,4,'r4');"
        )
        sqlite3_close(repl)
        _ = try FileManager.default.replaceItemAt(summaryDB, withItemAt: replacementDB)

        // Replacement DB marks not_fully_idle=1 -> read(allowActive: false) returns nil after reopening.
        let fourth = try AntigravityNativeReplyReader.read(id: id, turn: "step-2", path: log.path, cache: cache)
        #expect(fourth == nil)
        #expect(cache.metrics().summaryDatabaseOpens == 2)
    }

    @Test("AntigravitySummaryHierarchyCache caches handle, schema columns, and versioned results across WAL writes, schema changes, and DB replacement")
    func summaryHierarchyCacheLifecycle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-hierarchy-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dbURL = root.appendingPathComponent("conversation_summaries.db")
        var writerConn: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &writerConn) == SQLITE_OK)
        let writer = try #require(writerConn)
        try exec(writer, "PRAGMA journal_mode=WAL;")
        try exec(
            writer,
            "CREATE TABLE conversation_summaries(conversation_id TEXT, parent_conversation_id TEXT);"
                + "INSERT INTO conversation_summaries VALUES('conv-1', NULL);"
        )

        let cache = AntigravitySummaryHierarchyCache()

        // Cold query opens DB, inspects PRAGMA table_info, and queries once.
        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: dbURL.path, conversationID: "conv-1", cache: cache) == false)
        let m1 = cache.metrics()
        #expect(m1.databaseOpens == 1)
        #expect(m1.schemaReads == 1)
        #expect(m1.queries == 1)

        // Repeated query on unchanged DB hits versioned cache (0 opens, 0 schema reads, 0 queries).
        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: dbURL.path, conversationID: "CONV-1", cache: cache) == false)
        #expect(cache.metrics() == m1)

        // External WAL update advances data_version -> immediately observes non-top-level without reopening or re-reading schema.
        try exec(writer, "UPDATE conversation_summaries SET parent_conversation_id='parent-0' WHERE conversation_id='conv-1';")
        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: dbURL.path, conversationID: "conv-1", cache: cache) == true)
        let m2 = cache.metrics()
        #expect(m2.databaseOpens == 1)
        #expect(m2.schemaReads == 1)
        #expect(m2.queries == 2)

        // Schema change (ALTER TABLE) advances schema_version -> re-reads PRAGMA table_info and detects new column.
        try exec(writer, "ALTER TABLE conversation_summaries ADD COLUMN non_top_level INTEGER;")
        try exec(writer, "INSERT INTO conversation_summaries VALUES('conv-2', NULL, 1);")
        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: dbURL.path, conversationID: "conv-2", cache: cache) == true)
        let m3 = cache.metrics()
        #expect(m3.databaseOpens == 1)
        #expect(m3.schemaReads == 2)
        #expect(m3.queries == 3)

        // Atomic DB replacement (closing old writer and sidecars cleanly) invalidates handle & results and reopens.
        sqlite3_close(writer)
        try? FileManager.default.removeItem(atPath: dbURL.path + "-wal")
        try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
        let replacementURL = root.appendingPathComponent("replacement.db")
        var replConn: OpaquePointer?
        #expect(sqlite3_open(replacementURL.path, &replConn) == SQLITE_OK)
        let repl = try #require(replConn)
        try exec(repl, "PRAGMA journal_mode=WAL;")
        try exec(
            repl,
            "CREATE TABLE conversation_summaries(conversation_id TEXT, parent_conversation_id TEXT);"
                + "INSERT INTO conversation_summaries VALUES('conv-1', NULL);"
        )
        sqlite3_close(repl)
        _ = try FileManager.default.replaceItemAt(dbURL, withItemAt: replacementURL)

        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: dbURL.path, conversationID: "conv-1", cache: cache) == false)
        #expect(cache.metrics().databaseOpens == 2)
    }

    @Test("R01: > 2 MiB transcripts recover intact recent turns across mid-line tail truncation and fail closed on truncated/corrupt target turns")
    func largeAndCorruptTranscriptTailRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-reply-large-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Build ~2.7 MiB of valid JSONL (4,000 steps) so the 2 MiB tail seek splits an older line mid-JSON.
        let padding = String(repeating: "x", count: 600)
        var lines: [String] = []
        lines.reserveCapacity(4_000)
        for step in 0..<3_998 {
            if step.isMultiple(of: 2) {
                lines.append(#"{"step_index":\#(step),"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Prompt \#(step) \#(padding)"}"#)
            } else {
                lines.append(#"{"step_index":\#(step),"type":"PLANNER_RESPONSE","status":"DONE","content":"Reply \#(step) \#(padding)","tool_calls":[]}"#)
            }
        }
        lines.append(#"{"step_index":3998,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Latest question"}"#)
        lines.append(#"{"step_index":3999,"type":"PLANNER_RESPONSE","status":"DONE","content":"Final 2MiB Answer","tool_calls":[]}"#)
        let fullData = Data((lines.joined(separator: "\n") + "\n").utf8)
        #expect(fullData.count > 2_097_152)
        // Confirm seek offset lands mid-line (not right after a newline).
        let tailStart = fullData.count - 2_097_152
        #expect(fullData[tailStart - 1] != 10)
        try fullData.write(to: log)

        let summaryDB = root.appendingPathComponent("conversation_summaries.db")
        var writerConn: OpaquePointer?
        #expect(sqlite3_open(summaryDB.path, &writerConn) == SQLITE_OK)
        let writer = try #require(writerConn)
        defer { sqlite3_close(writer) }
        try exec(writer, "PRAGMA journal_mode=WAL;")
        try exec(
            writer,
            "CREATE TABLE conversation_summaries(conversation_id TEXT,status TEXT,not_fully_idle INTEGER,step_count INTEGER,last_modified_time TEXT);"
                + "INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',0,4000,'r-large');"
        )

        let cache = AntigravityNativeReplyCache()

        // 1. Intact latest turn recovers cleanly despite truncated head line, and second read hits cache.
        let latest = try AntigravityNativeReplyReader.read(id: id, turn: "step-3998", path: log.path, cache: cache)
        #expect(latest?.answer == "Final 2MiB Answer")
        #expect(latest?.isLatestTurn == true)
        #expect(cache.metrics().transcriptReads == 1)

        let latestCached = try AntigravityNativeReplyReader.read(id: id, turn: "step-3998", path: log.path, cache: cache)
        #expect(latestCached?.answer == "Final 2MiB Answer")
        #expect(cache.metrics().transcriptReads == 1)

        // 2. Turn outside the 2 MiB window (or at the truncated boundary) fails closed.
        let outsideWindow = try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: cache)
        #expect(outsideWindow == nil)

        // 3. Corrupt older record before target turn does not block intact newer turn.
        let olderCorrupt =
            "{corrupt older line\n"
                + #"{"step_index":1,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"New task"}"# + "\n"
                + #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","content":"Intact newer turn","tool_calls":[]}"# + "\n"
        try Data(olderCorrupt.utf8).write(to: log)
        try exec(writer, "UPDATE conversation_summaries SET step_count=3,last_modified_time='r-older-corrupt' WHERE conversation_id='\(id)';")

        let intactNewer = try AntigravityNativeReplyReader.read(id: id, turn: "step-1", path: log.path, cache: cache)
        #expect(intactNewer?.answer == "Intact newer turn")
        let missingOlder = try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: cache)
        #expect(missingOlder == nil)

        // 4. Corrupt record inside/after target turn fails closed.
        let corruptInTurn =
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Task"}"# + "\n"
                + "{corrupt middle line\n"
                + #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","content":"Unverified answer","tool_calls":[]}"# + "\n"
        try Data(corruptInTurn.utf8).write(to: log)
        try exec(writer, "UPDATE conversation_summaries SET step_count=3,last_modified_time='r-mid-corrupt' WHERE conversation_id='\(id)';")

        let failedClosed = try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: cache)
        #expect(failedClosed == nil)
    }

    @Test("R07: SQLite caches enforce lazy idleTTL eviction and active release via clear() and AntigravityPluginCore.shutdown()")
    func idleTTLEvictionAndExplicitShutdownClear() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sqlite-ttl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let transcript =
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Task"}"# + "\n"
                + #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"OK","tool_calls":[]}"# + "\n"
        try Data(transcript.utf8).write(to: log)

        let summaryDB = root.appendingPathComponent("conversation_summaries.db")
        var writerConn: OpaquePointer?
        #expect(sqlite3_open(summaryDB.path, &writerConn) == SQLITE_OK)
        let writer = try #require(writerConn)
        defer { sqlite3_close(writer) }
        try exec(writer, "PRAGMA journal_mode=WAL;")
        try exec(
            writer,
            "CREATE TABLE conversation_summaries(conversation_id TEXT,status TEXT,not_fully_idle INTEGER,step_count INTEGER,last_modified_time TEXT,parent_conversation_id TEXT);"
                + "INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',0,2,'r1',NULL);"
        )

        let clock = LockIsolated(ContinuousClock.now)
        let hierarchyCache = AntigravitySummaryHierarchyCache(idleTTL: .seconds(30), now: { clock.value })
        let replyCache = AntigravityNativeReplyCache(idleTTL: .seconds(30), now: { clock.value })

        // Cold queries open each cache once.
        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: summaryDB.path, conversationID: id, cache: hierarchyCache) == false)
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: replyCache)?.answer == "OK")
        #expect(hierarchyCache.metrics().databaseOpens == 1)
        #expect(replyCache.metrics().summaryDatabaseOpens == 1)

        // Within 29s TTL, both caches reuse open handles.
        clock.withValue { $0 = $0.advanced(by: .seconds(29)) }
        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: summaryDB.path, conversationID: id, cache: hierarchyCache) == false)
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: replyCache)?.answer == "OK")
        #expect(hierarchyCache.metrics().databaseOpens == 1)
        #expect(replyCache.metrics().summaryDatabaseOpens == 1)

        // Advancing 30s past last use lazily evicts both handles on next access.
        clock.withValue { $0 = $0.advanced(by: .seconds(30)) }
        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: summaryDB.path, conversationID: id, cache: hierarchyCache) == false)
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: replyCache)?.answer == "OK")
        #expect(hierarchyCache.metrics().databaseOpens == 2)
        #expect(replyCache.metrics().summaryDatabaseOpens == 2)

        // Explicit clear() immediately releases handles and transcripts.
        hierarchyCache.clear()
        replyCache.clear()
        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: summaryDB.path, conversationID: id, cache: hierarchyCache) == false)
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: replyCache)?.answer == "OK")
        #expect(hierarchyCache.metrics().databaseOpens == 3)
        #expect(replyCache.metrics().summaryDatabaseOpens == 3)
        #expect(replyCache.metrics().transcriptReads == 2)

        // AntigravityPluginCore.shutdown() actively releases injected caches without mutating `.shared` (parallel-safe R10).
        let shutdownHierarchyCache = AntigravitySummaryHierarchyCache(idleTTL: .seconds(30), now: { clock.value })
        let shutdownReplyCache = AntigravityNativeReplyCache(idleTTL: .seconds(30), now: { clock.value })
        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: summaryDB.path, conversationID: id, cache: shutdownHierarchyCache) == false)
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: shutdownReplyCache)?.answer == "OK")
        #expect(shutdownHierarchyCache.metrics().databaseOpens == 1)
        #expect(shutdownReplyCache.metrics().summaryDatabaseOpens == 1)

        let core = AntigravityPluginCore(
            sidecar: EchoPluginCore(),
            summaryHierarchyCache: shutdownHierarchyCache,
            nativeReplyCache: shutdownReplyCache
        )
        await core.shutdown()

        #expect(AntigravityPluginCore.summaryMarksNonTopLevel(databasePath: summaryDB.path, conversationID: id, cache: shutdownHierarchyCache) == false)
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: shutdownReplyCache)?.answer == "OK")
        #expect(shutdownHierarchyCache.metrics().databaseOpens == 2)
        #expect(shutdownReplyCache.metrics().summaryDatabaseOpens == 2)
    }

    @Test("R07 (Round 2): In-flight queries crossing clear() cannot repopulate cached handles, transcripts, or results")
    func inFlightQueryCannotRepopulateCacheAfterClear() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sqlite-clear-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let transcript =
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Task"}"# + "\n"
                + #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"OK","tool_calls":[]}"# + "\n"
        try Data(transcript.utf8).write(to: log)

        let summaryDB = root.appendingPathComponent("conversation_summaries.db")
        var writerConn: OpaquePointer?
        #expect(sqlite3_open(summaryDB.path, &writerConn) == SQLITE_OK)
        let writer = try #require(writerConn)
        defer { sqlite3_close(writer) }
        try exec(writer, "PRAGMA journal_mode=WAL;")
        try exec(
            writer,
            "CREATE TABLE conversation_summaries(conversation_id TEXT,status TEXT,not_fully_idle INTEGER,step_count INTEGER,last_modified_time TEXT,parent_conversation_id TEXT);"
                + "INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',0,2,'r1',NULL);"
        )

        // 1. AntigravitySummaryHierarchyCache: clear() during in-flight query blocks both handle checkin and result store.
        let hierarchyCache = AntigravitySummaryHierarchyCache()
        #expect(hierarchyCache.isNonTopLevel(databasePath: summaryDB.path, conversationID: id) {
            hierarchyCache.clear()
        } == false)
        #expect(hierarchyCache.metrics().databaseOpens == 1)
        #expect(hierarchyCache.metrics().queries == 1)

        // Next call must reopen DB and re-query rather than reusing the stale checked-out handle/result.
        #expect(hierarchyCache.isNonTopLevel(databasePath: summaryDB.path, conversationID: id) == false)
        #expect(hierarchyCache.metrics().databaseOpens == 2)
        #expect(hierarchyCache.metrics().queries == 2)

        // 2. AntigravityNativeReplyCache: clear() while summary handle is checked out blocks handle checkin and transcript store.
        let replyCache = AntigravityNativeReplyCache()
        let checkout = try #require(replyCache.checkoutSummaryHandle(path: summaryDB.path))
        let stamp = try #require(AntigravityNativeReplyCache.TranscriptStamp.read(path: log.path))
        #expect(replyCache.metrics().summaryDatabaseOpens == 1)

        // Simulate plugin shutdown clearing cache while in-flight read holds checkout.
        replyCache.clear()
        replyCache.storeTranscriptLines([], path: log.path, stamp: stamp, generation: checkout.generation)
        replyCache.checkinSummaryHandle(checkout.handle, generation: checkout.generation, healthy: true)

        // Subsequent read must see an empty cache (reopen DB and re-read transcript).
        let fresh = try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path, cache: replyCache)
        #expect(fresh?.answer == "OK")
        #expect(replyCache.metrics().summaryDatabaseOpens == 2)
        #expect(replyCache.metrics().transcriptReads == 1)
    }
}
