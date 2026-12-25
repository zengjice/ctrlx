import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CodexPluginCore

struct CodexWorkflowTranscriptTests {
    @Test(arguments: 160...299)
    func automaticHandoffAcceptsConfiguredCLIRange(minor: Int) {
        let provider: any AgentWorkflowProviding = CodexPluginCore()
        for patch in [0, 1, 12] {
            #expect(provider.workflowRuntimeIssue(cliVersion: "codex-cli 0.\(minor).\(patch)") == nil)
        }
    }

    @Test
    func unavailableCLIVersionDoesNotBlockAnExistingAgent() {
        let provider: any AgentWorkflowProviding = CodexPluginCore()
        #expect(provider.workflowRuntimeIssue(cliVersion: nil) == nil)
        #expect(provider.workflowRuntimeIssue(cliVersion: "") == nil)
    }

    @Test
    func automaticHandoffRejectsOutsideRangeAndUnknownCLIFormats() {
        let provider: any AgentWorkflowProviding = CodexPluginCore()
        // swiftlint:disable custom_no_number_decimals - Keep all components of the version fixtures.
        for version in [
            "codex-cli 0.159.99", "codex-cli 0.300.0", "codex-cli 1.160.0",
            "codex-cli 0.16.0", "codex-cli 0.160", "codex-cli 0.160.0.1",
            "codex-cli 0.160.-1", "codex-cli 0.160.01", "codex-cli 0.0160.0",
            "codex-cli 0.163.0-beta", "codex-cli 0.169.0+build", "codex-cli 0.160.0\n",
            "codex-cli 0.170.0-beta", "codex-cli 0.299.0+build", "codex-cli 0.170.01", "codex-cli 0.0170.0",
            "codex-cli 0.160.x", "0.160.0", "2.1.308 (Claude Code)",
        ] {
            // swiftlint:enable custom_no_number_decimals
            #expect(provider.workflowRuntimeIssue(cliVersion: version) != nil, "Unexpectedly accepted: \(version)")
        }
        // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
        let issue = provider.workflowRuntimeIssue(cliVersion: "codex-cli 0.300.0")
        #expect(issue?.contains("0.160.x–0.299.x") == true)
        #expect(issue?.contains("Verified build") == false)
    }

    private func record(_ type: String, _ payload: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": type, "payload": payload])
    }

    @Test(arguments: [[1], [3, 5]], [false, true])
    func imageSubmissionKeepsTheNumberedTaskBody(numbers: [Int], wrapped: Bool) throws {
        var parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        _ = try parser.submittedTurnID(in: record("session_meta", ["id": "session"]))
        var content: [[String: Any]] = []
        for number in numbers {
            if wrapped {
                content.append(["type": "input_text", "text": "<image name=[Image #\(number)] path=\"/tmp/image-\(number).png\">"])
            }
            content.append(["type": "input_image", "image_url": "data:image/png;base64,fixture"])
            if wrapped {
                content.append(["type": "input_text", "text": "</image>"])
            }
        }
        let body = numbers.map { "[Image #\($0)]" }.joined(separator: " ") + " Initial task:\nImplement the fixture\n[CtrlX workflow invocation: fixture]"
        for (text, valid) in [(body, true), (body.replacingOccurrences(of: "[Image #\(numbers[0])]", with: "[Image #99]"), !wrapped), ("Initial task without image labels", false), ("[Image #1] " + body, false)] {
            let message = try record("response_item", ["type": "message", "role": "user", "content": content + [["type": "input_text", "text": text]]])
            #expect(try parser.submittedInput(in: message) == (valid ? text : nil))
        }
        let plain = "Keep literal <image> text and [Image #1] references"
        #expect(try parser.submittedInput(in: record("response_item", ["type": "message", "role": "user", "content": [["type": "input_text", "text": plain]]])) == plain)
    }

