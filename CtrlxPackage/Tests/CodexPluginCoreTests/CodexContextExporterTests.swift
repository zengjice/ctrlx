import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CodexPluginCore

struct CodexContextExporterTests {
    @Test
    func cancelledHistoryLookupRemainsCancellation() async {
        await withDependencies {
            $0[AgentForkHistoryClient.self].locate = { _, _, _ in throw CancellationError() }
        } operation: {
            await #expect(throws: CancellationError.self) {
                try await CodexPluginCore().exportChatHistory(sessionID: UUID().uuidString, projectPath: "/repo", invocation: nil)
            }
        }
    }

    @Test
    func cancellationAfterLocatingHistoryDoesNotStartFileParsing() async throws {
        actor Gate {
            let started: AsyncStream<Void>.Continuation
            var continuation: CheckedContinuation<AgentForkHistoryLocation, Never>?
            init(started: AsyncStream<Void>.Continuation) {
                self.started = started
            }

            func locate() async -> AgentForkHistoryLocation {
                await withCheckedContinuation {
                    continuation = $0
                    started.yield(())
                }
            }

            func release() {
                continuation?.resume(returning: .init(root: "/missing", filePath: "/missing/cancelled-rollout.jsonl"))
                continuation = nil
            }
        }
        let signal = AsyncStream<Void>.makeStream()
        let gate = Gate(started: signal.continuation)
        let task = Task {
            try await withDependencies {
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in await gate.locate() }
            } operation: {
                try await CodexPluginCore().exportChatHistory(sessionID: UUID().uuidString, projectPath: "/repo", invocation: nil)
            }
        }
        var started = signal.stream.makeAsyncIterator()
        await started.next()
        task.cancel()
        await gate.release()
        signal.continuation.finish()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test(arguments: [false, true])
    func largeImageCompactionLoadsChatHistoryWithoutUnderestimatingContext(nativeSample: Bool) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("codex-chat-compaction-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        let image = "data:image/jpeg;base64," + String(repeating: "A", count: 4_300_000)
        let message: [String: Any] = ["id": "kept-user", "type": "message", "role": "user", "content": [["type": "input_text", "text": "Keep this  原始问题"], ["type": "input_image", "image_url": image]]]
        var rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": id]],
            ["type": "turn_context", "payload": ["model": "fixture-model"]],
            ["type": "event_msg", "payload": ["type": "token_count", "info": ["model_context_window": 32_000, "last_token_usage": ["total_tokens": 12_000]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Superseded old input"]]]],
            ["type": "compacted", "payload": ["message": "", "replacement_history": [message, ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Retained native context"]]]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Latest reply"]]]],
        ]
        if nativeSample {
            rows.append(["type": "event_msg", "payload": ["type": "token_count", "info": ["model_context_window": 32_000, "last_token_usage": ["total_tokens": 8_000]]]])
        }
        try writeJSONL(rows, to: file)
        let exported = try await withDependencies {
            $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: file.deletingLastPathComponent().path, filePath: file.path) }
        } operation: {
            try await CodexPluginCore().exportChatHistory(sessionID: id, projectPath: "/repo", invocation: nil)
        }
        #expect(exported.items.map(\.text) == ["Keep this  原始问题", "Retained native context", "Latest reply"])
        #expect(exported.items.first?.id == "kept-user" && exported.omittedAtSource == 1)
        let usage = try #require(exported.contextUsage)
        if nativeSample {
            #expect(usage.usedTokens == 8_000 && !usage.usedTokensEstimated)
        } else {
            #expect((usage.usedTokens ?? 0) >= image.utf8.count && usage.usedTokensEstimated)
            #expect(AgentHandoffBudget(usage: usage, maximumInputBytes: 256_000).byteLimit == 0)
        }
        rows.append(["type": "event_msg", "payload": ["type": "thread_rolled_back", "num_turns": 1]])
        try writeJSONL(rows, to: file)
        #expect(try CodexContextExporter.export(sessionID: id, filePath: file.path).items.isEmpty)
    }

    @Test("Repeated image-heavy compactions preserve chat text, native IDs and raw evidence")
    func repeatedImageCompactions() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("codex-repeated-compaction-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        let image = "data:image/jpeg;base64," + String(repeating: "A", count: 4_300_000)
        let original: [String: Any] = ["id": "original-user", "type": "message", "role": "user", "content": [["type": "input_text", "text": "First  原始提问"], ["type": "input_image", "image_url": image]]]
        let answer: [String: Any] = ["id": "original-answer", "type": "message", "role": "assistant", "content": [["type": "output_text", "text": "First answer"]]]
        let next: [String: Any] = ["id": "next-user", "type": "message", "role": "user", "content": [["type": "input_text", "text": "Second prompt"]]]
        func compaction(_ messages: [[String: Any]]) -> [String: Any] {
            ["type": "compacted", "payload": ["message": "", "replacement_history": messages, "retained_context": ["items": [original]], "replacement_history_metadata": messages.map { ["id": $0["id"] as? String ?? ""] }]]
        }
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": id]],
            compaction([original, answer]),
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "next-turn"]],
            ["type": "response_item", "payload": next],
            compaction([original, answer, next]),
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Latest answer"]]]],
        ], to: file)
        let bytes = try Data(contentsOf: file)
        let exported = try CodexContextExporter.export(sessionID: id, filePath: file.path)
        #expect(exported.items.map(\.text) == ["First  原始提问", "First answer", "Second prompt", "Latest answer"])
        #expect(exported.items.filter { $0.kind == .userMessage }.map(\.id) == ["original-user", "next-user"])
        #expect(exported.evidence.byteCount == bytes.count)
        #expect(exported.evidence.contentSHA256 == AgentHandoffBuilder.sha256Hex(String(decoding: bytes, as: UTF8.self)))
        let usage = try #require(exported.contextUsage)
        #expect(usage.usedTokensEstimated && (usage.usedTokens ?? 0) > 8_600_000)
    }

    @Test("Ignored reasoning does not consume the decoded history budget; retained text and metadata do")
    func decodedHistoryBudget() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("codex-retention-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": id]],
            ["type": "response_item", "payload": ["type": "reasoning", "encrypted_content": String(repeating: "x", count: 16_384)]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Original request"]]]],
        ], to: file)
        let exported = try CodexContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumBytes: 1_024))
        #expect(exported.items.map(\.text) == ["Original request"])
        #expect(throws: AgentHandoffExportError.self) {
            _ = try CodexContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumBytes: 8))
        }
        #expect(throws: AgentHandoffExportError.self) {
            _ = try CodexContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumRecords: 1))
        }
    }

    private func writeJSONL(_ objects: [[String: Any]], to url: URL) throws {
        let lines = try objects.map { object -> String in
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }

    @Test("Context occupancy uses the latest native sample and invalidates it on rollback")
    func contextOccupancy() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("context-budget-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        var rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": id]],
            ["type": "turn_context", "payload": ["model": "fixture-model", "turn_id": "turn1"]],
            ["type": "event_msg", "payload": ["type": "token_count", "info": ["model_context_window": 32_000, "total_token_usage": ["total_tokens": 900_000], "last_token_usage": ["total_tokens": 7_000]]]],
        ]
        try writeJSONL(rows, to: file)
        let usage = try #require(CodexContextExporter.export(sessionID: id, filePath: file.path).contextUsage)
        #expect(usage.model == "fixture-model")
        #expect(usage.windowTokens == 32_000)
        #expect(usage.usedTokens == 7_000)
        rows.append(["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "新任务"]]]])
        try writeJSONL(rows, to: file)
        let withTail = try #require(CodexContextExporter.export(sessionID: id, filePath: file.path).contextUsage)
        #expect(try withTail.usedTokens == 7_000 + (JSONSerialization.data(withJSONObject: #require(rows.last), options: [.sortedKeys]).count))
        #expect(withTail.usedTokensEstimated)
        rows.append(["type": "event_msg", "payload": ["type": "thread_rolled_back", "num_turns": 1]])
        try writeJSONL(rows, to: file)
        #expect(try CodexContextExporter.export(sessionID: id, filePath: file.path).contextUsage == .init(model: "fixture-model", windowTokens: 32_000, usedTokens: 0, usedTokensEstimated: true))
    }

    @Test("Native tool results consume budget even when portable history filters them", arguments: ["function_call_output", "custom_tool_call_output"])
    func nativeToolContext(outputType: String) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("native-tool-budget-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        var rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": id]],
            ["type": "turn_context", "payload": ["model": "fixture-model"]],
            ["type": "event_msg", "payload": ["type": "token_count", "info": ["model_context_window": 32_000, "last_token_usage": ["total_tokens": 12_000]]]],
            ["type": "response_item", "payload": ["type": "function_call", "call_id": "mcp-1", "name": "mcp__docs__read", "arguments": "{}"]],
            ["type": "response_item", "payload": ["type": outputType, "call_id": "mcp-1", "output": String(repeating: "x", count: 34_816)]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Tool checked"]]]],
        ]
        try writeJSONL(rows, to: file)
        let exported = try CodexContextExporter.export(sessionID: id, filePath: file.path)
        #expect(exported.items.map(\.text) == ["Tool checked"])
        let usage = try #require(exported.contextUsage)
        #expect(usage.usedTokens ?? 0 >= 12_000 + 34_816)
        #expect(usage.usedTokensEstimated)
        #expect(AgentHandoffBudget(usage: usage, maximumInputBytes: 256_000).byteLimit == 0)

        // A later native sample replaces the estimate, not adds to it.
        rows.append(["type": "event_msg", "payload": ["type": "token_count", "info": ["model_context_window": 32_000, "last_token_usage": ["total_tokens": 8_000]]]])
        try writeJSONL(rows, to: file)
        #expect(try CodexContextExporter.export(sessionID: id, filePath: file.path).contextUsage == .init(model: "fixture-model", windowTokens: 32_000, usedTokens: 8_000))

        // With no current usage sample, only active native context is estimated.
        rows.append(["type": "compacted", "payload": ["message": "Compacted context"]])
        try writeJSONL(rows, to: file)
        let compacted = try #require(CodexContextExporter.export(sessionID: id, filePath: file.path).contextUsage)
        #expect(compacted.usedTokensEstimated && (compacted.usedTokens ?? 0) < 34_816)
        rows.append(["type": "response_item", "payload": ["type": outputType, "call_id": "mcp-2", "output": String(repeating: "x", count: 34_816)]])
        try writeJSONL(rows, to: file)
        let withTool = try #require(CodexContextExporter.export(sessionID: id, filePath: file.path).contextUsage)
        #expect(withTool.usedTokens ?? 0 >= 34_816)
        #expect(AgentHandoffBudget(usage: withTool, maximumInputBytes: 256_000).byteLimit == 0)
    }

    @Test("Rollback removes unsampled tool output from the estimate without restoring stale usage")
    func nativeToolRollback() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("native-tool-rollback-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        let first: [String: Any] = ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Kept task"]]]]
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": id]], first,
            ["type": "event_msg", "payload": ["type": "token_count", "info": ["model_context_window": 32_000, "last_token_usage": ["total_tokens": 12_000]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Rewound task"]]]],
            ["type": "response_item", "payload": ["type": "function_call_output", "call_id": "mcp-1", "output": String(repeating: "x", count: 34_816)]],
            ["type": "event_msg", "payload": ["type": "thread_rolled_back", "num_turns": 1]],
        ], to: file)
        let usage = try #require(CodexContextExporter.export(sessionID: id, filePath: file.path).contextUsage)
        #expect(try usage.usedTokens == (JSONSerialization.data(withJSONObject: first, options: [.sortedKeys]).count))
        #expect(usage.usedTokensEstimated && usage.windowTokens == 32_000)
    }

    @Test("Model catalogs preserve the effective native window instead of an expanded maximum")
    func catalogContextWindow() throws {
        let data = Data(#"{"models":[{"slug":"fixture","visibility":"list","supported_reasoning_levels":[],"context_window":100000,"max_context_window":1000000,"effective_context_window_percent":80}]}"#.utf8)
        #expect(try CodexModelCatalog.parse(data).first?.contextWindowTokens == 80_000)
    }

    @Test("Exports verified rollout, strips boilerplate and reasoning, pairs shell and apply_patch")
    func rolloutExportAndFiltering() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("rollout-2026-12-07-\(sessionID).jsonl")
        let patch = """
        *** Begin Patch
        *** Update File: Sources/App.swift
        @@
        -old
        +new
        *** Add File: Tests/AppTests.swift
        +test
        *** End Patch
        """
        try writeJSONL([
            ["type": "session_meta", "timestamp": "2026-12-07T10:00:00Z", "payload": ["id": sessionID, "cwd": "/repo/ctrlx"]],
            ["type": "response_item", "payload": ["type": "message", "role": "developer", "content": [["type": "input_text", "text": "System policy"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "<environment_context>\n<cwd>/repo/ctrlx</cwd>\n</environment_context>"]]]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [
                ["type": "input_text", "text": "<image name=[Image #1] path=\"/tmp/a.png\">"],
                ["type": "input_image", "image_url": "data:image/png;base64,AAA"],
                ["type": "input_text", "text": "</image>"],
                ["type": "input_text", "text": "Refactor the handoff builder"],
            ]]],
            ["type": "response_item", "payload": ["type": "reasoning", "encrypted_content": "gAAAAAB..."]],
            ["type": "response_item", "payload": ["type": "custom_tool_call", "call_id": "call_patch", "name": "apply_patch", "input": patch]],
            ["type": "response_item", "payload": ["type": "custom_tool_call_output", "call_id": "call_patch", "output": "{\"output\":\"Success\",\"metadata\":{\"exit_code\":0}}"]],
            ["type": "response_item", "payload": ["type": "function_call", "call_id": "call_sh", "name": "exec_command", "arguments": "{\"cmd\":\"swift test --filter Handoff\"}"]],
            ["type": "response_item", "payload": ["type": "function_call_output", "call_id": "call_sh", "output": "{\"output\":\"Test run passed.\",\"metadata\":{\"exit_code\":0}}"]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Refactored and tests pass."]]]],
            ["type": "event_msg", "payload": ["type": "turn_aborted", "turn_id": "turn-2", "reason": "interrupted by user"]],
        ], to: file)

        let exported = try CodexContextExporter.export(sessionID: sessionID, filePath: file.path)
        #expect(exported.pluginID == "codex")
        #expect(exported.items.map(\.kind) == [.userMessage, .fileChange, .commandExecution, .assistantMessage, .interrupted])
        #expect(exported.items[0].text == "Refactor the handoff builder")
        #expect(exported.items[1].filePaths == ["Sources/App.swift", "Tests/AppTests.swift"])
        #expect(exported.items[1].status == "completed")
        #expect(exported.items[2].exitCode == 0)
        #expect(exported.items[2].text.contains("swift test --filter Handoff"))
        #expect(exported.items[2].text.contains("Test run passed."))
        #expect(!exported.items.contains { $0.text.contains("System policy") || $0.text.contains("environment_context") || $0.text.contains("gAAAAAB") })

        let core = CodexPluginCore()
        let viaCore = try await withDependencies {
            $0[AgentForkHistoryClient.self].locate = { id, _, layout in
                #expect(id == sessionID && layout == .codex)
                return .init(root: dir.path, filePath: file.path)
            }
        } operation: {
            try await core.exportHandoffHistory(sessionID: sessionID, projectPath: "/repo/ctrlx")
        }
        #expect(viaCore.items == exported.items)
    }

    @Test("Handles native compacted record and rejects mismatched session_meta")
    func compactedRolloutAndMismatch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-compact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("rollout-\(sessionID).jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": sessionID]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Earlier work"]]]],
            ["type": "compacted", "payload": ["message": "Compacted state summary."]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Continue phase 2"]]]],
        ], to: file)

        let exported = try CodexContextExporter.export(sessionID: sessionID, filePath: file.path)
        #expect(exported.items.map(\.kind) == [.summary, .userMessage])
        #expect(exported.items[0].text == "Compacted state summary.")
        #expect(exported.omittedAtSource == 1)

        #expect(throws: AgentHandoffExportError.self) {
            _ = try CodexContextExporter.export(sessionID: UUID().uuidString.lowercased(), filePath: file.path)
        }
    }

    @Test("Handles empty compacted record, tool dedup, array outputs, failed apply_patch, chronological pending order, uppercase UUID, strict cursor, and pinned root")
    func fidelityEdgeCasesAndStrictCursorAndPinnedRoot() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-edge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("rollout-\(sessionID).jsonl")
        let failedPatch = """
        *** Begin Patch
        *** Update File: Sources/Broken.swift
        *** End Patch
        """
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": sessionID]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Keep me"]]]],
            // Empty compacted record with boilerplate-only replacement_history must NOT wipe earlier items.
            ["type": "compacted", "payload": [
                "message": "",
                "replacement_history": [
                    ["type": "message", "role": "developer", "content": [["type": "input_text", "text": "Boilerplate only"]]],
                ],
            ]],
            // Tool call emitted by BOTH item_completed and function_call_output must NOT duplicate.
            ["type": "response_item", "payload": ["type": "function_call", "call_id": "call_dup", "name": "exec_command", "arguments": "{\"cmd\":\"ls\"}"]],
            ["type": "event_msg", "payload": ["type": "item_completed", "item": ["id": "call_dup", "type": "command_execution", "command": "ls", "exit_code": 0, "aggregated_output": "README.md"]]],
            ["type": "response_item", "payload": ["type": "function_call_output", "call_id": "call_dup", "output": [["type": "output_text", "text": "README.md"]]]],
            // Array-shaped function_call_output.
            ["type": "response_item", "payload": ["type": "function_call", "call_id": "call_arr", "name": "exec_command", "arguments": "{\"cmd\":\"pwd\"}"]],
            ["type": "response_item", "payload": ["type": "function_call_output", "call_id": "call_arr", "output": [["type": "input_text", "text": "/repo"]]]],
            // Unresolved command call must stay chronologically BEFORE final assistant reply.
            ["type": "response_item", "payload": ["type": "function_call", "call_id": "call_open", "name": "exec_command", "arguments": "{\"cmd\":\"tail -f log\"}"]],
            // Failed apply_patch must record failed status.
            ["type": "response_item", "payload": ["type": "custom_tool_call", "call_id": "call_bad_patch", "name": "apply_patch", "input": failedPatch]],
            ["type": "response_item", "payload": ["type": "custom_tool_call_output", "call_id": "call_bad_patch", "output": "{\"output\":\"Patch failed to apply\",\"metadata\":{\"exit_code\":1}}"]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "All done."]]]],
        ], to: file)

        let exported = try CodexContextExporter.export(sessionID: sessionID.uppercased(), filePath: file.path)
        #expect(exported.items.contains { $0.text == "Keep me" })
        #expect(exported.items.filter { $0.id == "call_dup" }.count == 1)
        let arrItem = try #require(exported.items.first { $0.id == "call_arr" })
        #expect(arrItem.text.contains("/repo"))
        let badPatch = try #require(exported.items.first { $0.id == "call_bad_patch" })
        #expect(badPatch.kind == .fileChange && badPatch.status == "failed")
        let openIdx = try #require(exported.items.firstIndex { $0.id == "call_open" })
        let doneIdx = try #require(exported.items.firstIndex { $0.text == "All done." })
        #expect(openIdx < doneIdx)
        #expect(exported.items[openIdx].status == "incomplete")

        #expect(throws: AgentHandoffExportError.self) {
            _ = try CodexContextExporter.export(sessionID: sessionID, filePath: file.path, afterCursor: "invalid")
        }

        // Non-nil invocation with empty configurationRoots pins strictly to the single default Codex home.
        let core = CodexPluginCore()
        _ = try await withDependencies {
            $0[AgentForkHistoryClient.self].locate = { _, roots, _ in
                #expect(roots.count == 1)
                return .init(root: dir.path, filePath: file.path)
            }
        } operation: {
            try await core.exportHandoffHistory(
                sessionID: sessionID,
                projectPath: "/repo",
                invocation: AgentResumeInvocation(executable: "/bin/codex", arguments: [], configurationRoots: [:])
            )
        }
    }

    @Test("Handles thread_rolled_back by dropping rolled-back turns and pending tools, and fails closed on invalid num_turns")
    func threadRolledBackAndInvalidTurnCount() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-rollback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("rollout-\(sessionID).jsonl")
        let revertedPatch = """
        *** Begin Patch
        *** Update File: Sources/Reverted.swift
        *** End Patch
        """
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": sessionID]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Keep turn 1"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Kept reply 1"]]]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t2"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Undo turn 2"]]]],
            ["type": "response_item", "payload": ["type": "function_call", "call_id": "call_reverted_cmd", "name": "exec_command", "arguments": "{\"cmd\":\"rm -rf wrong\"}"]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Undone reply 2"]]]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t3"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Undo turn 3"]]]],
            ["type": "response_item", "payload": ["type": "custom_tool_call", "call_id": "call_reverted_patch", "name": "apply_patch", "input": revertedPatch]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Undone reply 3"]]]],
            ["type": "event_msg", "payload": ["type": "thread_rolled_back", "num_turns": 2]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t4"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Correct new turn"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Correct reply"]]]],
        ], to: file)

        let exported = try CodexContextExporter.export(sessionID: sessionID, filePath: file.path)
        #expect(exported.items.map(\.text) == ["Keep turn 1", "Kept reply 1", "Correct new turn", "Correct reply"])
        #expect(!exported.items.contains { $0.id == "call_reverted_cmd" || $0.id == "call_reverted_patch" })
        #expect(exported.omittedAtSource == 0)

        // Rollback of only the post-compaction turn preserves compaction summary and pre-compaction digest.
        let compactRollbackFile = dir.appendingPathComponent("rollout-compact-rb-\(sessionID).jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": sessionID]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Initial handoff prompt"]]]],
            ["type": "compacted", "payload": ["message": "Compacted state."]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Mistaken turn"]]]],
            ["type": "event_msg", "payload": ["type": "thread_rolled_back", "num_turns": 1]],
        ], to: compactRollbackFile)
        let compactRolled = try CodexContextExporter.export(sessionID: sessionID, filePath: compactRollbackFile.path)
        #expect(compactRolled.items.map(\.kind) == [.summary])
        #expect(compactRolled.items.first?.text == "Compacted state.")
        #expect(compactRolled.preCompactionUserDigests.count == 1)
        #expect(compactRolled.preCompactionUserDigests.first?.promptSHA256 == AgentHandoffBuilder.sha256Hex("Initial handoff prompt"))
        #expect(compactRolled.preCompactionUserDigests.first?.nativeTurnID == "t1")

        // Rollback crossing past the compaction boundary clears BOTH summary and pre-compaction digests.
        let compactCrossedFile = dir.appendingPathComponent("rollout-compact-rb-all-\(sessionID).jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": sessionID]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Initial handoff prompt"]]]],
            ["type": "compacted", "payload": ["message": "Compacted state."]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Mistaken turn"]]]],
            ["type": "event_msg", "payload": ["type": "thread_rolled_back", "num_turns": 2]],
        ], to: compactCrossedFile)
        let compactCrossed = try CodexContextExporter.export(sessionID: sessionID, filePath: compactCrossedFile.path)
        #expect(compactCrossed.items.isEmpty)
        #expect(compactCrossed.preCompactionUserDigests.isEmpty)

        // Invalid num_turns (boolean / negative / missing) must fail closed.
        for badPayload: [String: Any] in [
            ["type": "thread_rolled_back", "num_turns": true],
            ["type": "thread_rolled_back", "num_turns": -1],
            ["type": "thread_rolled_back"],
        ] {
            let badFile = dir.appendingPathComponent("rollout-bad-\(UUID().uuidString).jsonl")
            try writeJSONL([
                ["type": "session_meta", "payload": ["id": sessionID]],
                ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Turn 1"]]]],
                ["type": "event_msg", "payload": badPayload],
            ], to: badFile)
            #expect(throws: AgentHandoffExportError.self) {
                _ = try CodexContextExporter.export(sessionID: sessionID, filePath: badFile.path)
            }
        }
    }

    @Test("Rolling back a compacted handoff turn clears pre-compaction digests so parent history is never resurrected")
    func compactThenRollbackHandoffTurnDoesNotResurrectParent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-rb-parent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let parentItems = [
            AgentHandoffItem(id: "a1", sequence: 1, kind: .userMessage, role: .user, text: "Original task A", sourcePluginID: "claude-code", sourceConversationID: "conv-a"),
            AgentHandoffItem(id: "a2", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Reply from A", sourcePluginID: "claude-code", sourceConversationID: "conv-a"),
        ]
        let built = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "claude-code",
            targetPluginID: "codex",
            sourceWorkingDirectory: "/repo",
            targetWorkingDirectory: "/repo",
            items: parentItems,
            continuationPrompt: "Old continuation from A"
        ))
        let verifiedParent = AgentHandoffVerifiedParent(
            handoffID: UUID(),
            parentItems: parentItems,
            expectedPromptSHA256: built.renderedSHA256,
            expectedNativeTurnID: "turn-1",
            priorContinuationPrompt: "Old continuation from A"
        )
        let sessionID = UUID().uuidString.lowercased()

        // Case A: summary-only compaction -> rollback(1) -> new unrelated task.
        let summaryOnlyFile = dir.appendingPathComponent("rollout-summary-\(sessionID).jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": sessionID]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": built.renderedPrompt]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Worked on A"]]]],
            ["type": "compacted", "payload": ["message": "Summary of A"]],
            ["type": "event_msg", "payload": ["type": "thread_rolled_back", "num_turns": 1]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-2"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Brand new task"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Brand new reply"]]]],
        ], to: summaryOnlyFile)

        let expA = try CodexContextExporter.export(sessionID: sessionID, filePath: summaryOnlyFile.path)
        #expect(expA.preCompactionUserDigests.isEmpty)
        let mergedA = AgentHandoffBuilder.mergeChainResult(
            currentItems: expA.items,
            preCompactionUserDigests: expA.preCompactionUserDigests,
            verifiedParent: verifiedParent
        )
        #expect(mergedA.didMergeParent == false)
        #expect(mergedA.items.map(\.text) == ["Brand new task", "Brand new reply"])

        // Case B: replacement_history compaction retaining handoff prompt + summary -> rollback(1) -> new unrelated task.
        let replacementFile = dir.appendingPathComponent("rollout-repl-\(sessionID).jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": sessionID]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": built.renderedPrompt]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Worked on A"]]]],
            ["type": "turn_context", "payload": ["turn_id": "turn-2"]],
            ["type": "compacted", "payload": [
                "message": "",
                "replacement_history": [
                    ["type": "message", "role": "user", "content": [["type": "input_text", "text": built.renderedPrompt]]],
                    ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Another language model started to solve this problem and produced a summary of its thinking process.\nSummary of A"]]],
                ],
            ]],
            ["type": "event_msg", "payload": ["type": "thread_rolled_back", "num_turns": 1]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-3"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Fresh task after rollback"]]]],
        ], to: replacementFile)

        let expB = try CodexContextExporter.export(sessionID: sessionID, filePath: replacementFile.path)
        #expect(expB.preCompactionUserDigests.isEmpty)
        let mergedB = AgentHandoffBuilder.mergeChainResult(
            currentItems: expB.items,
            preCompactionUserDigests: expB.preCompactionUserDigests,
            verifiedParent: verifiedParent
        )
        #expect(mergedB.didMergeParent == false)
        #expect(mergedB.items.map(\.text) == ["Fresh task after rollback"])
    }

    @Test("Rolling back an oversized >4 MiB user image message preserves earlier valid turns")
    func rollbackOversizedImageTurnPreservesEarlierTurns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-oversized-rb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("rollout-\(sessionID).jsonl")
        let hugeImageDataURL = "data:image/png;base64," + String(repeating: "A", count: 4_300_000)
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": sessionID]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Keep turn 1"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Keep reply 1"]]]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t2"]],
            // Oversized >4 MiB user image turn (sortedKeys places payload.role and payload.type AFTER payload.content).
            ["type": "response_item", "payload": [
                "type": "message",
                "role": "user",
                "content": [
                    ["type": "input_image", "image_url": hugeImageDataURL],
                    ["type": "input_text", "text": "Analyze this huge screenshot"],
                ],
            ]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Undo image response"]]]],
            ["type": "event_msg", "payload": ["type": "thread_rolled_back", "num_turns": 1]],
        ], to: file)

        let exported = try CodexContextExporter.export(sessionID: sessionID, filePath: file.path)
        #expect(exported.items.map(\.text) == ["Keep turn 1", "Keep reply 1"])
        #expect(exported.omittedAtSource == 0)

        // Oversized compacted record must fail closed rather than silently dropping compaction.
        let oversizedCompactFile = dir.appendingPathComponent("rollout-huge-compact-\(sessionID).jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": sessionID]],
            ["type": "compacted", "payload": ["message": String(repeating: "Z", count: 4_300_000)]],
        ], to: oversizedCompactFile)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try CodexContextExporter.export(sessionID: sessionID, filePath: oversizedCompactFile.path)
        }
    }

    @Test("Codex compaction retaining handoff prompt in replacement_history restores original turnID and replaces without duplicating")
    func compactedReplacementHistoryAvoidsDuplicateNesting() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-compact-nodup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let parentItems = [
            AgentHandoffItem(id: "a1", sequence: 1, kind: .userMessage, role: .user, text: "Original A prompt", sourcePluginID: "claude-code", sourceConversationID: "conv-a"),
            AgentHandoffItem(id: "a2", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Original A reply", sourcePluginID: "claude-code", sourceConversationID: "conv-a"),
        ]
        let built = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "claude-code",
            targetPluginID: "codex",
            sourceWorkingDirectory: "/repo",
            targetWorkingDirectory: "/repo",
            items: parentItems,
            continuationPrompt: "Continue in Codex"
        ))
        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("rollout-\(sessionID).jsonl")
        let codexSummary = "Another language model started to solve this problem and produced a summary of its thinking process.\nKey findings."
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": sessionID]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": built.renderedPrompt + "\n\n[CtrlX message: 44444444-4444-4444-8444-444444444444]"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Implemented step 1"]]]],
            // Compaction occurs on turn-2 while retaining the original user handoff message in replacement_history.
            ["type": "turn_context", "payload": ["turn_id": "turn-2"]],
            ["type": "compacted", "payload": [
                "message": "",
                "replacement_history": [
                    ["type": "message", "role": "user", "content": [["type": "input_text", "text": built.renderedPrompt + "\n\n[CtrlX message: 44444444-4444-4444-8444-444444444444]"]]],
                    ["type": "message", "role": "user", "content": [["type": "input_text", "text": codexSummary]]],
                ],
            ]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-3"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Finish tests"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "All tests pass"]]]],
        ], to: file)

        let exported = try CodexContextExporter.export(sessionID: sessionID, filePath: file.path)
        // Original native turn_id must be restored on the retained user message.
        #expect(exported.items.first?.nativeTurnID == "turn-1")
        #expect(exported.items.contains { $0.kind == .summary && $0.text == codexSummary })

        let verifiedParent = AgentHandoffVerifiedParent(
            handoffID: UUID(),
            parentItems: parentItems,
            expectedPromptSHA256: built.renderedSHA256,
            expectedNativeTurnID: "turn-1",
            priorContinuationPrompt: "Continue in Codex"
        )
        let merged = AgentHandoffBuilder.mergeChainResult(
            currentItems: exported.items,
            preCompactionUserDigests: exported.preCompactionUserDigests,
            verifiedParent: verifiedParent
        )
        #expect(merged.didMergeParent == true)
        #expect(merged.items.map(\.text) == [
            "Original A prompt",
            "Original A reply",
            "Continue in Codex",
            codexSummary,
            "Finish tests",
            "All tests pass",
        ])
        // Raw injected handoff prompt must NOT remain nested anywhere in merged items.
        #expect(!merged.items.contains { $0.text.contains("Context handoff (claude-code -> codex).") })
    }

    @Test("Truncated replacement_history message keeps identity for both in-place replacement and 2-turn rollback")
    func truncatedReplacementHistoryPreservesIdentityForReplaceAndRollback() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-trunc-compact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let parentItems = [
            AgentHandoffItem(id: "a1", sequence: 1, kind: .userMessage, role: .user, text: "Original A requirement", sourcePluginID: "claude-code", sourceConversationID: "conv-a"),
            AgentHandoffItem(id: "a2", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Original A design", sourcePluginID: "claude-code", sourceConversationID: "conv-a"),
        ]
        let built = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "claude-code",
            targetPluginID: "codex",
            sourceWorkingDirectory: "/repo",
            targetWorkingDirectory: "/repo",
            items: parentItems,
            continuationPrompt: "Implement in Codex"
        ))
        let verifiedParent = AgentHandoffVerifiedParent(
            handoffID: UUID(),
            parentItems: parentItems,
            expectedPromptSHA256: built.renderedSHA256,
            expectedNativeTurnID: "turn-1",
            priorContinuationPrompt: "Implement in Codex"
        )
        let truncatedPrompt = String(built.renderedPrompt.prefix(48)) + "\n…1200 tokens truncated…\n" + String(built.renderedPrompt.suffix(36))
        #expect(truncatedPrompt.count < built.renderedPrompt.count)
        let codexSummary = "Another language model started to solve this problem and produced a summary of its thinking process.\nCompact summary."
        let sessionID = UUID().uuidString.lowercased()

        // Test BOTH when Codex preserves native message `id` AND when `id` is absent.
        for includeNativeID in [true, false] {
            var u1Payload: [String: Any] = ["type": "message", "role": "user", "content": [["type": "input_text", "text": built.renderedPrompt]]]
            var u2Payload: [String: Any] = ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Second turn"]]]
            var r1Payload: [String: Any] = ["type": "message", "role": "user", "content": [["type": "input_text", "text": truncatedPrompt]]]
            var r2Payload: [String: Any] = ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Second turn"]]]
            if includeNativeID {
                u1Payload["id"] = "msg_handoff_1"
                u2Payload["id"] = "msg_turn_2"
                r1Payload["id"] = "msg_handoff_1"
                r2Payload["id"] = "msg_turn_2"
            }

            let baseRecords: [[String: Any]] = [
                ["type": "session_meta", "payload": ["id": sessionID]],
                ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-1"]],
                ["type": "response_item", "payload": u1Payload],
                ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Reply 1"]]]],
                ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-2"]],
                ["type": "response_item", "payload": u2Payload],
                ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Reply 2"]]]],
                ["type": "turn_context", "payload": ["turn_id": "turn-3"]],
                ["type": "compacted", "payload": [
                    "message": "",
                    "replacement_history": [
                        r1Payload,
                        r2Payload,
                        ["type": "message", "role": "user", "content": [["type": "input_text", "text": codexSummary]]],
                    ],
                ]],
            ]

            // 1. Finding #7: Handoff without rollback replaces the truncated handoff message IN PLACE with zero duplicate nesting.
            let replaceFile = dir.appendingPathComponent("rollout-replace-\(includeNativeID)-\(sessionID).jsonl")
            try writeJSONL(baseRecords + [
                ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-4"]],
                ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Continue work"]]]],
            ], to: replaceFile)
            let exportedReplace = try CodexContextExporter.export(sessionID: sessionID, filePath: replaceFile.path)
            let mergedReplace = AgentHandoffBuilder.mergeChainResult(
                currentItems: exportedReplace.items,
                preCompactionUserDigests: exportedReplace.preCompactionUserDigests,
                verifiedParent: verifiedParent
            )
            #expect(mergedReplace.didMergeParent == true)
            #expect(mergedReplace.items.map(\.text) == [
                "Original A requirement",
                "Original A design",
                "Implement in Codex",
                "Second turn",
                codexSummary,
                "Continue work",
            ])
            #expect(!mergedReplace.items.contains { $0.text.contains("tokens truncated") || $0.text.contains("Context handoff (claude-code -> codex).") })

            // 2. Finding #1: Rolling back 2 turns drops BOTH turns and their pre-truncation digest -> parent A is NEVER resurrected.
            let rollbackFile = dir.appendingPathComponent("rollout-rollback-\(includeNativeID)-\(sessionID).jsonl")
            try writeJSONL(baseRecords + [
                ["type": "event_msg", "payload": ["type": "thread_rolled_back", "num_turns": 2]],
                ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-5"]],
                ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "New unrelated task"]]]],
                ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "New reply"]]]],
            ], to: rollbackFile)
            let exportedRollback = try CodexContextExporter.export(sessionID: sessionID, filePath: rollbackFile.path)
            #expect(exportedRollback.preCompactionUserDigests.isEmpty)
            let mergedRollback = AgentHandoffBuilder.mergeChainResult(
                currentItems: exportedRollback.items,
                preCompactionUserDigests: exportedRollback.preCompactionUserDigests,
                verifiedParent: verifiedParent
            )
            #expect(mergedRollback.didMergeParent == false)
            #expect(mergedRollback.items.map(\.text) == ["New unrelated task", "New reply"])
        }
    }
}
