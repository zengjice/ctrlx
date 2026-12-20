import CSQLite
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityNativePermissionTests {
    @Test(arguments: ["full", "padded", "wordWrapped", "softWrapped", "otherCommand", "otherReason", "truncated", "quotedSpace", "multiline"])
    func nativeEvidenceMustMatchTheVisibleCommand(scenario: String) {
        let command = "printf '%s' 'alpha  beta'; touch fixture.txt"
        let body: [String] = switch scenario {
        case "wordWrapped": ["  printf '%s' 'alpha  beta';", "  touch fixture.txt"]
        case "softWrapped": ["  printf '%s' 'alpha  beta'; touch fix", "ture.txt"]
        case "otherCommand": ["  printf another-command"]
        case "truncated": ["  printf '%s' 'alpha…"]
        case "quotedSpace": ["  printf '%s' 'alpha beta'; touch fixture.txt"]
        default: ["  " + command]
        }
        let lines = (["Reason: " + (scenario == "otherReason" ? "explicit Ask rule" : AntigravityNativePermission.inconclusiveReason), "Requesting permission for:"] + body + ["", "Run this command?"]).map {
            scenario == "padded" ? $0.padding(toLength: 120, withPad: " ", startingAt: 0) : $0
        }
        #expect(AntigravityNativePermission.matchesCommand(scenario == "multiline" ? command + "\nprintf second" : command, lines: lines) == ["full", "padded", "wordWrapped", "softWrapped"].contains(scenario))
    }

    private func context(root: URL = URL(fileURLWithPath: "/private/fixture"), callID: String = AntigravityNativePermissionFixtures.callID, step: Int = 2) throws -> AntigravityNativePermissionContext {
        try #require(AntigravityNativePermissionContext(payload: [
            "conversationId": AntigravityNativePermissionFixtures.conversationID,
            "artifactDirectoryPath": root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path,
            "stepIdx": step,
        ], callID: callID))
    }

    @Test(arguments: ["inconclusive", "explicitAsk", "forceAsk", "hookAsk"])
    func nativeCauseDistinguishesDefaultReviewFromPolicy(scenario: String) throws {
        let encoded: String = switch scenario {
        case "inconclusive": AntigravityNativePermissionFixtures.inconclusive
        case "explicitAsk": AntigravityNativePermissionFixtures.explicitAsk
        case "forceAsk": AntigravityNativePermissionFixtures.forceAsk
        default: AntigravityNativePermissionFixtures.hookAsk
        }
        let data = try #require(Data(base64Encoded: encoded))
        #expect(try AntigravityNativePermission.isInconclusiveAutoReview(data, context: context(), lines: AntigravityNativePermissionFixtures.lines) == (scenario == "inconclusive"))
    }

    @Test(arguments: [UInt8(6), 9])
    func nativeRecordMustBelongToTheExactToolAndConversation(status: UInt8) throws {
        var data = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.inconclusive))
        let range = try #require(data.range(of: Data([32, 9])))
        data.replaceSubrange(range, with: [32, status])
        #expect(try !AntigravityNativePermission.isInconclusiveAutoReview(data, context: context(callID: "replacement"), lines: AntigravityNativePermissionFixtures.lines))
        #expect(try !AntigravityNativePermission.isInconclusiveAutoReview(data, context: context(step: 3), lines: AntigravityNativePermissionFixtures.lines))
        #expect(try !AntigravityNativePermission.isSettled(data, context: context(callID: "replacement")))
        #expect(try !AntigravityNativePermission.isSettled(data, context: context(step: 3)))
        let other = try #require(AntigravityNativePermissionContext(payload: [
            "conversationId": "00000000-0000-0000-0000-000000000002",
            "artifactDirectoryPath": "/private/fixture/brain/00000000-0000-0000-0000-000000000002", "stepIdx": 2,
        ], callID: AntigravityNativePermissionFixtures.callID))
        #expect(!AntigravityNativePermission.isInconclusiveAutoReview(data, context: other, lines: AntigravityNativePermissionFixtures.lines))
        #expect(!AntigravityNativePermission.isSettled(data, context: other))
    }

    @Test
    func malformedAndIncompleteNativeEvidenceStaysManual() throws {
        let data = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.inconclusive))
        for count in [0, 1, 10, data.count - 1] {
            #expect(try !AntigravityNativePermission.isInconclusiveAutoReview(data.prefix(count), context: context(), lines: AntigravityNativePermissionFixtures.lines))
        }
        for malformed in [Data([0]), Data(repeating: 255, count: 20), data + Data([0xFF]), data + Data([8, 132, 1])] {
            #expect(try !AntigravityNativePermission.isInconclusiveAutoReview(malformed, context: context(), lines: AntigravityNativePermissionFixtures.lines))
        }
        // Even the same reason text cannot turn a native Ask/force-ask cause into YOLO.
        for cause in [UInt8(1), 2, 6, 99] {
            let needle = Data([50, 2, 8, 5])
            let range = try #require(data.range(of: needle))
            var changed = data
            changed.replaceSubrange(range, with: [50, 2, 8, cause])
            #expect(try !AntigravityNativePermission.isInconclusiveAutoReview(changed, context: context(), lines: AntigravityNativePermissionFixtures.lines))
        }
    }

    @Test(arguments: ["pending", "wal", "running", "completed", "cancelled", "terminalSeven", "answered", "otherStep", "otherTool", "unknownFormat", "otherPending", "missing"])
    func readOnlyNativeLookupRequiresThePendingStep(scenario: String) async throws {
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
            case "completed": 3
            case "cancelled": 6
            case "terminalSeven": 7
            case "running": 2
            default: 9
            }
            #expect(sqlite3_bind_int(insert, 3, status) == SQLITE_OK)
            #expect(sqlite3_bind_int(insert, 4, scenario == "unknownFormat" ? 1 : 0) == SQLITE_OK)
            var data = try #require(Data(base64Encoded: scenario == "answered" ? AntigravityNativePermissionFixtures.answered : AntigravityNativePermissionFixtures.inconclusive))
            let range = try #require(data.range(of: Data([32, 9])))
            data.replaceSubrange(range, with: [32, UInt8(status)])
            data.withUnsafeBytes { bytes in
                #expect(sqlite3_bind_blob(insert, 5, bytes.baseAddress, Int32(bytes.count), nil) == SQLITE_OK)
                #expect(sqlite3_step(insert) == SQLITE_DONE)
            }
            if scenario == "otherPending" {
                #expect(sqlite3_exec(database, "INSERT INTO steps SELECT 3,step_type,status,step_format,step_payload FROM steps", nil, nil, nil) == SQLITE_OK)
            }
            #expect(await AntigravityNativePermissionClient.liveValue.isInconclusiveAutoReview(context, AntigravityNativePermissionFixtures.lines) == ["pending", "wal"].contains(scenario))
            #expect(await AntigravityNativePermissionClient.liveValue.isSettled(context) == ["completed", "cancelled", "terminalSeven", "answered"].contains(scenario))
        } else {
            #expect(await AntigravityNativePermissionClient.liveValue.isInconclusiveAutoReview(context, AntigravityNativePermissionFixtures.lines) == false)
            #expect(!FileManager.default.fileExists(atPath: context.database.path))
        }
    }
}
