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

    @Test(arguments: ["settled", "error", "pending", "running", "stale-summary", "new-input", "implicit", "partial", "uncommitted-error", "unfinished-error"])
    func nativeIdleRequiresASettledMatchingTail(kind: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-idle-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("antigravity-cli")
        let id = UUID().uuidString
        let log = cli.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let error = ["error", "uncommitted-error", "unfinished-error"].contains(kind)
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
        let count = kind == "stale-summary" ? 1 : 2
        try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,last_user_input_step_index,step_count,last_modified_time);INSERT INTO conversation_summaries VALUES('\(id)','\(status)',\(kind == "pending" ? 1 : 0),0,\(count),'r1')", nil, nil, nil) == SQLITE_OK)
        let native = cli.appendingPathComponent("conversations/\(id).db")
        if error, kind != "uncommitted-error" {
            try FileManager.default.createDirectory(at: native.deletingLastPathComponent(), withIntermediateDirectories: true)
            var steps: OpaquePointer?
            try #require(sqlite3_open(native.path, &steps) == SQLITE_OK)
            defer { sqlite3_close(steps) }
            try #require(sqlite3_exec(steps, "CREATE TABLE steps(idx,step_type,status);INSERT INTO steps VALUES(1,17,\(kind == "unfinished-error" ? 1 : 3))", nil, nil, nil) == SQLITE_OK)
        }
        let revision = try await AntigravityNativeStateClient.liveValue.idleRevision(root.path, id)
        #expect(revision == (["settled", "error"].contains(kind) ? "0:2:r1" : nil))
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