    @Test
    func requiresMatchingSessionAndNativeTurnCompletion() throws {
        var parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        let completion = try record("event_msg", ["type": "task_complete", "turn_id": "turn", "last_agent_message": "Final"])
        #expect(try parser.consume(completion) == nil)
        _ = try parser.consume(record("session_meta", ["id": "session"]))
        #expect(try parser.consume(record("event_msg", ["type": "agent_message", "turn_id": "turn", "message": "Partial"])) == nil)
        #expect(try parser.consume(record("event_msg", ["type": "task_complete", "turn_id": "old", "last_agent_message": "Old"])) == nil)
        #expect(try parser.consume(completion) == .succeeded("Final"))
    }

    @Test
    func activityUsesOnlyVisibleItemsFromTheAcceptedTurn() throws {
        var parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        func item(_ item: [String: Any], turn: String = "turn", thread: String = "session") throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "type": "event_msg", "timestamp": "1970-01-01T00:00:01.125Z",
                "payload": ["type": "item_completed", "turn_id": turn, "thread_id": thread, "item": item],
            ])
        }
        let update = ["type": "AgentMessage", "id": "update", "phase": "commentary", "content": [["type": "Text", "text": "Checking the source"]]] as [String: Any]
        _ = try parser.consume(record("session_meta", ["id": "session"]))
        _ = try parser.consume(item(update))
        #expect(parser.activity.isEmpty)
        parser.captureActivity()
        _ = try parser.consume(item(update, turn: "old"))
        _ = try parser.consume(item(update, thread: "different"))
        _ = try parser.consume(item(["type": "Reasoning", "id": "private", "summary_text": ["Private reasoning"]]))
        _ = try parser.consume(item(update.merging(["phase": "final_answer"]) { _, new in new }))
        #expect(parser.activity.isEmpty)
        _ = try parser.consume(item(update))
        _ = try parser.consume(item(update))
        _ = try parser.consume(item([
            "type": "CommandExecution", "id": "command", "status": "completed",
            "parsed_cmd": [["type": "unknown", "cmd": "git status --secret=hidden"]], "aggregated_output": "Hidden output",
        ]))
        _ = try parser.consume(item(["type": "McpToolCall", "id": "tool", "status": "failed", "tool": "lookup", "error": "Hidden error"]))
        #expect(parser.activity.map(\.text) == ["Checking the source", "Ran git", "lookup failed"])
        #expect(parser.activity.allSatisfy { $0.timestamp == Date(timeIntervalSince1970: 1.125) })
        #expect(try parser.consume(record("event_msg", ["type": "task_complete", "turn_id": "turn", "last_agent_message": "Final"])) == .succeeded("Final"))
        _ = try parser.consume(item(["type": "FileChange", "id": "late", "status": "completed"]))
        #expect(parser.activity.count == 3)
    }

    @Test
    func activityKeepsOnlyTheMostRecentBoundedEntries() {
        var activity = AgentTurnActivityLog()
        for index in 0..<30 {
            activity.record(id: String(index), kind: .update, text: String(repeating: "中", count: 500))
        }
        #expect(activity.entries.map(\.id) == (12..<30).map(String.init))
        #expect(activity.entries.last?.text.unicodeScalars.count == 360)
    }

    @Test
    func longActivityOnlyTracksEvictionsRequestedForRecovery() throws {
        var parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        parser.captureActivity()
        _ = try parser.consume(record("session_meta", ["id": "session"]))
        for index in 0..<50_000 {
            _ = try parser.consume(record("event_msg", [
                "type": "item_completed", "turn_id": "turn", "item": ["type": "ImageView", "id": String(index)],
            ]))
        }
        #expect(parser.activity.map(\.id) == (49_982..<50_000).map(String.init))
        #expect(parser.evictedActivityIDs.isEmpty)

        parser.trackActivityEvictions(for: ["49982", "49999"])
        _ = try parser.consume(record("event_msg", [
            "type": "item_completed", "turn_id": "turn", "item": ["type": "ImageView", "id": "50000"],
        ]))
        #expect(parser.evictedActivityIDs == ["49982"])
        parser.trackActivityEvictions(for: ["49999"])
        #expect(parser.evictedActivityIDs.isEmpty)
    }

    @Test
    func offlineActivityAfterAnOlderSharedEntryContinuesAfterSavedHistory() {
        var original = AgentTurnActivityLog()
        for index in 1...36 {
            original.record(id: "tool-\(index)", kind: .tool, text: "Tool \(index)")
        }
        var replay = AgentTurnActivityLog(aligningWith: original.entries)
        for index in 1...19 {
            replay.record(id: "tool-\(index)", kind: .tool, text: "Tool \(index)")
        }
        for index in 1...18 {
            replay.record(id: "offline-\(index)", kind: .tool, text: "Offline tool \(index)")
        }
        #expect(replay.entries.map(\.id) == (1...18).map { "offline-\($0)" })
        #expect(replay.entries.compactMap(\.sequence) == Array(37...54))
    }

    @Test
    func rejectedSubmissionHasMatchingCompletionWithoutAnAnswer() throws {
        var parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "rejected-turn")
        _ = try parser.consume(record("session_meta", ["id": "session"]))
        #expect(try parser.consume(record("event_msg", ["type": "task_started", "turn_id": "rejected-turn"])) == nil)
        #expect(try parser.consume(record("event_msg", ["type": "task_complete", "turn_id": "old", "last_agent_message": NSNull()])) == nil)
        #expect(try parser.consume(record("event_msg", ["type": "task_complete", "turn_id": "rejected-turn", "last_agent_message": NSNull()])) == .failed("The native Codex turn has no final answer to hand off."))
    }

    @Test
    func failedCompletionCannotForwardEarlierText() throws {
        var parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        _ = try parser.consume(record("session_meta", ["id": "session"]))
        #expect(try parser.consume(record("event_msg", ["type": "task_complete", "turn_id": "turn", "last_agent_message": "Partial", "error": ["message": "Rate limited"]])) == .failed("Rate limited"))
    }

    @Test
    func failedCompletionSupportsObjectStringAndBlankErrorFallbacksWithoutTreatingStandaloneErrorAsTerminal() throws {
        let disconnect = "stream disconnected before completion: response.failed event received"
        var objectParser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        _ = try objectParser.consume(record("session_meta", ["id": "session"]))
        #expect(try objectParser.consume(record("event_msg", ["type": "error", "turn_id": "turn", "message": disconnect])) == nil)
        #expect(try objectParser.consume(record("event_msg", ["type": "task_complete", "turn_id": "turn", "last_agent_message": NSNull(), "error": ["message": disconnect]])) == .failed(disconnect))

        var stringParser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        _ = try stringParser.consume(record("session_meta", ["id": "session"]))
        #expect(try stringParser.consume(record("event_msg", ["type": "turn_complete", "turn_id": "turn", "last_agent_message": NSNull(), "error": disconnect])) == .failed(disconnect))

        var blankStringParser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        _ = try blankStringParser.consume(record("session_meta", ["id": "session"]))
        #expect(try blankStringParser.consume(record("event_msg", ["type": "task_complete", "turn_id": "turn", "last_agent_message": NSNull(), "error": "  \n "])) == .failed("The native Codex turn completed with an error."))

        var blankObjectParser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        _ = try blankObjectParser.consume(record("session_meta", ["id": "session"]))
        #expect(try blankObjectParser.consume(record("event_msg", ["type": "task_complete", "turn_id": "turn", "last_agent_message": NSNull(), "error": ["message": "   "]])) == .failed("The native Codex turn completed with an error."))

        var recoveredAfterError = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        _ = try recoveredAfterError.consume(record("session_meta", ["id": "session"]))
        #expect(try recoveredAfterError.consume(record("event_msg", ["type": "error", "turn_id": "turn", "message": disconnect])) == nil)
        #expect(try recoveredAfterError.consume(record("event_msg", ["type": "task_complete", "turn_id": "turn", "last_agent_message": NSNull()])) == .failed("The native Codex turn has no final answer to hand off."))
    }

    @Test
    func abortIsInterruptionAndV2CompletionAliasIsAccepted() throws {
        var parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        _ = try parser.consume(record("session_meta", ["id": "session"]))
        #expect(try parser.consume(record("event_msg", ["type": "turn_aborted", "turn_id": "turn"])) == .interrupted("The native Codex turn was interrupted."))
        #expect(try parser.consume(record("event_msg", ["type": "turn_complete", "turn_id": "turn", "last_agent_message": "Final"])) == .succeeded("Final"))
    }

    @Test("R2: Codex search commands, web.search extensions, and started commands record execution evidence while commentary does not")
    func searchCommandsAndExtensionsRecordExecutionEvidence() throws {
        // 1) Pure commentary leaves recordedExecutionActivity == false.
        var commentary = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        commentary.captureActivity(aligningWith: [])
        _ = try commentary.consume(record("session_meta", ["id": "session"]))
        _ = try commentary.consume(record("event_msg", [
            "type": "item_completed", "turn_id": "turn", "thread_id": "session",
            "item": ["id": "msg-1", "type": "AgentMessage", "phase": "commentary", "content": [["text": "Planning"]]],
        ]))
        #expect(!commentary.recordedExecutionActivity)
        #expect(commentary.recordedActivityKinds == [.update])

        // 2) CommandExecution with parsed_cmd.type == "search" maps to display `.search` AND records execution.
        var searchCmd = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        searchCmd.captureActivity(aligningWith: [])
        _ = try searchCmd.consume(record("session_meta", ["id": "session"]))
        _ = try searchCmd.consume(record("event_msg", [
            "type": "item_completed", "turn_id": "turn", "thread_id": "session",
            "item": ["id": "cmd-1", "type": "CommandExecution", "status": "completed", "parsed_cmd": [["type": "search", "cmd": "rg foo"]]],
        ]))
        #expect(searchCmd.recordedActivityKinds.contains(.search))
        #expect(searchCmd.recordedExecutionActivity)

        // 3) Extension(kind == "web.search") and item_started CommandExecution both record execution.
        var webSearch = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        webSearch.captureActivity(aligningWith: [])
        _ = try webSearch.consume(record("session_meta", ["id": "session"]))
        _ = try webSearch.consume(record("event_msg", [
            "type": "item_completed", "turn_id": "turn", "thread_id": "session",
            "item": ["id": "ext-1", "type": "Extension", "kind": "web.search"],
        ]))
        #expect(webSearch.recordedExecutionActivity)

        var startedCmd = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
        _ = try startedCmd.consume(record("session_meta", ["id": "session"]))
        _ = try startedCmd.consume(record("event_msg", [
            "type": "item_started", "turn_id": "turn", "thread_id": "session",
            "item": ["id": "cmd-2", "type": "CommandExecution", "status": "in_progress"],
        ]))
        #expect(startedCmd.recordedExecutionActivity)
    }

    @Test("R2: response_item tool calls and outputs record execution within the verified session and turn while keeping pure commentary and adjacent turns isolated")
    func responseItemToolCallsTrackExecutionStrictlyPerSessionAndTurn() throws {
        func record(_ type: String, _ payload: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["type": type, "payload": payload])
        }

        let disconnect = "stream disconnected before completion: response.failed event received"

        // 1) Same verified turn executes apply_patch + exec_command via response_item (no item_started/item_completed), then disconnects -> execution recorded.
        var executed = CodexWorkflowTranscript(conversationID: "sess-1", nativeTurnID: "turn-1")
        executed.captureActivity(aligningWith: [])
        _ = try executed.consume(record("session_meta", ["id": "sess-1"]))
        _ = try executed.consume(record("event_msg", ["type": "task_started", "turn_id": "turn-1"]))
        _ = try executed.consume(record("response_item", ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Fix bug"]]]))
        _ = try executed.consume(record("response_item", ["type": "reasoning", "encrypted_content": "abc"]))
        #expect(!executed.recordedExecutionActivity)
        _ = try executed.consume(record("response_item", ["type": "custom_tool_call", "call_id": "c1", "name": "apply_patch", "input": "*** Begin Patch\n*** End Patch"]))
        _ = try executed.consume(record("response_item", ["type": "custom_tool_call_output", "call_id": "c1", "output": "{\"metadata\":{\"exit_code\":0}}"]))
        _ = try executed.consume(record("response_item", ["type": "function_call", "call_id": "c2", "name": "exec_command", "arguments": "{\"cmd\":\"swift test\"}"]))
        _ = try executed.consume(record("response_item", ["type": "function_call_output", "call_id": "c2", "output": "{\"metadata\":{\"exit_code\":0}}"]))
        let executedOutcome = try executed.consume(record("event_msg", ["type": "task_complete", "turn_id": "turn-1", "error": disconnect]))
        #expect(executedOutcome == .failed(disconnect))
        #expect(executed.recordedExecutionActivity)

        // 2) Turn started via turn_context without task_started also scopes response_item execution.
        var contextStarted = CodexWorkflowTranscript(conversationID: "sess-1", nativeTurnID: "turn-ctx")
        let ctxLine = try record("turn_context", ["turn_id": "turn-ctx"])
        #expect(try contextStarted.isTurnStart(ctxLine))
        _ = try contextStarted.consume(record("session_meta", ["id": "sess-1"]))
        _ = try contextStarted.consume(ctxLine)
        _ = try contextStarted.consume(record("response_item", ["type": "function_call", "call_id": "c3", "name": "exec_command", "arguments": "{}"]))
        #expect(contextStarted.recordedExecutionActivity)

        // 3) Preceding turn (turn-0) and following turn (turn-2) tool executions do NOT taint pure-progress turn-1.
        var isolated = CodexWorkflowTranscript(conversationID: "sess-1", nativeTurnID: "turn-1")
        isolated.captureActivity(aligningWith: [])
        _ = try isolated.consume(record("session_meta", ["id": "sess-1"]))
        _ = try isolated.consume(record("event_msg", ["type": "task_started", "turn_id": "turn-0"]))
        _ = try isolated.consume(record("response_item", ["type": "custom_tool_call", "call_id": "prev", "name": "apply_patch", "input": "patch"]))
        _ = try isolated.consume(record("event_msg", ["type": "task_complete", "turn_id": "turn-0", "last_agent_message": "done"]))
        _ = try isolated.consume(record("event_msg", ["type": "task_started", "turn_id": "turn-1"]))
        _ = try isolated.consume(record("response_item", ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Summarize"]]]))
        _ = try isolated.consume(record("response_item", ["type": "reasoning", "encrypted_content": "def"]))
        _ = try isolated.consume(record("event_msg", [
            "type": "item_completed", "turn_id": "turn-1", "thread_id": "sess-1",
            "item": ["id": "u1", "type": "AgentMessage", "phase": "commentary", "content": [["type": "Text", "text": "Thinking"]]],
        ]))
        let isolatedOutcome = try isolated.consume(record("event_msg", ["type": "task_complete", "turn_id": "turn-1", "error": disconnect]))
        #expect(isolatedOutcome == .failed(disconnect))
        _ = try isolated.consume(record("event_msg", ["type": "task_started", "turn_id": "turn-2"]))
        _ = try isolated.consume(record("response_item", ["type": "function_call", "call_id": "next", "name": "exec_command", "arguments": "{}"]))
        #expect(!isolated.recordedExecutionActivity)

        // 4) Wrong session_meta ID ignores response_item execution.
        var wrongSession = CodexWorkflowTranscript(conversationID: "sess-1", nativeTurnID: "turn-1")
        _ = try wrongSession.consume(record("session_meta", ["id": "sess-other"]))
        _ = try wrongSession.consume(record("event_msg", ["type": "task_started", "turn_id": "turn-1"]))
        _ = try wrongSession.consume(record("response_item", ["type": "function_call", "call_id": "c4", "name": "exec_command", "arguments": "{}"]))
        #expect(!wrongSession.recordedExecutionActivity)
    }
}
