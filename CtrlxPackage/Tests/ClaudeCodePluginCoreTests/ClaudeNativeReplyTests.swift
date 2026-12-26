import CtrlxPluginProtocol
import Foundation
import Testing
@testable import ClaudeCodePluginCore

struct ClaudeNativeReplyTests {
    private func record(_ id: String, parent: String?, session: String = "conv-1", _ extra: [String: Any]) -> [String: Any] {
        [
            "sessionId": session,
            "isSidechain": false,
            "uuid": id,
            "parentUuid": parent as Any? ?? NSNull(),
        ].merging(extra) { _, value in value }
    }

    private func writeJSONL(_ rows: [[String: Any]], to url: URL, trailingNewline: Bool = true) throws {
        var data = Data()
        for (index, row) in rows.enumerated() {
            try data.append(JSONSerialization.data(withJSONObject: row))
            if trailingNewline || index + 1 < rows.count {
                data.append(10)
            }
        }
        try data.write(to: url, options: .atomic)
    }

    @Test("recoverNativeReply always returns nil so ordinary chat recovery semantics stay unchanged")
    func recoverNativeReplyRemainsNil() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-claude-nr-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("claude.jsonl")
        try writeJSONL([
            record("u1", parent: nil, ["type": "user", "promptId": "p1", "message": ["content": "Task"]]),
            record("a1", parent: "u1", ["type": "assistant", "message": ["id": "m1", "stop_reason": "end_turn", "content": [["type": "text", "text": "Done"]]]]),
            record("s1", parent: "a1", ["type": "system", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""]),
        ], to: file)
        let core = ClaudeCodePluginCore()
        #expect(try await core.recoverNativeReply(conversationID: "conv-1", nativeTurnID: "p1", transcriptPath: file.path) == nil)
    }

    @Test("latestCompletedReply and backgroundReplyStatus handle complete, follow-up, tool-mid, api-error, interrupted, truncated, and wrong-session transcripts")
    func nativeReplyMatrix() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-claude-matrix-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let core = ClaudeCodePluginCore()

        let baseT1: [[String: Any]] = [
            record("u1", parent: nil, ["type": "user", "promptId": "p1", "message": ["content": "Task"]]),
            record("a1", parent: "u1", ["type": "assistant", "message": ["id": "m1", "stop_reason": "end_turn", "content": [["type": "text", "text": "Answer P1"]]]]),
            record("s1", parent: "a1", ["type": "system", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""]),
        ]

        // 1. Complete T1
        let complete = dir.appendingPathComponent("complete.jsonl")
        try writeJSONL(baseT1, to: complete)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "p1", transcriptPath: complete.path) == .init(turnID: "p1", text: "Answer P1", isFollowUpTurn: false))
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "p1", transcriptPath: complete.path, savedReplyText: "Answer P1") == .intact)

        // 2. T1 complete + follow-up T2 complete
        let followUp = dir.appendingPathComponent("followup.jsonl")
        try writeJSONL(baseT1 + [
            record("u2", parent: "s1", ["type": "user", "promptId": "p2", "message": ["content": "Status?"]]),
            record("a2", parent: "u2", ["type": "assistant", "message": ["id": "m2", "stop_reason": "end_turn", "content": [["type": "text", "text": "Answer P2"]]]]),
            record("s2", parent: "a2", ["type": "system", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""]),
        ], to: followUp)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "p1", transcriptPath: followUp.path) == .init(turnID: "p2", text: "Answer P2", isFollowUpTurn: true))
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "p1", transcriptPath: followUp.path, savedReplyText: "Answer P1") == .intact)

        // 3. Tool mid-state or missing unblocked stop_hook_summary -> latestCompletedReply nil
        let toolMid = dir.appendingPathComponent("tool-mid.jsonl")
        try writeJSONL(baseT1 + [
            record("u2", parent: "s1", ["type": "user", "promptId": "p2", "message": ["content": "Check"]]),
            record("a2", parent: "u2", ["type": "assistant", "message": ["id": "m2", "stop_reason": "tool_use", "content": [["type": "text", "text": "Running"], ["type": "tool_use", "id": "t1", "name": "Bash"]]]]),
        ], to: toolMid)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "p1", transcriptPath: toolMid.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "p1", transcriptPath: toolMid.path, savedReplyText: "Answer P1") == .intact)

        // 4. API error message -> latest nil, background superseded(nil)
        let apiError = dir.appendingPathComponent("api-error.jsonl")
        try writeJSONL([
            record("u1", parent: nil, ["type": "user", "promptId": "p1", "message": ["content": "Task"]]),
            record("a1", parent: "u1", ["type": "assistant", "isApiErrorMessage": true, "message": ["id": "m1", "stop_reason": "end_turn", "content": [["type": "text", "text": "Invalid API key"]]]]),
            record("s1", parent: "a1", ["type": "system", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""]),
        ], to: apiError)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "p1", transcriptPath: apiError.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "p1", transcriptPath: apiError.path, savedReplyText: "Answer P1") == .superseded(interruptedReason: nil))

        // 5. Interrupted by a new human prompt before unblocked summary
        let interrupted = dir.appendingPathComponent("interrupted.jsonl")
        try writeJSONL([
            record("u1", parent: nil, ["type": "user", "promptId": "p1", "message": ["content": "Task"]]),
            record("a1", parent: "u1", ["type": "assistant", "message": ["id": "m1", "stop_reason": "tool_use", "content": [["type": "tool_use", "id": "t1", "name": "Bash"]]]]),
            record("u2", parent: "a1", ["type": "user", "promptId": "p2", "message": ["content": "Stop and answer"]]),
            record("a2", parent: "u2", ["type": "assistant", "message": ["id": "m2", "stop_reason": "end_turn", "content": [["type": "text", "text": "Recovered P2"]]]]),
            record("s2", parent: "a2", ["type": "system", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""]),
        ], to: interrupted)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "p1", transcriptPath: interrupted.path, savedReplyText: "Answer P1") == .superseded(interruptedReason: "A different user prompt interrupted this workflow turn."))
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "p1", transcriptPath: interrupted.path) == .init(turnID: "p2", text: "Recovered P2", isFollowUpTurn: true))

        // 6. Truncated file (no trailing newline) -> fail closed
        let truncated = dir.appendingPathComponent("truncated.jsonl")
        try writeJSONL(baseT1, to: truncated, trailingNewline: false)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "p1", transcriptPath: truncated.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "p1", transcriptPath: truncated.path, savedReplyText: "Answer P1") == .unknown)

        // 7. Wrong session -> fail closed
        #expect(try await core.latestCompletedReply(conversationID: "other-session", afterNativeTurnID: "p1", transcriptPath: complete.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "other-session", nativeTurnID: "p1", transcriptPath: complete.path, savedReplyText: "Answer P1") == .unknown)

        // 8. R2: Reused anchor promptId MUST be rejected, while same-turn normal final-reply updates remain accepted.
        let reusedPrompt = dir.appendingPathComponent("reused-prompt.jsonl")
        try writeJSONL(baseT1 + [
            record("u2", parent: "s1", ["type": "user", "promptId": "p1", "message": ["content": "Second prompt reusing p1"]]),
            record("a2", parent: "u2", ["type": "assistant", "message": ["id": "m2", "stop_reason": "end_turn", "content": [["type": "text", "text": "Forged P1"]]]]),
            record("s2", parent: "a2", ["type": "system", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""]),
        ], to: reusedPrompt)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "p1", transcriptPath: reusedPrompt.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "p1", transcriptPath: reusedPrompt.path, savedReplyText: "Answer P1") == .invalidated)

        let sameTurnUpdated = dir.appendingPathComponent("same-turn-updated.jsonl")
        try writeJSONL(baseT1 + [
            record("tr1", parent: "s1", ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "tu1", "content": "done"]]]]),
            record("a2", parent: "tr1", ["type": "assistant", "message": ["id": "m2", "stop_reason": "end_turn", "content": [["type": "text", "text": "Updated P1 final"]]]]),
            record("s2", parent: "a2", ["type": "system", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""]),
        ], to: sameTurnUpdated)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "p1", transcriptPath: sameTurnUpdated.path) == .init(turnID: "p1", text: "Updated P1 final", isFollowUpTurn: false))
    }
}
