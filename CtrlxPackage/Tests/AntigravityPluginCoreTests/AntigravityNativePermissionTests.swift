import CSQLite
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityNativePermissionTests {
    @Test(arguments: [
        "full", "padded", "wordWrapped", "softWrapped", "spaceWrapped",
        "threeSpace", "threeSpaceWordWrapped", "threeSpaceSoftWrapped",
        "wrappedReason", "wrappedReasonPadded", "wordWrappedReason", "eightSpaceWrappedReason",
        "fullCommandSection", "fullCommandSectionWrapped",
        "oneSpace", "fourSpace", "fullCommandMissingPreview", "fullCommandMismatch", "fullCommandTruncated",
        "truncatedReason", "emptyReason", "otherCommand", "otherReason", "truncated", "quotedSpace", "multiline",
    ], [false, true])
    func nativeEvidenceMustMatchTheVisibleCommand(scenario: String, reviewed: Bool) {
        let command = "printf '%s' 'alpha  beta'; touch fixture.txt"
        let reason = scenario == "emptyReason" ? "" : reviewed ? AntigravityNativePermissionFixtures.reviewedReason : AntigravityNativePermissionFixtures.inconclusiveReason
        let body: [String] = switch scenario {
        case "wordWrapped": ["  printf '%s' 'alpha  beta';", "  touch fixture.txt"]
        case "softWrapped": ["  printf '%s' 'alpha  beta'; touch fix", "ture.txt"]
        case "spaceWrapped": ["  printf '%s' 'alpha  beta';", " touch fixture.txt"]
        case "threeSpace": ["   " + command]
        case "threeSpaceWordWrapped": ["   printf '%s' 'alpha  beta';", "   touch fixture.txt"]
        case "threeSpaceSoftWrapped": ["   printf '%s' 'alpha  beta'; touch fix", "ture.txt"]
        case "fullCommandSection": ["   touch fixture.txt", "", "Full command:", "   " + command]
        case "fullCommandSectionWrapped": ["   touch fixture.txt", "", "Full command:", "   printf '%s' 'alpha  beta'; touch fix", "ture.txt"]
        case "oneSpace": [" " + command]
        case "fourSpace": ["    " + command]
        case "fullCommandMissingPreview": ["Full command:", "   " + command]
        case "fullCommandMismatch": ["   touch fixture.txt", "", "Full command:", "   printf another-command"]
        case "fullCommandTruncated": ["   touch fixture.txt", "", "Full command:", "   printf '%s' 'alpha…"]
        case "otherCommand": ["  printf another-command"]
        case "truncated": ["  printf '%s' 'alpha…"]
        case "quotedSpace": ["  printf '%s' 'alpha beta'; touch fixture.txt"]
        default: ["  " + command]
        }
        let reasonLines: [String]
        switch scenario {
        case "wrappedReason",
             "wrappedReasonPadded":
            let middle = reason.index(reason.startIndex, offsetBy: reason.count / 2)
            reasonLines = ["Reason: " + reason[..<middle], String(reason[middle...])]
        case "wordWrappedReason":
            let parts = reason.split(separator: " ", maxSplits: 1).map(String.init)
            reasonLines = ["Reason: " + parts[0], parts[1]]
        case "eightSpaceWrappedReason":
            let parts = reason.split(separator: " ", maxSplits: 1).map(String.init)
            reasonLines = ["Reason: " + parts[0], "        " + parts[1]]
        case "truncatedReason": reasonLines = ["Reason: " + reason.prefix(12) + "…"]
        case "otherReason": reasonLines = ["Reason: explicit Ask rule"]
        default: reasonLines = ["Reason: " + reason]
        }
        let lines = (reasonLines + ["Requesting permission for:"] + body + ["", "Run this command?"]).map {
            ["padded", "wrappedReasonPadded"].contains(scenario) ? $0.padding(toLength: 120, withPad: " ", startingAt: 0) : $0
        }
        let expectedMatch = [
            "full", "padded", "wordWrapped", "softWrapped", "spaceWrapped",
            "threeSpace", "threeSpaceWordWrapped", "threeSpaceSoftWrapped",
            "wrappedReason", "wrappedReasonPadded", "wordWrappedReason", "eightSpaceWrappedReason",
            "fullCommandSection", "fullCommandSectionWrapped",
        ].contains(scenario)
        #expect(AntigravityNativePermission.matchesCommand(scenario == "multiline" ? command + "\nprintf second" : command, reason: reason, lines: lines) == expectedMatch)
    }

    private func context(root: URL = URL(fileURLWithPath: "/private/fixture"), callID: String = AntigravityNativePermissionFixtures.callID, step: Int = 2, tool: String = "run_command") throws -> AntigravityNativePermissionContext {
        try #require(AntigravityNativePermissionContext(payload: [
            "conversationId": AntigravityNativePermissionFixtures.conversationID,
            "artifactDirectoryPath": root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path,
            "stepIdx": step,
        ], callID: callID, tool: tool))
    }

    @Test(arguments: ["inconclusive", "reviewed", "wrappedReview", "explicitAsk", "forceAsk", "hookAsk"])
    func nativeCauseDistinguishesDefaultReviewFromPolicy(scenario: String) throws {
        let encoded: String = switch scenario {
        case "inconclusive": AntigravityNativePermissionFixtures.inconclusive
        case "explicitAsk": AntigravityNativePermissionFixtures.explicitAsk
        case "forceAsk": AntigravityNativePermissionFixtures.forceAsk
        case "reviewed",
             "wrappedReview": AntigravityNativePermissionFixtures.reviewed
        default: AntigravityNativePermissionFixtures.hookAsk
        }
        let data = try #require(Data(base64Encoded: encoded))
        let lines = scenario == "wrappedReview" ? AntigravityNativePermissionFixtures.wrappedReviewedLines : scenario == "reviewed" ? AntigravityNativePermissionFixtures.reviewedLines : AntigravityNativePermissionFixtures.lines
        #expect(try AntigravityNativePermission.isAutoReview(data, context: context(), lines: lines) == ["inconclusive", "reviewed", "wrappedReview"].contains(scenario))
    }

    @Test(arguments: [UInt8(6), 9], [false, true])
    func nativeRecordMustBelongToTheExactToolAndConversation(status: UInt8, reviewed: Bool) throws {
        var data = try #require(Data(base64Encoded: reviewed ? AntigravityNativePermissionFixtures.reviewed : AntigravityNativePermissionFixtures.inconclusive))
        let lines = reviewed ? AntigravityNativePermissionFixtures.reviewedLines : AntigravityNativePermissionFixtures.lines
        let range = try #require(data.range(of: Data([32, 9])))
        data.replaceSubrange(range, with: [32, status])
        #expect(try !AntigravityNativePermission.isAutoReview(data, context: context(callID: "replacement"), lines: lines))
        #expect(try !AntigravityNativePermission.isAutoReview(data, context: context(step: 3), lines: lines))
        #expect(try !AntigravityNativePermission.isAutoReview(data, context: context(tool: "write_file"), lines: lines))
        #expect(try !AntigravityNativePermission.isSettled(data, context: context(callID: "replacement")))
        #expect(try !AntigravityNativePermission.isSettled(data, context: context(step: 3)))
        #expect(try !AntigravityNativePermission.isSettled(data, context: context(tool: "write_file")))
        let other = try #require(AntigravityNativePermissionContext(payload: [
            "conversationId": "00000000-0000-0000-0000-000000000002",
            "artifactDirectoryPath": "/private/fixture/brain/00000000-0000-0000-0000-000000000002", "stepIdx": 2,
        ], callID: AntigravityNativePermissionFixtures.callID))
        #expect(!AntigravityNativePermission.isAutoReview(data, context: other, lines: lines))
        #expect(!AntigravityNativePermission.isSettled(data, context: other))
    }

    @Test(arguments: [false, true])
    func malformedAndIncompleteNativeEvidenceStaysManual(reviewed: Bool) throws {
        let data = try #require(Data(base64Encoded: reviewed ? AntigravityNativePermissionFixtures.reviewed : AntigravityNativePermissionFixtures.inconclusive))
        let lines = reviewed ? AntigravityNativePermissionFixtures.reviewedLines : AntigravityNativePermissionFixtures.lines
        for count in [0, 1, 10, data.count - 1] {
            #expect(try !AntigravityNativePermission.isAutoReview(data.prefix(count), context: context(), lines: lines))
        }
        for malformed in [Data([0]), Data(repeating: 255, count: 20), data + Data([0xFF]), data + Data([8, 132, 1])] {
            #expect(try !AntigravityNativePermission.isAutoReview(malformed, context: context(), lines: lines))
        }
        // Even the same reason text cannot turn a native Ask/force-ask cause into YOLO.
        for cause in [UInt8(1), 2, 6, 99] {
            let needle = Data([50, 2, 8, 5])
            let range = try #require(data.range(of: needle))
            var changed = data
            changed.replaceSubrange(range, with: [50, 2, 8, cause])
            #expect(try !AntigravityNativePermission.isAutoReview(changed, context: context(), lines: lines))
        }
    }

    @Test(arguments: [false, true])
    func nativeReviewReasonMustAgreeWithItsDecisionHistory(changePrompt: Bool) throws {
        var data = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.reviewed))
        let reason = Data(AntigravityNativePermissionFixtures.reviewedReason.utf8)
        let range = try #require(data.range(of: reason, options: changePrompt ? .backwards : []))
        data.replaceSubrange(range, with: Data(repeating: 63, count: reason.count))
        #expect(try !AntigravityNativePermission.isAutoReview(data, context: context(), lines: AntigravityNativePermissionFixtures.reviewedLines))
    }

    @Test(arguments: ["pending", "wal", "running", "completed", "cancelled", "terminalSeven", "answered", "otherStep", "otherTool", "unknownFormat", "otherPending", "mismatchedStatus", "missing"], [false, true])
    func readOnlyNativeLookupRequiresThePendingStep(scenario: String, reviewed: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-permission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try context(root: root)
        if scenario != "missing" {
            try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)
            var connection: OpaquePointer?
            #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
            let database = try #require(connection)
            defer { sqlite3_close(database) }
            #expect(sqlite3_exec(database, "CREATE TABLE steps(idx INTEGER,step_type INTEGER,status INTEGER,step_format INTEGER,step_payload BLOB)", nil, nil, nil) == SQLITE_OK)
            if scenario == "wal" {
                #expect(sqlite3_exec(database, "PRAGMA journal_mode=WAL", nil, nil, nil) == SQLITE_OK)
            }
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(database, "INSERT INTO steps VALUES(?,?,?,?,?)", -1, &statement, nil) == SQLITE_OK)
            let insert = try #require(statement)
            defer { sqlite3_finalize(insert) }
            #expect(sqlite3_bind_int64(insert, 1, scenario == "otherStep" ? 3 : 2) == SQLITE_OK)
            #expect(sqlite3_bind_int(insert, 2, scenario == "otherTool" ? 17 : 132) == SQLITE_OK)
            let status: Int32 = switch scenario {
            case "completed",
                 "mismatchedStatus": 3
            case "cancelled": 6
            case "terminalSeven": 7
            case "running": 2
            default: 9
            }
            #expect(sqlite3_bind_int(insert, 3, status) == SQLITE_OK)
            #expect(sqlite3_bind_int(insert, 4, scenario == "unknownFormat" ? 1 : 0) == SQLITE_OK)
            var data = try #require(Data(base64Encoded: scenario == "answered" ? AntigravityNativePermissionFixtures.answered : reviewed ? AntigravityNativePermissionFixtures.reviewed : AntigravityNativePermissionFixtures.inconclusive))
            let range = try #require(data.range(of: Data([32, 9])))
            data.replaceSubrange(range, with: [32, scenario == "mismatchedStatus" ? 9 : UInt8(status)])
            data.withUnsafeBytes { bytes in
                #expect(sqlite3_bind_blob(insert, 5, bytes.baseAddress, Int32(bytes.count), nil) == SQLITE_OK)
                #expect(sqlite3_step(insert) == SQLITE_DONE)
            }
            if scenario == "otherPending" {
                #expect(sqlite3_exec(database, "INSERT INTO steps SELECT 3,step_type,status,step_format,step_payload FROM steps", nil, nil, nil) == SQLITE_OK)
            }
            #expect(await AntigravityNativePermissionClient.liveValue.isAutoReview(context, reviewed ? AntigravityNativePermissionFixtures.reviewedLines : AntigravityNativePermissionFixtures.lines) == ["pending", "wal"].contains(scenario))
            #expect(await AntigravityNativePermissionClient.liveValue.isSettled(context) == ["completed", "cancelled", "terminalSeven", "answered"].contains(scenario))
        } else {
            #expect(await AntigravityNativePermissionClient.liveValue.isAutoReview(context, AntigravityNativePermissionFixtures.lines) == false)
            #expect(!FileManager.default.fileExists(atPath: context.database.path))
        }
    }

    @Test("Native permission lookup waits through short exclusive locks and falls back on long locks", arguments: ["DELETE", "WAL"])
    func readOnlyNativeLookupHandlesExclusiveLockContention(journalMode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-permission-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try context(root: root)
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        do {
            var setupConnection: OpaquePointer?
            #expect(sqlite3_open(context.database.path, &setupConnection) == SQLITE_OK)
            let setup = try #require(setupConnection)
            defer { sqlite3_close(setup) }
            #expect(sqlite3_exec(setup, "PRAGMA journal_mode=\(journalMode)", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_exec(setup, "CREATE TABLE steps(idx INTEGER,step_type INTEGER,status INTEGER,step_format INTEGER,step_payload BLOB)", nil, nil, nil) == SQLITE_OK)

            var insertStatement: OpaquePointer?
            #expect(sqlite3_prepare_v2(setup, "INSERT INTO steps VALUES(2,132,9,0,?)", -1, &insertStatement, nil) == SQLITE_OK)
            let insert = try #require(insertStatement)
            defer { sqlite3_finalize(insert) }
            let payload = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.reviewed))
            payload.withUnsafeBytes { bytes in
                #expect(sqlite3_bind_blob(insert, 1, bytes.baseAddress, Int32(bytes.count), nil) == SQLITE_OK)
                #expect(sqlite3_step(insert) == SQLITE_DONE)
            }
        }

        func acquireExclusiveLock() throws -> OpaquePointer {
            var connection: OpaquePointer?
            #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
            let database = try #require(connection)
            #expect(sqlite3_exec(database, "PRAGMA locking_mode=EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_exec(database, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_exec(database, "UPDATE steps SET status=status WHERE idx=2", nil, nil, nil) == SQLITE_OK)
            return database
        }

        func releaseExclusiveLock(_ database: OpaquePointer) {
            #expect(sqlite3_exec(database, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_close(database) == SQLITE_OK)
        }

        // Verify a zero-timeout read-only probe actually hits SQLITE_BUSY under an exclusive lock.
        let probeLocker = try acquireExclusiveLock()
        let unwaitedStatus: Int32 = {
            var probeConnection: OpaquePointer?
            guard sqlite3_open_v2(context.database.path, &probeConnection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let probe = probeConnection else {
                if let probeConnection {
                    sqlite3_close(probeConnection)
                }
                return SQLITE_ERROR
            }
            defer { sqlite3_close(probe) }
            guard sqlite3_exec(probe, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else { return SQLITE_ERROR }
            var statement: OpaquePointer?
            let prepareResult = sqlite3_prepare_v2(probe, "SELECT count(*) FROM steps", -1, &statement, nil)
            if let statement {
                defer { sqlite3_finalize(statement) }
                if prepareResult == SQLITE_OK {
                    return sqlite3_step(statement)
                }
            }
            return prepareResult
        }()
        #expect(unwaitedStatus == SQLITE_BUSY)

        // Short lock: synchronize reader launch, hold briefly while reader waits in busy_timeout, then release.
        let started = AsyncStream<Void>.makeStream()
        let shortLockReader = Task.detached {
            started.continuation.yield()
            started.continuation.finish()
            return await AntigravityNativePermissionClient.liveValue.isAutoReview(context, AntigravityNativePermissionFixtures.reviewedLines)
        }
        var startedIterator = started.stream.makeAsyncIterator()
        _ = await startedIterator.next()
        try await Task.sleep(for: .milliseconds(35))
        releaseExclusiveLock(probeLocker)
        #expect(await shortLockReader.value == true)

        // Short lock with mismatched command lines must still stay manual.
        let mismatchLocker = try acquireExclusiveLock()
        let mismatchStarted = AsyncStream<Void>.makeStream()
        let mismatchReader = Task.detached {
            mismatchStarted.continuation.yield()
            mismatchStarted.continuation.finish()
            return await AntigravityNativePermissionClient.liveValue.isAutoReview(context, ["  Run command", "  rm -rf /tmp/unrelated"])
        }
        var mismatchIterator = mismatchStarted.stream.makeAsyncIterator()
        _ = await mismatchIterator.next()
        try await Task.sleep(for: .milliseconds(35))
        releaseExclusiveLock(mismatchLocker)
        #expect(await mismatchReader.value == false)

        // Long lock held until lookup finishes must time out and fall back to manual approval.
        let timeoutLocker = try acquireExclusiveLock()
        let timedOutResult = await AntigravityNativePermissionClient.liveValue.isAutoReview(context, AntigravityNativePermissionFixtures.reviewedLines)
        releaseExclusiveLock(timeoutLocker)
        #expect(timedOutResult == false)
    }
}
