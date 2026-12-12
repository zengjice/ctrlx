import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import ClaudeCodePluginCore

struct ClaudeContextExporterTests {
    @Test("Thinking payloads do not consume the decoded budget; parent links and retained text remain bounded")
    func decodedHistoryBudget() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("claude-retention-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        try writeJSONL([
            ["uuid": "u1", "sessionId": id, "type": "user", "message": ["content": "Original request"]],
            ["uuid": "a1", "parentUuid": "u1", "sessionId": id, "type": "assistant", "message": ["content": [["type": "thinking", "thinking": String(repeating: "x", count: 16_384)]]]],
            ["uuid": "a2", "parentUuid": "a1", "sessionId": id, "type": "assistant", "message": ["content": [["type": "text", "text": "Latest reply"]]]],
        ], to: file)
        let exported = try ClaudeContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumBytes: 1_024))
        #expect(exported.items.map(\.text) == ["Original request", "Latest reply"])
        #expect(throws: AgentHandoffExportError.self) {
            _ = try ClaudeContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumBytes: 8))
        }
        #expect(throws: AgentHandoffExportError.self) {
            _ = try ClaudeContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumRecords: 1))
        }
    }

    private func writeJSONL(_ objects: [[String: Any]], to url: URL) throws {
        let lines = try objects.map { object -> String in
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }
        let body = lines.joined(separator: "\n") + "\n"
        try Data(body.utf8).write(to: url)
    }

    @Test("Context usage is the latest active-branch request including cache, not cumulative telemetry")
    func latestBranchContextUsage() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("claude-context-budget-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        try writeJSONL([
            ["uuid": "u1", "sessionId": id, "type": "user", "message": ["content": "Task"]],
            ["uuid": "a1", "parentUuid": "u1", "sessionId": id, "type": "assistant", "message": ["model": "model-a", "content": [["type": "text", "text": "First"]], "usage": ["input_tokens": 100, "cache_read_input_tokens": 200, "output_tokens": 60]]],
            ["uuid": "abandoned", "parentUuid": "u1", "sessionId": id, "type": "assistant", "message": ["model": "other", "content": [["type": "text", "text": "Abandoned"]], "usage": ["input_tokens": 900_000]]],
            ["uuid": "u2", "parentUuid": "a1", "sessionId": id, "type": "user", "message": ["content": "Continue"]],
            ["uuid": "a2", "parentUuid": "u2", "sessionId": id, "type": "assistant", "message": ["model": "model-a", "content": [["type": "text", "text": "Latest"]], "usage": ["input_tokens": 20, "cache_read_input_tokens": 60, "cache_creation_input_tokens": 10, "output_tokens": 10]]],
        ], to: file)
        let usage = try #require(ClaudeContextExporter.export(sessionID: id, filePath: file.path).contextUsage)
        #expect(usage.usedTokens == 100)
        #expect(usage.model == "model-a")
    }

    @Test("Synthetic errors cannot reset occupancy; unsampled user and tool content consume budget")
    func unsampledContextTail() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("claude-budget-tail-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        let tail: [[String: Any]] = [
            ["uuid": "u2", "parentUuid": "a1", "sessionId": id, "type": "user", "message": ["content": "New task"]],
            ["uuid": "e1", "parentUuid": "u2", "sessionId": id, "type": "assistant", "isApiErrorMessage": true, "message": ["model": "<synthetic>", "content": [["type": "text", "text": "API error"]], "usage": ["input_tokens": 0]]],
        ]
        try writeJSONL([
            ["uuid": "u1", "sessionId": id, "type": "user", "message": ["content": "Task"]],
            ["uuid": "a1", "parentUuid": "u1", "sessionId": id, "type": "assistant", "message": ["model": "real-model", "content": [["type": "text", "text": "Answer"]], "usage": ["input_tokens": 100]]],
        ] + tail, to: file)
        let usage = try #require(ClaudeContextExporter.export(sessionID: id, filePath: file.path).contextUsage)
        let tailBytes = try tail.reduce(0) { try $0 + JSONSerialization.data(withJSONObject: $1, options: [.sortedKeys]).count }
        #expect(usage.model == "real-model")
        #expect(usage.usedTokens == 100 + tailBytes)
        #expect(usage.usedTokensEstimated)
    }

    @Test("Exports active parentUuid branch, pairs tools, and filters sidechains, thinking, and meta")
    func activeBranchAndTools() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-claude-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("\(sessionID).jsonl")
        try writeJSONL([
            ["uuid": "u1", "parentUuid": NSNull(), "sessionId": sessionID, "isSidechain": false, "type": "user", "promptId": "p1", "timestamp": "2026-12-07T10:00:00Z", "message": ["role": "user", "content": "Fix parser bug"]],
            // Meta frame & sidechain must be excluded.
            ["uuid": "meta1", "parentUuid": "u1", "sessionId": sessionID, "isSidechain": false, "isMeta": true, "type": "user", "message": ["role": "user", "content": "Internal hook boilerplate"]],
            ["uuid": "side1", "parentUuid": "u1", "sessionId": sessionID, "isSidechain": true, "type": "user", "message": ["role": "user", "content": "Subagent private prompt"]],
            // Multi-line assistant turn coalescing + thinking exclusion + Edit + Bash.
            ["uuid": "a1-think", "parentUuid": "u1", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "msg_1", "role": "assistant", "content": [["type": "thinking", "thinking": "Secret reasoning"]]]],
            ["uuid": "a1-text", "parentUuid": "a1-think", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "msg_1", "role": "assistant", "content": [["type": "text", "text": "Checking parser."]]]],
            ["uuid": "a1-tools", "parentUuid": "a1-text", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "msg_1", "role": "assistant", "content": [
                ["type": "tool_use", "id": "tool_edit", "name": "Edit", "input": ["file_path": "/repo/Parser.swift"]],
                ["type": "tool_use", "id": "tool_bash", "name": "Bash", "input": ["command": "swift test"]],
                ["type": "tool_use", "id": "tool_plan", "name": "ExitPlanMode", "input": ["plan": "1. Fix edge case\n2. Add test"]],
            ]]],
            ["uuid": "tr1", "parentUuid": "a1-tools", "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "tool_edit", "is_error": false, "content": "Edited /repo/Parser.swift"],
                ["type": "tool_result", "tool_use_id": "tool_bash", "is_error": false, "content": "All 12 tests passed."],
            ]]],
            // Abandoned branch from tr1 (rewound later).
            ["uuid": "u-abandoned", "parentUuid": "tr1", "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": "Wrong direction"]],
            ["uuid": "a-abandoned", "parentUuid": "u-abandoned", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "msg_bad", "role": "assistant", "content": [["type": "text", "text": "Discarded answer"]]]],
            // Active branch resumes from tr1.
            ["uuid": "u2", "parentUuid": "tr1", "sessionId": sessionID, "isSidechain": false, "type": "user", "promptId": "p2", "message": ["role": "user", "content": "Summarize changes"]],
            ["uuid": "a2", "parentUuid": "u2", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "msg_2", "role": "assistant", "content": [["type": "text", "text": "Updated Parser.swift and verified tests."]]]],
        ], to: file)

        let exported = try ClaudeContextExporter.export(sessionID: sessionID, filePath: file.path)
        #expect(exported.pluginID == "claude-code")
        #expect(exported.conversationID == sessionID)
        #expect(exported.items.map(\.kind) == [.userMessage, .assistantMessage, .proposedPlan, .fileChange, .commandExecution, .userMessage, .assistantMessage])
        #expect(!exported.items.contains { $0.text.contains("Secret reasoning") || $0.text.contains("Wrong direction") || $0.text.contains("Subagent") || $0.text.contains("Internal hook") })
        #expect(exported.items.first { $0.kind == .fileChange }?.filePaths == ["/repo/Parser.swift"])
        #expect(exported.items.first { $0.kind == .fileChange }?.status == "completed")
        #expect(exported.items.first { $0.kind == .commandExecution }?.exitCode == 0)
        #expect(exported.items.first { $0.kind == .commandExecution }?.text.contains("All 12 tests passed.") == true)

        // Core integration via AgentForkHistoryClient dependency.
        let core = ClaudeCodePluginCore()
        let viaCore = try await withDependencies {
            $0[AgentForkHistoryClient.self].locate = { id, _, layout in
                #expect(id == sessionID && layout == .claude)
                return .init(root: dir.path, filePath: file.path)
            }
        } operation: {
            try await core.exportHandoffHistory(sessionID: sessionID, projectPath: "/repo")
        }
        #expect(viaCore.items == exported.items)
    }

    @Test("Respects native compact_boundary with isCompactSummary and rejects mismatched sessionId")
    func compactionBoundaryAndMismatchRejection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-claude-compact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("\(sessionID).jsonl")
        try writeJSONL([
            ["uuid": "u1", "parentUuid": NSNull(), "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": "Old pre-compact turn"]],
            ["uuid": "a1", "parentUuid": "u1", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m1", "role": "assistant", "content": [["type": "text", "text": "Old answer"]]]],
            ["uuid": "cb1", "parentUuid": "a1", "sessionId": sessionID, "isSidechain": false, "type": "system", "subtype": "compact_boundary"],
            ["uuid": "cs1", "parentUuid": "cb1", "sessionId": sessionID, "isSidechain": false, "isCompactSummary": true, "isMeta": true, "type": "user", "message": ["role": "user", "content": "Compacted summary of earlier work."]],
            ["uuid": "u2", "parentUuid": "cs1", "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": "Post-compact step"]],
        ], to: file)

        let exported = try ClaudeContextExporter.export(sessionID: sessionID, filePath: file.path)
        #expect(exported.items.map(\.kind) == [.summary, .userMessage])
        #expect(exported.items.first?.text == "Compacted summary of earlier work.")
        #expect(exported.omittedAtSource >= 2)

        // Different session ID must fail closed.
        #expect(throws: AgentHandoffExportError.self) {
            _ = try ClaudeContextExporter.export(sessionID: UUID().uuidString.lowercased(), filePath: file.path)
        }
    }

    @Test("Unwraps pasted_content envelope so multi-hop merge replaces injected prompt")
    func pastedContentUnwrappedForMultiHopMerge() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-claude-pasted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let parentItems = [
            AgentHandoffItem(id: "c1", sequence: 1, kind: .userMessage, role: .user, text: "Original codex task", sourcePluginID: "codex", sourceConversationID: "conv-parent"),
            AgentHandoffItem(id: "c2", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Codex partial work", sourcePluginID: "codex", sourceConversationID: "conv-parent"),
        ]
        let built = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "codex",
            targetPluginID: "claude-code",
            sourceWorkingDirectory: "/repo",
            targetWorkingDirectory: "/repo",
            items: parentItems,
            continuationPrompt: "Finish in Claude"
        ))
        let receiptTagged = built.renderedPrompt + "\n\n[CtrlX message: 22222222-2222-4222-8222-222222222222]"
        let pastedEnvelope = "<pasted_content id=\"1\">\n\(receiptTagged)\n</pasted_content id=\"1\">"

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("\(sessionID).jsonl")
        try writeJSONL([
            ["uuid": "u1", "parentUuid": NSNull(), "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": pastedEnvelope]],
            ["uuid": "a1", "parentUuid": "u1", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m1", "role": "assistant", "content": [["type": "text", "text": "Finished in Claude."]]]],
        ], to: file)

        let exported = try ClaudeContextExporter.export(sessionID: sessionID, filePath: file.path)
        let verified = AgentHandoffVerifiedParent(
            handoffID: UUID(),
            parentItems: parentItems,
            expectedPromptSHA256: built.renderedSHA256,
            expectedNativeTurnID: nil,
            priorContinuationPrompt: "Finish in Claude"
        )
        let merged = AgentHandoffBuilder.mergeChain(currentItems: exported.items, verifiedParent: verified)
        #expect(merged.map(\.text) == ["Original codex task", "Codex partial work", "Finish in Claude", "Finished in Claude."])
    }

    @Test("Oversized intermediate line and disconnected trailing system row do not drop earlier turns")
    func oversizedGapAndTrailingSystemPreserveHistory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-claude-gap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("\(sessionID).jsonl")
        try writeJSONL([
            ["uuid": "u1", "parentUuid": NSNull(), "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": "Turn 1"]],
            ["uuid": "a1", "parentUuid": "u1", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m1", "role": "assistant", "content": [["type": "text", "text": "Reply 1"]]]],
            // Oversized line (> 4 MiB default maxLineBytes) whose uuid is referenced by u2.
            ["uuid": "huge-gap", "parentUuid": "a1", "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": String(repeating: "B", count: 4_300_000)]],
            ["uuid": "u2", "parentUuid": "huge-gap", "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": "Turn 2"]],
            ["uuid": "a2", "parentUuid": "u2", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m2", "role": "assistant", "content": [["type": "text", "text": "Reply 2"]]]],
            // Disconnected trailing system event must not wipe conversation history.
            ["uuid": "sys-tail", "parentUuid": NSNull(), "sessionId": sessionID, "isSidechain": false, "type": "system", "subtype": "turn_duration"],
        ], to: file)

        let exported = try ClaudeContextExporter.export(sessionID: sessionID, filePath: file.path)
        #expect(exported.omittedAtSource == 1)
        #expect(exported.items.map(\.text) == ["Turn 1", "Reply 1", "Turn 2", "Reply 2"])
    }

    @Test("Handles failed edits, user text alongside tool_result, exit-code false positives, unresolved order, case-insensitive UUID, strict cursor, and pinned root")
    func fidelityEdgeCasesAndStrictCursorAndPinnedRoot() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-claude-edge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("\(sessionID).jsonl")
        try writeJSONL([
            ["uuid": "u1", "parentUuid": NSNull(), "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": "Run checks"]],
            ["uuid": "a1", "parentUuid": "u1", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m1", "role": "assistant", "content": [
                ["type": "tool_use", "id": "edit_fail", "name": "Edit", "input": ["file_path": "/repo/Fail.swift"]],
                ["type": "tool_use", "id": "bash_ok", "name": "Bash", "input": ["command": "echo 'exit code: 1'"]],
                ["type": "tool_use", "id": "bash_hanging", "name": "Bash", "input": ["command": "sleep 60"]],
            ]]],
            ["uuid": "tr1", "parentUuid": "a1", "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "edit_fail", "is_error": true, "content": "Permission denied"],
                ["type": "tool_result", "tool_use_id": "bash_ok", "is_error": false, "content": "Printed exit code: 1 successfully"],
                ["type": "text", "text": "Also check the next file"],
            ]]],
            ["uuid": "a2", "parentUuid": "tr1", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m2", "role": "assistant", "content": [["type": "text", "text": "Done checking."]]]],
        ], to: file)

        // Uppercase sessionID matches lowercase sessionId in file.
        let exported = try ClaudeContextExporter.export(sessionID: sessionID.uppercased(), filePath: file.path)
        let failedEdit = try #require(exported.items.first { $0.id == "edit_fail" })
        #expect(failedEdit.kind == .fileChange && failedEdit.status == "failed")
        let okBash = try #require(exported.items.first { $0.id == "bash_ok" })
        #expect(okBash.exitCode == 0 && okBash.status == "completed")
        #expect(exported.items.contains { $0.kind == .userMessage && $0.text == "Also check the next file" })

        // Unresolved bash_hanging must stay at its original chronological position BEFORE a2.
        let hangingIndex = try #require(exported.items.firstIndex { $0.id == "bash_hanging" })
        let a2Index = try #require(exported.items.firstIndex { $0.text == "Done checking." })
        #expect(hangingIndex < a2Index)
        #expect(exported.items[hangingIndex].status == "incomplete")

        // Malformed cursor fails closed.
        #expect(throws: AgentHandoffExportError.self) {
            _ = try ClaudeContextExporter.export(sessionID: sessionID, filePath: file.path, afterCursor: "not-a-cursor")
        }

        // Non-nil invocation with empty configurationRoots pins strictly to the single default root.
        let core = ClaudeCodePluginCore()
        let expectedDefault = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path
        _ = try await withDependencies {
            $0[AgentForkHistoryClient.self].locate = { _, roots, _ in
                #expect(roots == [expectedDefault])
                return .init(root: dir.path, filePath: file.path)
            }
        } operation: {
            try await core.exportHandoffHistory(
                sessionID: sessionID,
                projectPath: "/repo",
                invocation: AgentResumeInvocation(executable: "/bin/claude", arguments: [], configurationRoots: [:])
            )
        }
    }

    @Test("Oversized image after rewind preserves active branch without splicing abandoned branch; unreadable chain break fails closed")
    func oversizedAfterRewindNeverSplicesAbandonedBranch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-claude-branch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("\(sessionID).jsonl")
        try writeJSONL([
            ["uuid": "u1", "parentUuid": NSNull(), "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": "Base task"]],
            ["uuid": "a1", "parentUuid": "u1", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m1", "role": "assistant", "content": [["type": "text", "text": "Base reply"]]]],
            // Abandoned branch after rewind (sits immediately before u2b in file order).
            ["uuid": "u2a", "parentUuid": "a1", "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": "ABANDONED request"]],
            ["uuid": "a2a", "parentUuid": "u2a", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m2a", "role": "assistant", "content": [["type": "text", "text": "ABANDONED reply"]]]],
            // Active branch resumes from a1 with a >4 MiB base64 image block; sortedKeys places `parentUuid` and `uuid` AFTER `message`.
            ["uuid": "u2b", "parentUuid": "a1", "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": [
                ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": String(repeating: "A", count: 4_300_000)]],
            ]]],
            ["uuid": "a2b", "parentUuid": "u2b", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m2b", "role": "assistant", "content": [["type": "text", "text": "Active branch reply"]]]],
        ], to: file)

        let exported = try ClaudeContextExporter.export(sessionID: sessionID, filePath: file.path)
        #expect(exported.omittedAtSource == 1)
        #expect(exported.items.map(\.text) == ["Base task", "Base reply", "Active branch reply"])
        #expect(!exported.items.contains { $0.text.contains("ABANDONED") })

        // Corrupt/malformed intermediate line breaking parentUuid must fail closed instead of guessing.
        let brokenFile = dir.appendingPathComponent("\(sessionID)-broken.jsonl")
        let l1 = try String(decoding: JSONSerialization.data(withJSONObject: ["uuid": "u1", "parentUuid": NSNull(), "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": "Turn 1"]], options: [.sortedKeys]), as: UTF8.self)
        let l2 = "{not valid json"
        let l3 = try String(decoding: JSONSerialization.data(withJSONObject: ["uuid": "a2", "parentUuid": "lost-uuid", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m2", "role": "assistant", "content": [["type": "text", "text": "Reply 2"]]]], options: [.sortedKeys]), as: UTF8.self)
        try Data((l1 + "\n" + l2 + "\n" + l3 + "\n").utf8).write(to: brokenFile)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try ClaudeContextExporter.export(sessionID: sessionID, filePath: brokenFile.path)
        }
    }

    @Test("Compaction boundary preserves pre-compaction user digests so multi-hop chain survives /compact")
    func compactBoundaryPreservesPreCompactionDigests() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-claude-compact-chain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let parentItems = [
            AgentHandoffItem(id: "c1", sequence: 1, kind: .userMessage, role: .user, text: "Original Codex prompt", sourcePluginID: "codex", sourceConversationID: "conv-a"),
            AgentHandoffItem(id: "c2", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Original Codex reply", sourcePluginID: "codex", sourceConversationID: "conv-a"),
        ]
        let built = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "codex",
            targetPluginID: "claude-code",
            sourceWorkingDirectory: "/repo",
            targetWorkingDirectory: "/repo",
            items: parentItems,
            continuationPrompt: "Continue in Claude"
        ))
        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("\(sessionID).jsonl")
        try writeJSONL([
            ["uuid": "u1", "parentUuid": NSNull(), "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": built.renderedPrompt + "\n\n[CtrlX message: 33333333-3333-4333-8333-333333333333]"]],
            ["uuid": "a1", "parentUuid": "u1", "sessionId": sessionID, "isSidechain": false, "type": "assistant", "message": ["id": "m1", "role": "assistant", "content": [["type": "text", "text": "Worked on task"]]]],
            ["uuid": "cb1", "parentUuid": NSNull(), "logicalParentUuid": "a1", "sessionId": sessionID, "isSidechain": false, "type": "system", "subtype": "compact_boundary"],
            ["uuid": "cs1", "parentUuid": "cb1", "sessionId": sessionID, "isSidechain": false, "isCompactSummary": true, "isMeta": true, "type": "user", "message": ["role": "user", "content": "Claude compact summary."]],
            ["uuid": "u2", "parentUuid": "cs1", "sessionId": sessionID, "isSidechain": false, "type": "user", "message": ["role": "user", "content": "Next step after compact"]],
        ], to: file)

        let exported = try ClaudeContextExporter.export(sessionID: sessionID, filePath: file.path)
        #expect(exported.preCompactionUserDigests.contains { $0.promptSHA256 == built.renderedSHA256 })

        let verified = AgentHandoffVerifiedParent(
            handoffID: UUID(),
            parentItems: parentItems,
            expectedPromptSHA256: built.renderedSHA256,
            expectedNativeTurnID: nil,
            priorContinuationPrompt: "Continue in Claude"
        )
        let merged = AgentHandoffBuilder.mergeChainResult(
            currentItems: exported.items,
            preCompactionUserDigests: exported.preCompactionUserDigests,
            verifiedParent: verified
        )
        #expect(merged.didMergeParent == true)
        #expect(merged.items.map(\.text) == [
            "Original Codex prompt",
            "Original Codex reply",
            "Continue in Claude",
            "Claude compact summary.",
            "Next step after compact",
        ])
    }
}
