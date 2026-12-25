import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CodexPluginCore

struct CodexNativeReplyTests {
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
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-nr-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("codex.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Done"]],
        ], to: file)
        let core = CodexPluginCore()
        let recovered = try await core.recoverNativeReply(conversationID: "conv-1", nativeTurnID: "t1", transcriptPath: file.path)
        #expect(recovered == nil)
    }

    @Test("latestCompletedReply and backgroundReplyStatus handle complete, follow-up, tool-mid, error, aborted, overwrite, truncated, and wrong-session transcripts")
    func nativeReplyMatrix() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-matrix-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let core = CodexPluginCore()

        // 1. Complete T1 -> intact & latest (isFollowUpTurn == false)
        let complete = dir.appendingPathComponent("complete.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Answer T1"]],
        ], to: complete)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "t1", transcriptPath: complete.path) == .init(turnID: "t1", text: "Answer T1", isFollowUpTurn: false))
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "t1", transcriptPath: complete.path, savedReplyText: "Answer T1") == .intact)

        // 2. T1 complete + follow-up T2 complete -> T1 stays intact while latest is T2 (isFollowUpTurn == true)
        let followUp = dir.appendingPathComponent("followup.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Answer T1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t2"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t2", "last_agent_message": "Answer T2"]],
        ], to: followUp)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "t1", transcriptPath: followUp.path) == .init(turnID: "t2", text: "Answer T2", isFollowUpTurn: true))
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "t1", transcriptPath: followUp.path, savedReplyText: "Answer T1") == .intact)

        // 3. Tool mid-state in T2 -> latestCompletedReply is nil (fail-closed) while T1 stays intact
        let toolMid = dir.appendingPathComponent("tool-mid.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Answer T1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t2"]],
            ["type": "event_msg", "payload": ["type": "item_started", "turn_id": "t2", "item": ["type": "CommandExecution"]]],
        ], to: toolMid)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "t1", transcriptPath: toolMid.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "t1", transcriptPath: toolMid.path, savedReplyText: "Answer T1") == .intact)

        // 4. Error completion -> latest nil, background superseded(nil)
        let failed = dir.appendingPathComponent("failed.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "error": "stream disconnected"]],
        ], to: failed)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "t1", transcriptPath: failed.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "t1", transcriptPath: failed.path, savedReplyText: "Answer T1") == .superseded(interruptedReason: nil))

        // 5. Aborted turn -> latest nil, background superseded with interruptedReason
        let aborted = dir.appendingPathComponent("aborted.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "turn_aborted", "turn_id": "t1"]],
        ], to: aborted)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "t1", transcriptPath: aborted.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "t1", transcriptPath: aborted.path, savedReplyText: "Answer T1") == .superseded(interruptedReason: "The native Codex turn was interrupted."))

        // 6. Same-turn overwrite -> background superseded(nil)
        let overwrite = dir.appendingPathComponent("overwrite.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Answer T1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Later same-turn answer"]],
        ], to: overwrite)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "t1", transcriptPath: overwrite.path, savedReplyText: "Answer T1") == .superseded(interruptedReason: nil))

        // 7. Truncated file (no trailing newline) -> fail closed
        let truncated = dir.appendingPathComponent("truncated.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Answer T1"]],
        ], to: truncated, trailingNewline: false)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "t1", transcriptPath: truncated.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "t1", transcriptPath: truncated.path, savedReplyText: "Answer T1") == .unknown)

        // 8. Wrong session -> fail closed
        #expect(try await core.latestCompletedReply(conversationID: "wrong-conv", afterNativeTurnID: "t1", transcriptPath: complete.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "wrong-conv", nativeTurnID: "t1", transcriptPath: complete.path, savedReplyText: "Answer T1") == .unknown)

        // 9. R2: Reused anchor turn ID (consecutive task_started, interleaved turn, or post-completion turn_context) MUST be rejected,
        // while single-turn turn_context -> task_started and same-turn final reply updates remain accepted.
        let reusedConsecutive = dir.appendingPathComponent("reused-consecutive.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Original"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Forged"]],
        ], to: reusedConsecutive)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "t1", transcriptPath: reusedConsecutive.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "t1", transcriptPath: reusedConsecutive.path, savedReplyText: "Original") == .invalidated)

        let reusedInterleaved = dir.appendingPathComponent("reused-interleaved.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Original"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t2"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t2", "last_agent_message": "Mid"]],
            ["type": "turn_context", "payload": ["turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Forged"]],
        ], to: reusedInterleaved)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "t1", transcriptPath: reusedInterleaved.path) == nil)
        #expect(try await core.backgroundReplyStatus(conversationID: "conv-1", nativeTurnID: "t1", transcriptPath: reusedInterleaved.path, savedReplyText: "Original") == .invalidated)

        let singleTurnWithContextAndUpdate = dir.appendingPathComponent("single-turn-update.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": "conv-1"]],
            ["type": "turn_context", "payload": ["turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Interim"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Updated final"]],
        ], to: singleTurnWithContextAndUpdate)
        #expect(try await core.latestCompletedReply(conversationID: "conv-1", afterNativeTurnID: "t1", transcriptPath: singleTurnWithContextAndUpdate.path) == .init(turnID: "t1", text: "Updated final", isFollowUpTurn: false))
    }
}
