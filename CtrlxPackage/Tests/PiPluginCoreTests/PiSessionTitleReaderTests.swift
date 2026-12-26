import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import PiPluginCore

private actor StubPiSidecar: PluginCore {
    func initialize(_: PluginEnv, host _: any PluginHost) async throws {}
    func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async {}
    func refreshProjects() async {}
    func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
    func install(configRoot _: String?) async throws -> InstallResult { .installed(message: "ok") }
    func uninstall(configRoot _: String?) async throws {}
    func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "1.0") }
    func shutdown() async {}
    func applySettings(_: Data) async -> SettingsResult { .applied }
}

@Suite("Pi Session Title Reader")
struct PiSessionTitleReaderTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pi-title-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Reads latest session_info name, honors clear, validates header ID, caches and invalidates on append")
    func latestSessionInfoClearAndCache() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let proj = root.appendingPathComponent("--Users-dev-repo--", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)

        let sid = UUID().uuidString.lowercased()
        let file = proj.appendingPathComponent("2026-12-26_\(sid).jsonl")
        let cache = PiSessionTitleCache()

        let lines1 = [
            #"{"type":"session","version":3,"id":"\#(sid)","cwd":"/Users/dev/repo"}"#,
            #"{"type":"session_info","name":"First Pi Name"}"#,
            #"{corrupt line"#,
            #"{"type":"session_info","name":"Second Pi Name"}"#,
        ].joined(separator: "\n") + "\n"
        try lines1.write(to: file, atomically: true, encoding: .utf8)

        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == "Second Pi Name")
        #expect(await cache.metrics().fileReads == 1)

        // Stat cache hit on repeat read.
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == "Second Pi Name")
        #expect(await cache.metrics().fileReads == 1)

        // Explicit clear in appended session_info invalidates cache and returns nil.
        let lines2 = lines1 + #"{"type":"session_info","name":""}"# + "\n"
        try lines2.write(to: file, atomically: true, encoding: .utf8)
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == nil)
        #expect(await cache.metrics().fileReads == 2)
    }

    @Test("Rejects mismatched session header and isolates cross-account directories; nil invocation fails closed")
    func headerMismatchAndCrossAccountIsolation() async throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        let badDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
            try? FileManager.default.removeItem(at: badDir)
        }
        let sid = UUID().uuidString.lowercased()
        let otherID = UUID().uuidString.lowercased()

        for (dir, headerID, name) in [
            (dirA, sid, "Pi Root A"),
            (dirB, sid, "Pi Root B"),
            (badDir, otherID, "Spoofed Header"),
        ] {
            let proj = dir.appendingPathComponent("proj", isDirectory: true)
            try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
            let content = [
                #"{"type":"session","version":3,"id":"\#(headerID)","cwd":"/Users/dev/repo"}"#,
                #"{"type":"session_info","name":"\#(name)"}"#,
            ].joined(separator: "\n") + "\n"
            try content.write(to: proj.appendingPathComponent("s_\(sid).jsonl"), atomically: true, encoding: .utf8)
        }

        let core = PiPluginCore(sidecar: StubPiSidecar())
        let invA = AgentResumeInvocation(executable: "/usr/bin/pi", arguments: [], configurationRoots: ["PI_CODING_AGENT_SESSION_DIR": dirA.path])
        let invB = AgentResumeInvocation(executable: "/usr/bin/pi", arguments: [], configurationRoots: ["PI_CODING_AGENT_SESSION_DIR": dirB.path])
        let invBad = AgentResumeInvocation(executable: "/usr/bin/pi", arguments: [], configurationRoots: ["PI_CODING_AGENT_SESSION_DIR": badDir.path])

        #expect(await core.nativeSessionTitle(for: .init(sessionID: sid, invocation: invA)) == "Pi Root A")
        #expect(await core.nativeSessionTitle(for: .init(sessionID: sid, invocation: invB)) == "Pi Root B")
        #expect(await core.nativeSessionTitle(for: .init(sessionID: sid, invocation: invBad)) == nil)
        #expect(await core.nativeSessionTitle(for: .init(sessionID: sid, invocation: nil)) == nil)
    }

    @Test("R8: Incremental append scanning reads only delta bytes while handling turns, renames, clears, and atomic rewrites")
    func incrementalAppendScanning() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let proj = root.appendingPathComponent("--Users-dev-large--", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)

        let sid = UUID().uuidString.lowercased()
        let file = proj.appendingPathComponent("2026-12-26_\(sid).jsonl")
        let cache = PiSessionTitleCache()

        // Create a >256 KiB Pi session file with an initial session_info title.
        let filler = String(repeating: "x", count: 2_000)
        var lines = [
            #"{"type":"session","version":3,"id":"\#(sid)","cwd":"/Users/dev/large"}"#,
            #"{"type":"session_info","name":"Initial Pi Large"}"#,
        ]
        for i in 0..<140 {
            lines.append(#"{"type":"message","seq":\#(i),"text":"\#(filler)"}"#)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)

        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == "Initial Pi Large")
        let afterCold = await cache.metrics()
        #expect(afterCold.fileReads == 1)
        #expect(afterCold.bytesRead > 250_000)

        // Append a regular message (no session_info) via same inode -> retains title with tiny delta read.
        let handle = try FileHandle(forUpdating: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"message","seq":999,"text":"hello"}"#.utf8 + [0x0A]))
        try handle.synchronize()
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == "Initial Pi Large")
        let afterTurn = await cache.metrics()
        #expect(afterTurn.bytesRead - afterCold.bytesRead < 4_096)

        // Append session_info rename -> updates title with tiny delta read.
        try handle.write(contentsOf: Data(#"{"type":"session_info","name":"Renamed Pi Large"}"#.utf8 + [0x0A]))
        try handle.synchronize()
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == "Renamed Pi Large")
        let afterRename = await cache.metrics()
        #expect(afterRename.bytesRead - afterTurn.bytesRead < 4_096)

        // Append explicit clear -> returns nil with tiny delta read.
        try handle.write(contentsOf: Data(#"{"type":"session_info","name":""}"#.utf8 + [0x0A]))
        try handle.synchronize()
        try handle.close()
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == nil)
        let afterClear = await cache.metrics()
        #expect(afterClear.bytesRead - afterRename.bytesRead < 4_096)

        // Atomic replacement (new inode) rescans cleanly.
        let rewritten = [
            #"{"type":"session","version":3,"id":"\#(sid)","cwd":"/Users/dev/large"}"#,
            #"{"type":"session_info","name":"Rewritten Pi"}"#,
        ].joined(separator: "\n") + "\n"
        try rewritten.write(to: file, atomically: true, encoding: .utf8)
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == "Rewritten Pi")
    }

    @Test("R8: Cold-start >8 MiB Pi sessions recover early session_info rename/clear accurately, keep incremental appends small, and fail closed when safety cap is exceeded")
    func coldStartOver8MiBAndSafetyCap() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let proj = root.appendingPathComponent("--Users-dev-huge--", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)

        let renamedID = UUID().uuidString.lowercased()
        let clearedID = UUID().uuidString.lowercased()
        let renamedFile = proj.appendingPathComponent("2026_\(renamedID).jsonl")
        let clearedFile = proj.appendingPathComponent("2026_\(clearedID).jsonl")

        // Build ~9 MiB payload after early session_info (strictly > 8 MiB).
        let chunkLine = #"{"type":"message","text":""# + String(repeating: "p", count: 32_768) + "\"}\n"
        let fillerData = Data(String(repeating: chunkLine, count: 290).utf8) // ~9.5 MiB
        #expect(fillerData.count > 9 * 1_024 * 1_024)

        var renamedData = Data([
            #"{"type":"session","version":3,"id":"\#(renamedID)","cwd":"/Users/dev/huge"}"#,
            #"{"type":"session_info","name":"Pi Title Beyond 8MiB"}"#,
        ].joined(separator: "\n").utf8)
        renamedData.append(0x0A)
        renamedData.append(fillerData)
        try renamedData.write(to: renamedFile, options: .atomic)

        var clearedData = Data([
            #"{"type":"session","version":3,"id":"\#(clearedID)","cwd":"/Users/dev/huge"}"#,
            #"{"type":"session_info","name":"Pi Earlier Name"}"#,
            #"{"type":"session_info","name":""}"#,
        ].joined(separator: "\n").utf8)
        clearedData.append(0x0A)
        clearedData.append(fillerData)
        try clearedData.write(to: clearedFile, options: .atomic)

        let cache = PiSessionTitleCache()
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: renamedID) == "Pi Title Beyond 8MiB")
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: clearedID) == nil)

        // Subsequent append on >9 MiB file reads only delta bytes.
        let beforeAppend = await cache.metrics().bytesRead
        let handle = try FileHandle(forUpdating: renamedFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"message","text":"tail"}"#.utf8 + [0x0A]))
        try handle.synchronize()
        try handle.close()
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: renamedID) == "Pi Title Beyond 8MiB")
        #expect(await cache.metrics().bytesRead - beforeAppend < 4_096)

        // R9: When safety cap is exceeded before reaching byte 0, fail closed (nil),
        // cache the exhausted stamp so unchanged sweeps read 0 bytes, scan normal appends
        // incrementally, and immediately recover when a new session_info is appended.
        let cappedCache = PiSessionTitleCache(maxColdReverseScanBytes: 64 * 1_024)
        #expect(await cappedCache.title(sessionsDirectory: root.path, sessionID: renamedID) == nil)
        let afterCap = await cappedCache.metrics()
        #expect(await cappedCache.title(sessionsDirectory: root.path, sessionID: renamedID) == nil)
        #expect(await cappedCache.metrics() == afterCap)

        // Appending a normal turn reads only delta bytes and stays nil.
        let capHandle = try FileHandle(forUpdating: renamedFile)
        try capHandle.seekToEnd()
        try capHandle.write(contentsOf: Data(#"{"type":"message","text":"still-over-cap"}"#.utf8 + [0x0A]))
        try capHandle.synchronize()
        #expect(await cappedCache.title(sessionsDirectory: root.path, sessionID: renamedID) == nil)
        let afterNormalAppend = await cappedCache.metrics()
        #expect(afterNormalAppend.bytesRead - afterCap.bytesRead < 4_096)

        // Appending a new session_info recovers the live title incrementally!
        try capHandle.write(contentsOf: Data(#"{"type":"session_info","name":"Pi Live After Cap"}"#.utf8 + [0x0A]))
        try capHandle.synchronize()
        try capHandle.close()
        #expect(await cappedCache.title(sessionsDirectory: root.path, sessionID: renamedID) == "Pi Live After Cap")
        #expect(await cappedCache.metrics().bytesRead - afterNormalAppend.bytesRead < 4_096)
    }

    @Test("R8 (Round 3): Unreadable incremental append fails closed without poisoning cache, and recovers latest title without another append")
    func transientIncrementalReadFailureRecoversWithoutAnotherAppend() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let proj = root.appendingPathComponent("--Users-dev-recover--", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)

        let sid = UUID().uuidString.lowercased()
        let file = proj.appendingPathComponent("2026_\(sid).jsonl")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        let filler = String(repeating: "p", count: 2_000)
        var lines = [
            #"{"type":"session","version":3,"id":"\#(sid)","cwd":"/Users/dev/recover"}"#,
            #"{"type":"session_info","name":"Pi Title A"}"#,
        ]
        for i in 0..<140 {
            lines.append(#"{"type":"message","seq":\#(i),"text":"\#(filler)"}"#)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)

        let cache = PiSessionTitleCache()
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == "Pi Title A")

        // Append rename B, then revoke read permissions before polling.
        let handle = try FileHandle(forUpdating: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"session_info","name":"Pi Renamed B"}"#.utf8 + [0x0A]))
        try handle.synchronize()
        try handle.close()

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        let beforeFailed = await cache.metrics().bytesRead
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == nil)

        // Restore read permissions with NO further append -> immediately reads B via delta scan!
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(await cache.title(sessionsDirectory: root.path, sessionID: sid) == "Pi Renamed B")
        #expect(await cache.metrics().bytesRead - beforeFailed < 4_096)
    }
}
