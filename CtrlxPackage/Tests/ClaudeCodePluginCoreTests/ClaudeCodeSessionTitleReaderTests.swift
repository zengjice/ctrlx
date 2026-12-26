import CtrlxPluginProtocol
import Foundation
import Testing
@testable import ClaudeCodePluginCore

@Suite("Claude Code Session Title Reader")
struct ClaudeCodeSessionTitleReaderTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-title-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Prioritizes custom-title > ai-title > summary, respects clear, ignores oversized lines & firstPrompt")
    func jsonlPriorityClearAndOversizedLines() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectPath = "/Users/dev/demo"
        let encoded = ClaudeCodeSessionTitleCache.encodeProjectPath(projectPath)
        let projectDir = root.appendingPathComponent("projects/\(encoded)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let sid = UUID().uuidString.lowercased()
        let jsonl = projectDir.appendingPathComponent("\(sid).jsonl")
        let cache = ClaudeCodeSessionTitleCache()

        let hugePayload = String(repeating: "x", count: 80_000)
        try [
            #"{"type":"user","sessionId":"\#(sid)","message":{"content":"Raw user prompt must be ignored"}}"#,
            #"{"type":"tool_result","sessionId":"\#(sid)","content":"\#(hugePayload)"}"#,
            #"{corrupted json line"#,
            #"{"type":"summary","sessionId":"\#(sid)","summary":"Initial Summary"}"#,
            #"{"type":"ai-title","sessionId":"\#(sid)","aiTitle":"AI Generated Title"}"#,
        ].joined(separator: "\n").write(to: jsonl, atomically: true, encoding: .utf8)

        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == "AI Generated Title")
        #expect(await cache.metrics().jsonlReads == 1)

        // Stat cache hit on unchanged file.
        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == "AI Generated Title")
        #expect(await cache.metrics().jsonlReads == 1)

        // Appending custom-title overrides ai-title.
        try [
            #"{"type":"summary","sessionId":"\#(sid)","summary":"Initial Summary"}"#,
            #"{"type":"ai-title","sessionId":"\#(sid)","aiTitle":"AI Generated Title"}"#,
            #"{"type":"custom-title","sessionId":"\#(sid)","customTitle":"Manual Rename"}"#,
        ].joined(separator: "\n").write(to: jsonl, atomically: true, encoding: .utf8)
        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == "Manual Rename")
        #expect(await cache.metrics().jsonlReads == 2)

        // Explicitly clearing custom-title returns nil (does not fall back to ai-title/sessions-index).
        try #"{"entries":[{"sessionId":"\#(sid)","summary":"Index Fallback","firstPrompt":"Prompt"}]}"#
            .write(to: projectDir.appendingPathComponent("sessions-index.json"), atomically: true, encoding: .utf8)
        try [
            #"{"type":"ai-title","sessionId":"\#(sid)","aiTitle":"AI Generated Title"}"#,
            #"{"type":"custom-title","sessionId":"\#(sid)","customTitle":""}"#,
        ].joined(separator: "\n").write(to: jsonl, atomically: true, encoding: .utf8)
        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == nil)
    }

    @Test("Falls back to sessions-index.json summary/customTitle, never firstPrompt, excludes sidechains")
    func sessionsIndexFallbackAndSidechainExclusion() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectPath = "/Users/dev/app"
        let encoded = ClaudeCodeSessionTitleCache.encodeProjectPath(projectPath)
        let projectDir = root.appendingPathComponent("projects/\(encoded)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let summaryID = UUID().uuidString.lowercased()
        let promptOnlyID = UUID().uuidString.lowercased()
        let sidechainID = UUID().uuidString.lowercased()
        let cache = ClaudeCodeSessionTitleCache()

        try #"{"type":"user","sessionId":"\#(summaryID)","isSidechain":false}"#
            .write(to: projectDir.appendingPathComponent("\(summaryID).jsonl"), atomically: true, encoding: .utf8)
        try #"{"type":"user","sessionId":"\#(sidechainID)","isSidechain":true,"summary":"Subagent Summary"}"#
            .write(to: projectDir.appendingPathComponent("\(sidechainID).jsonl"), atomically: true, encoding: .utf8)

        let indexJSON = """
        {
          "entries": [
            {"sessionId":"\(summaryID)","summary":"Indexed Summary","firstPrompt":"Do not use","isSidechain":false},
            {"sessionId":"\(promptOnlyID)","firstPrompt":"Only First Prompt","isSidechain":false},
            {"sessionId":"\(sidechainID)","summary":"Sidechain Index Summary","isSidechain":true}
          ]
        }
        """
        try indexJSON.write(to: projectDir.appendingPathComponent("sessions-index.json"), atomically: true, encoding: .utf8)

        #expect(await cache.title(configRoot: root.path, sessionID: summaryID, projectPath: projectPath) == "Indexed Summary")
        #expect(await cache.title(configRoot: root.path, sessionID: promptOnlyID, projectPath: projectPath) == nil)
        #expect(await cache.title(configRoot: root.path, sessionID: sidechainID, projectPath: projectPath) == nil)
    }

    @Test("Cross-account isolation with identical sessionID; nil invocation fails closed")
    func crossAccountIsolation() async throws {
        let rootA = try makeTempDir()
        let rootB = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let sid = UUID().uuidString.lowercased()
        let projectPath = "/Users/dev/shared"
        let encoded = ClaudeCodeSessionTitleCache.encodeProjectPath(projectPath)
        for (root, title) in [(rootA, "Claude Account A"), (rootB, "Claude Account B")] {
            let dir = root.appendingPathComponent("projects/\(encoded)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try #"{"type":"custom-title","sessionId":"\#(sid)","customTitle":"\#(title)"}"#
                .write(to: dir.appendingPathComponent("\(sid).jsonl"), atomically: true, encoding: .utf8)
        }

        let core = ClaudeCodePluginCore()
        let invA = AgentResumeInvocation(executable: "/usr/bin/claude", arguments: [], configurationRoots: ["CLAUDE_CONFIG_DIR": rootA.path])
        let invB = AgentResumeInvocation(executable: "/usr/bin/claude", arguments: [], configurationRoots: ["CLAUDE_CONFIG_DIR": rootB.path])

        #expect(await core.nativeSessionTitle(for: .init(sessionID: sid, projectPath: projectPath, invocation: invA)) == "Claude Account A")
        #expect(await core.nativeSessionTitle(for: .init(sessionID: sid, projectPath: projectPath, invocation: invB)) == "Claude Account B")
        #expect(await core.nativeSessionTitle(for: .init(sessionID: sid, projectPath: projectPath, invocation: nil)) == nil)
    }

    @Test("R8: Incremental append scanning reads only delta bytes while handling partial trailing lines, clears, and atomic rewrites")
    func incrementalAppendScanning() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectPath = "/Users/dev/large"
        let encoded = ClaudeCodeSessionTitleCache.encodeProjectPath(projectPath)
        let projectDir = root.appendingPathComponent("projects/\(encoded)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let sid = UUID().uuidString.lowercased()
        let jsonl = projectDir.appendingPathComponent("\(sid).jsonl")
        let cache = ClaudeCodeSessionTitleCache()

        // Create a >256 KiB JSONL file.
        let filler = String(repeating: "a", count: 2_000)
        var initialLines: [String] = [
            #"{"type":"ai-title","sessionId":"\#(sid)","aiTitle":"Initial Large Session"}"#,
        ]
        for i in 0..<140 {
            initialLines.append(#"{"type":"assistant","sessionId":"\#(sid)","seq":\#(i),"text":"\#(filler)"}"#)
        }
        try (initialLines.joined(separator: "\n") + "\n").write(to: jsonl, atomically: true, encoding: .utf8)

        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == "Initial Large Session")
        let afterCold = await cache.metrics()
        #expect(afterCold.jsonlReads == 1)
        #expect(afterCold.bytesRead > 250_000)

        // Append a partial trailing custom-title line without newline (same inode).
        let handle = try FileHandle(forUpdating: jsonl)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"custom-title","sessionId":"\#(sid)","customTitle":"Part"#.utf8))
        try handle.synchronize()

        // Partial invalid JSON leaves prior AI title intact and reads only tiny delta.
        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == "Initial Large Session")
        let afterPartial = await cache.metrics()
        #expect(afterPartial.bytesRead - afterCold.bytesRead < 4_096)

        // Complete the trailing line with newline -> delta re-reads from last committed newline.
        try handle.write(contentsOf: Data("ial Completed\"}\n".utf8))
        try handle.synchronize()
        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == "Partial Completed")
        let afterComplete = await cache.metrics()
        #expect(afterComplete.bytesRead - afterPartial.bytesRead < 4_096)

        // Append explicit clear -> returns nil with tiny delta read.
        try handle.write(contentsOf: Data(#"{"type":"custom-title","sessionId":"\#(sid)","customTitle":""}"#.utf8 + [0x0A]))
        try handle.synchronize()
        try handle.close()
        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == nil)
        let afterClear = await cache.metrics()
        #expect(afterClear.bytesRead - afterComplete.bytesRead < 4_096)

        // Atomic replacement (new inode) resets offset and parses full replacement cleanly.
        try #"{"type":"ai-title","sessionId":"\#(sid)","aiTitle":"Rewritten File"}"#
            .write(to: jsonl, atomically: true, encoding: .utf8)
        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == "Rewritten File")
    }

    @Test("R8 (Round 3): Unreadable appended JSONL fails closed without poisoning cache or falling back to stale sessions-index, and recovers cleanly without another append")
    func transientIncrementalReadFailureRecoversWithoutAnotherAppend() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectPath = "/Users/dev/recover"
        let encoded = ClaudeCodeSessionTitleCache.encodeProjectPath(projectPath)
        let projectDir = root.appendingPathComponent("projects/\(encoded)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let sid = UUID().uuidString.lowercased()
        let jsonl = projectDir.appendingPathComponent("\(sid).jsonl")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: jsonl.path) }

        try #"{"entries":[{"sessionId":"\#(sid)","summary":"Stale Index Fallback","isSidechain":false}]}"#
            .write(to: projectDir.appendingPathComponent("sessions-index.json"), atomically: true, encoding: .utf8)
        let filler = String(repeating: "c", count: 2_000)
        var initial = [#"{"type":"ai-title","sessionId":"\#(sid)","aiTitle":"Claude Title A"}"#]
        for i in 0..<140 {
            initial.append(#"{"type":"assistant","sessionId":"\#(sid)","seq":\#(i),"text":"\#(filler)"}"#)
        }
        try (initial.joined(separator: "\n") + "\n").write(to: jsonl, atomically: true, encoding: .utf8)

        let cache = ClaudeCodeSessionTitleCache()
        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == "Claude Title A")

        // Append rename B on same inode, then make file temporarily unreadable.
        let handle = try FileHandle(forUpdating: jsonl)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"custom-title","sessionId":"\#(sid)","customTitle":"Claude Renamed B"}"#.utf8 + [0x0A]))
        try handle.synchronize()
        try handle.close()

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: jsonl.path)
        let beforeFailed = await cache.metrics().bytesRead
        // Must fail closed (nil), neither returning stale A nor falling back to stale sessions-index.
        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == nil)

        // Restore read permissions with NO further append -> immediately picks up B via delta read!
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: jsonl.path)
        #expect(await cache.title(configRoot: root.path, sessionID: sid, projectPath: projectPath) == "Claude Renamed B")
        #expect(await cache.metrics().bytesRead - beforeFailed < 4_096)
    }
}
