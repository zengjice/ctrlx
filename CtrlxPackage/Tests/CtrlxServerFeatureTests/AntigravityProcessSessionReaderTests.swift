import CtrlxCommon
import Darwin
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@Suite(.serialized)
struct AntigravityProcessSessionReaderTests {
    @Test("Real agy idle Resume and /new are verifiable without CtrlX Hooks", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_AGY_NATIVE_IDENTITY_TESTS"] == "1"))
    func nativeIdleResume() async throws {
        let process = Process(), output = Pipe(), input = Pipe()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", root.appendingPathComponent("scripts/tests/fixtures/antigravity_idle_resume.py").path]
        process.standardOutput = output
        process.standardInput = input
        let exit = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        process.terminationHandler = { _ in
            exit.continuation.yield(())
            exit.continuation.finish()
        }
        try process.run()
        do {
            try await verifyNativeResume(input: input, output: output)
        } catch {
            try? input.fileHandleForWriting.close()
            for await _ in exit.stream {
                break
            }
            throw error
        }
        try input.fileHandleForWriting.close()
        for await _ in exit.stream {
            break
        }
        #expect(process.terminationStatus == 0)
    }

    private func verifyNativeResume(input: Pipe, output: Pipe) async throws {
        func next() throws -> [String: String] {
            var line = Data()
            while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
                line.append(byte)
            }
            return try JSONDecoder().decode([String: String].self, from: line)
        }
        let fixture = try next()
        var pid = try #require(fixture["pid"])
        let gemini = try #require(fixture["root"]), id = try #require(fixture["sessionID"])
        var runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
        let reader = AntigravityProcessSessionReader()
        #expect(await reader.sessionID(processID: pid, runtimeID: runtime, configurationRoot: gemini) == id)
        await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[ProcessRunner.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self] = .liveValue
        } operation: {
            #expect(await AntigravityProcessSessionClient.liveValue.sessionID(pid, runtime) == id)
        }
        try input.fileHandleForWriting.write(contentsOf: Data("restart\n".utf8))
        let resumed = try next()
        let previousPID = pid, previousRuntime = runtime
        pid = try #require(resumed["pid"])
        runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
        #expect(pid != previousPID && resumed["sessionID"] == id)
        #expect(await reader.sessionID(processID: previousPID, runtimeID: previousRuntime, configurationRoot: gemini) == nil)
        #expect(await reader.sessionID(processID: pid, runtimeID: runtime, configurationRoot: gemini) == id)
        try input.fileHandleForWriting.write(contentsOf: Data("new\n".utf8))
        // Consume only the acknowledgement; the new ID must come from the reader.
        var acknowledgement = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
            acknowledgement.append(byte)
        }
        #expect(String(decoding: acknowledgement, as: UTF8.self) == #"{"switched":true}"#)
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(10))
        var observed: String?
        repeat {
            observed = await reader.sessionID(processID: pid, runtimeID: runtime, configurationRoot: gemini)
            if let observed, observed != id {
                break
            }
            try await clock.sleep(for: .milliseconds(50))
        } while
            clock.now < deadline
        let current = try #require(observed)
        #expect(current != id && UUID(uuidString: current) != nil)
        await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[ProcessRunner.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self] = .liveValue
        } operation: {
            // Native /new can still be closing descriptors after the prompt returns.
            // The Host retries unavailable inspection without substituting argv.
            let deadline = clock.now.advanced(by: .seconds(10))
            var discovered: String?
            repeat {
                discovered = await AntigravityProcessSessionClient.liveValue.sessionID(pid, runtime)
                if discovered != nil {
                    break
                }
                try? await clock.sleep(for: .milliseconds(50))
            } while clock.now < deadline
            #expect(discovered == current)
        }
    }

    @Test("An idle native presence handle identifies the current conversation without argv or hooks")
    func idleAndSwitch() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let first = UUID().uuidString.lowercased(), second = UUID().uuidString.lowercased()
        let reader = AntigravityProcessSessionReader()
        let fd = try fixture.open(first)
        #expect(await reader.sessionID(processID: fixture.pid, runtimeID: fixture.runtime, configurationRoot: fixture.root.path) == first)
        #expect(await reader.sessionID(processID: fixture.pid, runtimeID: "reused-pid", configurationRoot: fixture.root.path) == nil)
        // The old file remains on disk; closing the native handle retires it.
        fixture.close(fd)
        _ = try fixture.open(second)
        #expect(await reader.sessionID(processID: fixture.pid, runtimeID: fixture.runtime, configurationRoot: fixture.root.path) == second)
        let other = try fixture.open(first)
        #expect(await reader.sessionID(processID: fixture.pid, runtimeID: fixture.runtime, configurationRoot: fixture.root.path) == nil)
        fixture.close(other)
        #expect(await reader.sessionID(processID: fixture.pid, runtimeID: fixture.runtime, configurationRoot: fixture.root.path) == second)
    }

    @Test("Missing, ambiguous and stale native ownership never establish a conversation", arguments: ["unlocked", "readonly", "missing", "multiple", "wrong-root", "invalid-id", "replaced", "symlink"])
    func rejectedEvidence(scenario: String) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let id = scenario == "invalid-id" ? "not-a-session" : UUID().uuidString.lowercased()
        let path = fixture.presence.appendingPathComponent(id + ".lock")
        if scenario == "readonly" {
            try Data().write(to: path)
        }
        if scenario != "missing" {
            _ = try fixture.open(id, flags: scenario == "readonly" ? O_RDONLY : O_RDWR | O_CREAT, locked: scenario != "unlocked")
        }
        if scenario == "multiple" {
            _ = try fixture.open(UUID().uuidString.lowercased())
        } else if scenario == "replaced" || scenario == "symlink" {
            try FileManager.default.moveItem(at: path, to: path.appendingPathExtension("old"))
            if scenario == "symlink" {
                try FileManager.default.createSymbolicLink(at: path, withDestinationURL: path.appendingPathExtension("old"))
            } else {
                try Data().write(to: path)
            }
        }
        let root = scenario == "wrong-root" ? fixture.root.appendingPathComponent("another") : fixture.root
        #expect(await AntigravityProcessSessionReader().sessionID(processID: fixture.pid, runtimeID: fixture.runtime, configurationRoot: root.path) == nil)
    }

    @Test("R3 sibling: AntigravityProcessSessionReader rejects a lock file exclusively locked by another process")
    func competingProcessLockRejected() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let id = UUID().uuidString.lowercased()
        let path = fixture.presence.appendingPathComponent(id + ".lock").path
        _ = try fixture.open(id, flags: O_RDWR | O_CREAT, locked: false)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = [
            "-c",
            "import fcntl, os, sys; fd=os.open(sys.argv[1], os.O_RDWR|os.O_CREAT, 0o600); fcntl.flock(fd, fcntl.LOCK_EX|fcntl.LOCK_NB); print('ready', flush=True); sys.stdin.read()",
            path,
        ]
        let outPipe = Pipe()
        let inPipe = Pipe()
        child.standardOutput = outPipe
        child.standardInput = inPipe
        try child.run()
        defer {
            try? inPipe.fileHandleForWriting.close()
            if child.isRunning {
                child.terminate()
                child.waitUntilExit()
            }
        }
        var line = Data()
        while let b = try outPipe.fileHandleForReading.read(upToCount: 1), !b.isEmpty, b != Data([10]) {
            line.append(b)
        }
        try #require(String(bytes: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "ready")
        #expect(await AntigravityProcessSessionReader().sessionID(processID: fixture.pid, runtimeID: fixture.runtime, configurationRoot: fixture.root.path) == nil)
    }

    @Test("R1: livePresence preserves configurationRoot when unlocked and fails closed on ANTIGRAVITY_APP_DATA_DIR")
    func livePresenceRootAndRelocationContract() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let rootPath = fixture.root.path
        let relocatedAppDataPath = fixture.root.appendingPathComponent("custom-app-data").path
        let switchedID = UUID().uuidString.lowercased()

        // First sync with no presence lock yet must preserve the resolved configurationRoot
        // so launch-boundary checks can still detect a switch to another conversation.
        let unlockedState = await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(
                    executable: "/usr/local/bin/agy",
                    arguments: ["--no-server"],
                    configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": rootPath],
                    version: "1.6.4"
                )
            }
        } operation: {
            await AntigravityProcessSessionClient.liveValue.livePresence(fixture.pid, fixture.runtime)
        }
        #expect(unlockedState == .absent(configurationRoot: rootPath))

        guard case let .absent(resolvedRoot) = unlockedState else {
            Issue.record("Expected .absent with resolved configuration root")
            return
        }
        #expect(AntigravityProcessSessionClient.liveValue.livePresenceAtLaunch(fixture.pid, fixture.runtime, resolvedRoot) == .absent(configurationRoot: rootPath))

        // Process acquires presence/<switchedID>.lock before terminal launch.
        _ = try fixture.open(switchedID)
        #expect(AntigravityProcessSessionClient.liveValue.livePresenceAtLaunch(fixture.pid, fixture.runtime, resolvedRoot) == .verified(switchedID, configurationRoot: rootPath))

        // Relocated ANTIGRAVITY_APP_DATA_DIR must fail closed (.unknown), never .unavailable.
        let relocatedState = await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(
                    executable: "/usr/local/bin/agy",
                    arguments: ["--no-server"],
                    configurationRoots: [
                        "ANTIGRAVITY_GEMINI_DIR": rootPath,
                        "ANTIGRAVITY_APP_DATA_DIR": relocatedAppDataPath,
                    ],
                    version: "1.6.4"
                )
            }
        } operation: {
            await AntigravityProcessSessionClient.liveValue.livePresence(fixture.pid, fixture.runtime)
        }
        #expect(relocatedState == .unknown)
    }

    final private class Fixture {
        let root: URL
        let presence: URL
        let pid = String(getpid())
        let runtime: String
        var descriptors: Set<Int32> = []

        init() throws {
            self.root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-presence-\(UUID())").resolvingSymlinksInPath()
            self.presence = root.appendingPathComponent("antigravity-cli/presence")
            self.runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
            try FileManager.default.createDirectory(at: presence, withIntermediateDirectories: true)
        }

        func open(_ id: String, flags: Int32 = O_RDWR | O_CREAT, locked: Bool = true) throws -> Int32 {
            let fd = Darwin.open(presence.appendingPathComponent(id + ".lock").path, flags | O_CLOEXEC, 0o600)
            try #require(fd >= 0)
            descriptors.insert(fd)
            if locked {
                try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            }
            return fd
        }

        func close(_ fd: Int32) {
            Darwin.close(fd)
            descriptors.remove(fd)
        }

        func close() {
            for fd in descriptors {
                Darwin.close(fd)
            }
            try? FileManager.default.removeItem(at: root)
        }
    }
}
