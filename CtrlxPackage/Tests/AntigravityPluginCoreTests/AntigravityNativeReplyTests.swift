import CSQLite
import CtrlxPluginProtocol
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
        #expect(accepts(["--resume=conversation"]))
        #expect(accepts(["-r", "conversation", "--settings", #"{"altScreenMode":"always"}"#]))
        #expect(!accepts(["--continue"]))
        #expect(!accepts(["--conversation", "other"]))
        #expect(!accepts(["--model", "--conversation", "conversation"]))
        #expect(!accepts(["--", "--conversation", "conversation"]))
        #expect(!accepts(["--conversation", "conversation"], roots: ["ANTIGRAVITY_APP_DATA_DIR": "/elsewhere"]))
        #expect(!accepts(["--conversation", "conversation"], roots: ["ANTIGRAVITY_GEMINI_DIR": "/elsewhere"]))
    }

    @Test
    func settledNativeReplyRequiresTheSameFinalTurnAndSummary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-reply-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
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

    @Test("Narrow native questions retain wrapped options when the Skip hint is truncated")
    func narrowQuestionFooter() throws {
        let request = try #require(AntigravityPluginCore.questions([["question": "Which private implementation should be selected?", "options": ["Preserve the original Agent, saved history and workspace.", "Replace the existing task."]]]))
        let lines = ["Question", "Question 1/1: Which private implementation", "should be selected?", "> 1. Preserve the original Agent, saved", "history and workspace.", "  2. Replace the existing task.", "  3. Write-in...", "  ↑/↓ Navigate · → Next · enter Select · esc"]
        #expect(AntigravityPluginCore.questionPosition(lines, questions: request) == 0)
        #expect(AntigravityPluginCore.selectedMenuIndex(lines) == 1)
        #expect(AntigravityPluginCore.questionPosition(Array(lines.dropLast()), questions: request) == nil)
        #expect(AntigravityPluginCore.permissionDenyIndex(lines, tool: "edit_file") == nil)
    }
}
