import CSQLite
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityContextExporterTests {
    @Test("Tool errors and running states take precedence over a zero exit code", arguments: ["ERROR", "FAILED", "RUNNING", "DONE"])
    func toolResultStatePrecedence(status: String) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agy-tool-state-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try writeJSONL([
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Task"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "tool_calls": [
                ["name": "run_command", "args": ["CommandLine": "swift test"]],
                ["name": "edit_file", "args": ["Path": "file.swift"]],
            ]],
            ["step_index": 2, "type": "GENERIC", "status": status, "exit_code": 0, "content": "Command exited with code 0."],
            ["step_index": 3, "type": "GENERIC", "status": status, "content": "Edit result"],
        ], to: file)
        let exported = try AntigravityContextExporter.export(sessionID: UUID().uuidString, filePath: file.path)
        let expected = status == "DONE" ? "completed" : status == "RUNNING" ? "incomplete" : "failed"
        #expect(exported.items.filter { $0.kind == .commandExecution || $0.kind == .fileChange }.map(\.status) == [expected, expected])
    }

    @Test
    func incrementalChatMatchesFullExportAcrossTurnsAndPendingTools() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agy-chat-incremental-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        let history = AntigravityContextExporter.ChatHistory()
        let records: [[String: Any]] = [
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Request"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "tool_calls": [
                ["id": "command", "name": "run_command", "args": ["CommandLine": "echo test"]],
                ["id": "edit", "name": "edit_file", "args": ["Path": "/fixture/file"]],
            ]],
            ["step_index": 2, "type": "GENERIC", "content": "test", "exit_code": 0],
            ["step_index": 3, "type": "GENERIC", "content": "Edited"],
            ["step_index": 4, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Done", "tool_calls": []],
            ["step_index": 5, "type": "USER_INPUT", "source": "USER_IMPLICIT", "content": "Private subtask"],
            ["step_index": 6, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Private answer", "tool_calls": []],
            ["step_index": 7, "type": "USER_INPUT", "source": "SYSTEM_SDK", "content": "Hook"],
            ["step_index": 8, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Next task"],
            ["step_index": 9, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Next answer", "tool_calls": []],
        ]
        for count in 1...records.count {
            try writeJSONL(Array(records.prefix(count)), to: file)
            let incremental = try await history.export(sessionID: id, filePath: file.path)
            let full = try AntigravityContextExporter.export(sessionID: id, filePath: file.path)
            #expect(incremental == full)
            #expect(Set(incremental.items.map(\.id)).count == incremental.items.count)
        }
        // A changed prefix followed by an append is not an append-only update.
        var rewritten = records
        rewritten[0]["content"] = "Changed"
        rewritten.append(["step_index": 10, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "After rewrite", "tool_calls": []])
        try writeJSONL(rewritten, to: file)
        #expect(try await history.export(sessionID: id, filePath: file.path) == AntigravityContextExporter.export(sessionID: id, filePath: file.path))
        try writeJSONL(Array(records.prefix(1)), to: file)
        #expect(try await history.export(sessionID: id, filePath: file.path).items.map(\.text) == ["Request"])
    }

    @Test
    func failedAppendDoesNotPoisonChatCheckpoint() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agy-chat-partial-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased(), history = AntigravityContextExporter.ChatHistory()
        let input: [String: Any] = ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Task"]
        let answer: [String: Any] = ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Reply", "tool_calls": []]
        try writeJSONL([input], to: file)
        _ = try await history.export(sessionID: id, filePath: file.path)
        let prefix = try Data(contentsOf: file)
        try (prefix + Data("{".utf8)).write(to: file)
        await #expect(throws: AgentHandoffExportError.self) { try await history.export(sessionID: id, filePath: file.path) }
        try writeJSONL([input, answer], to: file)
        #expect(try await history.export(sessionID: id, filePath: file.path) == AntigravityContextExporter.export(sessionID: id, filePath: file.path))
    }

    @Test
    func incrementalChatRetainsFullTranscriptRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-chat-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("transcript.jsonl"), id = UUID().uuidString.lowercased()
        let history = AntigravityContextExporter.ChatHistory()
        let input: [String: Any] = ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Task"]
        try writeJSONL([input], to: file)
        _ = try await history.export(sessionID: id, filePath: file.path)
        try writeJSONL([input, ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Stub", "truncated_fields": ["content"], "tool_calls": []]], to: file)
        let full = dir.appendingPathComponent("transcript_full.jsonl")
        for text in ["Full answer", "Updated full answer"] {
            try writeJSONL([input, ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": text, "tool_calls": []]], to: full)
            #expect(try await history.export(sessionID: id, filePath: file.path).items.last?.text == text)
        }
    }

    @Test("A native transcript larger than 256 MiB exports first and latest messages without retaining thinking")
    func largeTranscript() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agy-large-handoff-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID().uuidString.lowercased()
        try writeJSONL([["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Original request"]], to: file)
        let writer = try FileHandle(forWritingTo: file)
        try writer.seekToEnd()
        let thinking = try JSONSerialization.data(withJSONObject: ["type": "PLANNER_RESPONSE", "status": "DONE", "thinking": String(repeating: "x", count: 1_024 * 1_024), "content": "", "tool_calls": []]) + Data([0x0A])
        for _ in 0..<257 {
            try writer.write(contentsOf: thinking)
        }
        try writer.write(contentsOf: JSONSerialization.data(withJSONObject: ["step_index": 258, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Latest verified result", "tool_calls": []]) + Data([0x0A]))
        try writer.close()

        // Keep the decoded budget tiny to prove discarded raw bytes are not
        // charged as retained context. This uses a real >256 MiB file.
        let exported = try AntigravityContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumBytes: 1_024))
        #expect(exported.evidence.byteCount > 256 * 1_024 * 1_024)
        #expect(exported.evidence.contentSHA256.count == 64)
        #expect(exported.evidence.cursor == "line:259")
        #expect(exported.items.map(\.text) == ["Original request", "Latest verified result"])
        #expect(exported.omittedAtSource == 0)
    }

    @Test("Decoded text, pending tools, and full-transcript recovery are bounded")
    func decodedHistoryBudget() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-retention-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("transcript.jsonl")
        let id = UUID().uuidString.lowercased()
        try writeJSONL([
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Request"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "tool_calls": [["id": "cmd", "name": "run_command", "args": ["CommandLine": String(repeating: "x", count: 2_048)]]]],
        ], to: file)
        let pendingExport = try AntigravityContextExporter.export(sessionID: id, filePath: file.path)
        #expect(pendingExport.items.last?.kind == .commandExecution)
        #expect(pendingExport.items.last?.status == "incomplete")
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumBytes: 1_024))
        }
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumRecords: 1))
        }
        try writeJSONL([["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Stub", "truncated_fields": ["content"]]], to: file)
        try writeJSONL([["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": String(repeating: "x", count: 2_048)]], to: dir.appendingPathComponent("transcript_full.jsonl"))
        let recovered = try AntigravityContextExporter.export(sessionID: id, filePath: file.path)
        #expect(recovered.items.first?.text == String(repeating: "x", count: 2_048))
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumBytes: 1_024))
        }
        try writeJSONL([["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Recovered", "metadata": Array(repeating: "", count: 200)]], to: dir.appendingPathComponent("transcript_full.jsonl"))
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.export(sessionID: id, filePath: file.path, budget: .init(maximumRecords: 100))
        }
    }

    private func createSummaryDB(
        at path: String,
        conversationID: String?,
        status: String = "CASCADE_RUN_STATUS_IDLE",
        notFullyIdle: Int = 0,
        stepCount: Int = 7,
        lastModifiedTime: String = "2026-12-07T10:00:00Z"
    ) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let handle else {
            throw AgentHandoffExportError("Failed to create test SQLite db")
        }
        defer { sqlite3_close(handle) }
        #expect(sqlite3_exec(
            handle,
            "CREATE TABLE conversation_summaries(conversation_id TEXT, status TEXT, not_fully_idle INTEGER, step_count INTEGER, last_modified_time TEXT);",
            nil, nil, nil
        ) == SQLITE_OK)
        if let conversationID {
            let sql = "INSERT INTO conversation_summaries VALUES('\(conversationID)', '\(status)', \(notFullyIdle), \(stepCount), '\(lastModifiedTime)');"
            #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
        }
    }

    private func createConversationDB(at url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        // Metadata field 20 contains the owning conversation in field 4.
        let id = url.deletingPathExtension().lastPathComponent
        let metadata = (Data([0xA2, 1, 38, 34, 36]) + Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        let sql = """
        CREATE TABLE parent_references(idx INTEGER PRIMARY KEY, data BLOB);
        CREATE TABLE steps(idx INTEGER PRIMARY KEY, metadata BLOB);
        INSERT INTO steps VALUES(0,x'\(metadata)');
        """
        guard
            sqlite3_open(url.path, &db) == SQLITE_OK,
            sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw AgentHandoffExportError("Failed to create test conversation database")
        }
    }

    private func writeJSONL(_ objects: [[String: Any]], to url: URL) throws {
        let lines = try objects.map { object -> String in
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }

    @Test("Verifies idle summary SQLite, locates transcript, and rejects running conversations")
    func idleVerificationAndLocate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-export-\(UUID().uuidString)")
        let base = root.appendingPathComponent("antigravity-cli")
        let sessionID = UUID().uuidString.lowercased()
        let conversations = base.appendingPathComponent("conversations")
        let logs = base.appendingPathComponent("brain/\(sessionID)/.system_generated/logs")
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try createConversationDB(at: conversations.appendingPathComponent("\(sessionID).db"))
        let transcript = logs.appendingPathComponent("transcript.jsonl")
        try writeJSONL([
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nBuild handoff exporter\n</USER_REQUEST>\n<ADDITIONAL_METADATA>private</ADDITIONAL_METADATA>"],
            ["step_index": 1, "type": "USER_INPUT", "source": "SYSTEM_SDK", "content": "Injected hook reminder"],
            ["step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [
                ["id": "c1", "name": "edit_file", "args": ["Path": "/repo/Exporter.swift"]],
                ["id": "c2", "name": "run_command", "args": ["CommandLine": "swift test"]],
            ]],
            ["step_index": 3, "type": "TOOL_RESPONSE", "tool_call_id": "c1", "tool_name": "edit_file", "content": "Edited /repo/Exporter.swift"],
            ["step_index": 4, "type": "TOOL_RESPONSE", "tool_call_id": "c2", "tool_name": "run_command", "exit_code": 0, "content": "Passed 8 tests."],
            ["step_index": 5, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Exporter implemented and tested.", "tool_calls": []],
            // Subagent turn must be excluded.
            ["step_index": 6, "type": "USER_INPUT", "source": "USER_IMPLICIT", "content": "Subagent task"],
            ["step_index": 7, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Subagent private output", "tool_calls": []],
        ], to: transcript)

        let summaryPath = base.appendingPathComponent("conversation_summaries.db").path
        try createSummaryDB(at: summaryPath, conversationID: sessionID, status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1, stepCount: 8)

        // Running conversation must be rejected fail-closed.
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.verifyIdleAndLocateTranscript(geminiRoot: root.path, sessionID: sessionID)
        }

        // Chat may inspect public output while running; handoff remains idle-only.
        do {
            let core = AntigravityPluginCore(sidecar: EchoPluginCore())
            let invocation = AgentResumeInvocation(executable: "/bin/agy", arguments: [], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": root.path])
            try await withDependencies {
                $0[AntigravityTranscriptClient.self] = .liveValue
            } operation: {
                let live = try await core.exportChatHistory(sessionID: sessionID, projectPath: "/repo", invocation: invocation)
                #expect(live.items.last?.text == "Exporter implemented and tested.")
                #expect(!live.items.contains { $0.text.contains("Subagent") || $0.text.contains("Injected hook") })
                await #expect(throws: AgentHandoffExportError.self) {
                    try await core.exportHandoffHistory(sessionID: sessionID, projectPath: "/repo", invocation: invocation)
                }
            }
        }

        // Mark idle and re-test full export + plugin core integration.
        try FileManager.default.removeItem(atPath: summaryPath)
        try createSummaryDB(at: summaryPath, conversationID: sessionID, status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: 0, stepCount: 8)

        let located = try AntigravityContextExporter.verifyIdleAndLocateTranscript(geminiRoot: root.path, sessionID: sessionID.uppercased())
        #expect(located.transcriptPath == transcript.resolvingSymlinksInPath().path)
        #expect(located.stepCount == 8)

        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let invocation = AgentResumeInvocation(executable: "/bin/agy", arguments: [], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": root.path])
        let exported = try await withDependencies {
            $0[AntigravityTranscriptClient.self] = .liveValue
        } operation: {
            try await core.exportHandoffHistory(sessionID: sessionID, projectPath: "/repo", invocation: invocation)
        }
        #expect(exported.pluginID == "antigravity")
        #expect(exported.items.map(\.kind) == [.userMessage, .fileChange, .commandExecution, .assistantMessage])
        #expect(exported.items[0].text == "Build handoff exporter")
        #expect(exported.items[1].filePaths == ["/repo/Exporter.swift"])
        #expect(exported.items[2].exitCode == 0)
        #expect(exported.items[3].text == "Exporter implemented and tested.")
        #expect(!exported.items.contains { $0.text.contains("Subagent") || $0.text.contains("ADDITIONAL_METADATA") || $0.text.contains("Injected hook") })

        // End-to-end build into Claude Code and portable agy -> agy fork.
        let built = try AgentHandoffBuilder.build(.init(
            sourcePluginID: exported.pluginID,
            targetPluginID: "claude-code",
            sourceWorkingDirectory: "/repo",
            targetWorkingDirectory: "/repo",
            items: exported.items,
            continuationPrompt: "Review and continue."
        ))
        #expect(built.selectedItems.count == 4)
        #expect(built.renderedByteCount <= built.effectiveByteBudget)
    }

    @Test("Rejects custom ANTIGRAVITY_APP_DATA_DIR and incomplete trailing JSONL")
    func rejectsCustomAppDataAndPartialTranscript() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let id = UUID().uuidString.lowercased()
        let invocation = AgentResumeInvocation(executable: "/bin/agy", arguments: [], configurationRoots: ["ANTIGRAVITY_APP_DATA_DIR": "/custom"])
        await #expect(throws: AgentHandoffExportError.self) {
            _ = try await core.exportHandoffHistory(sessionID: id, projectPath: "/repo", invocation: invocation)
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-partial-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("transcript.jsonl")
        try Data("{\"step_index\":0,\"type\":\"USER_INPUT\",\"source\":\"USER_EXPLICIT\",\"content\":\"Hi\"}".utf8).write(to: file)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.export(sessionID: id, filePath: file.path)
        }
    }

    @Test("Fails closed when summary DB or row is missing, step_count lags transcript, or symlinks escape root")
    func failClosedSummaryVerificationAndSymlinkContainment() async throws {
        let outer = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-sec-\(UUID().uuidString)")
        let root = outer.appendingPathComponent("gemini")
        let base = root.appendingPathComponent("antigravity-cli")
        let sessionID = UUID().uuidString.lowercased()
        let conversations = base.appendingPathComponent("conversations")
        let logs = base.appendingPathComponent("brain/\(sessionID)/.system_generated/logs")
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outer) }

        try createConversationDB(at: conversations.appendingPathComponent("\(sessionID).db"))
        let transcript = logs.appendingPathComponent("transcript.jsonl")
        try writeJSONL([
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Hello"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "World", "tool_calls": []],
        ], to: transcript)

        // 1. Missing conversation_summaries.db must fail closed.
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.verifyIdleAndLocateTranscript(geminiRoot: root.path, sessionID: sessionID)
        }

        // 2. Empty table (missing row / SQLITE_DONE) must fail closed.
        let summaryPath = base.appendingPathComponent("conversation_summaries.db").path
        try createSummaryDB(at: summaryPath, conversationID: nil)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.verifyIdleAndLocateTranscript(geminiRoot: root.path, sessionID: sessionID)
        }

        // 3. Stale step_count (< maxStepIndex + 1) must fail closed during core export.
        try FileManager.default.removeItem(atPath: summaryPath)
        try createSummaryDB(at: summaryPath, conversationID: sessionID, status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: 0, stepCount: 1)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let invocation = AgentResumeInvocation(executable: "/bin/agy", arguments: [], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": root.path])
        await #expect(throws: AgentHandoffExportError.self) {
            _ = try await withDependencies {
                $0[AntigravityTranscriptClient.self] = .liveValue
            } operation: {
                try await core.exportHandoffHistory(sessionID: sessionID, projectPath: "/repo", invocation: invocation)
            }
        }

        // 4. Symlinked brain/<id> escaping root must be rejected.
        try FileManager.default.removeItem(atPath: summaryPath)
        try createSummaryDB(at: summaryPath, conversationID: sessionID, status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: 0, stepCount: 2)
        let escapedBrain = outer.appendingPathComponent("escaped-brain")
        try FileManager.default.moveItem(at: base.appendingPathComponent("brain/\(sessionID)"), to: escapedBrain)
        try FileManager.default.createSymbolicLink(atPath: base.appendingPathComponent("brain/\(sessionID)").path, withDestinationPath: escapedBrain.path)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.verifyIdleAndLocateTranscript(geminiRoot: root.path, sessionID: sessionID)
        }

        // Restore brain dir and verify symlinked conversation_summaries.db escaping root is rejected.
        try FileManager.default.removeItem(at: base.appendingPathComponent("brain/\(sessionID)"))
        try FileManager.default.moveItem(at: escapedBrain, to: base.appendingPathComponent("brain/\(sessionID)"))
        let escapedSummary = outer.appendingPathComponent("escaped-summary.db")
        try FileManager.default.moveItem(atPath: summaryPath, toPath: escapedSummary.path)
        try FileManager.default.createSymbolicLink(atPath: summaryPath, withDestinationPath: escapedSummary.path)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.verifyIdleAndLocateTranscript(geminiRoot: root.path, sessionID: sessionID)
        }
    }

    @Test("Gates PLANNER_RESPONSE tool_calls on DONE, emits ERROR status, scopes fallback tool matching per turn, and rejects bad cursor")
    func plannerErrorGatingAndTurnScopedToolMatching() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-planner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID().uuidString.lowercased()
        let file = dir.appendingPathComponent("transcript.jsonl")
        try writeJSONL([
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Turn 1"],
            // ERROR planner response with tool_calls must emit .error and NOT claim fileChange.
            ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "ERROR", "content": "Model failed", "tool_calls": [
                ["id": "bad-edit", "name": "edit_file", "args": ["Path": "/repo/NeverEdited.swift"]],
            ]],
            // Pending command in Turn 1 left unresolved.
            ["step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [
                ["id": "t1-cmd", "name": "run_command", "args": ["CommandLine": "echo turn1"]],
            ]],
            // Turn 2 starts: fallback name-only TOOL_RESPONSE must NOT bind to Turn 1's pending command.
            ["step_index": 3, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Turn 2"],
            ["step_index": 4, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [
                ["id": "t2-cmd", "name": "run_command", "args": ["CommandLine": "echo turn2"]],
            ]],
            ["step_index": 5, "type": "TOOL_RESPONSE", "tool_name": "run_command", "exit_code": 0, "content": "turn2 output"],
            ["step_index": 6, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Turn 2 done", "tool_calls": []],
        ], to: file)

        let exported = try AntigravityContextExporter.export(sessionID: sessionID, filePath: file.path)
        #expect(exported.items.contains { $0.kind == .error && $0.text == "Model failed" })
        #expect(!exported.items.contains { $0.filePaths?.contains("/repo/NeverEdited.swift") == true })

        let t1Idx = try #require(exported.items.firstIndex { $0.id == "step-2-tool-0" })
        let t2UserIdx = try #require(exported.items.firstIndex { $0.text == "Turn 2" })
        let t2Cmd = try #require(exported.items.first { $0.id == "step-4-tool-0" })
        // Unresolved t1-cmd stays BEFORE Turn 2 and does NOT steal Turn 2's output.
        #expect(t1Idx < t2UserIdx)
        #expect(exported.items[t1Idx].status == "incomplete")
        #expect(t2Cmd.status == "completed" && t2Cmd.text.contains("turn2 output"))

        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.export(sessionID: sessionID, filePath: file.path, afterCursor: "bad-cursor")
        }
    }

    @Test("Recovers truncated_fields from transcript_full.jsonl, ignores thinking-only truncation, rejects symlinked full log, and annotates unrecovered truncation")
    func truncatedFieldsRecoveryAndAnnotation() throws {
        let outer = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-trunc-\(UUID().uuidString)")
        let logsDir = outer.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outer) }

        let sessionID = UUID().uuidString.lowercased()
        let compactFile = logsDir.appendingPathComponent("transcript.jsonl")
        let fullFile = logsDir.appendingPathComponent("transcript_full.jsonl")

        let compactRecords: [[String: Any]] = [
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nShort stub...\n</USER_REQUEST>", "truncated_fields": ["content"]],
            // Thinking-only truncation must NOT require full-log recovery.
            ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Thinking-only reply", "tool_calls": [], "truncated_fields": ["thinking"]],
            ["step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [["id": "cmd-1", "name": "run_command", "args": ["CommandLine": "echo stub"]]], "truncated_fields": ["tool_calls"]],
            ["step_index": 3, "type": "TOOL_RESPONSE", "tool_call_id": "cmd-1", "tool_name": "run_command", "exit_code": 0, "content": "out stub...", "truncated_fields": ["content"]],
            ["step_index": 4, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Final stub...", "tool_calls": [], "truncated_fields": ["content"]],
        ]
        let fullRecords: [[String: Any]] = [
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nComplete detailed user request body\n</USER_REQUEST>"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Thinking-only reply", "tool_calls": []],
            ["step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [["id": "cmd-1", "name": "run_command", "args": ["CommandLine": "swift test --filter FullRecovery"]]]],
            ["step_index": 3, "type": "TOOL_RESPONSE", "tool_call_id": "cmd-1", "tool_name": "run_command", "exit_code": 0, "content": "All 42 recovered tests passed."],
            ["step_index": 4, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Complete final assistant explanation without elision.", "tool_calls": []],
        ]
        try writeJSONL(compactRecords, to: compactFile)
        try writeJSONL(fullRecords, to: fullFile)

        // 1. Sibling transcript_full.jsonl restores every truncated exported field cleanly.
        let recovered = try AntigravityContextExporter.export(sessionID: sessionID, filePath: compactFile.path)
        #expect(recovered.omittedAtSource == 0)
        #expect(recovered.items[0].text == "Complete detailed user request body")
        #expect(recovered.items[1].text == "Thinking-only reply")
        #expect(recovered.items[2].text.contains("swift test --filter FullRecovery"))
        #expect(recovered.items[2].text.contains("All 42 recovered tests passed."))
        #expect(recovered.items[3].text == "Complete final assistant explanation without elision.")

        // 2. Mismatched step_index in transcript_full.jsonl is NOT trusted -> annotated as truncated + omittedAtSource > 0.
        var mismatchedFull = fullRecords
        mismatchedFull[0]["step_index"] = 999
        try writeJSONL(mismatchedFull, to: fullFile)
        let partial = try AntigravityContextExporter.export(sessionID: sessionID, filePath: compactFile.path)
        #expect(partial.omittedAtSource == 1)
        #expect(partial.items[0].text.contains("[truncated in source transcript]"))
        #expect(partial.items[0].status == "truncated")
        #expect(partial.items[3].text == "Complete final assistant explanation without elision.")

        // 3. Missing transcript_full.jsonl explicitly marks truncated items and reports omittedAtSource.
        try FileManager.default.removeItem(at: fullFile)
        let unrecovered = try AntigravityContextExporter.export(sessionID: sessionID, filePath: compactFile.path)
        #expect(unrecovered.omittedAtSource == 4)
        #expect(unrecovered.items[0].status == "truncated")
        #expect(unrecovered.items[0].text.contains("[truncated in source transcript]"))
        #expect(unrecovered.items[1].status == nil) // thinking-only truncation is not marked truncated

        // 4. Symlinked transcript_full.jsonl must fail closed.
        let escapedTarget = outer.appendingPathComponent("outside_full.jsonl")
        try writeJSONL(fullRecords, to: escapedTarget)
        try FileManager.default.createSymbolicLink(atPath: fullFile.path, withDestinationPath: escapedTarget.path)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AntigravityContextExporter.export(sessionID: sessionID, filePath: compactFile.path)
        }
    }

    @Test("Positional GENERIC tool responses without tool_name/call_id pair cleanly with multi-tool PLANNER_RESPONSE batches")
    func positionalGenericToolResponsePairing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-pos-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = "bbbbbbbb-1111-4111-8111-222222222222"
        let logsDir = dir.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcript = logsDir.appendingPathComponent("transcript.jsonl")

        // Mirrors actual agy 1.5.26 schema: PLANNER_RESPONSE tool_calls have only ["name", "args"],
        // and subsequent GENERIC records omit tool_name/call_id and pair positionally.
        let records: [[String: Any]] = [
            ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nInspect and patch App.swift\n</USER_REQUEST>"],
            [
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "tool_calls": [
                    ["name": "read_file", "args": ["Path": "/repo/App.swift"]],
                    ["name": "edit_file", "args": ["Path": "/repo/App.swift"]],
                    ["name": "run_command", "args": ["CommandLine": "swift test --filter AppTests"]],
                ],
            ],
            ["step_index": 2, "type": "GENERIC", "source": "MODEL", "status": "DONE", "content": "Showing lines 1-20 of 20"],
            ["step_index": 3, "type": "GENERIC", "source": "MODEL", "status": "DONE", "content": "Made 1 replacement in /repo/App.swift"],
            ["step_index": 4, "type": "GENERIC", "source": "MODEL", "status": "DONE", "content": "Created At: 2026-12-09T01:18:33+08:00\nCommand exited with code 0.\n\nCommand output:\nAll 3 tests passed."],
            ["step_index": 5, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Patched App.swift and verified tests.", "tool_calls": []],
        ]
        try writeJSONL(records, to: transcript)

        let exported = try AntigravityContextExporter.export(sessionID: sessionID, filePath: transcript.path)
        #expect(exported.items.count == 4)
        #expect(exported.items[0].kind == .userMessage)
        #expect(exported.items[1].kind == .fileChange)
        #expect(exported.items[1].filePaths == ["/repo/App.swift"])
        #expect(exported.items[1].status == "completed")
        #expect(exported.items[2].kind == .commandExecution)
        #expect(exported.items[2].exitCode == 0)
        #expect(exported.items[2].status == "completed")
        #expect(exported.items[2].text.contains("swift test --filter AppTests"))
        #expect(exported.items[2].text.contains("All 3 tests passed."))
        #expect(exported.items[3].kind == .assistantMessage)
    }
}
