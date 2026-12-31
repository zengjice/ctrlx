import ConcurrencyExtras
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import AntigravityPluginCore
@testable import ClaudeCodePluginCore
@testable import CodexPluginCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentChatIndexTests {
    final private class Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chat-index-\(UUID())", isDirectory: true)
        let instance: AgentWorkflowInstance
        var path: URL {
            folder.appendingPathComponent("transcript.jsonl")
        }

        var cache: URL {
            folder.appendingPathComponent("index", isDirectory: true)
        }

        var database: URL {
            cache.appendingPathComponent("test.sqlite")
        }

        var header: String {
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(instance.conversationID)\"}}\n"
        }

        var source: AgentChatSource {
            let location = AgentForkHistoryLocation(root: folder.path, filePath: path.path)
            switch instance.pluginID {
            case "claude-code": return ClaudeContextExporter.chatSource(sessionID: instance.conversationID, location: location)
            case "antigravity": return AntigravityContextExporter.chatSource(location: .init(transcriptPath: path.path, summaryDatabasePath: "", baseRootPath: folder.path))
            default: return CodexContextExporter.chatSource(sessionID: instance.conversationID, location: location)
            }
        }

        init(plugin: String = "codex") throws {
            self.instance = .init(
                hostID: UUID(),
                pluginID: plugin,
                processID: 123,
                processRuntimeID: "one",
                workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%1",
                conversationID: UUID().uuidString,
                displayName: "dev",
                workingDirectory: "/project",
                capabilities: .init(maximumInputBytes: 32_000),
                readiness: .ready
            )
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data((source.validateHeader == nil ? "" : header).utf8).write(to: path)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func append(_ data: Data, to url: URL? = nil) throws {
            let handle = try FileHandle(forWritingTo: url ?? path)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        }

        func append(_ text: String) throws {
            try append(Data(text.utf8))
        }

        func open() throws -> ChatIndexSession {
            try .init(source: source, database: AgentChatDatabase(url: database))
        }

        func load(_ session: ChatIndexSession, _ request: ChatIndexRequest = .init()) throws -> ChatIndexPage {
            for _ in 0..<500 {
                try session.advance(instance: instance)
                if !session.hasWork {
                    return try session.page(request, instance: instance, completion: nil)
                }
            }
            throw AgentWorkflowError("History scan did not converge.")
        }
    }

    private func message(_ input: String, role: String = "user") -> String {
        "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"\(role)\",\"content\":\"\(input)\"}}\n"
    }

    private func rollback(_ n: Int) -> String {
        "{\"type\":\"event_msg\",\"payload\":{\"type\":\"thread_rolled_back\",\"num_turns\":\(n)}}\n"
    }

    @Test(arguments: ["codex", "traex", "claude-code", "antigravity"])
    func nativeInputTimeSurvivesPagingAndReopeningTheIndex(plugin: String) throws {
        let f = try Fixture(plugin: plugin)
        let first: String
        switch plugin {
        case "claude-code":
            first = #"{"type":"user","uuid":"a","timestamp":"2026-12-14T05:30:00Z","message":{"role":"user","content":"first"}}"#
        case "antigravity":
            first = #"{"type":"USER_INPUT","step_index":0,"source":"USER_EXPLICIT","content":"first","created_at":"2026-12-14T05:30:00Z"}"#
        default:
            first = #"{"type":"response_item","timestamp":"2026-12-14T05:30:00Z","payload":{"type":"message","role":"user","content":"first"}}"#
        }
        try f.append(first + "\n")
        let page = try f.load(f.open())
        let id = try #require(page.messages.first?.id)
        #expect(page.inputDates[id] == AgentTurnActivity.parseTimestamp("2026-12-14T05:30:00Z"))
        #expect(try f.load(f.open()).inputDates == page.inputDates)
    }

    @Test(arguments: ["codex", "traex"])
    func appendHalfUTF8RestartAndIdleReuse(plugin: String) throws {
        let f = try Fixture(plugin: plugin)
        let reply = Data(message("你好", role: "assistant").utf8)
        let split = try #require(reply.firstIndex(of: 0xE4)) + 1
        try f.append(message("one"))
        try f.append(reply[..<split])
        let initial: UUID
        do {
            let index = try f.open()
            let first = try f.load(index)
            initial = try #require(first.messages.first?.id)
            #expect(first.messages.count == 1 && first.messages.first?.answer == nil)
            let cost = index.bytesRead
            _ = try f.load(index)
            #expect(index.bytesRead == cost)
            try f.append(reply[split..<(split + 1)])
            #expect(try f.load(index).messages.first?.answer == nil)
        }
        let reopened = try f.open()
        try f.append(reply[(split + 1)...])
        try f.append(message("two"))
        let latest = try f.load(reopened)
        #expect(latest.messages.map(\.text) == ["one", "two"])
        #expect(latest.messages.first?.answer == "你好" && latest.messages.first?.id == initial)
        #expect(reopened.parsed == 2)
        #expect(latest.issue == nil)
    }

    @Test(arguments: ["codex", "traex"])
    func appendedRepliesKeepOneTurnAndSeparateOnlyNativeMessages(plugin: String) throws {
        let f = try Fixture(plugin: plugin)
        try f.append(message("check") + message("正在检查🧪", role: "assistant"))
        let session = try f.open()
        let first = try #require(f.load(session).messages.first)
        #expect(first.answerSegmentStarts == nil)
        try f.append(message("第一段\\n\\n第二段", role: "assistant") + message("done", role: "assistant"))
        let latest = try f.load(session)
        let reply = try #require(latest.messages.first)
        #expect(latest.messages.count == 1 && reply.id == first.id)
        #expect(reply.answer == "正在检查🧪\n\n第一段\n\n第二段\n\ndone")
        #expect(reply.answerSegmentStarts == ["正在检查🧪\n\n".utf16.count, "正在检查🧪\n\n第一段\n\n第二段\n\n".utf16.count])
        #expect(reply.actions.map(\.id) == ["copy"])
        #expect(try f.load(f.open(), .init(detail: reply.id)).messages == [reply])
    }

    @Test
    func stablePagesAndTextReferenceWhileAppending() throws {
        let f = try Fixture()
        let answer = String(repeating: "long 内文", count: 3_000)
        for index in 0..<26 {
            try f.append(message("u\(index)") + message(index == 14 ? answer : "r\(index)", role: "assistant"))
        }
        let index = try f.open()
        let latest = try f.load(index)
        #expect(latest.messages.count == 12 && latest.hasEarlier)
        let cursor = try #require(latest.messages.first?.id)
        let ref = try #require(AgentChatHistory.bounded(latest.messages).references.first)
        try f.append(message("new"))
        let previous = try f.load(index, .init(before: cursor))
        #expect(previous.messages.map(\.text) == (2..<14).map { "u\($0)" })
        let detail = try f.load(index, .init(detail: ref.messageID))
        #expect(detail.messages.count == 1)
        let chunk = try AgentChatHistory.text(ref, offset: 0, messages: detail.messages)
        #expect(chunk.nextOffset != nil && answer.hasPrefix(chunk.text))
        try f.append(rollback(14))
        #expect(try f.load(index, .init(before: cursor)).invalidAnchor)
        let head = try f.load(index)
        #expect(head.messages.last?.text == "u12")
    }

    @Test
    func rollbackSpansUnindexedPrefixAndCompactionIsOnlyAnActivity() throws {
        let f = try Fixture()
        try f.append((0..<640).map { message("u\($0)") }.joined())
        try f.append(rollback(320) + message("after"))
        try f.append(#"{"type":"compacted","payload":{"replacement_history":[{"type":"message","role":"user","content":"archive"}]}}"# + "\n")
        try f.append(#"{"type":"compacted","payload":{"message":"summary"}}"# + "\n")
        let session = try f.open()
        try session.advance(instance: f.instance)
        #expect(session.hasWork)
        let generation = try #require(session.progress?.generation)
        try f.append(rollback(2) + message("final"))
        let page = try f.load(session)
        #expect(page.generation != generation)
        #expect(page.messages.suffix(2).map(\.text) == ["u318", "final"])
        #expect(page.issue == nil)
        try f.append(#"{"type":"compacted","payload":{"replacement_history":[{"type":"message","role":"user","content":"duplicate"}]}}"# + "\n")
        let next = try f.load(session)
        #expect(next.messages.last?.text == "final")
        #expect(next.messages.last?.activity.count == 1 && next.issue == nil)
    }

    @Test
    func malformedRecordIsolatesRepliesAndValidLaterTurnRemainsReadable() throws {
        let f = try Fixture()
        try f.append(message("before") + "{\n" + message("unowned", role: "assistant") + message("after") + message("safe", role: "assistant"))
        let result = try f.load(f.open())
        #expect(result.issue != nil)
        #expect(result.messages.first?.answer == nil)
        #expect(result.messages.last?.answer == "safe")
    }

    @Test
    func replacementSameSizeRewriteAndWrongHeaderDiscardOldPage() throws {
        let f = try Fixture()
        try f.append(message("old"))
        let session = try f.open()
        let previous = try f.load(session)
        let replacement = Data((f.header + message("new")).utf8)
        try replacement.write(to: f.path)
        let changed = try f.load(session)
        #expect(changed.messages.first?.text == "new")
        #expect(changed.generation != previous.generation)
        try replacement.write(to: f.path, options: .atomic)
        #expect(try f.load(session).generation != changed.generation)
        try Data(f.header.replacingOccurrences(of: f.instance.conversationID, with: UUID().uuidString).utf8).write(to: f.path)
        #expect(throws: AgentChatSourceError.self) { try f.load(session) }
    }

    @Test
    func largeTailSparsePrefixAndToolDeduplication() throws {
        let f = try Fixture()
        let file = try FileHandle(forWritingTo: f.path)
        try file.seek(toOffset: 3 * 1_024 * 1_024 * 1_024)
        try file.write(contentsOf: Data(("\n" + message("recent")).utf8))
        try file.close()
        try f.append(#"{"type":"response_item","payload":{"type":"function_call","call_id":"a","name":"exec_command","arguments":"{\"cmd\":\"ls\"}"}}"# + "\n")
        try f.append(#"{"type":"response_item","payload":{"type":"function_call_output","call_id":"a","output":"sample"}}"# + "\n")
        try f.append(#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"a","command":"ls","output":"sample"}}}"# + "\n")
        let session = try f.open()
        try session.advance(instance: f.instance)
        let page = try session.page(.init(), instance: f.instance, completion: nil)
        #expect(page.messages.last?.text == "recent")
        #expect(page.messages.last?.activity.count == 1)
        #expect(session.bytesRead < 4 * 1_024 * 1_024 && page.hasEarlier)
    }

    @Test
    func claudeMixedToolResultBelongsToPriorInputAcrossPagesAndDetails() throws {
        let f = try Fixture(plugin: "claude-code")
        try f.append("""
        {"type":"user","uuid":"u1","message":{"role":"user","content":"first task"}}
        {"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"tool_use","id":"bash1","name":"Bash","input":{"command":"printf result"}}]}}

        """)
        let session = try f.open()
        let first = try #require(try f.load(session).messages.first)
        #expect(first.activity == ["Command: printf result"])
        try f.append("""
        {"type":"user","uuid":"u2","parentUuid":"a1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"bash1","content":"previous tool output","is_error":false},{"type":"tool_result","tool_use_id":"unknown","content":"unrelated"},{"type":"text","text":"next task"}]}}
        {"type":"assistant","uuid":"a2","parentUuid":"u2","message":{"role":"assistant","content":[{"type":"text","text":"next reply"}]}}

        """)
        let page = try f.load(session)
        let next = try #require(page.messages.last)
        let expected = ["Command: printf result\nExit code: 0\nprevious tool output"]
        #expect(page.messages.map(\.text) == ["first task", "next task"])
        #expect(page.messages.first?.activity == expected)
        #expect(next.activity.isEmpty && next.answer == "next reply")
        for request in [ChatIndexRequest(before: next.id), ChatIndexRequest(detail: first.id)] {
            let prior = try f.load(session, request)
            #expect(prior.messages.map(\.id) == [first.id])
            #expect(prior.messages.first?.activity == expected)
            #expect(prior.messages.first?.answer == nil)
        }
        #expect(try f.load(session, .init(detail: next.id)).messages == [next])
    }

    @Test
    func claudeExitStatusUsesTheToolErrorFlagBeforeStdout() throws {
        let f = try Fixture(plugin: "claude-code")
        try f.append("""
        {"type":"user","uuid":"u","message":{"role":"user","content":"task"}}
        {"type":"assistant","uuid":"a","parentUuid":"u","message":{"role":"assistant","content":[{"type":"tool_use","id":"1","name":"Bash","input":{"command":"echo"}},{"type":"tool_use","id":"2","name":"Bash","input":{"command":"build"}},{"type":"tool_use","id":"3","name":"Bash","input":{"command":"test"}}]}}
        {"type":"user","uuid":"r","parentUuid":"a","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"1","is_error":false,"content":"Printed exit code: 1 successfully"},{"type":"tool_result","tool_use_id":"2","is_error":true,"content":"Exited with code 17"},{"type":"tool_result","tool_use_id":"3","is_error":true,"content":"failed"}]}}

        """)
        let page = try f.load(f.open())
        #expect(page.messages.count == 1)
        #expect(page.messages.first?.activity == [
            "Command: echo\nExit code: 0\nPrinted exit code: 1 successfully",
            "Command: build\nExit code: 17\nExited with code 17",
            "Command: test\nExit code: 1\nfailed",
        ])
    }

    @Test
    func antigravityStandaloneErrorsRespectTurnBoundariesAndRecoverTruncation() throws {
        let f = try Fixture(plugin: "antigravity")
        try f.append("""
        {"type":"USER_INPUT","step_index":0,"source":"USER_EXPLICIT","content":"first"}
        {"type":"ERROR","step_index":1,"error":"model failed","content":"fallback"}
        {"type":"USER_INPUT","step_index":2,"source":"USER_IMPLICIT","content":"private"}
        {"type":"ERROR","step_index":3,"error":"hidden"}
        {"type":"USER_INPUT","step_index":4,"source":"USER_EXPLICIT","content":"second"}
        {"type":"ERROR","step_index":5,"content":"network failed"}
        {"type":"USER_INPUT","step_index":6,"source":"USER_EXPLICIT","content":"third"}
        {"type":"PLANNER_RESPONSE","step_index":7,"status":"ERROR","content":"planner failed"}

        """)
        let session = try f.open()
        let page = try f.load(session)
        #expect(page.messages.map(\.issue) == ["model failed", "network failed", "planner failed"])
        #expect(page.issue == nil)
        try f.append("""
        {"type":"USER_INPUT","step_index":8,"source":"USER_EXPLICIT","content":"fourth"}
        {"type":"ERROR","step_index":9,"error":"cut","truncated_fields":["error"]}

        """)
        let partial = try f.load(session)
        #expect(partial.messages.last?.issue == "cut" && partial.issue != nil)
        let full = f.folder.appendingPathComponent("transcript_full.jsonl")
        try Data((#"{"type":"ERROR","step_index":9,"error":"complete failure"}"# + "\n").utf8).write(to: full)
        let recovered = try f.load(session)
        #expect(recovered.messages.last?.issue == "complete failure" && recovered.issue == nil)
    }

    @Test
    func oldIndexThatSkippedAntigravityErrorsIsRebuiltOnReopen() async throws {
        let f = try Fixture(plugin: "antigravity")
        try f.append("""
        {"type":"USER_INPUT","step_index":0,"source":"USER_EXPLICIT","content":"task"}
        {"type":"ERROR","step_index":1,"error":"model failed"}

        """)
        let index = AgentChatIndex(directory: f.cache)
        let source = f.source
        let old = AgentChatSource(path: source.path, root: source.root) { data in
            guard let record = try source.project(data), record.input != nil else { return nil }
            return record
        }
        let before = try await index.page(.init(), instance: f.instance, completion: nil) { old }
        #expect(before.messages.count == 1 && before.messages.first?.issue == nil)
        await index.stop()
        let after = try await index.page(.init(), instance: f.instance, completion: nil) { source }
        #expect(after.generation != before.generation)
        #expect(after.messages.first?.issue == "model failed")
        await index.stop()
        let warm = try await index.page(.init(), instance: f.instance, completion: nil) { source }
        #expect(warm.generation == after.generation && warm.messages == after.messages)
        await index.stop()
    }

    @Test
    func activeClaudeAncestrySurvivesForkAndExcludesHiddenBlocks() throws {
        let f = try Fixture(plugin: "claude-code")
        try f.append("""
        {"type":"user","uuid":"a","message":{"role":"user","content":"original"}}
        {"type":"assistant","uuid":"b","parentUuid":"a","message":{"content":[{"type":"text","text":"abandoned"}]}}
        {"type":"assistant","uuid":"c","parentUuid":"a","message":{"content":[{"type":"thinking","thinking":"private"},{"type":"text","text":"active"}]}}
        {"type":"user","isSidechain":true,"uuid":"side","message":{"content":"subagent"}}
        {"type":"system","uuid":"detached"}

        """)
        let session = try f.open()
        let page = try f.load(session)
        #expect(page.messages.count == 1 && page.messages.first?.answer == "active")
        try f.append(#"{"type":"assistant","uuid":"d","parentUuid":"b","message":{"content":[{"type":"text","text":"new"},{"type":"text","text":"same reply"}]}}"# + "\n")
        let next = try f.load(session)
        #expect(next.messages.first?.answer == "abandoned\n\nnew\n\nsame reply")
        #expect(next.messages.first?.answerSegmentStarts == ["abandoned\n\n".utf16.count])
    }

    @Test
    func antigravityRecoveryAndExplicitTurnBoundaries() throws {
        let f = try Fixture(plugin: "antigravity")
        try f.append("""
        {"type":"USER_INPUT","step_index":0,"source":"USER_EXPLICIT","content":"question"}
        {"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","content":"cut","truncated_fields":["content"]}
        {"type":"USER_INPUT","step_index":2,"source":"USER_IMPLICIT","content":"hidden"}
        {"type":"PLANNER_RESPONSE","step_index":3,"status":"DONE","content":"hidden response"}

        """)
        let full = f.folder.appendingPathComponent("transcript_full.jsonl")
        try Data((#"{"type":"PLANNER_RESPONSE","step_index":1,"status":"DONE","content":"complete"}"# + "\n").utf8).write(to: full)
        let session = try f.open()
        let page = try f.load(session)
        #expect(page.messages.count == 1 && page.messages.first?.answer == "complete")
        #expect(page.issue == nil)
        try f.append("""
        {"type":"USER_INPUT","step_index":4,"source":"USER_EXPLICIT","content":"next"}
        {"type":"PLANNER_RESPONSE","step_index":5,"status":"DONE","content":"progress"}
        {"type":"PLANNER_RESPONSE","step_index":6,"status":"DONE","content":"final"}

        """)
        let next = try #require(f.load(session).messages.last)
        #expect(next.text == "next" && next.answer == "progress\n\nfinal")
        #expect(next.answerSegmentStarts == ["progress\n\n".utf16.count])
    }

    @Test
    func antigravityRecoveredPromptAnchorsLedgerPagesAndDetails() throws {
        let f = try Fixture(plugin: "antigravity")
        let id = UUID()
        let prompt = "complete question [CtrlX message: \(id.uuidString)]"
        try f.append("""
        {"type":"USER_INPUT","step_index":0,"source":"USER_EXPLICIT","content":"earlier"}
        {"type":"USER_INPUT","step_index":1,"source":"USER_EXPLICIT","content":"cut","truncated_fields":["content"]}
        {"type":"PLANNER_RESPONSE","step_index":2,"status":"DONE","content":"answer"}

        """)
        let full = f.folder.appendingPathComponent("transcript_full.jsonl")
        try Data("""
        {"type":"USER_INPUT","step_index":1,"source":"USER_EXPLICIT","content":"\(prompt)"}

        """.utf8).write(to: full)
        let session = try f.open()
        let page = try f.load(session)
        #expect(AgentChatHistory.bindings(in: page.messages).first?.id == id)
        #expect(try f.load(session, .init(before: id, prompt: prompt)).messages.map(\.text) == ["earlier"])
        #expect(try f.load(session, .init(detail: id, prompt: prompt)).messages.first?.answer == "answer")
        try FileManager.default.removeItem(at: full)
        #expect(try f.load(session, .init(before: id, prompt: prompt)).invalidAnchor)
    }

    @Test
    func concurrentReadersShareSourceAndClearPreservesNativeTranscript() async throws {
        let f = try Fixture()
        try f.append(message("one"))
        let source = f.source, instance = f.instance
        let calls = LockIsolated(0)
        let service = AgentChatIndex(directory: f.cache, lifetime: .milliseconds(500))
        #expect(try await service.diskBytes() == 0 && !service.isWatching)
        let locate: AgentChatIndex.Locate = {
            calls.withValue { $0 += 1 }
            try await Task.sleep(for: .milliseconds(10))
            return source
        }
        async let first = service.page(.init(), instance: instance, completion: nil, locate: locate)
        async let second = service.page(.init(), instance: instance, completion: nil, locate: locate)
        let pages = try await (first, second)
        #expect(pages.0.messages == pages.1.messages && calls.value == 1)
        #expect(try await service.diskBytes() > 0)
        try f.append(message("two"))
        await service.wake(plugin: instance.pluginID, conversation: instance.conversationID)
        await service.wake(plugin: instance.pluginID, conversation: instance.conversationID)
        try await Task.sleep(for: .milliseconds(220))
        #expect(service.revision(for: instance) != pages.0.revision)
        let page = try await service.page(.init(), instance: instance, completion: nil, locate: locate)
        #expect(page.messages.map(\.text) == ["one", "two"])
        try await Task.sleep(for: .milliseconds(800))
        #expect(!service.isWatching)
        try await service.clear()
        #expect(try await service.diskBytes() == 0)
        #expect(try String(contentsOf: f.path, encoding: .utf8) == f.header + message("one") + message("two"))
    }

    @Test
    func noHistoryFromReplacedBindingsAndPartialRefreshKeepsVisibleMessages() throws {
        let f = try Fixture()
        var previous = AgentChatSnapshot(hostID: f.instance.hostID, instance: f.instance)
        previous.messages = [.init(id: UUID(), text: "readable", answer: "old", pending: false)]
        previous.historyGeneration = UUID()
        var state = AgentChatSnapshot(hostID: f.instance.hostID, instance: f.instance)
        state.historySyncing = true
        state.messages = [.init(id: UUID(), text: "pending", answer: nil, pending: true)]
        var other = state
        other.historyGeneration = UUID()
        other.preserveHistoryIfNeeded(from: previous)
        #expect(other.messages.count == 1)
        var onlyPending = state
        onlyPending.historySyncing = nil
        onlyPending.preserveHistoryIfNeeded(from: previous)
        #expect(onlyPending.messages.map(\.text) == ["readable", "pending"])
        #expect(onlyPending.historySyncing == true)
        var fullPage = previous
        fullPage.messages = (0..<AgentChatWire.pageSize).map { .init(id: UUID(), text: String($0), answer: nil, pending: false) }
        var merged = state
        merged.preserveHistoryIfNeeded(from: fullPage)
        #expect(merged.olderPageBeforeID == fullPage.messages[1].id)
        state.preserveHistoryIfNeeded(from: previous)
        #expect(state.messages.map(\.text) == ["readable", "pending"])
        let old = try JSONDecoder().decode(AgentChatSnapshot.self, from: JSONEncoder().encode(previous))
        #expect(old.historyRevision == nil && old.historySyncing == nil)
    }
}

extension AgentChatIndexTests {
    /// Opt in with a read-only, frozen rollout. Keep native text and IDs out
    /// of test logs and store only the disposable index in the fixture folder.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CTRLX_CHAT_INDEX_REPLAY"] != nil))
    func replayFrozenRollouts() throws {
        let files = try #require(ProcessInfo.processInfo.environment["CTRLX_CHAT_INDEX_REPLAY"])
        for path in files.components(separatedBy: ":") {
            let url = URL(fileURLWithPath: path)
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            let header = try #require(try input.read(upToCount: 262_144)?.split(separator: 10).first)
            let json = try #require(try JSONSerialization.jsonObject(with: header) as? [String: Any])
            let id = try #require((json["payload"] as? [String: Any])?["id"] as? String)
            let source = CodexContextExporter.chatSource(sessionID: id, location: .init(root: url.deletingLastPathComponent().path, filePath: path))
            let f = try Fixture()
            var instance = f.instance
            instance.conversationID = id
            let start = ContinuousClock.now
            let index = try ChatIndexSession(source: source, database: AgentChatDatabase(url: f.database))
            for _ in 0..<1_000 {
                try index.advance(instance: instance)
                let page = try index.page(.init(), instance: instance, completion: nil)
                if !page.messages.isEmpty {
                    print("Frozen rollout first page: \(ContinuousClock.now - start), bytes read \(index.bytesRead), rows \(page.messages.count)")
                    break
                }
                if !index.hasWork {
                    break
                }
            }
            let first = try index.page(.init(), instance: instance, completion: nil)
            #expect(!first.messages.isEmpty)
            #expect(first.issue == nil)
            let warm = ContinuousClock.now
            let again = try ChatIndexSession(source: source, database: AgentChatDatabase(url: f.database))
            try again.advance(instance: instance, backfill: false)
            let restored = try again.page(.init(), instance: instance, completion: nil)
            print("Frozen rollout reopen: \(ContinuousClock.now - warm), bytes read \(again.bytesRead)")
            #expect(first.messages.map(\.id) == restored.messages.map(\.id))
        }
    }
}

extension AgentChatIndexTests {
    @Test
    func reopeningReadOnlyHistoryRefreshesCacheAge() throws {
        let f = try Fixture()
        try f.append(message("old"))
        _ = try f.load(f.open())
        let yesterday = Date.now.addingTimeInterval(-86_400)
        try FileManager.default.setAttributes([.modificationDate: yesterday], ofItemAtPath: f.database.path)
        let page = try f.load(f.open())
        #expect(page.messages.first?.text == "old")
        let modified = try #require(try f.database.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        #expect(modified > yesterday.addingTimeInterval(3_600))
    }

    @Test
    func cachePressurePausesOlderPagesButKeepsLiveAppends() throws {
        let f = try Fixture()
        try f.append((0..<600).map { message("u\($0)") }.joined())
        let index = try f.open()
        try index.database.run("PRAGMA max_page_count=384")
        let page = try f.load(index)
        #expect(!index.allowsBackfill && !index.hasWork)
        #expect(!page.syncing && page.issue != nil)
        #expect(page.messages.last?.text == "u599")
        let boundary = try #require(index.progress?.main.low)
        #expect(boundary > 0)
        try f.append(message("new") + message("answer", role: "assistant"))
        let updated = try f.load(index)
        #expect(updated.messages.last?.text == "new")
        #expect(updated.messages.last?.answer == "answer")
        #expect(index.progress?.main.low == boundary)
    }

    @Test
    func longCompactionCrossesBlocksAndAPartialAppendIsNeverReplayed() throws {
        let f = try Fixture()
        try f.append(message("retained"))
        let head = #"{"type":"compacted","payload":{"replacement_history":[{"content":[{"type":"input_image","image_url":"data:image/png;base64,"#
        let tail = #""}]}]}}"# + "\n"
        try f.append(head + String(repeating: "x", count: 5 * 1_024 * 1_024) + tail)
        let index = try f.open()
        let page = try f.load(index)
        #expect(page.messages.first?.text == "retained" && page.issue == nil)
        #expect(page.messages.first?.activity.count == 1)
        try f.append(head + String(repeating: "y", count: 3 * 1_024 * 1_024))
        try index.advance(instance: f.instance)
        #expect(try index.page(.init(), instance: f.instance, completion: nil).syncing)
        let partial = try f.load(index)
        #expect(partial.messages == page.messages && !partial.syncing)
        let bytes = index.bytesRead
        _ = try f.load(index)
        #expect(index.bytesRead == bytes)
        try f.append(tail + message("next"))
        let next = try f.load(index)
        #expect(next.messages.first?.activity.count == 2)
        #expect(next.messages.map(\.text) == ["retained", "next"] && next.issue == nil)
        let stored = try Data(contentsOf: f.database)
        #expect(stored.count < 256 * 1_024)
        #expect(stored.range(of: Data(String(repeating: "y", count: 128).utf8)) == nil)
    }

    @Test
    func ledgerAnchorRequiresPromptAndActivityDoesNotPersistArbitraryResults() throws {
        let f = try Fixture()
        let id = UUID()
        let prompt = "second [CtrlX message: \(id.uuidString)]"
        try f.append(message("first") + message(prompt))
        try f.append(#"{"type":"response_item","payload":{"type":"function_call_output","call_id":"unknown","output":"never-persist-this-value"}}"# + "\n")
        try f.append(#"{"type":"response_item","payload":{"type":"reasoning","text":"private-thoughts"}}"# + "\n")
        let index = try f.open()
        let page = try f.load(index)
        #expect(AgentChatHistory.bindings(in: page.messages).first?.id == id)
        #expect(try f.load(index, .init(before: id, prompt: "other")).invalidAnchor)
        #expect(try f.load(index, .init(before: id, prompt: prompt)).messages.map(\.text) == ["first"])
        let stored = try Data(contentsOf: f.database)
        #expect(stored.range(of: Data("never-persist-this-value".utf8)) == nil)
        #expect(stored.range(of: Data("private-thoughts".utf8)) == nil)
    }

    @Test
    func transactionRollbackAndCorruptCacheFallBackWithoutTouchingSource() async throws {
        let f = try Fixture()
        try f.append(message("safe"))
        let data = try Data(contentsOf: f.path)
        do {
            let db = try AgentChatDatabase(url: f.folder.appendingPathComponent("transaction/test.sqlite"))
            #expect(throws: AgentChatSourceError.self) {
                try db.transaction {
                    try db.run("INSERT INTO checkpoint VALUES(1,?)", [.blob(Data("corrupt".utf8))])
                    throw AgentChatSourceError.malformed
                }
            }
            #expect(try db.number("SELECT count(*) FROM checkpoint") == 0)
        }
        let source = f.source
        let index = AgentChatIndex(directory: f.cache)
        let first = try await index.page(.init(), instance: f.instance, completion: nil) { source }
        await index.stop()
        #expect(first.issue == nil && first.messages.map(\.text) == ["safe"])
        let databases = try FileManager.default.contentsOfDirectory(at: f.cache, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "sqlite" }
        try #require(databases.count == 1)
        let url = databases[0]
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        try Data("invalid sqlite".utf8).write(to: url)
        let fallback = try await index.page(.init(), instance: f.instance, completion: nil) { source }
        #expect(fallback.messages.map(\.text) == first.messages.map(\.text) && fallback.issue != nil)
        await index.stop()
        let rebuilt = try await index.page(.init(), instance: f.instance, completion: nil) { source }
        #expect(rebuilt.issue == nil && rebuilt.messages.first?.text == "safe")
        await index.stop()
        #expect(try Data(contentsOf: f.path) == data)
    }

    @Test
    func symlinkAndDeletedSourceCannotReturnCachedContent() async throws {
        let f = try Fixture()
        try f.append(message("private"))
        let source = f.source
        let index = AgentChatIndex(directory: f.cache)
        _ = try await index.page(.init(), instance: f.instance, completion: nil) { source }
        let moved = f.folder.appendingPathComponent("renamed")
        try FileManager.default.moveItem(at: f.path, to: moved)
        try FileManager.default.createSymbolicLink(at: f.path, withDestinationURL: moved)
        await #expect(throws: AgentChatSourceError.self) {
            try await index.page(.init(), instance: f.instance, completion: nil) { source }
        }
        try FileManager.default.removeItem(at: f.path)
        await #expect(throws: CocoaError.self) {
            try await index.page(.init(), instance: f.instance, completion: nil) { source }
        }
        #expect(try await index.diskBytes() == 0)
        await index.stop()
    }
}

extension AgentChatIndexTests {
    @Test
    func unrelatedBackfillKeepsTheVerifiedTail() throws {
        let f = try Fixture()
        try f.append((0..<900).map { message("message-\($0)") }.joined())
        let session = try f.open()
        // Each reverse batch covers at most 256 records.
        while session.parsed < AgentChatWire.pageSize + 1, session.hasWork {
            try session.advance(instance: f.instance)
        }
        let first = try session.page(.init(), instance: f.instance, completion: nil)
        let token = try #require(first.pageID)
        let low = try #require(session.progress?.main.low)
        try session.advance(instance: f.instance)
        let nextLow = try #require(session.progress?.main.low)
        #expect(nextLow < low && nextLow > 0)
        let cost = session.bytesRead
        let next = try session.page(.init(), instance: f.instance, completion: nil)
        #expect(next.pageID == token && next.messages == first.messages)
        #expect(session.bytesRead == cost)
        let complete = try f.load(session)
        #expect(complete.messages == first.messages && complete.pageID != token)
    }

    @Test
    func unchangedPageSkipsProjectionAndLedgerChangesInvalidateIt() async throws {
        let f = try Fixture()
        try f.append(message("hello") + message("done", role: "assistant"))
        let session = try f.open()
        let first = try f.load(session)
        let id = try #require(first.pageID)
        let cost = session.bytesRead
        var again = try f.load(session)
        let againOmitted = again.omitIfKnown(id)
        #expect(againOmitted)
        #expect(again.unchanged && again.messages.isEmpty && session.bytesRead == cost)
        #expect(try f.load(session).messages == first.messages)
        let store = AgentMessageStore(directory: f.folder.appendingPathComponent("messages"))
        let saved = AgentMessage(instance: f.instance, text: "another message")
        try await store.insert(saved)
        let revision = try #require(await store.chatRevision(for: saved.agentID))
        let query = ChatIndexRequest(ledgerRevision: revision)
        var pending = try f.load(session, query)
        let pendingOmitted = pending.omitIfKnown(id)
        #expect(!pendingOmitted)
        try await store.update(saved.id) { $0.status = .cancelled }
        let next = try #require(await store.chatRevision(for: saved.agentID))
        #expect(next != revision)
        let changed = try f.load(session, .init(ledgerRevision: next))
        #expect(changed.pageID != pending.pageID)
        try f.append(message("new"))
        var updated = try f.load(session, .init(ledgerRevision: next))
        let updatedOmitted = updated.omitIfKnown(changed.pageID)
        #expect(!updatedOmitted)
        #expect(updated.messages.last?.text == "new")
        var busy = f.instance
        busy.readiness = .busy
        let inProgress = try session.page(.init(ledgerRevision: next), instance: busy, completion: nil)
        #expect(inProgress.pageID != updated.pageID)
        #expect(inProgress.messages.last?.pending == true)
    }

    @Test
    func historyPageTokenNeverFollowsAnAnchorOrReplacement() throws {
        let f = try Fixture()
        for i in 0..<15 {
            try f.append(message("message-\(i)"))
        }
        let session = try f.open()
        let latest = try f.load(session)
        let cursor = try #require(latest.messages.first?.id)
        var older = try f.load(session, .init(before: cursor))
        let olderOmitted = older.omitIfKnown(latest.pageID)
        #expect(!olderOmitted && older.messages.count == 3)
        var replacement = f.instance
        replacement.workingDirectory = "/other"
        let moved = try session.page(.init(before: cursor), instance: replacement, completion: nil)
        #expect(moved.pageID != older.pageID)
        try f.append(rollback(15) + message("fresh"))
        var newPage = try f.load(session)
        let newPageOmitted = newPage.omitIfKnown(latest.pageID)
        #expect(!newPageOmitted && newPage.messages.map(\.text) == ["fresh"])
    }
}
