import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

#if os(macOS)
    import Darwin

    @Suite("ProcessRunner output completeness", .serialized)
    struct ProcessRunnerOutputTests {
        @Test(arguments: [false, true])
        func cancelledCommandDoesNotLaunch(bounded: Bool) async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let marker = directory.appendingPathComponent("launched")
            let gate = AsyncStream<Void>.makeStream()
            let task = Task {
                for await _ in gate.stream {
                    break
                }
                if bounded {
                    return try await ProcessRunner.liveValue.runBoundedCancellable("/usr/bin/touch", [marker.path], nil, 5, 1_024)
                }
                return try await ProcessRunner.liveValue.runCancellable("/usr/bin/touch", [marker.path], nil, 5)
            }
            task.cancel()
            gate.continuation.finish()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(!FileManager.default.fileExists(atPath: marker.path))
        }

        @Test(arguments: [false, true])
        func cancellationStopsCommandAndChildBeforeReturning(bounded: Bool) async throws {
            try await withDependencies {
                $0[LoginShellPath.self] = LoginShellPath(resolve: { "/usr/bin:/bin" })
                $0.continuousClock = ContinuousClock()
            } operation: {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let ready = directory.appendingPathComponent("pids")
                let task = Task {
                    let arguments = [
                        "-c",
                        "trap '' TERM; sleep 20 & child=$!; printf '%s %s' \"$$\" \"$child\" > \"$1.tmp\"; mv \"$1.tmp\" \"$1\"; wait",
                        "process-runner-test",
                        ready.path,
                    ]
                    if bounded {
                        return try await ProcessRunner.liveValue.runBoundedCancellable("/bin/sh", arguments, nil, 25, 1_024)
                    }
                    return try await ProcessRunner.liveValue.runCancellable("/bin/sh", arguments, nil, 25)
                }
                defer { task.cancel() }
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let pids = try String(contentsOf: ready, encoding: .utf8).split(separator: " ").compactMap { Int32($0) }
                try #require(pids.count == 2)
                #expect(getpgid(pids[0]) == pids[0])
                #expect(getpgid(pids[1]) == pids[0])
                task.cancel()
                await #expect(throws: CancellationError.self) { try await task.value }
                for pid in pids {
                    let reapDeadline = ContinuousClock.now.advanced(by: .seconds(2))
                    while kill(pid, 0) == 0, ContinuousClock.now < reapDeadline {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(kill(pid, 0) == -1 && errno == ESRCH)
                }
            }
        }

        @Test func cancellableCommandPreservesSuccessfulOutput() async throws {
            try await withDependencies {
                $0[LoginShellPath.self] = LoginShellPath(resolve: { "/usr/bin:/bin" })
                $0.continuousClock = ContinuousClock()
            } operation: {
                let result = try await ProcessRunner.liveValue.runCancellable("/bin/echo", ["complete"], nil, 5)
                #expect(result.isSuccess)
                #expect(result.stdoutString == "complete\n")
            }
        }

        @Test(arguments: [false, true])
        func boundedOutputKeepsRecentBytesAndDrainsBothStreams(cancellable: Bool) async throws {
            try await withDependencies {
                $0[LoginShellPath.self] = LoginShellPath(resolve: { "/usr/bin:/bin" })
                $0.continuousClock = ContinuousClock()
            } operation: {
                let script = "awk 'BEGIN { for (i=0; i<20000; i++) { print i; print i > \"/dev/stderr\" } }'"
                let expected = Data((0..<20_000).map { "\($0)\n" }.joined().utf8)
                let runner = ProcessRunner.liveValue
                let run = cancellable ? runner.runBoundedCancellable : runner.runBounded
                let result = try await run("/bin/sh", ["-c", script], nil, 10, 1_024)
                #expect(result.isSuccess)
                #expect(result.stdout == expected.suffix(1_024))
                #expect(result.stderr == expected.suffix(1_024))
                #expect(result.outputTruncated)
                let small = try await run("/bin/echo", ["测试 🙂"], nil, 10, 1_024)
                #expect(small.stdoutString == "测试 🙂\n")
                #expect(!small.outputTruncated)
            }
        }

        @Test(arguments: 0..<10) func fastConcurrentProcessesKeepCompleteOutput(round: Int) async throws {
            try await withDependencies {
                $0[LoginShellPath.self] = LoginShellPath(resolve: { "/usr/bin:/bin" })
                $0.continuousClock = ContinuousClock()
            } operation: {
                let runner = ProcessRunner.liveValue
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for index in 0..<40 {
                        group.addTask {
                            let expected = "pane-\(round)-\(index)\n"
                            let result = try await runner.run("/bin/echo", ["pane-\(round)-\(index)"], nil, 10)
                            #expect(result.isSuccess)
                            #expect(result.stdoutString == expected)
                        }
                    }
                    try await group.waitForAll()
                }
            }
        }

        @Test func pipeSizedOutputKeepsBothStreamsAndTail() async throws {
            try await withDependencies {
                $0[LoginShellPath.self] = LoginShellPath(resolve: { "/usr/bin:/bin" })
                $0.continuousClock = ContinuousClock()
            } operation: {
                let script = "awk 'BEGIN { for (i=0; i<20000; i++) { print i; print i > \"/dev/stderr\" } }'"
                let expected = (0..<20000).map { "\($0)\n" }.joined()
                for _ in 0..<5 {
                    let result = try await ProcessRunner.liveValue.run("/bin/sh", ["-c", script], nil, 10)
                    #expect(result.isSuccess)
                    #expect(result.stdoutString == expected)
                    #expect(result.stderrString == expected)
                }
            }
        }

        @Test
        func streamingOutputDeliversAllChunksInOrderWithoutBufferingStdoutAndBoundsStderr() async throws {
            try await withDependencies {
                $0[LoginShellPath.self] = LoginShellPath(resolve: { "/usr/bin:/bin" })
                $0.continuousClock = ContinuousClock()
            } operation: {
                let script = "awk 'BEGIN { for (i=0; i<20000; i++) { print i; print i > \"/dev/stderr\" } }'"
                let expected = Data((0..<20_000).map { "\($0)\n" }.joined().utf8)
                let streamed = LockIsolated(Data())
                let result = try await ProcessRunner.liveValue.runStreamingCancellable(
                    "/bin/sh",
                    ["-c", script],
                    nil,
                    10,
                    1_024,
                    { chunk in
                        streamed.withValue { $0.append(chunk) }
                    }
                )
                #expect(result.isSuccess)
                #expect(result.stdout.isEmpty)
                #expect(streamed.value == expected)
                #expect(result.stderr == expected.suffix(1_024))
                #expect(result.outputTruncated)
            }
        }

        @Test("R08: DarwinProcessTable matches /bin/ps basenames directly for native binaries, versioned Claude symlinks, and argv[0] overrides inside isolated tmux")
        func darwinProcessTableMatchesPSForAgentLaunchShapes() async throws {
            let fm = FileManager.default
            // 1. Direct DarwinProcessTable call (cannot pass by silently falling back to /bin/ps).
            let directData = try #require(DarwinProcessTable.psOutput())
            let directText = try #require(String(bytes: directData, encoding: .utf8))
            let directLines = directText.split(separator: "\n")
            let myPID = String(getpid())
            let myPPID = String(getppid())
            #expect(directLines.contains { line in
                let cols = line.split(whereSeparator: \.isWhitespace)
                return cols.count >= 3 && String(cols[0]) == myPID && String(cols[1]) == myPPID
            })

            // 2. Compare DarwinProcessTable vs real /bin/ps inside an isolated tmux server
            //    with short binary (`codex`), versioned symlink (`claude -> versions/2.1.999`),
            //    and `exec -a pi` argv[0] override.
            let tmuxCandidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
            guard let tmuxPath = tmuxCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
                return
            }
            let tmpDir = URL(fileURLWithPath: "/tmp/cx-r08-\(UUID().uuidString.prefix(8))", isDirectory: true)
            let versionsDir = tmpDir.appendingPathComponent("versions")
            let binDir = tmpDir.appendingPathComponent("bin")
            try fm.createDirectory(at: versionsDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmpDir) }

            let sockName = "ctrlx-r08-\(UUID().uuidString.prefix(8))"
            func runRaw(_ exe: String, _ args: [String]) throws -> String {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                let out = Pipe()
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                try p.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return try #require(String(bytes: data, encoding: .utf8))
            }
            defer { _ = try? runRaw(tmuxPath, ["-L", sockName, "kill-server"]) }

            // Build a tiny real Mach-O sleeper (copying platform-signed `/bin/sleep`
            // gets SIGKILLed by AMFI on Apple Silicon arm64e).
            let sleepSource = tmpDir.appendingPathComponent("s.c")
            let codexBin = binDir.appendingPathComponent("codex")
            let versionedBin = versionsDir.appendingPathComponent("2.1.999")
            let claudeSymlink = binDir.appendingPathComponent("claude")
            try Data("int sleep(unsigned int); int main(void) { sleep(30); return 0; }\n".utf8).write(to: sleepSource)
            _ = try runRaw("/usr/bin/cc", [sleepSource.path, "-o", codexBin.path])
            try fm.copyItem(at: codexBin, to: versionedBin)
            try fm.createSymbolicLink(at: claudeSymlink, withDestinationURL: versionedBin)

            let codexPIDFile = tmpDir.appendingPathComponent("codex.pid").path
            let claudePIDFile = tmpDir.appendingPathComponent("claude.pid").path
            let piPIDFile = tmpDir.appendingPathComponent("pi.pid").path

            _ = try runRaw(tmuxPath, [
                "-L", sockName, "new-session", "-d", "-s", "r08",
                "/bin/sh", "-c", "echo $$ > '\(codexPIDFile)'; exec '\(codexBin.path)' 30",
            ])
            _ = try runRaw(tmuxPath, [
                "-L", sockName, "new-window", "-d", "-t", "r08:",
                "/bin/sh", "-c", "echo $$ > '\(claudePIDFile)'; exec '\(claudeSymlink.path)' 30",
            ])
            _ = try runRaw(tmuxPath, [
                "-L", sockName, "new-window", "-d", "-t", "r08:",
                "/bin/bash", "-c", "echo $$ > '\(piPIDFile)'; exec -a pi /bin/bash -c 'sleep 30; true'",
            ])

            func waitPID(_ path: String) async throws -> String {
                for _ in 0..<100 {
                    if let text = try? String(contentsOfFile: path, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                        return text
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw ProcessRunnerError.timeout
            }
            let codexPID = try await waitPID(codexPIDFile)
            let claudePID = try await waitPID(claudePIDFile)
            let piPID = try await waitPID(piPIDFile)
            // Let `exec` complete before sampling process tables.
            try await Task.sleep(for: .milliseconds(100))

            func parseBasenames(_ output: String) -> [String: String] {
                var result: [String: String] = [:]
                for line in output.split(separator: "\n") {
                    let cols = line.split(whereSeparator: \.isWhitespace)
                    guard cols.count >= 3 else { continue }
                    let comm = String(cols[cols.count - 1])
                    result[String(cols[0])] = comm.split(separator: "/").last.map(String.init) ?? comm
                }
                return result
            }

            let psMap = parseBasenames(try runRaw("/bin/ps", ["-eo", "pid,ppid,comm"]))
            let fastData = try #require(DarwinProcessTable.psOutput())
            let fastText = try #require(String(bytes: fastData, encoding: .utf8))
            let fastMap = parseBasenames(fastText)

            #expect(fastMap[codexPID] == "codex")
            #expect(psMap[codexPID] == "codex")
            #expect(fastMap[claudePID] == "claude")
            #expect(psMap[claudePID] == "claude")
            #expect(fastMap[piPID] == "pi")
            #expect(psMap[piPID] == "pi")
        }
    }
#endif
