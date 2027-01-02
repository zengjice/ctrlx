import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityNativeReplyTests {
    @Test("Lost SessionStart can recover only an explicit Resume of the same default-root conversation")
    func resumeOwnership() {
        func accepts(_ args: [String], roots: [String: String] = [:]) -> Bool {
            AntigravityPluginCore.isDefaultResume(.init(executable: "/fixture/agy", arguments: args, configurationRoots: roots), conversationID: "conversation", root: "/fixture/.gemini")
        }
        #expect(accepts(["--conversation", "conversation"]))
        #expect(accepts(["--no-server", "--conversation", "conversation"]))
        #expect(!accepts(["--server", "--conversation", "conversation"]))
        #expect(accepts(["--resume=conversation"]))
        #expect(accepts(["-r", "conversation", "--settings", #"{"altScreenMode":"always"}"#]))
        #expect(!accepts(["--continue"]))
        #expect(!accepts(["--conversation", "other"]))
        #expect(!accepts(["--model", "--conversation", "conversation"]))
        #expect(!accepts(["--", "--conversation", "conversation"]))
        #expect(!accepts(["--conversation", "conversation"], roots: ["ANTIGRAVITY_APP_DATA_DIR": "/elsewhere"]))
        #expect(!accepts(["--conversation", "conversation"], roots: ["ANTIGRAVITY_GEMINI_DIR": "/elsewhere"]))
    }

    @Test(arguments: ["transcript.jsonl", "transcript_full.jsonl"])
    func settledNativeReplyRequiresTheSameFinalTurnAndSummary(fileName: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-reply-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/\(fileName)")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let records = #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Task"}"# + "\n" + #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"Final","tool_calls":[]}"# + "\n"
        try Data(records.utf8).write(to: log)
        var db: OpaquePointer?
        #expect(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',0,2,'r1');", nil, nil, nil) == SQLITE_OK)
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path)?.answer == "Final")
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-9", path: log.path) == nil)
        #expect(sqlite3_exec(db, "UPDATE conversation_summaries SET not_fully_idle=1", nil, nil, nil) == SQLITE_OK)
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path) == nil)
        #expect(sqlite3_exec(db, "UPDATE conversation_summaries SET not_fully_idle=0,step_count=3", nil, nil, nil) == SQLITE_OK)
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path) == nil)
    }

    @Test(arguments: ["transcript.jsonl", "transcript_full.jsonl"], ["settled", "unfinished", "tools", "system", "implicit", "partial", "stale", "pending", "running", "wrong-turn"])
    func earlierTurnUsesItsOwnSettledAnswer(fileName: String, change: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-earlier-reply-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/\(fileName)")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let status = change == "unfinished" ? "RUNNING" : "DONE"
        let tools = change == "tools" ? #"[{"name":"run_command"}]"# : "[]"
        var rows = #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Original"}"# + "\n"
        rows += "{\"step_index\":1,\"type\":\"PLANNER_RESPONSE\",\"status\":\"\(status)\",\"content\":\"Original reply\",\"tool_calls\":\(tools)}\n"
        if change == "system" {
            rows += #"{"step_index":2,"type":"USER_INPUT","source":"SYSTEM_SDK","content":"Continue original"}"# + "\n"
        }
        let offset = change == "system" ? 3 : 2
        let source = change == "implicit" ? "USER_IMPLICIT" : "USER_EXPLICIT"
        rows += "{\"step_index\":\(offset),\"type\":\"USER_INPUT\",\"source\":\"\(source)\",\"content\":\"Follow-up\"}\n"
        rows += "{\"step_index\":\(offset + 1),\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"Follow-up reply\",\"tool_calls\":[]}\n"
        rows += "{\"step_index\":\(offset + 2),\"type\":\"USER_INPUT\",\"source\":\"USER_EXPLICIT\",\"content\":\"Another follow-up\"}\n"
        rows += "{\"step_index\":\(offset + 3),\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"Latest reply\",\"tool_calls\":[]}\n"
        if change == "partial" {
            rows.removeLast()
        }
        try Data(rows.utf8).write(to: log)
        var db: OpaquePointer?
        try #require(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let nativeStatus = change == "running" ? "CASCADE_RUN_STATUS_RUNNING" : "CASCADE_RUN_STATUS_IDLE"
        let count = offset + (change == "stale" ? 3 : 4)
        try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(id)','\(nativeStatus)',\(change == "pending" ? 1 : 0),\(count),'r1');", nil, nil, nil) == SQLITE_OK)
        let answer = try AntigravityNativeReplyReader.read(id: id, turn: change == "wrong-turn" ? "step-99" : "step-0", path: log.path)?.answer
        #expect(answer == (change == "settled" ? "Original reply" : nil))
        if change == "settled" {
            #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-2", path: log.path)?.answer == "Follow-up reply")
            #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-4", path: log.path)?.answer == "Latest reply")
            #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path)?.isLatestTurn == false)
            #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-4", path: log.path)?.isLatestTurn == true)
        }
    }

    @Test(arguments: [false, true])
    func latestTerminalInterruptionOnlyBelongsToTheLatestTurn(latest: Bool) async throws {
        let host = NativeReplyHost(), core = AntigravityPluginCore(sidecar: EchoPluginCore())
        await core.setReplyHost(host)
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .init(read: { _, _, _ in .init(answer: "Original reply", idle: true, isLatestTurn: latest) })
        } operation: {
            let result = try await core.recoverNativeReply(conversationID: host.conversation, nativeTurnID: "step-0", transcriptPath: "/fixture")
            #expect(result == (latest ? .interrupted("The native Antigravity turn was interrupted.") : .succeeded("Original reply")))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func unansweredTurnClosesOnlyAfterLaterInputAndNativeIdle(latest: Bool, idle: Bool) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .init(read: { _, _, _ in .init(answer: nil, idle: idle, isLatestTurn: latest) })
        } operation: {
            let result = try await core.recoverNativeReply(conversationID: UUID().uuidString, nativeTurnID: "step-0", transcriptPath: "/fixture")
            if idle, !latest {
                guard case let .interrupted(reason) = result else {
                    Issue.record("A closed unanswered turn must release its old wait without adopting a later answer")
                    return
                }
                #expect(reason.contains("later input"))
            } else {
                #expect(result == nil)
            }
        }
    }

    @Test
    func menuCursorIgnoresUserPromptsAboveTheNativeMenu() {
        #expect(AntigravityPluginCore.selectedMenuIndex(["> Old task", "Question", "> 2. Two"]) == 2)
        #expect(AntigravityPluginCore.selectedMenuIndex(["> Old task"]) == nil)
    }

    @Test
    func nativeWorkingRequiresAnAcceptedExplicitInput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-state-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("antigravity-cli")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
        var db: OpaquePointer?
        try #require(sqlite3_open(cli.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let id = UUID().uuidString
        try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,last_user_input_step_index,last_user_input_time);INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_RUNNING',0,'now')", nil, nil, nil) == SQLITE_OK)
        let log = cli.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((#"{"step_index":0,"type":"USER_INPUT","source":"USER_IMPLICIT"}"# + "\n").utf8).write(to: log)
        #expect(try await AntigravityNativeStateClient.liveValue.workingRevision(root.path, id) == nil)
        try Data((#"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT"}"# + "\n").utf8).write(to: log)
        #expect(try await AntigravityNativeStateClient.liveValue.workingRevision(root.path, id) == "0:now")
        try #require(sqlite3_exec(db, "UPDATE conversation_summaries SET last_user_input_step_index=-1", nil, nil, nil) == SQLITE_OK)
        #expect(try await AntigravityNativeStateClient.liveValue.workingRevision(root.path, id) == nil)
        try #require(sqlite3_exec(db, "UPDATE conversation_summaries SET last_user_input_step_index=0,status='CASCADE_RUN_STATUS_IDLE'", nil, nil, nil) == SQLITE_OK)
        #expect(try await AntigravityNativeStateClient.liveValue.workingRevision(root.path, id) == nil)
    }

    @Test
    func nativeFilePermissionRequiresTheActualCreationMenu() {
        let menu = ["Create file", "Allow creation of this file?", "> 1. Yes, allow creation", "  2. No, deny creation"]
        #expect(AntigravityPluginCore.permissionDenyIndex(menu, tool: "write_file") == 1)
        #expect(AntigravityPluginCore.permissionDenyIndex(menu, tool: "run_command") == nil)
        #expect(AntigravityPluginCore.permissionDenyIndex(["Allow creation of this file?"], tool: "write_file") == nil)
    }

    @Test(arguments: [
        "settled",
        "error",
        "canceled-error",
        "multi-tail-errors",
        "multi-tail-mixed-non-error",
        "pending",
        "running",
        "stale-summary",
        "new-input",
        "implicit",
        "partial",
        "uncommitted-error",
        "unfinished-error",
    ])
    func nativeIdleRequiresASettledMatchingTail(kind: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-idle-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("antigravity-cli")
        let id = UUID().uuidString
        let log = cli.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let error = ["error", "canceled-error", "multi-tail-errors", "multi-tail-mixed-non-error", "uncommitted-error", "unfinished-error"].contains(kind)
        let source = kind == "implicit" ? "USER_IMPLICIT" : "USER_EXPLICIT"
        var rows = "{\"step_index\":0,\"type\":\"USER_INPUT\",\"source\":\"\(source)\"}\n"
        if !error {
            rows += #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"Final"}"# + "\n"
        }
        if kind == "new-input" {
            rows += #"{"step_index":2,"type":"USER_INPUT","source":"USER_EXPLICIT"}"# + "\n"
        }
        if kind == "partial" {
            rows.removeLast()
        }
        try Data(rows.utf8).write(to: log)
        var db: OpaquePointer?
        try #require(sqlite3_open(cli.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let status = kind == "running" ? "CASCADE_RUN_STATUS_RUNNING" : "CASCADE_RUN_STATUS_IDLE"
        let count = switch kind {
        case "stale-summary": 1
        case "multi-tail-errors",
             "multi-tail-mixed-non-error": 3
        default: 2
        }
        try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,last_user_input_step_index,step_count,last_modified_time);INSERT INTO conversation_summaries VALUES('\(id)','\(status)',\(kind == "pending" ? 1 : 0),0,\(count),'r1')", nil, nil, nil) == SQLITE_OK)
        let native = cli.appendingPathComponent("conversations/\(id).db")
        if error, kind != "uncommitted-error" {
            try FileManager.default.createDirectory(at: native.deletingLastPathComponent(), withIntermediateDirectories: true)
            var steps: OpaquePointer?
            try #require(sqlite3_open(native.path, &steps) == SQLITE_OK)
            defer { sqlite3_close(steps) }
            try #require(sqlite3_exec(steps, "CREATE TABLE steps(idx,step_type,status);", nil, nil, nil) == SQLITE_OK)
            switch kind {
            case "canceled-error":
                try #require(sqlite3_exec(steps, "INSERT INTO steps VALUES(1,17,5);", nil, nil, nil) == SQLITE_OK)
            case "multi-tail-errors":
                try #require(sqlite3_exec(steps, "INSERT INTO steps VALUES(1,17,3),(2,17,5);", nil, nil, nil) == SQLITE_OK)
            case "multi-tail-mixed-non-error":
                try #require(sqlite3_exec(steps, "INSERT INTO steps VALUES(1,17,3),(2,14,3);", nil, nil, nil) == SQLITE_OK)
            default:
                try #require(sqlite3_exec(steps, "INSERT INTO steps VALUES(1,17,\(kind == "unfinished-error" ? 1 : 3));", nil, nil, nil) == SQLITE_OK)
            }
        }
        let revision = try await AntigravityNativeStateClient.liveValue.idleRevision(root.path, id)
        let expected: String? = switch kind {
        case "settled",
             "error",
             "canceled-error": "0:2:r1"
        case "multi-tail-errors": "0:3:r1"
        default: nil
        }
        #expect(revision == expected)
        if kind == "uncommitted-error" {
            #expect(!FileManager.default.fileExists(atPath: native.path))
        }
    }

    @Test
    func interruptionMustBeTheLatestVisibleNativeOutcome() {
        let interrupted = ["⎿  Interrupted · What should Antigravity CLI do instead?", "────────────", ">", "────────────", "? for shortcuts"]
        #expect(AntigravityPluginCore.isInterrupted(interrupted))
        #expect(!AntigravityPluginCore.isInterrupted(interrupted + ["Final", "────────────", ">", "────────────"]))
    }

    @Test
    func nativeQuestionsValidateAnswersBeforeSendingKeys() throws {
        let request = try #require(AntigravityPluginCore.questions([["question": "Which?", "options": ["One", "Two"], "is_multi_select": false]]))
        let question = try #require(request.questions.first)
        #expect(AntigravityPluginCore.answerKeys(.init(questionID: "q0", selectedOptionIDs: ["q0-o1"]), question: question) == [.down, .enter])
        #expect(AntigravityPluginCore.answerKeys(.init(questionID: "q0", selectedOptionIDs: ["unknown"]), question: question) == nil)
        #expect(AntigravityPluginCore.answerKeys(.init(questionID: "q0", selectedOptionIDs: ["q0-o0", "q0-o1"]), question: question) == nil)
        #expect(AntigravityPluginCore.answerKeys(.init(questionID: "q0", selectedOptionIDs: [], freeText: "bad\ncommand"), question: question) == nil)
        #expect(AntigravityPluginCore.questionPosition(["Question", "Question 1/1: Which?", "↑/↓ Navigate · esc Skip"], questions: request) == 0)
        #expect(AntigravityPluginCore.questionPosition(["> Which?"], questions: request) == nil)
    }

    @Test("Wrapped native questions retain word boundaries and reject a different question")
    func wrappedQuestions() throws {
        let request = try #require(AntigravityPluginCore.questions([["question": "Which implementation should the developer continue?", "options": ["One", "Two"]]]))
        #expect(AntigravityPluginCore.questionPosition(["Question", "Question 1/1: Which implementation", "should the developer continue?", "> 1. One", "esc Skip"], questions: request) == 0)
        #expect(AntigravityPluginCore.questionPosition(["Question", "Question 1/1: Which implemen", "tation should the developer continue?", "> 1. One", "esc Skip"], questions: request) == 0)
        #expect(AntigravityPluginCore.questionPosition(["Question", "Question 1/1: Which implementation", "should another developer continue?", "> 1. One", "esc Skip"], questions: request) == nil)
        #expect(AntigravityPluginCore.questionPosition(["Question", "Question 1/1: Which implementation", "> 1. should the developer continue?", "esc Skip"], questions: request) == nil)
    }

    @Test("Latest completed reply locks to the latest explicit turn and rejects incomplete or terminal-interrupted tails", arguments: ["incomplete-tool-call", "empty-latest-turn", "terminal-interrupted", "latest-settled"])
    func latestCompletedReplyLocksToLatestExplicitTurn(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-latest-reply-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NativeReplyHost()
        let id = scenario == "terminal-interrupted" ? host.conversation : UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        var rows = #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Original task"}"# + "\n"
        rows += #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"Old settled answer","tool_calls":[]}"# + "\n"
        let stepCount: Int
        switch scenario {
        case "incomplete-tool-call":
            rows += #"{"step_index":2,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Follow up"}"# + "\n"
            rows += #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Calling tool","tool_calls":[{"name":"run_command"}]}"# + "\n"
            stepCount = 4
        case "empty-latest-turn":
            rows += #"{"step_index":2,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Follow up without reply"}"# + "\n"
            stepCount = 3
        case "terminal-interrupted":
            stepCount = 2
        default:
            rows += #"{"step_index":2,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Follow up"}"# + "\n"
            rows += #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"New final answer","tool_calls":[]}"# + "\n"
            stepCount = 4
        }
        try Data(rows.utf8).write(to: log)
        var db: OpaquePointer?
        try #require(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',0,\(stepCount),'r1');", nil, nil, nil) == SQLITE_OK)

        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        if scenario == "terminal-interrupted" {
            await core.setReplyHost(host)
        }
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let reply = try await core.latestCompletedReply(conversationID: id, afterNativeTurnID: "step-0", transcriptPath: log.path)
            if scenario == "latest-settled" {
                #expect(reply == .init(turnID: "step-2", text: "New final answer", isFollowUpTurn: true))
            } else {
                #expect(reply == nil)
            }
        }
    }

    @Test("Missing or corrupted transcript steps between original turn and tail fail closed so follow-up replies cannot be misattributed", arguments: ["missing-step", "corrupted-json", "missing-step-index"])
    func transcriptGapOrCorruptedFollowUpFailsClosed(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-gap-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        var rows = #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Original task"}"# + "\n"
        rows += #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"Working","tool_calls":[{"name":"run_command"}]}"# + "\n"
        switch scenario {
        case "corrupted-json":
            rows += "{corrupted-user-input-line\n"
        case "missing-step-index":
            rows += #"{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Follow up without step_index"}"# + "\n"
        default:
            break
        }
        rows += #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Follow-up answer that must not belong to step-0","tool_calls":[]}"# + "\n"
        try Data(rows.utf8).write(to: log)
        var db: OpaquePointer?
        try #require(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',0,4,'r1');", nil, nil, nil) == SQLITE_OK)

        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path) == nil)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let reply = try await core.latestCompletedReply(conversationID: id, afterNativeTurnID: "step-0", transcriptPath: log.path)
            #expect(reply == nil)
        }
    }

    @Test(
        "Contiguous records with missing, unknown, or misclassified types fail closed while known AGY non-input records remain valid",
        arguments: [
            "missing-type",
            "invalid-type",
            "non-string-type",
            "user-source-on-non-input",
            "unknown-type-no-source",
            "truncated-planner-reply",
            "valid-known-non-input",
        ]
    )
    func unclassifiableOrCorruptedRecordFailsClosed(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-type-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        var rows = #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Original task"}"# + "\n"
        rows += #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"Working","tool_calls":[{"name":"run_command"}]}"# + "\n"
        switch scenario {
        case "missing-type":
            rows += #"{"step_index":2,"source":"USER_EXPLICIT","content":"Follow up missing type"}"# + "\n"
            rows += #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Follow-up answer","tool_calls":[]}"# + "\n"
        case "invalid-type":
            rows += #"{"step_index":2,"type":"CORRUPTED_INPUT","source":"USER_EXPLICIT","content":"Follow up bad type"}"# + "\n"
            rows += #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Follow-up answer","tool_calls":[]}"# + "\n"
        case "non-string-type":
            rows += #"{"step_index":2,"type":14,"source":"USER_EXPLICIT","content":"Follow up numeric type"}"# + "\n"
            rows += #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Follow-up answer","tool_calls":[]}"# + "\n"
        case "user-source-on-non-input":
            rows += #"{"step_index":2,"type":"GENERIC","source":"USER_EXPLICIT","content":"Mislabeled follow up"}"# + "\n"
            rows += #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Follow-up answer","tool_calls":[]}"# + "\n"
        case "unknown-type-no-source":
            rows += #"{"step_index":2,"type":"UNCLASSIFIABLE_STEP","content":"Opaque"}"# + "\n"
            rows += #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Follow-up answer","tool_calls":[]}"# + "\n"
        case "truncated-planner-reply":
            rows += #"{"step_index":2,"type":"GENERIC","source":"MODEL","content":"tool output"}"# + "\n"
            rows += #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Partial","truncated_fields":["content"],"tool_calls":[]}"# + "\n"
        default:
            rows += #"{"step_index":2,"type":"GENERIC","source":"MODEL","content":"tool output"}"# + "\n"
            rows += #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Original turn answer","tool_calls":[]}"# + "\n"
        }
        try Data(rows.utf8).write(to: log)
        var db: OpaquePointer?
        try #require(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',0,4,'r1');", nil, nil, nil) == SQLITE_OK)

        let snapshot = try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let reply = try await core.latestCompletedReply(conversationID: id, afterNativeTurnID: "step-0", transcriptPath: log.path)
            if scenario == "valid-known-non-input" {
                #expect(snapshot != nil)
                #expect(reply == .init(turnID: "step-0", text: "Original turn answer", isFollowUpTurn: false))
            } else if scenario == "truncated-planner-reply" {
                #expect(snapshot?.answer == nil)
                #expect(reply == nil)
            } else {
                #expect(snapshot == nil)
                #expect(reply == nil)
            }
        }
    }

    @Test("Narrow native questions retain wrapped options when the Skip hint is truncated")
    func narrowQuestionFooter() throws {
        let request = try #require(AntigravityPluginCore.questions([["question": "Which private implementation should be selected?", "options": ["Preserve the original Agent, saved history and workspace.", "Replace the existing task."]]]))
        let lines = ["Question", "Question 1/1: Which private implementation", "should be selected?", "> 1. Preserve the original Agent, saved", "history and workspace.", "  2. Replace the existing task.", "  3. Write-in...", "  ↑/↓ Navigate · → Next · enter Select · esc"]
        #expect(AntigravityPluginCore.questionPosition(lines, questions: request) == 0)
        #expect(AntigravityPluginCore.selectedMenuIndex(lines) == 1)
        #expect(AntigravityPluginCore.questionPosition(Array(lines.dropLast()), questions: request) == nil)
        #expect(AntigravityPluginCore.permissionDenyIndex(lines, tool: "edit_file") == nil)
    }

    @Test("R2: Antigravity search_web tool calls record execution evidence even when mapped to .search or missing step_index")
    func searchWebToolCallRecordsExecutionEvidence() throws {
        var pureText = AntigravityWorkflowTranscript(nativeTurnID: "step-0")
        pureText.captureActivity(aligningWith: [])
        _ = try pureText.consume(Data(#"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Check"}"#.utf8))
        _ = try pureText.consume(Data(#"{"step_index":1,"type":"PLANNER_RESPONSE","status":"RUNNING","content":"Thinking","tool_calls":[]}"#.utf8))
        #expect(!pureText.recordedExecutionActivity)

        var withSearch = AntigravityWorkflowTranscript(nativeTurnID: "step-0")
        withSearch.captureActivity(aligningWith: [])
        _ = try withSearch.consume(Data(#"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Check"}"#.utf8))
        _ = try withSearch.consume(Data(#"{"step_index":1,"type":"PLANNER_RESPONSE","status":"RUNNING","content":"","tool_calls":[{"name":"search_web","args":{"query":"swift"}}]}"#.utf8))
        #expect(withSearch.recordedActivityKinds.contains(.search))
        #expect(withSearch.recordedExecutionActivity)

        var withoutStepIndex = AntigravityWorkflowTranscript(nativeTurnID: "step-0")
        _ = try withoutStepIndex.consume(Data(#"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Check"}"#.utf8))
        _ = try withoutStepIndex.consume(Data(#"{"type":"PLANNER_RESPONSE","status":"RUNNING","content":"","tool_calls":[{"name":"search_web"}]}"#.utf8))
        #expect(withoutStepIndex.recordedExecutionActivity)
    }

    @Test(
        "Omitted native step_type=17 ERROR steps allow recovery and follow-up review while unverified gaps still fail closed",
        arguments: [
            "liveDeadlockFollowUp",
            "tailErrorOnTargetTurn",
            "midTurnErrorThenRecoveredReply",
            "midTurnErrorThenTruncatedReply",
            "midTurnErrorThenTrailingSystemMessage",
            "earlierTurnCleanBeforeLaterTurnTailError",
            "unverifiedGapNonError",
            "unverifiedGapUnfinishedError",
            "unverifiedGapMissingDB",
        ]
    )
    func nativeReplyHandlesOmittedNativeErrorStepsAcrossFollowUpAndTail(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-omitted-error-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript_full.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)

        var rows: [[String: Any]] = []
        var nativeErrorSteps: [(Int, Int, Int)] = []
        let stepCount: Int

        switch scenario {
        case "liveDeadlockFollowUp",
             "unverifiedGapNonError",
             "unverifiedGapUnfinishedError",
             "unverifiedGapMissingDB":
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nFix accepted items\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Interim background reply", "tool_calls": []],
                ["step_index": 2, "type": "ERROR_MESSAGE", "source": "SYSTEM", "status": "DONE"],
                // step_index 3 omitted from JSONL (native ERROR)
                ["step_index": 4, "type": "SYSTEM_MESSAGE", "source": "SYSTEM", "status": "DONE", "content": "Background task finished"],
                ["step_index": 5, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n[Workflow progress check-in]\n</USER_REQUEST>"],
                // step_index 6 omitted from JSONL (native ERROR)
                ["step_index": 7, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"],
                // step_index 8 omitted from JSONL (native ERROR)
                ["step_index": 9, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"],
                ["step_index": 10, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Final verified repair report", "tool_calls": []],
            ]
            stepCount = 11
            if scenario == "liveDeadlockFollowUp" {
                nativeErrorSteps = [(3, 17, 3), (6, 17, 3), (8, 17, 5)]
            } else if scenario == "unverifiedGapNonError" {
                nativeErrorSteps = [(3, 17, 3), (6, 17, 3), (8, 14, 3)]
            } else if scenario == "unverifiedGapUnfinishedError" {
                nativeErrorSteps = [(3, 17, 3), (6, 17, 3), (8, 17, 1)]
            }
        case "tailErrorOnTargetTurn":
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nFix accepted items\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Interim background reply", "tool_calls": []],
                // step_index 2 omitted at tail (native ERROR)
            ]
            stepCount = 3
            nativeErrorSteps = [(2, 17, 3)]
        case "midTurnErrorThenRecoveredReply":
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nFix accepted items\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Interim background reply", "tool_calls": []],
                // step_index 2 omitted mid-turn (native ERROR)
                ["step_index": 3, "type": "SYSTEM_MESSAGE", "source": "SYSTEM", "status": "DONE", "content": "Background task finished"],
                ["step_index": 4, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Recovered final answer", "tool_calls": []],
            ]
            stepCount = 5
            nativeErrorSteps = [(2, 17, 3)]
        case "midTurnErrorThenTruncatedReply":
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nFix accepted items\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Interim background reply", "tool_calls": []],
                // step_index 2 omitted mid-turn (native ERROR)
                ["step_index": 3, "type": "SYSTEM_MESSAGE", "source": "SYSTEM", "status": "DONE", "content": "Background task finished"],
                ["step_index": 4, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Partial", "truncated_fields": ["content"], "tool_calls": []],
            ]
            stepCount = 5
            nativeErrorSteps = [(2, 17, 3)]
        case "midTurnErrorThenTrailingSystemMessage":
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nFix accepted items\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Interim background reply", "tool_calls": []],
                // step_index 2 omitted mid-turn (native ERROR)
                ["step_index": 3, "type": "SYSTEM_MESSAGE", "source": "SYSTEM", "status": "DONE", "content": "Background task finished"],
            ]
            stepCount = 4
            nativeErrorSteps = [(2, 17, 3)]
        default: // "earlierTurnCleanBeforeLaterTurnTailError"
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nOriginal task\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Clean original answer", "tool_calls": []],
                ["step_index": 2, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nFollow up\n</USER_REQUEST>"],
                // step_index 3 omitted at tail of follow-up turn (native ERROR)
            ]
            stepCount = 4
            nativeErrorSteps = [(3, 17, 3)]
        }

        let payload = try rows.map { row -> String in
            let data = try JSONSerialization.data(withJSONObject: row)
            return try #require(String(bytes: data, encoding: .utf8))
        }.joined(separator: "\n") + "\n"
        try Data(payload.utf8).write(to: log)

        var summaryDB: OpaquePointer?
        try #require(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &summaryDB) == SQLITE_OK)
        defer { sqlite3_close(summaryDB) }
        try #require(sqlite3_exec(
            summaryDB,
            "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',0,\(stepCount),'r1');",
            nil, nil, nil
        ) == SQLITE_OK)

        let nativeDBPath = root.appendingPathComponent("conversations/\(id).db")
        if scenario != "unverifiedGapMissingDB" {
            try FileManager.default.createDirectory(at: nativeDBPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            var nativeDB: OpaquePointer?
            try #require(sqlite3_open(nativeDBPath.path, &nativeDB) == SQLITE_OK)
            defer { sqlite3_close(nativeDB) }
            try #require(sqlite3_exec(nativeDB, "CREATE TABLE steps(idx,step_type,status);", nil, nil, nil) == SQLITE_OK)
            for (idx, stepType, status) in nativeErrorSteps {
                try #require(sqlite3_exec(nativeDB, "INSERT INTO steps VALUES(\(idx),\(stepType),\(status));", nil, nil, nil) == SQLITE_OK)
            }
        }

        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let snapshot = try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path)
            let bgStatus = try await core.backgroundReplyStatus(
                conversationID: id,
                nativeTurnID: "step-0",
                transcriptPath: log.path,
                savedReplyText: "Interim background reply"
            )
            let latest = try await core.latestCompletedReply(conversationID: id, afterNativeTurnID: "step-0", transcriptPath: log.path)

            switch scenario {
            case "liveDeadlockFollowUp":
                let snap = try #require(snapshot)
                #expect(snap.idle)
                #expect(snap.answer == nil)
                #expect(!snap.isLatestTurn)
                #expect(snap.supersededAnswers.contains("Interim background reply"))
                #expect(latest == .init(turnID: "step-9", text: "Final verified repair report", isFollowUpTurn: true))
                guard case let .superseded(reason) = bgStatus else {
                    Issue.record("Expected .superseded for liveDeadlockFollowUp, got \(bgStatus)")
                    return
                }
                #expect(reason != nil)
            case "tailErrorOnTargetTurn":
                let snap = try #require(snapshot)
                #expect(snap.idle)
                #expect(snap.answer == nil)
                #expect(snap.isLatestTurn)
                #expect(latest == nil)
                guard case let .superseded(reason) = bgStatus else {
                    Issue.record("Expected .superseded with error reason for tailErrorOnTargetTurn, got \(bgStatus)")
                    return
                }
                #expect(reason != nil)
                let recovered = try await core.recoverNativeReply(conversationID: id, nativeTurnID: "step-0", transcriptPath: log.path)
                guard case .interrupted = recovered else {
                    Issue.record("Expected .interrupted for tailErrorOnTargetTurn, got \(String(describing: recovered))")
                    return
                }
            case "midTurnErrorThenRecoveredReply":
                let snap = try #require(snapshot)
                #expect(snap.answer == "Recovered final answer")
                #expect(snap.isLatestTurn)
                #expect(!snap.endedWithError)
                #expect(latest == .init(turnID: "step-0", text: "Recovered final answer", isFollowUpTurn: false))
                #expect(bgStatus == .superseded(interruptedReason: nil))
            case "midTurnErrorThenTruncatedReply",
                 "midTurnErrorThenTrailingSystemMessage":
                let snap = try #require(snapshot)
                #expect(snap.answer == nil)
                #expect(snap.isLatestTurn)
                #expect(!snap.endedWithError)
                #expect(latest == nil)
                #expect(bgStatus == .superseded(interruptedReason: nil))
                let recovered = try await core.recoverNativeReply(conversationID: id, nativeTurnID: "step-0", transcriptPath: log.path)
                #expect(recovered == nil)
            case "earlierTurnCleanBeforeLaterTurnTailError":
                let snap = try #require(snapshot)
                #expect(snap.answer == "Clean original answer")
                #expect(!snap.isLatestTurn)
                #expect(latest == nil)
                let recovered = try await core.recoverNativeReply(conversationID: id, nativeTurnID: "step-0", transcriptPath: log.path)
                #expect(recovered == .succeeded("Clean original answer"))
            default:
                #expect(snapshot == nil)
                #expect(bgStatus == .unknown)
                #expect(latest == nil)
                if scenario == "unverifiedGapMissingDB" {
                    #expect(!FileManager.default.fileExists(atPath: nativeDBPath.path))
                }
            }
        }
    }

    @Test(
        "Forward AntigravityWorkflowTranscript handles verified omitted step_type=17 errors and canceled tool steps while failing closed on unverified gaps",
        arguments: [
            "recoveredAfterMidTurnError",
            "recoveredAfterMidTurnCanceledTool",
            "closingAfterOmittedErrorClearsPreErrorInterim",
            "unverifiedGapNoDB",
            "unverifiedGapNonError",
            "unverifiedGapDoneTool",
        ]
    )
    func workflowTranscriptHandlesOmittedNativeErrorStepsAndRejectsUnverifiedGaps(scenario: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-fwd-gap-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript_full.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)

        if scenario != "unverifiedGapNoDB" {
            let nativeDBPath = root.appendingPathComponent("conversations/\(id).db")
            try FileManager.default.createDirectory(at: nativeDBPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            var nativeDB: OpaquePointer?
            try #require(sqlite3_open(nativeDBPath.path, &nativeDB) == SQLITE_OK)
            defer { sqlite3_close(nativeDB) }
            let (stepType, status): (Int, Int) = switch scenario {
            case "unverifiedGapNonError": (14, 3)
            case "recoveredAfterMidTurnCanceledTool": (132, 6)
            case "unverifiedGapDoneTool": (132, 3)
            default: (17, 3)
            }
            try #require(sqlite3_exec(nativeDB, "CREATE TABLE steps(idx,step_type,status); INSERT INTO steps VALUES(2,\(stepType),\(status));", nil, nil, nil) == SQLITE_OK)
        }

        let candidate = scenario == "closingAfterOmittedErrorClearsPreErrorInterim" ? "Interim reply" : "Recovered final"
        var parser = AntigravityWorkflowTranscript(nativeTurnID: "step-0", candidate: candidate, transcriptPath: log.path)
        _ = try parser.consume(Data(#"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\nTask\n</USER_REQUEST>"}"#.utf8))
        _ = try parser.consume(Data(#"{"step_index":1,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","content":"Interim reply","tool_calls":[]}"#.utf8))
        if scenario == "closingAfterOmittedErrorClearsPreErrorInterim" {
            // step 2 omitted native ERROR, followed by step 3 next explicit USER_INPUT.
            _ = try parser.consume(Data(#"{"step_index":3,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\nFollow-up\n</USER_REQUEST>"}"#.utf8))
            #expect(parser.recoveredCompletion == nil)
        } else {
            // step 2 omitted, step 3 SYSTEM_MESSAGE, step 4 final PLANNER_RESPONSE.
            _ = try parser.consume(Data(#"{"step_index":3,"type":"SYSTEM_MESSAGE","source":"SYSTEM","status":"DONE","content":"Background done"}"#.utf8))
            _ = try parser.consume(Data(#"{"step_index":4,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","content":"Recovered final","tool_calls":[]}"#.utf8))
            if scenario == "recoveredAfterMidTurnError" || scenario == "recoveredAfterMidTurnCanceledTool" {
                #expect(parser.recoveredCompletion == .succeeded("Recovered final"))
            } else {
                #expect(parser.recoveredCompletion == nil)
            }
        }
    }

    @Test(
        "Forward AntigravityWorkflowTranscript recovers from transient SQLite locks without corrupting the turn while still rejecting non-error gaps and persistent locks",
        arguments: [
            "unlockBeforeStep4",
            "unlockAfterUpdateCandidateRecheck",
            "nonErrorGapLockedThenUnlocked",
            "persistentLockStaysNil",
        ]
    )
    func workflowTranscriptRecoversFromTransientSQLiteLockAndRejectsInvalidOrLockedGaps(scenario: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-fwd-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript_full.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)

        let nativeDBPath = root.appendingPathComponent("conversations/\(id).db")
        try FileManager.default.createDirectory(at: nativeDBPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        var nativeDB: OpaquePointer?
        try #require(sqlite3_open(nativeDBPath.path, &nativeDB) == SQLITE_OK)
        defer { sqlite3_close(nativeDB) }
        let stepType = scenario == "nonErrorGapLockedThenUnlocked" ? 14 : 17
        try #require(sqlite3_exec(nativeDB, "CREATE TABLE steps(idx,step_type,status); INSERT INTO steps VALUES(2,\(stepType),3);", nil, nil, nil) == SQLITE_OK)

        var locker: OpaquePointer?
        try #require(sqlite3_open(nativeDBPath.path, &locker) == SQLITE_OK)
        var locked = false
        defer {
            if locked {
                _ = sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil)
            }
            sqlite3_close(locker)
        }
        func lockDB() throws {
            try #require(sqlite3_exec(locker, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK)
            locked = true
        }
        func unlockDB() throws {
            guard locked else { return }
            try #require(sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
            locked = false
        }

        var parser = AntigravityWorkflowTranscript(nativeTurnID: "step-0", candidate: "", transcriptPath: log.path)
        _ = try parser.consume(Data(#"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\nTask\n</USER_REQUEST>"}"#.utf8))
        _ = try parser.consume(Data(#"{"step_index":1,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","content":"Interim reply","tool_calls":[]}"#.utf8))

        // Hold an exclusive SQLite lock while step 3 crosses omitted step 2.
        try lockDB()
        #expect(try parser.consume(Data(#"{"step_index":3,"type":"SYSTEM_MESSAGE","source":"SYSTEM","status":"DONE","content":"Background done"}"#.utf8)) == nil)
        #expect(parser.recoveredCompletion == nil)

        if scenario == "unlockBeforeStep4" || scenario == "nonErrorGapLockedThenUnlocked" {
            try unlockDB()
        }

        #expect(try parser.consume(Data(#"{"step_index":4,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","content":"Recovered final","tool_calls":[]}"#.utf8)) == nil)
        let updated = parser.updateCandidate("Recovered final")

        switch scenario {
        case "unlockBeforeStep4":
            #expect(updated == .succeeded("Recovered final"))
            #expect(parser.recoveredCompletion == .succeeded("Recovered final"))
        case "unlockAfterUpdateCandidateRecheck":
            #expect(updated == nil)
            #expect(parser.recoveredCompletion == nil)
            try unlockDB()
            #expect(parser.recheckPendingVerification() == .succeeded("Recovered final"))
            #expect(parser.recoveredCompletion == .succeeded("Recovered final"))
        case "nonErrorGapLockedThenUnlocked":
            #expect(updated == nil)
            #expect(parser.recoveredCompletion == nil)
            #expect(parser.recheckPendingVerification() == nil)
        default: // "persistentLockStaysNil"
            #expect(updated == nil)
            #expect(parser.recoveredCompletion == nil)
            #expect(parser.recheckPendingVerification() == nil)
        }
    }

    @Test("D2: Native reply reader does not preemptively recover not_fully_idle=1 stuck error before sidecar stability window")
    func notFullyIdleErrorDoesNotPreemptivelyRecoverAsInterrupted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-d2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript_full.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lines = [
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\nTask\n</USER_REQUEST>"}"#,
            #"{"step_index":1,"type":"GENERIC","source":"MODEL","status":"DONE","content":"bg done"}"#,
        ].joined(separator: "\n") + "\n"
        try Data(lines.utf8).write(to: log)

        var summaryDB: OpaquePointer?
        try #require(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &summaryDB) == SQLITE_OK)
        defer { sqlite3_close(summaryDB) }
        try #require(sqlite3_exec(
            summaryDB,
            "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',1,3,'r1');",
            nil, nil, nil
        ) == SQLITE_OK)

        let nativeDBPath = root.appendingPathComponent("conversations/\(id).db")
        try FileManager.default.createDirectory(at: nativeDBPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        var nativeDB: OpaquePointer?
        try #require(sqlite3_open(nativeDBPath.path, &nativeDB) == SQLITE_OK)
        defer { sqlite3_close(nativeDB) }
        try #require(sqlite3_exec(nativeDB, "CREATE TABLE steps(idx,step_type,status); INSERT INTO steps VALUES(2,17,3);", nil, nil, nil) == SQLITE_OK)

        // While not_fully_idle=1, online reply monitor must return nil (letting sidecar's 2s stability window govern live failure).
        #expect(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path) == nil)

        // Contrast: when not_fully_idle=0, normal native recovery detects the committed error step.
        try #require(sqlite3_exec(summaryDB, "UPDATE conversation_summaries SET not_fully_idle=0;", nil, nil, nil) == SQLITE_OK)
        let recovered = try #require(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: log.path))
        #expect(recovered.endedWithError == true)
        #expect(recovered.answer == nil)
    }

    @Test("D3: PostInvocation for a distinct next turn retains prior pendingStop as superseded instead of cancelling it")
    func postInvocationForDistinctNextTurnRetainsPriorPendingStopAsSuperseded() async throws {
        actor BlockingSidecar: PluginCore {
            static let pluginID = "antigravity"
            func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
            func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
            func refreshProjects() async { }
            func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
            func install(configRoot _: String?) async throws -> InstallResult { .alreadyInstalled }
            func uninstall(configRoot _: String?) async throws { }
            func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "test") }
            func applySettings(_: Data) async -> SettingsResult { .applied }
            func shutdown() async { }
        }

        let host = NativeReplyHost()
        let conv = host.conversation
        let core = AntigravityPluginCore(sidecar: BlockingSidecar())
        await core.setReplyHost(host)

        let peer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: getuid()) { pid in
            pid == 123 ? .init(processID: 123, parentProcessID: 1, userID: getuid(), startSeconds: 100, startMicroseconds: 0) : nil
        })

        let stopTurn1 = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "Stop",
                "conversationId": conv,
                "nativeTurnID": "step-0",
                "fullyIdle": false,
                "terminationReason": "ERROR",
                "error": "request failed: EOF",
                "sourceSequence": 10,
            ])
        )
        let sameTurnPost = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "PostInvocation",
                "conversationId": conv,
                "nativeTurnID": "step-0",
                "sourceSequence": 11,
            ])
        )
        let nextTurnPost = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "PostInvocation",
                "conversationId": conv,
                "nativeTurnID": "step-4",
                "sourceSequence": 12,
            ])
        )

        await PluginIngressPeer.$current.withValue(peer) {
            #expect(await core.deferIngress(stopTurn1) { _ in } == true)
            #expect(await core.pendingStops["%1"]?.nativeTurnID == "step-0")
            #expect(await core.supersededStops["%1"] == nil)

            // Same-turn PostInvocation keeps Turn 1's pendingStop in place.
            #expect(await core.deferIngress(sameTurnPost) { _ in } == false)
            #expect(await core.pendingStops["%1"]?.nativeTurnID == "step-0")
            #expect(await core.supersededStops["%1"] == nil)

            // Distinct next-turn PostInvocation moves Turn 1's pendingStop into supersededStops (without cancelling it).
            #expect(await core.deferIngress(nextTurnPost) { _ in } == false)
            #expect(await core.pendingStops["%1"] == nil)
            let superseded = await core.supersededStops["%1"] ?? []
            #expect(superseded.count == 1)
            #expect(superseded.first?.nativeTurnID == "step-0")
            #expect(superseded.first?.task.isCancelled == false)
        }
        await core.shutdown()
    }

    @Test(
        "backgroundReplyStatus positively proves active background work and rejects fake-busy errors, later user turns, truncation, and killed sessions",
        arguments: [
            "idleNotFullyIdleWithRunningStep",
            "idleNotFullyIdleWithWaitingStepsFlag",
            "idleNotFullyIdleWithActiveChild",
            "emptySavedReplyWithRunningStep",
            "nonEmptySavedReplyMismatchRejected",
            "killedRunningChildRejected",
            "killedNotFullyIdleChildRejected",
            "fakeBusyNotFullyIdleChildWithoutActiveStepsRejected",
            "liveNotFullyIdleChildWithRunningStepAccepted",
            "liveNotFullyIdleChildWithWaitingStepsAccepted",
            "runningWithFlushedTranscript",
            "runningWithInFlightTailStep",
            "runningWithUnflushedNewUserInput",
            "fakeBusyOmittedTerminalError",
            "fakeBusyInlineTerminalError",
            "fakeBusyNoActiveSteps",
            "fakeBusyMissingStepsDB",
            "runningLaterExplicitTurn",
            "notFullyIdleLaterExplicitTurn",
            "truncatedTranscript",
            "killedWhileRunning",
        ]
    )
    func backgroundReplyStatusDistinguishesActiveBackgroundWorkFromFakeBusyAndSuperseded(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-active-bg-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript_full.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)

        var savedReply = "Waiting on background unit tests"
        var rows: [[String: Any]] = [
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nImplement\n</USER_REQUEST>"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": savedReply, "tool_calls": []],
        ]
        var summaryStatus = "CASCADE_RUN_STATUS_IDLE"
        let notFullyIdle = 1
        var stepCount = 2
        var killed = 0
        var hasWaitingSteps = 0
        var childConfig: (status: String, notFullyIdle: Int, killed: Int, hasWaitingSteps: Int, steps: [(Int, Int, Int)]?)?
        var createStepsDB = true
        var nativeSteps: [(Int, Int, Int)] = [(0, 14, 3), (1, 15, 3)]
        var truncate = false

        switch scenario {
        case "idleNotFullyIdleWithRunningStep":
            nativeSteps = [(0, 14, 3), (1, 132, 2), (2, 15, 3)]
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nImplement\n</USER_REQUEST>"],
                ["step_index": 1, "type": "GENERIC", "source": "MODEL", "status": "RUNNING", "content": "task-1"],
                ["step_index": 2, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": savedReply, "tool_calls": []],
            ]
            stepCount = 3
        case "idleNotFullyIdleWithWaitingStepsFlag":
            hasWaitingSteps = 1
            createStepsDB = false
        case "idleNotFullyIdleWithActiveChild":
            childConfig = ("CASCADE_RUN_STATUS_RUNNING", 1, 0, 0, nil)
            createStepsDB = false
        case "emptySavedReplyWithRunningStep":
            savedReply = ""
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nImplement\n</USER_REQUEST>"],
                ["step_index": 1, "type": "GENERIC", "source": "MODEL", "status": "RUNNING", "content": "task-1"],
            ]
            nativeSteps = [(0, 14, 3), (1, 132, 2)]
            stepCount = 2
        case "nonEmptySavedReplyMismatchRejected":
            savedReply = "Different stale reply"
            nativeSteps = [(0, 14, 3), (1, 132, 2), (2, 15, 3)]
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nImplement\n</USER_REQUEST>"],
                ["step_index": 1, "type": "GENERIC", "source": "MODEL", "status": "RUNNING", "content": "task-1"],
                ["step_index": 2, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Waiting on background unit tests", "tool_calls": []],
            ]
            stepCount = 3
        case "killedRunningChildRejected":
            childConfig = ("CASCADE_RUN_STATUS_RUNNING", 1, 1, 0, nil)
            createStepsDB = false
        case "killedNotFullyIdleChildRejected":
            childConfig = ("CASCADE_RUN_STATUS_IDLE", 1, 1, 1, [(0, 132, 2)])
            createStepsDB = false
        case "fakeBusyNotFullyIdleChildWithoutActiveStepsRejected":
            childConfig = ("CASCADE_RUN_STATUS_IDLE", 1, 0, 0, [(0, 14, 3), (1, 17, 3)])
            createStepsDB = false
        case "liveNotFullyIdleChildWithRunningStepAccepted":
            childConfig = ("CASCADE_RUN_STATUS_IDLE", 1, 0, 0, [(0, 14, 3), (1, 132, 2)])
            createStepsDB = false
        case "liveNotFullyIdleChildWithWaitingStepsAccepted":
            childConfig = ("CASCADE_RUN_STATUS_IDLE", 1, 0, 1, nil)
            createStepsDB = false
        case "runningWithFlushedTranscript":
            summaryStatus = "CASCADE_RUN_STATUS_RUNNING"
            rows.append(["step_index": 2, "type": "GENERIC", "source": "MODEL", "status": "DONE", "content": "checking"])
            stepCount = 3
        case "runningWithInFlightTailStep":
            summaryStatus = "CASCADE_RUN_STATUS_RUNNING"
            stepCount = 3
            nativeSteps.append((2, 132, 2))
        case "runningWithUnflushedNewUserInput":
            summaryStatus = "CASCADE_RUN_STATUS_RUNNING"
            stepCount = 3
            nativeSteps.append((2, 14, 2))
        case "fakeBusyOmittedTerminalError":
            stepCount = 3
            nativeSteps.append((2, 17, 3))
        case "fakeBusyInlineTerminalError":
            rows.append(["step_index": 2, "type": "ERROR", "source": "MODEL", "status": "DONE", "content": "EOF"])
            stepCount = 3
            nativeSteps.append((2, 17, 3))
        case "fakeBusyNoActiveSteps":
            nativeSteps = [(0, 14, 3), (1, 15, 3)]
        case "fakeBusyMissingStepsDB":
            createStepsDB = false
        case "runningLaterExplicitTurn":
            summaryStatus = "CASCADE_RUN_STATUS_RUNNING"
            rows.append(["step_index": 2, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nContinue manually\n</USER_REQUEST>"])
            stepCount = 3
            nativeSteps.append((2, 14, 3))
        case "notFullyIdleLaterExplicitTurn":
            rows.append(["step_index": 2, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nContinue manually\n</USER_REQUEST>"])
            stepCount = 3
            nativeSteps = [(0, 14, 3), (1, 132, 2), (2, 14, 3)]
        case "truncatedTranscript":
            summaryStatus = "CASCADE_RUN_STATUS_RUNNING"
            truncate = true
        case "killedWhileRunning":
            summaryStatus = "CASCADE_RUN_STATUS_RUNNING"
            killed = 1
        default:
            break
        }

        var data = try rows.reduce(into: Data()) { buf, row in
            try buf.append(JSONSerialization.data(withJSONObject: row))
            buf.append(10)
        }
        if truncate, !data.isEmpty {
            data.removeLast()
        }
        try data.write(to: log)

        var summaryDB: OpaquePointer?
        try #require(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &summaryDB) == SQLITE_OK)
        defer { sqlite3_close(summaryDB) }
        try #require(sqlite3_exec(
            summaryDB,
            """
            CREATE TABLE conversation_summaries(
                conversation_id,status,not_fully_idle,step_count,last_modified_time,killed,has_waiting_steps,parent_conversation_id
            );
            INSERT INTO conversation_summaries VALUES('\(id)','\(summaryStatus)',\(notFullyIdle),\(stepCount),'rev-1',\(killed),\(hasWaitingSteps),'');
            """,
            nil, nil, nil
        ) == SQLITE_OK)
        if let childConfig {
            let childID = UUID().uuidString.lowercased()
            try #require(sqlite3_exec(
                summaryDB,
                "INSERT INTO conversation_summaries VALUES('\(childID)','\(childConfig.status)',\(childConfig.notFullyIdle),1,'rev-c',\(childConfig.killed),\(childConfig.hasWaitingSteps),'\(id)');",
                nil, nil, nil
            ) == SQLITE_OK)
            if let childSteps = childConfig.steps {
                let childDBPath = root.appendingPathComponent("conversations/\(childID).db")
                try FileManager.default.createDirectory(at: childDBPath.deletingLastPathComponent(), withIntermediateDirectories: true)
                var childDB: OpaquePointer?
                try #require(sqlite3_open(childDBPath.path, &childDB) == SQLITE_OK)
                defer { sqlite3_close(childDB) }
                try #require(sqlite3_exec(childDB, "CREATE TABLE steps(idx,step_type,status);", nil, nil, nil) == SQLITE_OK)
                for (idx, stepType, status) in childSteps {
                    try #require(sqlite3_exec(childDB, "INSERT INTO steps VALUES(\(idx),\(stepType),\(status));", nil, nil, nil) == SQLITE_OK)
                }
            }
        }

        if createStepsDB {
            let nativeDBPath = root.appendingPathComponent("conversations/\(id).db")
            try FileManager.default.createDirectory(at: nativeDBPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            var nativeDB: OpaquePointer?
            try #require(sqlite3_open(nativeDBPath.path, &nativeDB) == SQLITE_OK)
            defer { sqlite3_close(nativeDB) }
            try #require(sqlite3_exec(nativeDB, "CREATE TABLE steps(idx,step_type,status);", nil, nil, nil) == SQLITE_OK)
            for (idx, stepType, status) in nativeSteps {
                try #require(sqlite3_exec(nativeDB, "INSERT INTO steps VALUES(\(idx),\(stepType),\(status));", nil, nil, nil) == SQLITE_OK)
            }
        }

        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let status = try await core.backgroundReplyStatus(
                conversationID: id,
                nativeTurnID: "step-0",
                transcriptPath: log.path,
                savedReplyText: savedReply
            )
            let expectedActive = [
                "idleNotFullyIdleWithRunningStep",
                "idleNotFullyIdleWithWaitingStepsFlag",
                "idleNotFullyIdleWithActiveChild",
                "emptySavedReplyWithRunningStep",
                "liveNotFullyIdleChildWithRunningStepAccepted",
                "liveNotFullyIdleChildWithWaitingStepsAccepted",
                "runningWithFlushedTranscript",
                "runningWithInFlightTailStep",
            ].contains(scenario)
            #expect(status == (expectedActive ? .active : .unknown))
            #expect(core.isActiveBackgroundTurnUnchangedSync(
                conversationID: id,
                nativeTurnID: "step-0",
                transcriptPath: log.path,
                savedReplyText: savedReply
            ) == expectedActive)
            // Active/non-idle snapshots must never trigger online reply recovery or latest-reply adoption.
            #expect(try await core.recoverNativeReply(conversationID: id, nativeTurnID: "step-0", transcriptPath: log.path) == nil)
            #expect(try await core.latestCompletedReply(conversationID: id, afterNativeTurnID: "step-0", transcriptPath: log.path) == nil)
        }
    }

    @Test(
        "Omitted canceled tool steps (step_type=132, status=6) allow recovery, idle detection, and forward verification while standalone cancels do not fabricate terminal errors and non-canceled tool gaps stay fail-closed",
        arguments: [
            "canceledToolBeforeErrorFollowUp",
            "canceledToolBeforeTailError",
            "idleWithStandaloneCanceledTail",
            "notFullyIdleWithActiveChildAndStandaloneCanceledTail",
            "notFullyIdleFakeBusyWithStandaloneCanceledTailRejected",
            "standaloneCanceledToolBeforeFollowUp",
            "runningWithCanceledAndInFlightTail",
            "runningWithStandaloneCanceledTailStaysUnknown",
            "doneToolGapRejected",
            "runningToolGapRejected",
            "waitingToolGapRejected",
            "plannerReplyGapRejected",
        ]
    )
    func nativeReplyHandlesOmittedCanceledToolStepsAndRejectsNonCanceledToolGaps(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-canceled-tool-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let cliRoot = root.appendingPathComponent("antigravity-cli")
        let fullLog = cliRoot.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript_full.jsonl")
        let compactLog = cliRoot.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: fullLog.deletingLastPathComponent(), withIntermediateDirectories: true)

        var rows: [[String: Any]] = [
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nFix accepted items\n</USER_REQUEST>"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Interim background reply", "tool_calls": []],
            ["step_index": 2, "type": "SYSTEM_MESSAGE", "source": "SYSTEM", "status": "DONE", "content": "Background finished"],
            ["step_index": 3, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "", "tool_calls": [["name": "edit_file"], ["name": "run_command"]]],
            ["step_index": 4, "type": "GENERIC", "source": "MODEL", "status": "DONE", "content": "Made 1 replacement"],
        ]
        var summaryStatus = "CASCADE_RUN_STATUS_IDLE"
        var notFullyIdle = 0
        var lastUserInputStep = 0
        var stepCount = 7
        var nativeSteps: [(Int, Int, Int)] = [(5, 132, 6), (6, 17, 3)]
        var includeActiveChild = false

        switch scenario {
        case "canceledToolBeforeErrorFollowUp":
            rows.append(["step_index": 7, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"])
            rows.append(["step_index": 8, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Final verified repair report", "tool_calls": []])
            lastUserInputStep = 7
            stepCount = 9
        case "canceledToolBeforeTailError":
            break
        case "idleWithStandaloneCanceledTail":
            stepCount = 6
            nativeSteps = [(5, 132, 6)]
        case "notFullyIdleWithActiveChildAndStandaloneCanceledTail":
            notFullyIdle = 1
            stepCount = 6
            nativeSteps = [(5, 132, 6)]
            includeActiveChild = true
        case "notFullyIdleFakeBusyWithStandaloneCanceledTailRejected":
            notFullyIdle = 1
            stepCount = 6
            nativeSteps = [(5, 132, 6)]
        case "standaloneCanceledToolBeforeFollowUp":
            rows.append(["step_index": 6, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"])
            rows.append(["step_index": 7, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Final verified repair report", "tool_calls": []])
            lastUserInputStep = 6
            stepCount = 8
            nativeSteps = [(5, 132, 6)]
        case "runningWithCanceledAndInFlightTail":
            summaryStatus = "CASCADE_RUN_STATUS_RUNNING"
            notFullyIdle = 1
            stepCount = 7
            nativeSteps = [(5, 132, 6), (6, 132, 2)]
        case "runningWithStandaloneCanceledTailStaysUnknown":
            summaryStatus = "CASCADE_RUN_STATUS_RUNNING"
            notFullyIdle = 1
            stepCount = 6
            nativeSteps = [(5, 132, 6)]
        case "doneToolGapRejected":
            rows.append(["step_index": 7, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"])
            rows.append(["step_index": 8, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Final verified repair report", "tool_calls": []])
            lastUserInputStep = 7
            stepCount = 9
            nativeSteps = [(5, 132, 3), (6, 17, 3)]
        case "runningToolGapRejected":
            rows.append(["step_index": 7, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"])
            rows.append(["step_index": 8, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Final verified repair report", "tool_calls": []])
            lastUserInputStep = 7
            stepCount = 9
            nativeSteps = [(5, 132, 2), (6, 17, 3)]
        case "waitingToolGapRejected":
            rows.append(["step_index": 7, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"])
            rows.append(["step_index": 8, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Final verified repair report", "tool_calls": []])
            lastUserInputStep = 7
            stepCount = 9
            nativeSteps = [(5, 132, 9), (6, 17, 3)]
        default: // "plannerReplyGapRejected"
            rows.append(["step_index": 7, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"])
            rows.append(["step_index": 8, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Final verified repair report", "tool_calls": []])
            lastUserInputStep = 7
            stepCount = 9
            nativeSteps = [(5, 15, 3), (6, 17, 3)]
        }

        let payload = try rows.map { row -> String in
            let data = try JSONSerialization.data(withJSONObject: row)
            return try #require(String(bytes: data, encoding: .utf8))
        }.joined(separator: "\n") + "\n"
        try Data(payload.utf8).write(to: fullLog)
        try Data(payload.utf8).write(to: compactLog)

        var summaryDB: OpaquePointer?
        try #require(sqlite3_open(cliRoot.appendingPathComponent("conversation_summaries.db").path, &summaryDB) == SQLITE_OK)
        defer { sqlite3_close(summaryDB) }
        try #require(sqlite3_exec(
            summaryDB,
            """
            CREATE TABLE conversation_summaries(
                conversation_id,status,not_fully_idle,step_count,last_modified_time,last_user_input_step_index,killed,has_waiting_steps,parent_conversation_id
            );
            INSERT INTO conversation_summaries VALUES('\(id)','\(summaryStatus)',\(notFullyIdle),\(stepCount),'r1',\(lastUserInputStep),0,0,'');
            """,
            nil, nil, nil
        ) == SQLITE_OK)
        if includeActiveChild {
            let childID = UUID().uuidString.lowercased()
            try #require(sqlite3_exec(
                summaryDB,
                "INSERT INTO conversation_summaries VALUES('\(childID)','CASCADE_RUN_STATUS_RUNNING',1,1,'rc',0,0,0,'\(id)');",
                nil, nil, nil
            ) == SQLITE_OK)
        }

        let nativeDBPath = cliRoot.appendingPathComponent("conversations/\(id).db")
        try FileManager.default.createDirectory(at: nativeDBPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        var nativeDB: OpaquePointer?
        try #require(sqlite3_open(nativeDBPath.path, &nativeDB) == SQLITE_OK)
        defer { sqlite3_close(nativeDB) }
        try #require(sqlite3_exec(nativeDB, "CREATE TABLE steps(idx,step_type,status);", nil, nil, nil) == SQLITE_OK)
        for (idx, stepType, status) in nativeSteps {
            try #require(sqlite3_exec(nativeDB, "INSERT INTO steps VALUES(\(idx),\(stepType),\(status));", nil, nil, nil) == SQLITE_OK)
        }

        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let bgStatus = try await core.backgroundReplyStatus(
                conversationID: id,
                nativeTurnID: "step-0",
                transcriptPath: fullLog.path,
                savedReplyText: "Interim background reply"
            )
            let latest = try await core.latestCompletedReply(conversationID: id, afterNativeTurnID: "step-0", transcriptPath: fullLog.path)

            switch scenario {
            case "canceledToolBeforeErrorFollowUp":
                let snap = try #require(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: fullLog.path))
                #expect(snap.idle && snap.answer == nil && !snap.isLatestTurn && snap.endedWithError)
                #expect(snap.supersededAnswers.contains("Interim background reply"))
                #expect(latest == .init(turnID: "step-7", text: "Final verified repair report", isFollowUpTurn: true))
                guard case let .superseded(reason) = bgStatus else {
                    Issue.record("Expected .superseded for canceledToolBeforeErrorFollowUp, got \(bgStatus)")
                    return
                }
                #expect(reason != nil)
                // Forward parser must still withhold the pre-cancel interim reply when turn closes across [5, 6].
                var parser = AntigravityWorkflowTranscript(nativeTurnID: "step-0", candidate: "Interim background reply", transcriptPath: fullLog.path)
                for row in rows {
                    _ = try parser.consume(try JSONSerialization.data(withJSONObject: row))
                }
                #expect(parser.recoveredCompletion == nil)
            case "canceledToolBeforeTailError":
                let snap = try #require(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: fullLog.path))
                #expect(snap.idle && snap.answer == nil && snap.isLatestTurn && snap.endedWithError)
                #expect(latest == nil)
                guard case let .superseded(reason) = bgStatus else {
                    Issue.record("Expected .superseded for canceledToolBeforeTailError, got \(bgStatus)")
                    return
                }
                #expect(reason != nil)
                let recovered = try await core.recoverNativeReply(conversationID: id, nativeTurnID: "step-0", transcriptPath: fullLog.path)
                guard case .interrupted = recovered else {
                    Issue.record("Expected .interrupted for canceledToolBeforeTailError, got \(String(describing: recovered))")
                    return
                }
                // Native idle state polling also recognizes the settled [5=(132,6), 6=(17,3)] tail.
                let stateClient = AntigravityNativeStateClient.liveCached()
                #expect(try await stateClient.idleRevision(root.path, id) == "0:7:r1")
            case "idleWithStandaloneCanceledTail":
                // R1: A standalone canceled tool step without a committed (17, 3/5) error must NOT fabricate endedWithError,
                // while still withholding the pre-cancel interim reply from being treated as an intact final answer.
                let snap = try #require(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: fullLog.path))
                #expect(snap.idle && snap.answer == nil && snap.isLatestTurn && !snap.endedWithError)
                #expect(snap.supersededAnswers.contains("Interim background reply"))
                #expect(bgStatus == .superseded(interruptedReason: nil))
                #expect(try await core.recoverNativeReply(conversationID: id, nativeTurnID: "step-0", transcriptPath: fullLog.path) == nil)
                #expect(latest == nil)
            case "notFullyIdleWithActiveChildAndStandaloneCanceledTail":
                // R1: With confirmed active background work (live running child) and only a standalone canceled tool step
                // at the tail, passive background monitoring must remain active instead of being blocked by a fake error.
                let snap = try #require(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: fullLog.path, allowActive: true))
                #expect(!snap.idle && snap.answer == nil && snap.isLatestTurn && !snap.endedWithError)
                #expect(snap.supersededAnswers.contains("Interim background reply"))
                #expect(bgStatus == .active)
                #expect(core.isActiveBackgroundTurnUnchangedSync(
                    conversationID: id,
                    nativeTurnID: "step-0",
                    transcriptPath: fullLog.path,
                    savedReplyText: "Interim background reply"
                ))
                #expect(try await core.recoverNativeReply(conversationID: id, nativeTurnID: "step-0", transcriptPath: fullLog.path) == nil)
                #expect(latest == nil)
            case "standaloneCanceledToolBeforeFollowUp":
                // R1 sibling (mid-transcript gap): Standalone canceled tool before follow-up does not fabricate endedWithError,
                // while follow-up turn status still reports .superseded via !isLatestTurn and unlocks latest reply.
                let snap = try #require(try AntigravityNativeReplyReader.read(id: id, turn: "step-0", path: fullLog.path))
                #expect(snap.idle && snap.answer == nil && !snap.isLatestTurn && !snap.endedWithError)
                #expect(snap.supersededAnswers.contains("Interim background reply"))
                #expect(latest == .init(turnID: "step-6", text: "Final verified repair report", isFollowUpTurn: true))
                guard case let .superseded(reason) = bgStatus else {
                    Issue.record("Expected .superseded for standaloneCanceledToolBeforeFollowUp, got \(bgStatus)")
                    return
                }
                #expect(reason != nil)
            case "runningWithCanceledAndInFlightTail":
                #expect(bgStatus == .active)
                #expect(latest == nil)
            default:
                #expect(bgStatus == .unknown)
                #expect(latest == nil)
            }
        }
    }
}

private actor NativeReplyHost: PluginHost {
    let conversation = UUID().uuidString
    let pane = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
    func eventOrigin(paneID: String) -> PluginEventOrigin? {
        .init(pluginID: "antigravity", paneID: paneID, workspacePane: pane, conversationID: conversation, processID: "123", runtimeID: "fixture")
    }

    func agentPanesIfAvailable() -> [String]? {
        ["%1"]
    }

    func terminalSnapshot(paneID _: String) -> [String]? {
        ["⎿  Interrupted · What should Antigravity CLI do instead?", "────────────", ">", "────────────"]
    }

    func setProjects(_: [AgentProject]) { }
    func emit(_: PluginEvent) { }
    func sendText(sessionID _: String, _: String) { }
    func sendKeys(sessionID _: String, _: [PluginTmuxKey]) { }
    func log(_: LogLine) { }
}

private extension AntigravityPluginCore {
    func setReplyHost(_ host: any PluginHost) {
        self.host = host
    }
}
