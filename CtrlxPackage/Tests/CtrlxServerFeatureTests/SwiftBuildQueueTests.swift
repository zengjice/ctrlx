#if os(macOS)
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Darwin
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerFeature

    @Suite("SwiftBuildQueue")
    struct SwiftBuildQueueTests {
        // MARK: - Helpers

        private final class ControlledProcess: @unchecked Sendable {
            let pid: Int32
            let runtimeID: String
            let launchSpec: SwiftBuildLaunchSpec
            private let onOutput: @Sendable (Data) -> Void
            private let exitStream: AsyncStream<Int32>
            private let exitContinuation: AsyncStream<Int32>.Continuation
            private let lock = NSLock()
            private var terminated = false
            private var finished = false

            init(pid: Int32, launchSpec: SwiftBuildLaunchSpec, onOutput: @escaping @Sendable (Data) -> Void) {
                self.pid = pid
                self.runtimeID = PluginIngressPeer.Process(
                    processID: pid,
                    parentProcessID: 1,
                    userID: getuid(),
                    startSeconds: 100,
                    startMicroseconds: 0,
                    processGroupID: pid
                ).runtimeID
                self.launchSpec = launchSpec
                self.onOutput = onOutput
                var cont: AsyncStream<Int32>.Continuation?
                self.exitStream = AsyncStream<Int32> { cont = $0 }
                self.exitContinuation = cont!
            }

            var wasTerminated: Bool {
                lock.withLock { terminated }
            }

            func emit(_ text: String) {
                onOutput(Data(text.utf8))
            }

            func finish(exitCode: Int32) {
                let shouldFinish: Bool = lock.withLock {
                    guard !finished else { return false }
                    finished = true
                    return true
                }
                guard shouldFinish else { return }
                exitContinuation.yield(exitCode)
                exitContinuation.finish()
            }

            func terminate() {
                lock.withLock { terminated = true }
                finish(exitCode: 143)
            }

            func makeHandle() -> SwiftBuildRunningProcessHandle {
                SwiftBuildRunningProcessHandle(
                    processID: pid,
                    runtimeID: runtimeID,
                    terminate: { [weak self] _ in
                        self?.terminate()
                    },
                    waitForExit: { [exitStream] in
                        for await code in exitStream {
                            return code
                        }
                        return 1
                    }
                )
            }
        }

        private final class MockRunnerHarness: @unchecked Sendable {
            private let lock = NSLock()
            private var nextPID: Int32 = 40_000
            private var spawnedList: [ControlledProcess] = []
            private var waiters: [(Int, CheckedContinuation<ControlledProcess, Never>)] = []
            var autoFinishExitCode: Int32?

            func runner() -> SwiftBuildProcessRunner {
                SwiftBuildProcessRunner { [weak self] spec, onOutput in
                    guard let self else { throw SwiftBuildQueueError.invalidCommand("Harness deallocated.") }
                    let proc: ControlledProcess = self.lock.withLock {
                        let pid = self.nextPID
                        self.nextPID += 1
                        let created = ControlledProcess(pid: pid, launchSpec: spec, onOutput: onOutput)
                        self.spawnedList.append(created)
                        let index = self.spawnedList.count - 1
                        var remaining: [(Int, CheckedContinuation<ControlledProcess, Never>)] = []
                        for (wantedIndex, cont) in self.waiters {
                            if wantedIndex == index {
                                cont.resume(returning: created)
                            } else {
                                remaining.append((wantedIndex, cont))
                            }
                        }
                        self.waiters = remaining
                        return created
                    }
                    if let autoCode = self.autoFinishExitCode {
                        proc.emit("auto-finish-\(proc.pid)\n")
                        proc.finish(exitCode: autoCode)
                    }
                    return proc.makeHandle()
                }
            }

            var spawnedCount: Int {
                lock.withLock { spawnedList.count }
            }

            func process(at index: Int) -> ControlledProcess? {
                lock.withLock { index < spawnedList.count ? spawnedList[index] : nil }
            }

            func waitForSpawn(at index: Int) async -> ControlledProcess {
                await withCheckedContinuation { continuation in
                    lock.withLock {
                        if index < spawnedList.count {
                            continuation.resume(returning: spawnedList[index])
                        } else {
                            waiters.append((index, continuation))
                        }
                    }
                }
            }
        }

        private static func makeTempDir(prefix: String = "ctrlx-bq-test") throws -> URL {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        private static func fakeTrustedResolver(_ rawExecutable: String) throws -> (tool: SwiftBuildTool, path: String) {
            try SwiftBuildCommandPlanner.resolveDefaultExecutable(rawExecutable)
        }

        // MARK: - AC-1 / AC-3 / P2-1 / P2-4: Command Planner

        @Test("Planner enforces allowlist, trusted paths, and xcodebuild action restrictions")
        func plannerAllowlistAndSecurity() throws {
            let cwd = try Self.makeTempDir()
            defer { try? FileManager.default.removeItem(at: cwd) }

            // Allowed commands
            let swiftBuild = try SwiftBuildCommandPlanner.validate(
                command: ["swift", "build", "-c", "release"],
                workingDirectory: cwd.path,
                executableResolver: Self.fakeTrustedResolver
            )
            #expect(swiftBuild.tool == .swift)
            #expect(!SwiftBuildCommandPlanner.hasExplicitParallelismArgument(tool: swiftBuild.tool, arguments: swiftBuild.toolArguments))

            let swiftTest = try SwiftBuildCommandPlanner.validate(
                command: ["swift", "test", "--", "--filter", "Foo"],
                workingDirectory: cwd.path,
                executableResolver: Self.fakeTrustedResolver
            )
            #expect(swiftTest.tool == .swift)

            let xcb = try SwiftBuildCommandPlanner.validate(
                command: ["xcodebuild", "-scheme", "CtrlxServer", "build"],
                workingDirectory: cwd.path,
                executableResolver: Self.fakeTrustedResolver
            )
            #expect(xcb.tool == .xcodebuild)

            let swiftc = try SwiftBuildCommandPlanner.validate(
                command: ["swiftc", "main.swift"],
                workingDirectory: cwd.path,
                executableResolver: Self.fakeTrustedResolver
            )
            #expect(swiftc.tool == .swiftc)

            // Rejected tools / subcommands / dangerous xcodebuild actions / PATH hijacks
            let rejected: [[String]] = [
                [],
                ["/bin/sh", "-c", "echo hi"],
                ["swift", "run", "MyTool"],
                ["swift", "package", "reset"],
                ["/tmp/swift", "build"],
                ["xcodebuild", "-exportArchive", "-archivePath", "foo.xcarchive"],
                ["xcodebuild", "-exportNotarizedApp"],
                ["xcodebuild", "-downloadPlatform", "iOS"],
            ]
            for bad in rejected {
                #expect(throws: SwiftBuildQueueError.self) {
                    _ = try SwiftBuildCommandPlanner.validate(
                        command: bad,
                        workingDirectory: cwd.path,
                        executableResolver: Self.fakeTrustedResolver
                    )
                }
            }
        }

        @Test("Planner injects -j / -jobs respecting explicit flags, -- separator, and env sanitization")
        func plannerParallelismAndEnvironment() throws {
            let cwd = try Self.makeTempDir()
            defer { try? FileManager.default.removeItem(at: cwd) }

            let config = SwiftBuildQueueConfiguration(
                maxConcurrentJobs: 2,
                configuredCompilerJobs: 0,
                hostProcessorCount: 8
            )
            #expect(config.effectiveCompilerJobs == 4)

            // 1. swift test inserts -j BEFORE `--` passthrough delimiter
            let testCmd = try SwiftBuildCommandPlanner.validate(
                command: ["swift", "test", "--", "--filter", "MySuite"],
                workingDirectory: cwd.path,
                environment: [
                    "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
                    "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
                    "LD_PRELOAD": "/tmp/evil.so",
                    "BASH_ENV": "/tmp/evil.sh",
                    "ZDOTDIR": "/tmp/z",
                ],
                executableResolver: Self.fakeTrustedResolver
            )
            let testSpec = SwiftBuildCommandPlanner.finalizeForLaunch(
                validated: testCmd,
                jobID: UUID(),
                configuration: config
            )
            #expect(testSpec.effectiveCompilerJobs == 4)
            #expect(testSpec.compilerJobsSource == .auto)
            #expect(testSpec.arguments == ["test", "-j", "4", "--", "--filter", "MySuite"])
            #expect(testSpec.environment["DEVELOPER_DIR"] == "/Applications/Xcode.app/Contents/Developer")
            #expect(testSpec.environment["DYLD_INSERT_LIBRARIES"] == nil)
            #expect(testSpec.environment["LD_PRELOAD"] == nil)
            #expect(testSpec.environment["BASH_ENV"] == nil)
            #expect(testSpec.environment["ZDOTDIR"] == nil)

            // 2. Explicit -j / --jobs / -jobs / IDEBuildOperationMaxNumberOfConcurrentCompileTasks wins
            let explicitSwift = try SwiftBuildCommandPlanner.validate(
                command: ["swift", "build", "--jobs=2"],
                workingDirectory: cwd.path,
                requestedCompilerJobs: 6,
                executableResolver: Self.fakeTrustedResolver
            )
            let explicitSwiftSpec = SwiftBuildCommandPlanner.finalizeForLaunch(
                validated: explicitSwift,
                jobID: UUID(),
                configuration: config
            )
            #expect(explicitSwiftSpec.effectiveCompilerJobs == nil)
            #expect(explicitSwiftSpec.compilerJobsSource == .explicitArgument)
            #expect(explicitSwiftSpec.arguments == ["build", "--jobs=2"])

            // 3. xcodebuild injects -jobs, unless IDEBuildOperationMaxNumberOfConcurrentCompileTasks is already set
            let xcbAuto = try SwiftBuildCommandPlanner.validate(
                command: ["xcodebuild", "-scheme", "Demo", "build"],
                workingDirectory: cwd.path,
                requestedCompilerJobs: 3,
                executableResolver: Self.fakeTrustedResolver
            )
            let xcbAutoSpec = SwiftBuildCommandPlanner.finalizeForLaunch(
                validated: xcbAuto,
                jobID: UUID(),
                configuration: config
            )
            #expect(xcbAutoSpec.effectiveCompilerJobs == 3)
            #expect(xcbAutoSpec.compilerJobsSource == .jobOverride)
            #expect(xcbAutoSpec.arguments == ["-jobs", "3", "-scheme", "Demo", "build"])

            let xcbExplicit = try SwiftBuildCommandPlanner.validate(
                command: ["xcodebuild", "-scheme", "Demo", "IDEBuildOperationMaxNumberOfConcurrentCompileTasks=5", "build"],
                workingDirectory: cwd.path,
                executableResolver: Self.fakeTrustedResolver
            )
            let xcbExplicitSpec = SwiftBuildCommandPlanner.finalizeForLaunch(
                validated: xcbExplicit,
                jobID: UUID(),
                configuration: config
            )
            #expect(xcbExplicitSpec.effectiveCompilerJobs == nil)
            #expect(xcbExplicitSpec.compilerJobsSource == .explicitArgument)
            #expect(!xcbExplicitSpec.arguments.contains("-jobs"))
        }

        @Test("Workspace detection handles Git directory, linked worktree .git file, and canonical non-Git dirs")
        func workspaceKeyResolution() throws {
            let root = try Self.makeTempDir()
            defer { try? FileManager.default.removeItem(at: root) }

            // Primary repo with `.git` directory
            let primaryRepo = root.appendingPathComponent("primary", isDirectory: true)
            let primarySubdir = primaryRepo.appendingPathComponent("Sources/App", isDirectory: true)
            try FileManager.default.createDirectory(at: primaryRepo.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: primarySubdir, withIntermediateDirectories: true)

            // Linked worktree with `.git` FILE
            let worktree = primaryRepo.appendingPathComponent(".worktrees/feature-x", isDirectory: true)
            let worktreeSubdir = worktree.appendingPathComponent("Tests", isDirectory: true)
            try FileManager.default.createDirectory(at: worktreeSubdir, withIntermediateDirectories: true)
            try Data("gitdir: ../../.git/worktrees/feature-x\n".utf8).write(to: worktree.appendingPathComponent(".git"))

            // Non-Git directory + symlink to it
            let plainDir = root.appendingPathComponent("plain", isDirectory: true)
            try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
            let symlinkDir = root.appendingPathComponent("plain-link")
            try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: plainDir)

            let keyPrimaryRoot = try SwiftBuildCommandPlanner.resolveWorkspaceKey(
                workingDirectory: SwiftBuildCommandPlanner.canonicalizeWorkingDirectory(primaryRepo.path),
                explicitKey: nil
            )
            let keyPrimarySub = try SwiftBuildCommandPlanner.resolveWorkspaceKey(
                workingDirectory: SwiftBuildCommandPlanner.canonicalizeWorkingDirectory(primarySubdir.path),
                explicitKey: nil
            )
            let keyWorktreeSub = try SwiftBuildCommandPlanner.resolveWorkspaceKey(
                workingDirectory: SwiftBuildCommandPlanner.canonicalizeWorkingDirectory(worktreeSubdir.path),
                explicitKey: nil
            )
            let keyPlain = try SwiftBuildCommandPlanner.resolveWorkspaceKey(
                workingDirectory: SwiftBuildCommandPlanner.canonicalizeWorkingDirectory(plainDir.path),
                explicitKey: nil
            )
            let keySymlink = try SwiftBuildCommandPlanner.resolveWorkspaceKey(
                workingDirectory: SwiftBuildCommandPlanner.canonicalizeWorkingDirectory(symlinkDir.path),
                explicitKey: nil
            )

            #expect(keyPrimaryRoot == keyPrimarySub)
            #expect(keyWorktreeSub != keyPrimaryRoot)
            #expect(keyWorktreeSub.hasSuffix("feature-x"))
            #expect(keyPlain == keySymlink)
        }

        // MARK: - AC-1 / AC-2 / AC-3 / P2-1: Work-Conserving Fairness & Dynamic Parallelism

        @Test("Work-conserving scheduler runs B1 while A2 waits behind A1, and computes compilerJobs at actual start")
        func workConservingSchedulingAndStartTimeCompilerJobs() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-state")
            let wsA = try Self.makeTempDir(prefix: "bq-ws-a")
            let wsB = try Self.makeTempDir(prefix: "bq-ws-b")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: wsA)
                try? FileManager.default.removeItem(at: wsB)
            }

            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 2,
                configuredCompilerJobs: 0,
                hostProcessorCount: 8,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )

            // Submit A1 (runs immediately), A2 (queued behind A1 on same workspace), B1 (runs immediately on free slot!)
            let (a1, a1Pos) = try await service.submit(command: ["swift", "build"], workingDirectory: wsA.path, label: "A1", owner: .localOperator)
            #expect(a1.state == .running)
            #expect(a1Pos == nil)
            let procA1 = await harness.waitForSpawn(at: 0)
            #expect(procA1.launchSpec.effectiveCompilerJobs == 4)

            let (a2, a2Pos) = try await service.submit(command: ["swift", "build"], workingDirectory: wsA.path, label: "A2", owner: .localOperator)
            #expect(a2.state == .queued)
            #expect(a2Pos == 1)

            let (b1, b1Pos) = try await service.submit(command: ["swift", "build"], workingDirectory: wsB.path, label: "B1", owner: .localOperator)
            #expect(b1.state == .running)
            #expect(b1Pos == nil)
            let procB1 = await harness.waitForSpawn(at: 1)
            #expect(procB1.launchSpec.effectiveCompilerJobs == 4)

            // Dynamically lower maxConcurrentJobs from 2 -> 1 while A1 and B1 are both running:
            // BOTH running jobs stay alive, and A2 must wait until active count drops to 0.
            let lowered = await service.updateConfiguration(maxConcurrentJobs: 1, configuredCompilerJobs: nil)
            #expect(lowered.maxConcurrentJobs == 1)
            #expect(lowered.effectiveCompilerJobs == 8)
            #expect(!procA1.wasTerminated)
            #expect(!procB1.wasTerminated)

            // Finish A1 -> B1 is still running (1 == maxConcurrentJobs), so A2 STILL waits!
            procA1.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(30))
            let a2StillQueued = await service.job(id: a2.id)?.0
            #expect(a2StillQueued?.state == .queued)
            #expect(harness.spawnedCount == 2)

            // Finish B1 -> now A2 starts, AND its compilerJobs is computed AT START TIME (8, not 4!).
            procB1.finish(exitCode: 0)
            let procA2 = await harness.waitForSpawn(at: 2)
            #expect(procA2.launchSpec.effectiveCompilerJobs == 8)
            #expect(procA2.launchSpec.compilerJobsSource == .auto)
            procA2.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(30))

            let finalSnap = await service.snapshot()
            #expect(finalSnap.runningJobs.isEmpty)
            #expect(finalSnap.queuedJobs.isEmpty)
            #expect(finalSnap.recentCompletedJobs.count == 3)
        }

        @Test("Raising maxConcurrentJobs immediately wakes eligible queued jobs")
        func raisingMaxParallelWakesQueuedImmediately() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-wake-state")
            let ws1 = try Self.makeTempDir(prefix: "bq-wake-1")
            let ws2 = try Self.makeTempDir(prefix: "bq-wake-2")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws1)
                try? FileManager.default.removeItem(at: ws2)
            }

            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                configuredCompilerJobs: 0,
                hostProcessorCount: 8,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )

            _ = try await service.submit(command: ["swift", "build"], workingDirectory: ws1.path, owner: .localOperator)
            let proc1 = await harness.waitForSpawn(at: 0)

            let (job2, pos2) = try await service.submit(command: ["swift", "build"], workingDirectory: ws2.path, owner: .localOperator)
            #expect(job2.state == .queued)
            #expect(pos2 == 1)
            #expect(harness.spawnedCount == 1)

            // Increase maxConcurrentJobs 1 -> 2: job2 must wake and spawn immediately while job1 still runs!
            _ = await service.updateConfiguration(maxConcurrentJobs: 2, configuredCompilerJobs: nil)
            let proc2 = await harness.waitForSpawn(at: 1)
            #expect(proc2.launchSpec.effectiveCompilerJobs == 4)

            proc1.finish(exitCode: 0)
            proc2.finish(exitCode: 0)
        }

        // MARK: - AC-4 / P2-2: Real POSIX Process-Group Isolation & Cancellation

        @Test("Real POSIX cancel terminates both root build process and grandchild process group cleanly")
        func realPosixProcessGroupCancellationKillsGrandchild() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-pg-state")
            let ws = try Self.makeTempDir(prefix: "bq-pg-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let pidFile = ws.appendingPathComponent("grandchild.pid")
            let scriptFile = ws.appendingPathComponent("spawn-child.sh")
            let script = """
            #!/bin/sh
            /bin/sleep 60 &
            CHILD_PID=$!
            echo "$CHILD_PID" > "\(pidFile.path)"
            echo "ready:$CHILD_PID"
            wait "$CHILD_PID"
            """
            try Data(script.utf8).write(to: scriptFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptFile.path)

            // Test-only resolver redirects `swiftc` to `/bin/sh` so we exercise the real
            // `POSIXSwiftBuildProcess` (posix_spawn + POSIX_SPAWN_SETPGROUP + kill(-pgid, ...)).
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                configuredCompilerJobs: 0,
                hostProcessorCount: 4,
                cancelGraceSeconds: 0.4,
                processRunner: .live,
                executableResolver: { _ in (.swiftc, "/bin/sh") }
            )

            // Pass explicit `-j 1` so planner doesn't inject `-j` before the script path.
            let (job, _) = try await service.submit(
                command: ["swiftc", scriptFile.path, "-j", "1"],
                workingDirectory: ws.path,
                label: "real-pg-cancel",
                owner: .localOperator
            )

            // Wait until grandchild PID file appears (max 5s).
            var grandchildPID: Int32?
            for _ in 0..<100 {
                if
                    let content = try? String(contentsOf: pidFile, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    let parsed = Int32(content), parsed > 0 {
                    grandchildPID = parsed
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let childPID = try #require(grandchildPID)
            let runningRecord = try #require(await service.job(id: job.id)?.0)
            let rootPID = try #require(runningRecord.processID)
            #expect(kill(childPID, 0) == 0)
            // Verify child is in the isolated build process group (pgid == rootPID).
            #expect(getpgid(childPID) == rootPID)

            // Active build snapshot must contain the root process for P1-1 enforcement.
            let activeSnapshot = service.activeBuildProcessesSnapshot()
            #expect(activeSnapshot.contains { $0.processID == rootPID })

            // Cancel and verify BOTH root and grandchild terminate cleanly.
            let (cancelled, alreadyTerminal) = try await service.cancel(jobID: job.id, reason: "test_cancel")
            #expect(!alreadyTerminal)
            #expect(cancelled.cancellationReason == "test_cancel")

            // Wait for completion event / exit reaping (max 3s).
            var finalState: SwiftBuildJobState = cancelled.state
            for _ in 0..<60 {
                if let current = await service.job(id: job.id)?.0, current.state.isTerminal {
                    finalState = current.state
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(finalState == .cancelled)

            // Allow kernel a brief moment to reap grandchild after kill(-pgid, ...).
            var childDead = false
            for _ in 0..<40 {
                if kill(childPID, 0) != 0, errno == ESRCH {
                    childDead = true
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(childDead)
            #expect(service.activeBuildProcessesSnapshot().isEmpty)
        }

        // MARK: - AC-4 / P2-3: Log Persistence, Truncation, Bounded Retention & Decoupled Streaming

        @Test("Logs survive subscriber disconnect, fast completion delivers cleanly, truncation never deadlocks, and retention prunes old logs")
        func logDecouplingTruncationAndRetention() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-log-state")
            let ws = try Self.makeTempDir(prefix: "bq-log-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                maxLogBytesPerJob: 256,
                maxRetainedCompletedJobs: 2,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )

            // 1. Disconnected subscriber does NOT abort job; big output truncates cleanly without deadlock.
            let (job1, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "job1", owner: .localOperator)
            let proc1 = await harness.waitForSpawn(at: 0)
            let sub1 = try await service.subscribe(jobID: job1.id, includeLogs: true)
            await sub1.unsubscribe() // disconnect immediately

            proc1.emit("line-1\n")
            proc1.emit(String(repeating: "x", count: 4096) + "\n")
            proc1.emit("after-truncation\n")
            proc1.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(40))

            let (done1, lines1, _) = try await service.readLogs(jobID: job1.id, tailLines: 50)
            #expect(done1.state == .succeeded)
            #expect(done1.exitCode == 0)
            #expect(done1.logTruncated)
            #expect(lines1.contains("line-1"))
            #expect(lines1.contains { $0.contains("log truncated at 256 bytes") })

            // Cancel-after-finish race must preserve succeeded state and exit code 0.
            let (afterCancel, alreadyTerminal) = try await service.cancel(jobID: job1.id, reason: "late_cancel")
            #expect(alreadyTerminal)
            #expect(afterCancel.state == .succeeded)
            #expect(afterCancel.exitCode == 0)

            // Subscribing AFTER fast completion returns terminal job + logs immediately.
            let lateSub = try await service.subscribe(jobID: job1.id, includeLogs: true)
            #expect(lateSub.job.state == .succeeded)
            #expect(lateSub.stream == nil)
            #expect(!lateSub.initialLines.isEmpty)

            // 2. Retention cap (2): completing 2 more jobs evicts job1 and deletes its log file.
            let job1LogURL = URL(fileURLWithPath: done1.logPath)
            #expect(FileManager.default.fileExists(atPath: job1LogURL.path))

            let (job2, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "job2", owner: .localOperator)
            let proc2 = await harness.waitForSpawn(at: 1)
            proc2.emit("job2-ok\n")
            proc2.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(30))

            let (job3, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "job3", owner: .localOperator)
            let proc3 = await harness.waitForSpawn(at: 2)
            proc3.emit("job3-ok\n")
            proc3.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(30))

            #expect(await service.job(id: job1.id) == nil)
            #expect(!FileManager.default.fileExists(atPath: job1LogURL.path))
            #expect(await service.job(id: job2.id)?.0.state == .succeeded)
            #expect(await service.job(id: job3.id)?.0.state == .succeeded)
        }

        // MARK: - AC-5 / P1-1: Security & Kernel Peer Authorization

        @Test("Managed build descendants (ancestry and reparented PGID) are denied operator commands and nested builds")
        func managedBuildPrivilegeDenialAndAgentOwnership() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-auth-state")
            let ws = try Self.makeTempDir(prefix: "bq-auth-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 2,
                hostProcessorCount: 8,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )

            let uid = getuid()
            func makePeer(chain: [PluginIngressPeer.Process]) throws -> PluginIngressPeer {
                let byPID = Dictionary(uniqueKeysWithValues: chain.map { ($0.processID, $0) })
                let first = try #require(chain.first)
                return try #require(PluginIngressPeer.capture(peerPID: first.processID, userID: uid) { byPID[$0] })
            }

            let procAgentARoot = PluginIngressPeer.Process(processID: 1100, parentProcessID: 1, userID: uid, startSeconds: 10, startMicroseconds: 1, processGroupID: 1100)
            let procAgentBRoot = PluginIngressPeer.Process(processID: 1200, parentProcessID: 1, userID: uid, startSeconds: 10, startMicroseconds: 2, processGroupID: 1200)

            let agentA = ManagedAgentProcessSnapshot.AgentProcess(processID: procAgentARoot.processID, runtimeID: procAgentARoot.runtimeID)
            let agentB = ManagedAgentProcessSnapshot.AgentProcess(processID: procAgentBRoot.processID, runtimeID: procAgentBRoot.runtimeID)

            let authorizer = CLICallerAuthorizer(
                isOperatorCLIEnabled: { true },
                managedAgents: {
                    ManagedAgentProcessSnapshot(
                        agents: [agentA, agentB],
                        managedBuildProcesses: service.activeBuildProcessesSnapshot()
                    )
                }
            )

            let peerAgentA = try makePeer(chain: [
                .init(processID: 1105, parentProcessID: 1100, userID: uid, startSeconds: 20, startMicroseconds: 10, processGroupID: 1100),
                procAgentARoot,
            ])
            let peerAgentB = try makePeer(chain: [
                .init(processID: 1205, parentProcessID: 1200, userID: uid, startSeconds: 20, startMicroseconds: 20, processGroupID: 1200),
                procAgentBRoot,
            ])
            let peerOperator = try makePeer(chain: [
                .init(processID: 9001, parentProcessID: 1, userID: uid, startSeconds: 90, startMicroseconds: 0, processGroupID: 9001),
            ])

            // 1. Agent A submits a build -> allowed!
            let submitReq = JSONRPCRequest(
                id: "sub-a",
                method: "build.submit",
                params: [
                    "command": .array([.string("swift"), .string("build")]),
                    "cwd": .string(ws.path),
                ]
            )
            let submitResp = await SwiftBuildQueueCLIService.handle(
                submitReq,
                peer: peerAgentA,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(submitResp.ok)
            let jobIDString = try #require(submitResp.result?["job"]?.objectValue?["id"]?.stringValue)
            let proc = await harness.waitForSpawn(at: 0)
            // Wait briefly for runReservedJob to register activeBuildProcesses.
            try await Task.sleep(for: .milliseconds(25))

            // 2. Direct child of build process (via ancestry) is blocked from operator & nested build!
            let buildChildByAncestry = try makePeer(chain: [
                .init(processID: proc.pid + 100, parentProcessID: proc.pid, userID: uid, startSeconds: 200, startMicroseconds: 500, processGroupID: proc.pid),
                .init(processID: proc.pid, parentProcessID: 1, userID: uid, startSeconds: 100, startMicroseconds: 0, processGroupID: proc.pid),
            ])
            // 3. Reparented grandchild (parent PID = 1, only PGID matches build root!) is ALSO blocked!
            let buildGrandchildReparented = try makePeer(chain: [
                .init(processID: proc.pid + 200, parentProcessID: 1, userID: uid, startSeconds: 200, startMicroseconds: 600, processGroupID: proc.pid),
            ])

            for buildPeer in [buildChildByAncestry, buildGrandchildReparented] {
                // Must fail CLICallerAuthorizer.operatorStandard (protects ALL CtrlX operator RPCs, not just build.*!)
                await #expect(throws: CLICallerAuthorizationError.self) {
                    try await authorizer.authorize(.operatorStandard, peer: buildPeer)
                }
                // Must fail build.config.set
                let cfgResp = await SwiftBuildQueueCLIService.handle(
                    JSONRPCRequest(id: "cfg", method: "build.config.set", params: ["max_parallel": .int(4)]),
                    peer: buildPeer,
                    service: service,
                    authorizer: authorizer,
                    persistConfiguration: { _ in }
                )
                #expect(!cfgResp.ok)
                #expect(cfgResp.error?.code == "operator_only")

                // Must fail nested build.submit
                let nestedResp = await SwiftBuildQueueCLIService.handle(
                    submitReq,
                    peer: buildPeer,
                    service: service,
                    authorizer: authorizer,
                    persistConfiguration: { _ in }
                )
                #expect(!nestedResp.ok)
                #expect(nestedResp.error?.code == "nested_build_denied")

                // Must fail build.cancel
                let cancelResp = await SwiftBuildQueueCLIService.handle(
                    JSONRPCRequest(id: "c", method: "build.cancel", params: ["job_id": .string(jobIDString)]),
                    peer: buildPeer,
                    service: service,
                    authorizer: authorizer,
                    persistConfiguration: { _ in }
                )
                #expect(!cancelResp.ok)
                #expect(cancelResp.error?.code == "operator_only")
            }

            // 4. Agent B CANNOT cancel Agent A's job, and CANNOT change queue config
            let crossCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "cb", method: "build.cancel", params: ["job_id": .string(jobIDString)]),
                peer: peerAgentB,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!crossCancel.ok)
            #expect(crossCancel.error?.code == "operator_only")

            let agentConfigResp = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "acfg", method: "build.config.set", params: ["max_parallel": .int(3)]),
                peer: peerAgentA,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!agentConfigResp.ok)
            #expect(agentConfigResp.error?.code == "operator_only")

            // 5. Local operator CAN change config
            let persisted = LockIsolated<SwiftBuildQueueConfiguration?>(nil)
            let opConfigResp = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "ocfg", method: "build.config.set", params: ["max_parallel": .int(3), "compiler_jobs": .int(2)]),
                peer: peerOperator,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { config in persisted.setValue(config) }
            )
            #expect(opConfigResp.ok)
            #expect(persisted.value?.maxConcurrentJobs == 3)
            #expect(persisted.value?.configuredCompilerJobs == 2)

            // 6. Agent A CAN cancel its own job
            let ownCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "ca", method: "build.cancel", params: ["job_id": .string(jobIDString)]),
                peer: peerAgentA,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(ownCancel.ok)
            #expect(proc.wasTerminated)
        }

        // MARK: - AC-6 / P2-2: Installer Quit Protection & Normal Shutdown

        @MainActor
        @Test("AppShutdownDelegate rejects installer quit when build queue is busy and allows normal quit")
        func installerQuitRejectionAndNormalShutdown() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-quit-state")
            let ws = try Self.makeTempDir(prefix: "bq-quit-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )

            // Idle: installer quit is NOT rejected
            #expect(service.installerQuitRejectionReason() == nil)

            // Submit 1 running + 1 queued job
            let (j1, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "j1", owner: .localOperator)
            let proc1 = await harness.waitForSpawn(at: 0)
            let (j2, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "j2", owner: .localOperator)
            #expect(service.installerQuitRejectionReason() != nil)

            // Installer quit request must be REJECTED (.terminateCancel) without calling onShouldTerminate!
            let terminateCalled = LockIsolated(false)
            withDependencies {
                $0[InstallerQuitRequestClient.self] = InstallerQuitRequestClient(
                    rejectionReason: { nil },
                    isInstallerQuitRequest: { true }
                )
            } operation: {
                let delegate = AppShutdownDelegate()
                delegate.installerQuitBusyReason = { service.installerQuitRejectionReason() }
                delegate.onShouldTerminate = { terminateCalled.setValue(true) }
                let reply = delegate.applicationShouldTerminate(.shared)
                #expect(reply == .terminateCancel)
                #expect(!terminateCalled.value)
            }

            // Verify real AppleEvent discrimination (`cxdl` present vs normal quit AppleEvent).
            let installerEvent = NSAppleEventDescriptor.appleEvent(
                withEventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEQuitApplication),
                targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            installerEvent.setParam(
                NSAppleEventDescriptor(string: String(Int(Date().timeIntervalSince1970) + 60)),
                forKeyword: InstallerQuitRequestClient.deadlineKeyword
            )
            let normalQuitEvent = NSAppleEventDescriptor.appleEvent(
                withEventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEQuitApplication),
                targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            #expect(InstallerQuitRequestClient.isInstallerQuitEvent(installerEvent))
            #expect(!InstallerQuitRequestClient.isInstallerQuitEvent(normalQuitEvent))
            #expect(!InstallerQuitRequestClient.isInstallerQuitEvent(nil))

            // Normal user quit (isInstallerQuitRequest == false) MUST proceed and clean up queue!
            let shutdownCompleted = LockIsolated(false)
            await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[InstallerQuitRequestClient.self] = InstallerQuitRequestClient(
                    rejectionReason: { nil },
                    isInstallerQuitRequest: { false }
                )
            } operation: { @MainActor in
                let delegate = AppShutdownDelegate()
                delegate.installerQuitBusyReason = { service.installerQuitRejectionReason() }
                delegate.replyHandler = { }
                delegate.onShouldTerminate = {
                    await service.shutdown()
                    shutdownCompleted.setValue(true)
                }
                let reply = delegate.applicationShouldTerminate(.shared)
                #expect(reply == .terminateLater)
                for _ in 0..<50 where !shutdownCompleted.value {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                #expect(shutdownCompleted.value)
            }

            #expect(proc1.wasTerminated)
            #expect(await service.job(id: j1.id)?.0.state == .cancelled)
            #expect(await service.job(id: j2.id)?.0.state == .cancelled)
            #expect(await service.job(id: j2.id)?.0.cancellationReason == "host_shutdown")
            #expect(service.installerQuitRejectionReason() == nil)

            // New submissions after shutdown are rejected with host_shutting_down.
            await #expect(throws: SwiftBuildQueueError.hostShuttingDown) {
                _ = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, owner: .localOperator)
            }
        }

        @Test("CLICallerAuthorizer requires kernel peer identity for all build.* methods and monitor tracks live snapshots")
        func peerRequirementAndMonitorUpdates() async throws {
            #expect(CLICallerAuthorizer.requiresPeer(for: "build.submit"))
            #expect(CLICallerAuthorizer.requiresPeer(for: "build.cancel"))
            #expect(CLICallerAuthorizer.requiresPeer(for: "build.config.set"))
            #expect(CLICallerAuthorizer.requiresPeer(for: "build.clear_completed"))
            #expect(CLICallerAuthorizer.requiresPeer(for: "build.wait"))

            let stateRoot = try Self.makeTempDir(prefix: "bq-mon-state")
            let ws = try Self.makeTempDir(prefix: "bq-mon-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let monitor = await MainActor.run { SwiftBuildQueueMonitor() }
            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver,
                onSnapshotChanged: { snapshot in
                    monitor.apply(snapshot)
                }
            )

            let (j1, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "mon-1", owner: .localOperator)
            let proc1 = await harness.waitForSpawn(at: 0)
            let (j2, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "mon-2", owner: .localOperator)
            try await Task.sleep(for: .milliseconds(40))

            let midCounts = await MainActor.run { (monitor.runningJobs.count, monitor.queuedJobs.count, monitor.unfinishedCount) }
            #expect(midCounts.0 == 1)
            #expect(midCounts.1 == 1)
            #expect(midCounts.2 == 2)

            proc1.finish(exitCode: 0)
            let proc2 = await harness.waitForSpawn(at: 1)
            proc2.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(40))

            let endCounts = await MainActor.run { (monitor.runningJobs.count, monitor.queuedJobs.count, monitor.recentCompletedJobs.count) }
            #expect(endCounts.0 == 0)
            #expect(endCounts.1 == 0)
            #expect(endCounts.2 == 2)
            #expect(await service.job(id: j1.id)?.0.state == .succeeded)
            #expect(await service.job(id: j2.id)?.0.state == .succeeded)

            let cleared = await service.clearCompleted()
            #expect(cleared == 2)
            try await Task.sleep(for: .milliseconds(30))
            let afterClear = await MainActor.run { monitor.recentCompletedJobs.count }
            #expect(afterClear == 0)
        }

        @MainActor
        @Test("AppSettings persists and clamps Swift build queue parallelism configuration")
        func settingsClampingAndPersistence() {
            let preferences = PreferencesService.inMemory()
            withDependencies {
                $0[PreferencesService.self] = preferences
            } operation: {
                let settings = AppSettings()
                #expect(settings.swiftBuildQueueMaxParallel == 1)
                #expect(settings.swiftBuildQueueCompilerJobs == 0)

                settings.swiftBuildQueueMaxParallel = 999
                #expect(settings.swiftBuildQueueMaxParallel == SwiftBuildCommandPlanner.defaultHostProcessorCount())

                settings.swiftBuildQueueMaxParallel = 0
                #expect(settings.swiftBuildQueueMaxParallel == 1)

                settings.swiftBuildQueueCompilerJobs = -5
                #expect(settings.swiftBuildQueueCompilerJobs == 0)

                let targetParallel = min(2, SwiftBuildCommandPlanner.defaultHostProcessorCount())
                settings.swiftBuildQueueMaxParallel = targetParallel
                settings.swiftBuildQueueCompilerJobs = 2

                let reloaded = AppSettings()
                #expect(reloaded.swiftBuildQueueMaxParallel == targetParallel)
                #expect(reloaded.swiftBuildQueueCompilerJobs == 2)
            }
        }

        // MARK: - Review Round 1 Regressions (P1-1, P2-2 .. P2-8, P3-1)

        @Test("P1-1: Surviving same-PGID background child stays denied after build root exits normally and prunes on ESRCH")
        func survivingChildStaysDeniedAfterRootExits() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-p1-state")
            let ws = try Self.makeTempDir(prefix: "bq-p1-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let pidFile = ws.appendingPathComponent("bg.pid")
            let scriptFile = ws.appendingPathComponent("bg-helper.sh")
            // Spawn background helper with redirected stdio so root exits immediately while child lives in same PGID.
            let script = """
            #!/bin/sh
            /bin/sleep 30 >/dev/null 2>&1 </dev/null &
            BG_PID=$!
            echo "$BG_PID" > "\(pidFile.path)"
            echo "root-exiting"
            exit 0
            """
            try Data(script.utf8).write(to: scriptFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptFile.path)

            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: .live,
                executableResolver: { _ in (.swiftc, "/bin/sh") }
            )

            let (job, _) = try await service.submit(
                command: ["swiftc", scriptFile.path, "-j", "1"],
                workingDirectory: ws.path,
                label: "p1-root-exit",
                owner: .localOperator
            )

            // Wait for root build job to finish normally (`succeeded`).
            var finishedRecord: SwiftBuildJobRecord?
            for _ in 0..<100 {
                if let current = await service.job(id: job.id)?.0, current.state.isTerminal {
                    finishedRecord = current
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            let done = try #require(finishedRecord)
            #expect(done.state == .succeeded)
            #expect(done.exitCode == 0)
            let rootPID = try #require(done.processID)

            let bgPIDText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            let bgPID = try #require(Int32(bgPIDText))
            defer { _ = Darwin.kill(bgPID, SIGKILL) }

            #expect(Darwin.kill(bgPID, 0) == 0)
            #expect(getpgid(bgPID) == rootPID)

            // Real kernel peer capture for the surviving child after root has already exited.
            let childPeer = try #require(PluginIngressPeerClient.liveValue.captureProcess(bgPID))
            let authorizer = CLICallerAuthorizer(
                isOperatorCLIEnabled: { true },
                managedAgents: {
                    ManagedAgentProcessSnapshot(
                        agents: [],
                        managedBuildProcesses: service.activeBuildProcessesSnapshot()
                    )
                }
            )

            // Surviving child MUST remain tracked and denied operator & nested-build permissions!
            #expect(service.activeBuildProcessesSnapshot().contains { $0.processID == rootPID })
            await #expect(throws: CLICallerAuthorizationError.self) {
                try await authorizer.authorize(.operatorStandard, peer: childPeer)
            }
            let cfgResp = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p1-cfg", method: "build.config.set", params: ["max_parallel": .int(2)]),
                peer: childPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!cfgResp.ok)
            #expect(cfgResp.error?.code == "operator_only")

            let nestResp = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p1-nest", method: "build.submit", params: ["command": .array([.string("swift"), .string("build")]), "cwd": .string(ws.path)]),
                peer: childPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!nestResp.ok)
            #expect(nestResp.error?.code == "nested_build_denied")

            // Once the surviving child exits (`ESRCH`), the retained PGID is lazily pruned!
            _ = Darwin.kill(bgPID, SIGKILL)
            var pruned = false
            for _ in 0..<60 {
                if Darwin.kill(bgPID, 0) != 0, errno == ESRCH {
                    if service.activeBuildProcessesSnapshot().isEmpty {
                        pruned = true
                        break
                    }
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(pruned)
        }

        @Test("P2-3: Background child inheriting stdout pipe cannot hold the build slot open after root exits")
        func inheritedPipeDoesNotBlockSlotAfterRootExits() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-p23-state")
            let ws = try Self.makeTempDir(prefix: "bq-p23-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let pidFile = ws.appendingPathComponent("pipe-child.pid")
            let script1 = ws.appendingPathComponent("inherit-pipe.sh")
            // Intentionally keep stdout/stderr inherited by background sleep 30!
            let content1 = """
            #!/bin/sh
            /bin/sleep 30 &
            echo "$!" > "\(pidFile.path)"
            echo "first-root-finished"
            exit 0
            """
            try Data(content1.utf8).write(to: script1)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script1.path)

            let script2 = ws.appendingPathComponent("second.sh")
            try Data("#!/bin/sh\necho second-ok\nexit 0\n".utf8).write(to: script2)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script2.path)

            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: .live,
                executableResolver: { _ in (.swiftc, "/bin/sh") }
            )

            let (job1, _) = try await service.submit(
                command: ["swiftc", script1.path, "-j", "1"],
                workingDirectory: ws.path,
                label: "pipe-holder",
                owner: .localOperator
            )
            let (job2, _) = try await service.submit(
                command: ["swiftc", script2.path, "-j", "1"],
                workingDirectory: ws.path,
                label: "queued-follower",
                owner: .localOperator
            )

            defer {
                if
                    let raw = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                    let pid = Int32(raw), pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }

            // Both jobs must complete promptly (< 4s, nowhere near sleep 30!).
            var j1Done = false
            var j2Done = false
            for _ in 0..<80 {
                if await service.job(id: job1.id)?.0.state.isTerminal == true { j1Done = true }
                if await service.job(id: job2.id)?.0.state.isTerminal == true { j2Done = true }
                if j1Done, j2Done { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(j1Done)
            #expect(j2Done)

            let (rec1, lines1, _) = try await service.readLogs(jobID: job1.id)
            let (rec2, lines2, _) = try await service.readLogs(jobID: job2.id)
            #expect(rec1.state == .succeeded)
            #expect(rec1.exitCode == 0)
            #expect(lines1.contains("first-root-finished"))
            #expect(rec2.state == .succeeded)
            #expect(lines2.contains("second-ok"))
        }

        @MainActor
        @Test("P2-2: Accepted installer quit atomically closes admission before async pre-shutdown stages finish, while expired request leaves queue open")
        func atomicInstallerQuitAdmissionLock() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-p22-state")
            let ws = try Self.makeTempDir(prefix: "bq-p22-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let harness = MockRunnerHarness()
            harness.autoFinishExitCode = 0
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )

            // 1. Expired installer quit MUST be rejected WITHOUT closing admission!
            withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[InstallerQuitRequestClient.self] = InstallerQuitRequestClient(
                    rejectionReason: { "Installer Quit request expired before cleanup started." },
                    isInstallerQuitRequest: { true }
                )
            } operation: {
                let delegate = AppShutdownDelegate()
                delegate.installerQuitBusyReason = { service.tryBeginInstallerQuitShutdown() }
                delegate.onShouldTerminate = { await service.shutdown() }
                #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
            }
            let (smokeJob, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, owner: .localOperator)
            try await Task.sleep(for: .milliseconds(30))
            #expect(await service.job(id: smokeJob.id)?.0.state == .succeeded)

            // 2. Valid idle installer quit atomically closes admission BEFORE delayed async stages reach `service.shutdown()`.
            let shutdownFinished = LockIsolated(false)
            await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[InstallerQuitRequestClient.self] = InstallerQuitRequestClient(
                    rejectionReason: { nil },
                    isInstallerQuitRequest: { true }
                )
            } operation: { @MainActor in
                let delegate = AppShutdownDelegate()
                delegate.installerQuitBusyReason = { service.tryBeginInstallerQuitShutdown() }
                delegate.replyHandler = { }
                delegate.onShouldTerminate = {
                    // Simulate slow earlier shutdown stages before `swiftBuildQueue.shutdown()`.
                    try? await Task.sleep(for: .milliseconds(100))
                    await service.shutdown()
                    shutdownFinished.setValue(true)
                }
                #expect(delegate.applicationShouldTerminate(.shared) == .terminateLater)

                // Submission during the pre-shutdown async window MUST immediately fail with hostShuttingDown!
                await #expect(throws: SwiftBuildQueueError.hostShuttingDown) {
                    _ = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, owner: .localOperator)
                }

                for _ in 0..<40 where !shutdownFinished.value {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                #expect(shutdownFinished.value)
            }
        }

        @Test("P2-4: Compiler forwarding flags (-Xswiftc/-Xcc/-Xfrontend) do not bypass top-level parallelism injection")
        func forwardingFlagsDoNotBypassParallelismInjection() throws {
            let cwd = try Self.makeTempDir(prefix: "bq-p24-ws")
            defer { try? FileManager.default.removeItem(at: cwd) }

            let config = SwiftBuildQueueConfiguration(maxConcurrentJobs: 2, configuredCompilerJobs: 0, hostProcessorCount: 8)

            // Forwarded flags are NOT top-level SwiftPM parallelism arguments.
            let forwardedCases: [[String]] = [
                ["swift", "build", "-Xswiftc", "-j2"],
                ["swift", "build", "-Xswiftc", "-j", "-Xswiftc", "2"],
                ["swift", "build", "-Xcc", "-j2", "-Xcxx", "-j2", "-Xlinker", "-j2", "-Xmanifest", "-j2", "-Xbuild-tools-swiftc", "-j2"],
                ["swift", "test", "--", "-j2"],
            ]
            for cmd in forwardedCases {
                let validated = try SwiftBuildCommandPlanner.validate(
                    command: cmd,
                    workingDirectory: cwd.path,
                    executableResolver: Self.fakeTrustedResolver
                )
                let spec = SwiftBuildCommandPlanner.finalizeForLaunch(validated: validated, jobID: UUID(), configuration: config)
                #expect(spec.compilerJobsSource == .auto)
                #expect(spec.effectiveCompilerJobs == 4)
                #expect(spec.arguments[1] == "-j" && spec.arguments[2] == "4")
            }

            // Explicit top-level `-j 2` AFTER `-Xswiftc -j2` still wins.
            let combined = try SwiftBuildCommandPlanner.validate(
                command: ["swift", "build", "-Xswiftc", "-j2", "-j", "2"],
                workingDirectory: cwd.path,
                executableResolver: Self.fakeTrustedResolver
            )
            let combinedSpec = SwiftBuildCommandPlanner.finalizeForLaunch(validated: combined, jobID: UUID(), configuration: config)
            #expect(combinedSpec.compilerJobsSource == .explicitArgument)
            #expect(combinedSpec.effectiveCompilerJobs == nil)
            #expect(combinedSpec.arguments == ["build", "-Xswiftc", "-j2", "-j", "2"])

            // swiftc `-Xfrontend -j2` does not suppress top-level swiftc `-j 4`.
            let swiftcFwd = try SwiftBuildCommandPlanner.validate(
                command: ["swiftc", "-Xfrontend", "-j2", "main.swift"],
                workingDirectory: cwd.path,
                executableResolver: Self.fakeTrustedResolver
            )
            let swiftcFwdSpec = SwiftBuildCommandPlanner.finalizeForLaunch(validated: swiftcFwd, jobID: UUID(), configuration: config)
            #expect(swiftcFwdSpec.compilerJobsSource == .auto)
            #expect(swiftcFwdSpec.effectiveCompilerJobs == 4)
            #expect(swiftcFwdSpec.arguments == ["-j", "4", "-Xfrontend", "-j2", "main.swift"])
        }

        @Test("P2-5: Local terminal can cancel its own job when operatorCLIEnabled is false, while other terminals are blocked")
        func localCallerSelfCancelWithOperatorCLIDisabled() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-p25-state")
            let ws = try Self.makeTempDir(prefix: "bq-p25-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 2,
                hostProcessorCount: 4,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )

            let uid = getuid()
            func makePeer(chain: [PluginIngressPeer.Process]) throws -> PluginIngressPeer {
                let byPID = Dictionary(uniqueKeysWithValues: chain.map { ($0.processID, $0) })
                let first = try #require(chain.first)
                return try #require(PluginIngressPeer.capture(peerPID: first.processID, userID: uid) { byPID[$0] })
            }

            let shell1 = PluginIngressPeer.Process(processID: 5100, parentProcessID: 1, userID: uid, startSeconds: 10, startMicroseconds: 1, processGroupID: 5100)
            let shell2 = PluginIngressPeer.Process(processID: 5200, parentProcessID: 1, userID: uid, startSeconds: 10, startMicroseconds: 2, processGroupID: 5200)
            let cli1Submit = try makePeer(chain: [
                .init(processID: 5101, parentProcessID: 5100, userID: uid, startSeconds: 20, startMicroseconds: 1, processGroupID: 5101),
                shell1,
            ])
            let cli1SiblingCancel = try makePeer(chain: [
                .init(processID: 5102, parentProcessID: 5100, userID: uid, startSeconds: 21, startMicroseconds: 1, processGroupID: 5102),
                shell1,
            ])
            let cli2Foreign = try makePeer(chain: [
                .init(processID: 5201, parentProcessID: 5200, userID: uid, startSeconds: 22, startMicroseconds: 1, processGroupID: 5201),
                shell2,
            ])

            // Operator CLI write commands are DISABLED!
            let authorizer = CLICallerAuthorizer(
                isOperatorCLIEnabled: { false },
                managedAgents: {
                    ManagedAgentProcessSnapshot(
                        agents: [],
                        managedBuildProcesses: service.activeBuildProcessesSnapshot()
                    )
                }
            )

            let submitReq = JSONRPCRequest(
                id: "s1",
                method: "build.submit",
                params: ["command": .array([.string("swift"), .string("build")]), "cwd": .string(ws.path)]
            )
            let sub1 = await SwiftBuildQueueCLIService.handle(submitReq, peer: cli1Submit, service: service, authorizer: authorizer, persistConfiguration: { _ in })
            #expect(sub1.ok)
            let job1ID = try #require(sub1.result?["job"]?.objectValue?["id"]?.stringValue)
            _ = await harness.waitForSpawn(at: 0)

            // Different terminal MUST be rejected with operator_disabled.
            let foreignCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "cf", method: "build.cancel", params: ["job_id": .string(job1ID)]),
                peer: cli2Foreign,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!foreignCancel.ok)
            #expect(foreignCancel.error?.code == "operator_disabled")

            // Sibling CLI in the SAME terminal shell CAN cancel its own job even when operatorCLIEnabled == false.
            let sameShellCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "cs", method: "build.cancel", params: ["job_id": .string(job1ID)]),
                peer: cli1SiblingCancel,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(sameShellCancel.ok)

            // Exact same CLI process (`build run` Ctrl-C) CAN cancel its own job too.
            let sub2 = await SwiftBuildQueueCLIService.handle(submitReq, peer: cli1Submit, service: service, authorizer: authorizer, persistConfiguration: { _ in })
            #expect(sub2.ok)
            let job2ID = try #require(sub2.result?["job"]?.objectValue?["id"]?.stringValue)
            _ = await harness.waitForSpawn(at: 1)

            let sameProcessCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "cp", method: "build.cancel", params: ["job_id": .string(job2ID)]),
                peer: cli1Submit,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(sameProcessCancel.ok)
        }

        @Test("P2-6: Log retention cap and clearCompleted enforce bounded managed logs across restarts while protecting concurrent owners and unrelated other.log")
        func logRetentionAndClearAcrossRestarts() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-p26-state")
            let ws = try Self.makeTempDir(prefix: "bq-p26-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let logsDir = stateRoot.appendingPathComponent("build-queue/logs", isDirectory: true)
            func managedJobLogFiles() -> [URL] {
                let entries = (try? FileManager.default.contentsOfDirectory(at: logsDir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])) ?? []
                return entries.filter { url in
                    SwiftBuildQueueService.isManagedJobLogFileName(url.lastPathComponent)
                        && (try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]))?.isRegularFile == true
                        && (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true
                }
            }

            // Session 1 (live Host owner): complete 2 jobs and keep a 3rd job actively running.
            let h1 = MockRunnerHarness()
            let s1 = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                maxRetainedCompletedJobs: 2,
                processRunner: h1.runner(),
                executableResolver: Self.fakeTrustedResolver
            )
            _ = try await s1.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "r1-1", owner: .localOperator)
            let p1 = await h1.waitForSpawn(at: 0)
            p1.emit("r1-1\n")
            p1.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(30))

            _ = try await s1.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "r1-2", owner: .localOperator)
            let p2 = await h1.waitForSpawn(at: 1)
            p2.emit("r1-2\n")
            p2.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(30))

            let (activeJob, _) = try await s1.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "r1-active", owner: .localOperator)
            let pActive = await h1.waitForSpawn(at: 2)
            pActive.emit("running-now\n")
            let activeLogURL = URL(fileURLWithPath: activeJob.logPath)
            #expect(FileManager.default.fileExists(atPath: activeLogURL.path))
            #expect(managedJobLogFiles().count == 3)

            // Place an unrelated `other.log`, `keep.txt`, and directory `build-job-<uuid>.log/` — none may ever be deleted.
            let unrelatedOtherLog = logsDir.appendingPathComponent("other.log")
            let unrelatedFile = logsDir.appendingPathComponent("keep.txt")
            let dirNamedLog = logsDir.appendingPathComponent(SwiftBuildQueueService.jobLogFileName(for: UUID()), isDirectory: true)
            try Data("external-log".utf8).write(to: unrelatedOtherLog)
            try Data("preserve".utf8).write(to: unrelatedFile)
            try FileManager.default.createDirectory(at: dirNamedLog, withIntermediateDirectories: true)

            // Concurrent passive/second instances MUST NOT prune s1's active or completed logs!
            let hPassive = MockRunnerHarness()
            let sPassive = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                maxRetainedCompletedJobs: 1,
                autoActivateOwnership: false,
                processRunner: hPassive.runner(),
                executableResolver: Self.fakeTrustedResolver
            )
            let hConcurrent = MockRunnerHarness()
            let sConcurrent = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                maxRetainedCompletedJobs: 1,
                autoActivateOwnership: true,
                processRunner: hConcurrent.runner(),
                executableResolver: Self.fakeTrustedResolver
            )
            _ = await sPassive.clearCompleted()
            _ = await sConcurrent.clearCompleted()
            #expect(FileManager.default.fileExists(atPath: activeLogURL.path))
            #expect(managedJobLogFiles().count == 3)

            // Finish active job and shut down Session 1 (releasing `.owner.lock`, simulating real Host exit).
            pActive.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(30))
            await s1.shutdown()
            #expect(managedJobLogFiles().count == 2)

            // Session 2 (real restart after Session 1 exited): acquires `.owner.lock`, completes 2 jobs -> cap stays 2 (not 4!).
            let h2 = MockRunnerHarness()
            h2.autoFinishExitCode = 0
            let s2 = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                maxRetainedCompletedJobs: 2,
                processRunner: h2.runner(),
                executableResolver: Self.fakeTrustedResolver
            )
            _ = try await s2.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "r2-1", owner: .localOperator)
            _ = await h2.waitForSpawn(at: 0)
            try await Task.sleep(for: .milliseconds(30))
            _ = try await s2.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "r2-2", owner: .localOperator)
            _ = await h2.waitForSpawn(at: 1)
            try await Task.sleep(for: .milliseconds(40))
            #expect(managedJobLogFiles().count == 2)
            #expect(FileManager.default.fileExists(atPath: unrelatedOtherLog.path))
            #expect(FileManager.default.fileExists(atPath: unrelatedFile.path))
            #expect(FileManager.default.fileExists(atPath: dirNamedLog.path))
            await s2.shutdown()

            // Session 3 (real restart): clearCompleted() removes orphaned managed logs while preserving `other.log`!
            let h3 = MockRunnerHarness()
            let s3 = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                maxRetainedCompletedJobs: 2,
                processRunner: h3.runner(),
                executableResolver: Self.fakeTrustedResolver
            )
            let cleared = await s3.clearCompleted()
            #expect(cleared == 2)
            #expect(managedJobLogFiles().isEmpty)
            #expect(FileManager.default.fileExists(atPath: unrelatedOtherLog.path))
            #expect(FileManager.default.fileExists(atPath: unrelatedFile.path))
            #expect(FileManager.default.fileExists(atPath: dirNamedLog.path))
            await s3.shutdown()
        }

        @Test("P2-7: Unverified peer (nil) is rejected across all unary and streaming build.* RPCs")
        func unverifiedPeerRejectedOnAllUnaryAndStreamRPCs() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-p27-state")
            let ws = try Self.makeTempDir(prefix: "bq-p27-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let harness = MockRunnerHarness()
            harness.autoFinishExitCode = 0
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )
            let (job, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, owner: .localOperator)
            let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

            let unaryCases: [(String, [String: JSONValue], String)] = [
                ("build.submit", ["command": .array([.string("swift"), .string("build")]), "cwd": .string(ws.path)], "caller_unverified"),
                ("build.status", ["job_id": .string(job.id.uuidString)], "caller_unverified"),
                ("build.list", [:], "caller_unverified"),
                ("build.logs", ["job_id": .string(job.id.uuidString)], "caller_unverified"),
                ("build.config.get", [:], "caller_unverified"),
                ("build.config.set", ["max_parallel": .int(2)], "operator_only"),
                ("build.cancel", ["job_id": .string(job.id.uuidString)], "operator_only"),
                ("build.clear_completed", [:], "operator_only"),
            ]
            for (method, params, expectedCode) in unaryCases {
                let resp = await SwiftBuildQueueCLIService.handle(
                    JSONRPCRequest(id: method, method: method, params: params),
                    peer: nil,
                    service: service,
                    authorizer: authorizer,
                    persistConfiguration: { _ in }
                )
                #expect(!resp.ok, "Expected \(method) to reject nil peer")
                #expect(resp.error?.code == expectedCode)
            }

            // Streaming methods (`build.wait`, `build.logs.stream`) MUST also reject nil peer in handshake.
            for streamMethod in ["build.wait", "build.logs.stream"] {
                var pair: [Int32] = [-1, -1]
                #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
                let writerFD = pair[0]
                let readerFD = pair[1]
                _ = fcntl(writerFD, F_SETFD, FD_CLOEXEC)
                _ = fcntl(readerFD, F_SETFD, FD_CLOEXEC)
                defer { Darwin.close(readerFD) }

                let writer = APISocketStreamWriter(fd: writerFD)
                await SwiftBuildQueueCLIService.handleStream(
                    JSONRPCRequest(id: streamMethod, method: streamMethod, params: ["job_id": .string(job.id.uuidString)]),
                    peer: nil,
                    writer: writer,
                    service: service
                )
                Darwin.close(writerFD)

                var received = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.read(readerFD, &buf, buf.count)
                    if n > 0 {
                        received.append(contentsOf: buf[0..<n])
                    } else {
                        break
                    }
                }
                let firstLine = try #require(String(bytes: received, encoding: .utf8)?.split(separator: "\n").first)
                let handshake = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(firstLine.utf8))
                #expect(!handshake.ok)
                #expect(handshake.error?.code == "caller_unverified")
            }
        }

        @Test("P2-8 & P3-1: Trailing unterminated lines have strictly increasing offsets, mid-line subscribe avoids duplicates, and disk write errors report accurate logBytes")
        func trailingLineOffsetsMidLineSubscribeAndStorageFailure() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-p28-state")
            let ws = try Self.makeTempDir(prefix: "bq-p28-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )

            // 1. P2-8a: `ok\nerror` (no trailing newline) delivers strictly increasing offsets [3, 8].
            let (j1, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "p28-unterminated", owner: .localOperator)
            let p1 = await harness.waitForSpawn(at: 0)
            let sub1 = try await service.subscribe(jobID: j1.id, includeLogs: true)
            let stream1 = try #require(sub1.stream)
            let collect1 = Task<[(lines: [String], offset: Int)], Never> {
                var chunks: [(lines: [String], offset: Int)] = []
                for await ev in stream1 {
                    if case let .logChunk(lines, offset, _) = ev {
                        chunks.append((lines, offset))
                    }
                }
                return chunks
            }
            p1.emit("ok\nerror")
            p1.finish(exitCode: 1)
            let chunks1 = await collect1.value
            #expect(chunks1.count == 2)
            #expect(chunks1[0].lines == ["ok"])
            #expect(chunks1[0].offset == 3)
            #expect(chunks1[1].lines == ["error"])
            #expect(chunks1[1].offset == 8)
            #expect(chunks1[1].offset > chunks1[0].offset)

            // 2. P2-8b: Subscribing mid-line (`ok\nerr` before `or\n`) delivers `["ok"]` then `["error"]` with zero duplication.
            let (j2, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "p28-midline", owner: .localOperator)
            let p2 = await harness.waitForSpawn(at: 1)
            p2.emit("ok\nerr")
            let sub2 = try await service.subscribe(jobID: j2.id, includeLogs: true)
            #expect(sub2.initialLines == ["ok"])
            #expect(sub2.initialOffset == 3)
            let stream2 = try #require(sub2.stream)
            let collect2 = Task<[String], Never> {
                var live: [String] = []
                for await ev in stream2 {
                    if case let .logChunk(lines, _, _) = ev {
                        live.append(contentsOf: lines)
                    }
                }
                return live
            }
            p2.emit("or\n")
            p2.finish(exitCode: 0)
            let live2 = await collect2.value
            #expect(sub2.initialLines + live2 == ["ok", "error"])

            // 3. P3-1: Log directory failure (`build-queue/logs` blocked while `build-queue/`
            // ownership and PGID persistence stay healthy) does not fail the build, streams
            // live lines, and reports logBytes == 0 + logError.
            let brokenState = try Self.makeTempDir(prefix: "bq-p31-broken")
            defer { try? FileManager.default.removeItem(at: brokenState) }
            let brokenQueueRoot = brokenState.appendingPathComponent("build-queue", isDirectory: true)
            try FileManager.default.createDirectory(at: brokenQueueRoot, withIntermediateDirectories: true)
            try Data("blocker".utf8).write(to: brokenQueueRoot.appendingPathComponent("logs"))

            let hBroken = MockRunnerHarness()
            let sBroken = SwiftBuildQueueService(
                stateRoot: brokenState,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: hBroken.runner(),
                executableResolver: Self.fakeTrustedResolver
            )
            let (j3, _) = try await sBroken.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "p31-storage-fail", owner: .localOperator)
            let p3 = await hBroken.waitForSpawn(at: 0)
            let sub3 = try await sBroken.subscribe(jobID: j3.id, includeLogs: true)
            let stream3 = try #require(sub3.stream)
            let collect3 = Task<[String], Never> {
                var lines: [String] = []
                for await ev in stream3 {
                    if case let .logChunk(chunk, _, _) = ev {
                        lines.append(contentsOf: chunk)
                    }
                }
                return lines
            }
            p3.emit("live-despite-disk-error\n")
            p3.finish(exitCode: 0)
            let live3 = await collect3.value
            try await Task.sleep(for: .milliseconds(30))

            let done3 = try #require(await sBroken.job(id: j3.id)?.0)
            #expect(done3.state == .succeeded)
            #expect(done3.exitCode == 0)
            #expect(live3 == ["live-despite-disk-error"])
            #expect(done3.logBytes == 0)
            #expect(done3.logError != nil)
            #expect(done3.toJSONObject()["log_error"] != nil)
        }

        // MARK: - Review Round 2 Regressions (P1-1 Host Restart, P2-3 Continuous Pipe Spam, P2-8 Server Buffer Lag)

        @Test("P1-1: Host shutdown terminates surviving retained PGID children, and crash-restart reloads persisted PGIDs while rejecting recycled PIDs")
        func hostRestartTerminatesAndReloadsSurvivingBuildPGIDs() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-p1-restart-state")
            let ws = try Self.makeTempDir(prefix: "bq-p1-restart-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            // Part A: Real POSIX graceful `shutdown()` terminates a surviving child whose root already exited!
            let pidFile = ws.appendingPathComponent("survive-shutdown.pid")
            let scriptFile = ws.appendingPathComponent("spawn-survive.sh")
            let script = """
            #!/bin/sh
            /bin/sleep 30 >/dev/null 2>&1 </dev/null &
            echo "$!" > "\(pidFile.path)"
            exit 0
            """
            try Data(script.utf8).write(to: scriptFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptFile.path)

            let service1 = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: .live,
                executableResolver: { _ in (.swiftc, "/bin/sh") }
            )
            let (job1, _) = try await service1.submit(
                command: ["swiftc", scriptFile.path, "-j", "1"],
                workingDirectory: ws.path,
                label: "p1-graceful-shutdown",
                owner: .localOperator
            )
            for _ in 0..<80 {
                if await service1.job(id: job1.id)?.0.state.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(30))
            }
            let bgPID1 = try #require(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
            defer { _ = Darwin.kill(bgPID1, SIGKILL) }
            #expect(Darwin.kill(bgPID1, 0) == 0)

            // Graceful shutdown MUST terminate the surviving retained PGID child!
            await service1.shutdown(graceSeconds: 1)
            var child1Dead = false
            for _ in 0..<40 {
                if Darwin.kill(bgPID1, 0) != 0, errno == ESRCH {
                    child1Dead = true
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(child1Dead)

            // Part B: Crash-restart (without shutdown) reloads persisted live PGID and keeps denying child,
            // while rejecting a recycled leader PID whose runtimeID changed!
            let crashStateRoot = try Self.makeTempDir(prefix: "bq-p1-crash-state")
            defer { try? FileManager.default.removeItem(at: crashStateRoot) }

            let bgPIDFile2 = ws.appendingPathComponent("crash-child.pid")
            let scriptFile2 = ws.appendingPathComponent("spawn-crash.sh")
            try Data("""
            #!/bin/sh
            /bin/sleep 30 >/dev/null 2>&1 </dev/null &
            echo "$!" > "\(bgPIDFile2.path)"
            exit 0
            """.utf8).write(to: scriptFile2)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptFile2.path)

            var savedRootPID: Int32 = 0
            do {
                let crashedHost = SwiftBuildQueueService(
                    stateRoot: crashStateRoot,
                    maxConcurrentJobs: 1,
                    hostProcessorCount: 4,
                    processRunner: .live,
                    executableResolver: { _ in (.swiftc, "/bin/sh") }
                )
                let (jCrash, _) = try await crashedHost.submit(
                    command: ["swiftc", scriptFile2.path, "-j", "1"],
                    workingDirectory: ws.path,
                    label: "p1-crash",
                    owner: .localOperator
                )
                for _ in 0..<80 {
                    if let rec = await crashedHost.job(id: jCrash.id)?.0, rec.state.isTerminal {
                        savedRootPID = rec.processID ?? 0
                        break
                    }
                    try await Task.sleep(for: .milliseconds(30))
                }
                // Release owner lock WITHOUT calling shutdown() to simulate crash + OS FD teardown.
                await crashedHost.releaseHostOwnership()
            }
            let bgPID2 = try #require(Int32(try String(contentsOf: bgPIDFile2, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
            defer { _ = Darwin.kill(bgPID2, SIGKILL) }
            #expect(savedRootPID > 0)
            #expect(Darwin.kill(bgPID2, 0) == 0)
            #expect(getpgid(bgPID2) == savedRootPID)

            // Fresh restarted Host service MUST reload savedRootPID from disk and deny bgPID2!
            let restartedHost = SwiftBuildQueueService(
                stateRoot: crashStateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: .live,
                executableResolver: { _ in (.swiftc, "/bin/sh") }
            )
            #expect(restartedHost.activeBuildProcessesSnapshot().contains { $0.processID == savedRootPID })

            let childPeer2 = try #require(PluginIngressPeerClient.liveValue.captureProcess(bgPID2))
            let restartedAuth = CLICallerAuthorizer(
                isOperatorCLIEnabled: { true },
                managedAgents: {
                    ManagedAgentProcessSnapshot(
                        agents: [],
                        managedBuildProcesses: restartedHost.activeBuildProcessesSnapshot()
                    )
                }
            )
            await #expect(throws: CLICallerAuthorizationError.self) {
                try await restartedAuth.authorize(.operatorStandard, peer: childPeer2)
            }

            // Recycled PID guard: if `inspectProcess(savedRootPID)` reports a different live leader runtimeID,
            // a restarted service MUST NOT falsely deny that unrelated process!
            let uid = getuid()
            let recycledLeader = try #require(PluginIngressPeer.capture(peerPID: savedRootPID, userID: uid) { pid in
                guard pid == savedRootPID else { return nil }
                return .init(processID: savedRootPID, parentProcessID: 1, userID: uid, startSeconds: 999_999, startMicroseconds: 42, processGroupID: savedRootPID)
            })
            await restartedHost.releaseHostOwnership()
            let persistedPID = savedRootPID
            let restartedRecycledCheck = SwiftBuildQueueService(
                stateRoot: crashStateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                executableResolver: Self.fakeTrustedResolver,
                isProcessGroupAlive: { $0 == persistedPID },
                inspectProcess: { $0 == persistedPID ? recycledLeader : nil }
            )
            #expect(restartedRecycledCheck.activeBuildProcessesSnapshot().isEmpty)
            await restartedRecycledCheck.shutdown()
        }

        @Test("P2-3: Continuously spamming background child inheriting pipe cannot block build slot past 250ms post-exit budget")
        func continuousOutputBackgroundChildRespectsPostExitDrainBudget() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-p23-spam-state")
            let ws = try Self.makeTempDir(prefix: "bq-p23-spam-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let pidFile = ws.appendingPathComponent("spam-child.pid")
            let script1 = ws.appendingPathComponent("spam-pipe.sh")
            // Spawn a continuously writing child inheriting stdout so Darwin.read keeps returning n > 0!
            let content1 = """
            #!/bin/sh
            /bin/sh -c 'while true; do echo spam-line-0123456789; done' &
            echo "$!" > "\(pidFile.path)"
            echo "root-done-marker"
            exit 0
            """
            try Data(content1.utf8).write(to: script1)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script1.path)

            let script2 = ws.appendingPathComponent("next.sh")
            try Data("#!/bin/sh\necho next-job-ran\nexit 0\n".utf8).write(to: script2)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script2.path)

            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                maxLogBytesPerJob: 4096,
                processRunner: .live,
                executableResolver: { _ in (.swiftc, "/bin/sh") }
            )

            let (job1, _) = try await service.submit(
                command: ["swiftc", script1.path, "-j", "1"],
                workingDirectory: ws.path,
                label: "spammer",
                owner: .localOperator
            )
            let (job2, _) = try await service.submit(
                command: ["swiftc", script2.path, "-j", "1"],
                workingDirectory: ws.path,
                label: "follower",
                owner: .localOperator
            )

            defer {
                if
                    let raw = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                    let pid = Int32(raw), pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }

            let started = ContinuousClock.now
            var j1Done = false
            var j2Done = false
            for _ in 0..<80 {
                if await service.job(id: job1.id)?.0.state.isTerminal == true { j1Done = true }
                if await service.job(id: job2.id)?.0.state.isTerminal == true { j2Done = true }
                if j1Done, j2Done { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let elapsed = started.duration(to: .now)
            #expect(j1Done)
            #expect(j2Done)
            #expect(elapsed < .seconds(4))

            let (rec2, lines2, _) = try await service.readLogs(jobID: job2.id)
            #expect(rec2.state == .succeeded)
            #expect(lines2.contains("next-job-ran"))
            await service.shutdown()
        }

        @Test("P2-8: Server AsyncStream buffer overflow marks slow log subscriber stream_lagged instead of silently completing, while no-log wait still succeeds")
        func slowSubscriberOverflowReportsStreamLaggedAndPreservesNoLogWait() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-p28-lag-state")
            let ws = try Self.makeTempDir(prefix: "bq-p28-lag-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )

            let (job, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "burst", owner: .localOperator)
            let proc = await harness.waitForSpawn(at: 0)

            // 1. Slow log subscriber (does NOT drain stream while 300 chunks burst).
            let slowLogSub = try await service.subscribe(jobID: job.id, includeLogs: true)
            // 2. Preserved path: no-log wait subscriber (`includeLogs: false`) MUST NOT lag!
            let noLogSub = try await service.subscribe(jobID: job.id, includeLogs: false)

            // Emit 300 distinct chunks before slowLogSub reads anything -> overflows 256-item buffer!
            for idx in 1...300 {
                proc.emit("burst-line-\(idx)\n")
            }
            proc.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(40))

            #expect(slowLogSub.didLag())
            #expect(!noLogSub.didLag())

            // Verify no-log wait subscriber still receives `.completed(succeeded)` cleanly!
            let noLogStream = try #require(noLogSub.stream)
            var sawNoLogCompletion = false
            for await event in noLogStream {
                if case let .completed(rec) = event, rec.state == .succeeded {
                    sawNoLogCompletion = true
                }
            }
            #expect(sawNoLogCompletion)

            // Also test the exact 256-chunk + completion boundary (257th item overflows buffer -> didLag == true).
            let (job256, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "burst-256", owner: .localOperator)
            let proc256 = await harness.waitForSpawn(at: 1)
            let sub256 = try await service.subscribe(jobID: job256.id, includeLogs: true)
            for idx in 1...256 {
                proc256.emit("boundary-\(idx)\n")
            }
            proc256.finish(exitCode: 0)
            try await Task.sleep(for: .milliseconds(40))
            #expect(sub256.didLag())

            // Now test a live `handleStream` slow consumer directly: start `job2`, open `build.logs.stream`
            // on a socketpair, wait deterministically for the handshake line (confirming subscription
            // registration), then burst 800 chunks while the peer stops reading so bounded buffering
            // overflows, verifying the stream ends with `reason == "stream_lagged"` and NEVER emits
            // `build.completed`!
            let (job2, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "burst-rpc", owner: .localOperator)
            let proc2 = await harness.waitForSpawn(at: 2)

            var pair: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            let writerFD = pair[0]
            let readerFD = pair[1]
            _ = fcntl(writerFD, F_SETFD, FD_CLOEXEC)
            _ = fcntl(readerFD, F_SETFD, FD_CLOEXEC)
            var recvTimeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(readerFD, SOL_SOCKET, SO_RCVTIMEO, &recvTimeout, socklen_t(MemoryLayout.size(ofValue: recvTimeout)))
            defer { Darwin.close(readerFD) }

            let uid = getuid()
            let validPeer = try #require(PluginIngressPeer.capture(peerPID: 7777, userID: uid) { pid in
                guard pid == 7777 else { return nil }
                return .init(processID: 7777, parentProcessID: 1, userID: uid, startSeconds: 50, startMicroseconds: 0, processGroupID: 7777)
            })

            let writer = APISocketStreamWriter(fd: writerFD)
            let streamTask = Task {
                await SwiftBuildQueueCLIService.handleStream(
                    JSONRPCRequest(id: "lag-rpc", method: "build.logs.stream", params: ["job_id": .string(job2.id.uuidString)]),
                    peer: validPeer,
                    writer: writer,
                    service: service
                )
                Darwin.close(writerFD)
            }

            // Read ONLY the handshake line first (off the Swift cooperative pool) to prove
            // `handleStream` has subscribed before bursting.
            let handshakeData: Data = await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    var line = Data()
                    var byte: UInt8 = 0
                    while true {
                        let n = Darwin.read(readerFD, &byte, 1)
                        if n == 1 {
                            if byte == UInt8(ascii: "\n") { break }
                            line.append(byte)
                        } else if n < 0, errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                    continuation.resume(returning: line)
                }
            }
            let handshake = try JSONDecoder().decode(JSONRPCResponse.self, from: handshakeData)
            #expect(handshake.ok)

            // Burst 800 chunks (> kernel + 256 writer queue + 256 AsyncStream capacity) while peer pauses reading.
            let pad = String(repeating: "x", count: 64)
            for idx in 1...800 {
                proc2.emit("rpc-burst-\(idx)-\(pad)\n")
            }
            proc2.finish(exitCode: 0)

            // Drain all remaining frames off the cooperative thread pool until writer closes the socket.
            let remainingData: Data = await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    var received = Data()
                    var buf = [UInt8](repeating: 0, count: 16_384)
                    while true {
                        let n = Darwin.read(readerFD, &buf, buf.count)
                        if n > 0 {
                            received.append(contentsOf: buf[0..<n])
                        } else if n < 0, errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                    continuation.resume(returning: received)
                }
            }
            await streamTask.value

            let eventLines = String(bytes: remainingData, encoding: .utf8)?
                .split(separator: "\n")
                .map(String.init) ?? []
            let events = eventLines.compactMap { line in
                try? JSONDecoder().decode(JSONRPCStreamEvent.self, from: Data(line.utf8))
            }
            let endEvent = try #require(events.last(where: { $0.event == "stream.end" }))
            #expect(endEvent.reason == "stream_lagged")
            #expect(!events.contains(where: { $0.event == "build.completed" }))
            await service.shutdown()
        }

        // MARK: - Review Round 3 Regressions (P1-1 Persistence Race/Fail-Closed, P1-2 Non-Owner Isolation, P2-6 Job Log Dir Protection, P2-8 since_offset)

        @Test("P1-1: Concurrent auth pruning cannot erase a newly spawned PGID on disk, and PGID persistence failures fail closed")
        func pgidPersistenceSerializedAndFailClosed() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-r3-p11-state")
            let ws = try Self.makeTempDir(prefix: "bq-r3-p11-ws")
            defer {
                let queueRoot = stateRoot.appendingPathComponent("build-queue", isDirectory: true)
                _ = Darwin.chmod(queueRoot.path, 0o700)
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            // Part A: Race `activeBuildProcessesSnapshot()` pruning of an exited PGID against
            // spawning a brand-new build across repeated rounds -> persisted registry must always retain live PID.
            let alivePGIDs = LockIsolated<Set<Int32>>([])
            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 2,
                hostProcessorCount: 4,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver,
                isProcessGroupAlive: { pgid in alivePGIDs.value.contains(pgid) }
            )
            let registryURL = stateRoot.appendingPathComponent("build-queue/active-pgids.json")

            for round in 0..<15 {
                let wsA = ws.appendingPathComponent("a-\(round)", isDirectory: true)
                let wsB = ws.appendingPathComponent("b-\(round)", isDirectory: true)
                try FileManager.default.createDirectory(at: wsA, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: wsB, withIntermediateDirectories: true)

                let (jA, _) = try await service.submit(command: ["swift", "build"], workingDirectory: wsA.path, label: "a-\(round)", owner: .localOperator)
                let pA = await harness.waitForSpawn(at: round * 2)
                alivePGIDs.withValue { _ = $0.insert(pA.pid) }
                pA.finish(exitCode: 0)
                for _ in 0..<40 {
                    if await service.job(id: jA.id)?.0.state.isTerminal == true { break }
                    try await Task.sleep(for: .milliseconds(5))
                }

                // Mark PGID A dead right as a concurrent reader prunes it while Job B spawns.
                alivePGIDs.withValue { _ = $0.remove(pA.pid) }
                let pruneTask = Task.detached {
                    for _ in 0..<10 {
                        _ = service.activeBuildProcessesSnapshot()
                    }
                }
                let (jB, _) = try await service.submit(command: ["swift", "build"], workingDirectory: wsB.path, label: "b-\(round)", owner: .localOperator)
                let pB = await harness.waitForSpawn(at: round * 2 + 1)
                alivePGIDs.withValue { _ = $0.insert(pB.pid) }
                await pruneTask.value
                // Wait briefly for runReservedJob to register pB after spawn callback.
                for _ in 0..<40 {
                    if await service.job(id: jB.id)?.0.processID == pB.pid { break }
                    try await Task.sleep(for: .milliseconds(5))
                }

                let rawData = try Data(contentsOf: registryURL)
                let jsonText = try #require(String(data: rawData, encoding: .utf8))
                #expect(jsonText.contains("\(pB.pid)"))

                alivePGIDs.withValue { _ = $0.remove(pB.pid) }
                pB.finish(exitCode: 0)
                for _ in 0..<40 {
                    if await service.job(id: jB.id)?.0.state.isTerminal == true { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            await service.shutdown()

            // Part B1: Pre-spawn corruption (`active-pgids.json` replaced by directory) -> refuses to spawn and fails closed.
            let corruptState = try Self.makeTempDir(prefix: "bq-r3-p11-corrupt")
            defer { try? FileManager.default.removeItem(at: corruptState) }
            let hCorrupt = MockRunnerHarness()
            let sCorrupt = SwiftBuildQueueService(
                stateRoot: corruptState,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: hCorrupt.runner(),
                executableResolver: Self.fakeTrustedResolver
            )
            let corruptRegistry = corruptState.appendingPathComponent("build-queue/active-pgids.json", isDirectory: true)
            try FileManager.default.createDirectory(at: corruptRegistry, withIntermediateDirectories: true)
            let (jCorrupt, _) = try await sCorrupt.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "corrupt", owner: .localOperator)
            for _ in 0..<40 {
                if await sCorrupt.job(id: jCorrupt.id)?.0.state.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let recCorrupt = try #require(await sCorrupt.job(id: jCorrupt.id)?.0)
            #expect(hCorrupt.spawnedCount == 0)
            #expect(recCorrupt.state == .failed)
            #expect(recCorrupt.errorMessage?.contains("Failed to persist managed build process identity") == true)
            await sCorrupt.shutdown()

            // Part B2: Runtime write failure AFTER spawn (`build-queue/` becomes read-only during spawn) ->
            // terminates the spawned process immediately and marks job `.failed` (never `.succeeded`).
            let roState = try Self.makeTempDir(prefix: "bq-r3-p11-ro")
            let roQueueRoot = roState.appendingPathComponent("build-queue", isDirectory: true)
            defer {
                _ = Darwin.chmod(roQueueRoot.path, 0o700)
                try? FileManager.default.removeItem(at: roState)
            }
            let hRO = MockRunnerHarness()
            let roRunner = SwiftBuildProcessRunner { spec, onOutput in
                let handle = try hRO.runner().spawn(spec, onOutput)
                // Flip `build-queue/` read-only right after spawn so atomic write of `active-pgids.json` fails.
                _ = Darwin.chmod(roQueueRoot.path, 0o500)
                return handle
            }
            let sRO = SwiftBuildQueueService(
                stateRoot: roState,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: roRunner,
                executableResolver: Self.fakeTrustedResolver
            )
            let (jRO, _) = try await sRO.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "ro-fail", owner: .localOperator)
            let pRO = await hRO.waitForSpawn(at: 0)
            for _ in 0..<60 {
                if await sRO.job(id: jRO.id)?.0.state.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let recRO = try #require(await sRO.job(id: jRO.id)?.0)
            #expect(pRO.wasTerminated)
            #expect(recRO.state == .failed)
            #expect(recRO.errorMessage?.contains("Failed to persist managed build process identity") == true)
            _ = Darwin.chmod(roQueueRoot.path, 0o700)
            await sRO.shutdown()
        }

        @Test("P1-2: Non-owner instance rejects build submission and its shutdown never signals another Host's live build PGIDs")
        func nonOwnerInstanceCannotSubmitOrTerminateOtherHostBuilds() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-r3-p12-state")
            let ws = try Self.makeTempDir(prefix: "bq-r3-p12-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let pidFile = ws.appendingPathComponent("host-a-child.pid")
            let scriptFile = ws.appendingPathComponent("host-a-build.sh")
            try Data("""
            #!/bin/sh
            /bin/sleep 30 >/dev/null 2>&1 </dev/null &
            echo "$!" > "\(pidFile.path)"
            wait
            """.utf8).write(to: scriptFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptFile.path)

            // Host A acquires exclusive ownership and starts a live POSIX build.
            let hostA = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                processRunner: .live,
                executableResolver: { _ in (.swiftc, "/bin/sh") }
            )
            let (jobA, _) = try await hostA.submit(
                command: ["swiftc", scriptFile.path, "-j", "1"],
                workingDirectory: ws.path,
                label: "host-a-live",
                owner: .localOperator
            )
            var childPID: Int32 = 0
            for _ in 0..<80 {
                if
                    let raw = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                    let parsed = Int32(raw), parsed > 0 {
                    childPID = parsed
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            defer {
                if childPID > 0 { _ = Darwin.kill(childPID, SIGKILL) }
            }
            let rootPID = try #require(await hostA.job(id: jobA.id)?.0.processID)
            #expect(childPID > 0)
            #expect(Darwin.kill(rootPID, 0) == 0)
            #expect(Darwin.kill(childPID, 0) == 0)

            // Instance B opens the SAME stateRoot while Host A owns `.owner.lock`.
            let signaledByB = LockIsolated<[(Int32, Int32)]>([])
            let instanceB = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                autoActivateOwnership: true,
                executableResolver: Self.fakeTrustedResolver,
                signalProcessGroup: { pgid, sig in
                    signaledByB.withValue { $0.append((pgid, sig)) }
                }
            )
            // Instance B must NOT adopt Host A's live PGID and MUST reject submissions.
            #expect(instanceB.activeBuildProcessesSnapshot().isEmpty)
            await #expect(throws: SwiftBuildQueueError.hostOwnershipUnavailable) {
                _ = try await instanceB.submit(command: ["swift", "build"], workingDirectory: ws.path, owner: .localOperator)
            }

            // Instance B shutting down MUST send ZERO signals and leave Host A's live build + registry untouched!
            await instanceB.shutdown(graceSeconds: 1)
            #expect(signaledByB.value.isEmpty)
            #expect(Darwin.kill(rootPID, 0) == 0)
            #expect(Darwin.kill(childPID, 0) == 0)
            let registryURL = stateRoot.appendingPathComponent("build-queue/active-pgids.json")
            #expect(FileManager.default.fileExists(atPath: registryURL.path))

            // Passive (`autoActivateOwnership: false`) instance also rejects submit until it claims ownership.
            let passiveState = try Self.makeTempDir(prefix: "bq-r3-p12-passive")
            defer { try? FileManager.default.removeItem(at: passiveState) }
            let hPassive = MockRunnerHarness()
            hPassive.autoFinishExitCode = 0
            let passive = SwiftBuildQueueService(
                stateRoot: passiveState,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                autoActivateOwnership: false,
                processRunner: hPassive.runner(),
                executableResolver: Self.fakeTrustedResolver
            )
            await #expect(throws: SwiftBuildQueueError.hostOwnershipUnavailable) {
                _ = try await passive.submit(command: ["swift", "build"], workingDirectory: ws.path, owner: .localOperator)
            }
            await passive.activateAsHostOwner()
            let (afterClaim, _) = try await passive.submit(command: ["swift", "build"], workingDirectory: ws.path, owner: .localOperator)
            _ = await hPassive.waitForSpawn(at: 0)
            for _ in 0..<40 {
                if await passive.job(id: afterClaim.id)?.0.state.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await passive.job(id: afterClaim.id)?.0.state == .succeeded)
            await passive.shutdown()

            // Clean up Host A normally.
            await hostA.shutdown(graceSeconds: 1)
        }

        @Test("P2-6: Eviction and clearCompleted never recursively delete a completed job's log path replaced by a directory or symlink")
        func evictionAndClearCompletedProtectReplacedJobLogDirectoryAndSymlink() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-r3-p26-state")
            let ws = try Self.makeTempDir(prefix: "bq-r3-p26-ws")
            let outsideFile = stateRoot.appendingPathComponent("outside-target.txt")
            try Data("do-not-delete".utf8).write(to: outsideFile)
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let harness = MockRunnerHarness()
            harness.autoFinishExitCode = 0
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                maxRetainedCompletedJobs: 1,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )

            // 1. Complete Job 1 and replace its EXACT `logPath` with a directory containing a file.
            let (j1, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "j1", owner: .localOperator)
            _ = await harness.waitForSpawn(at: 0)
            for _ in 0..<40 {
                if await service.job(id: j1.id)?.0.state.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let j1LogURL = URL(fileURLWithPath: j1.logPath)
            try FileManager.default.removeItem(at: j1LogURL)
            try FileManager.default.createDirectory(at: j1LogURL, withIntermediateDirectories: true)
            let j1NestedFile = j1LogURL.appendingPathComponent("precious-eviction.txt")
            try Data("keep-eviction".utf8).write(to: j1NestedFile)

            // 2. Complete Job 2 -> evicts Job 1 (`maxRetainedCompletedJobs: 1`); Job 1's directory & file MUST survive!
            let (j2, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "j2", owner: .localOperator)
            _ = await harness.waitForSpawn(at: 1)
            for _ in 0..<40 {
                if await service.job(id: j2.id)?.0.state.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: j1NestedFile.path))

            // 3. Replace Job 2's EXACT `logPath` with a directory, and also test a symlink replaced on Job 3.
            let j2LogURL = URL(fileURLWithPath: j2.logPath)
            try FileManager.default.removeItem(at: j2LogURL)
            try FileManager.default.createDirectory(at: j2LogURL, withIntermediateDirectories: true)
            let j2NestedFile = j2LogURL.appendingPathComponent("precious-clear.txt")
            try Data("keep-clear".utf8).write(to: j2NestedFile)

            // Clear Completed must preserve BOTH replaced directories & nested files.
            _ = await service.clearCompleted()
            #expect(FileManager.default.fileExists(atPath: j1NestedFile.path))
            #expect(FileManager.default.fileExists(atPath: j2NestedFile.path))

            // 4. Complete Job 3 -> replace its logPath with a symlink to `outsideFile`, and complete Job 4 (normal regular log).
            let (j3, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "j3", owner: .localOperator)
            _ = await harness.waitForSpawn(at: 2)
            for _ in 0..<40 {
                if await service.job(id: j3.id)?.0.state.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let j3LogURL = URL(fileURLWithPath: j3.logPath)
            try FileManager.default.removeItem(at: j3LogURL)
            try FileManager.default.createSymbolicLink(at: j3LogURL, withDestinationURL: outsideFile)
            _ = await service.clearCompleted()
            var symSt = stat()
            #expect(Darwin.lstat(j3LogURL.path, &symSt) == 0 && (symSt.st_mode & S_IFMT) == S_IFLNK)
            #expect(FileManager.default.fileExists(atPath: outsideFile.path))

            // 5. Preserved path: a normal regular managed log IS deleted by `clearCompleted()`.
            let (j4, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "j4", owner: .localOperator)
            _ = await harness.waitForSpawn(at: 3)
            for _ in 0..<40 {
                if await service.job(id: j4.id)?.0.state.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: j4.logPath))
            _ = await service.clearCompleted()
            #expect(!FileManager.default.fileExists(atPath: j4.logPath))
            await service.shutdown()
        }

        @Test("P2-8: build.logs since_offset recovers exact missed tail lines and reports complete=false on truncation or line limit")
        func buildLogsSinceOffsetRecoveryAndCompletenessFlags() async throws {
            let stateRoot = try Self.makeTempDir(prefix: "bq-r3-p28-state")
            let ws = try Self.makeTempDir(prefix: "bq-r3-p28-ws")
            defer {
                try? FileManager.default.removeItem(at: stateRoot)
                try? FileManager.default.removeItem(at: ws)
            }

            let harness = MockRunnerHarness()
            let service = SwiftBuildQueueService(
                stateRoot: stateRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                maxLogBytesPerJob: 160,
                processRunner: harness.runner(),
                executableResolver: Self.fakeTrustedResolver
            )
            let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })
            let uid = getuid()
            let validPeer = try #require(PluginIngressPeer.capture(peerPID: 8888, userID: uid) { pid in
                guard pid == 8888 else { return nil }
                return .init(processID: 8888, parentProcessID: 1, userID: uid, startSeconds: 10, startMicroseconds: 0, processGroupID: 8888)
            })

            // 1. Complete recovery from `since_offset: 7` ("line-1\n" is 7 bytes).
            let (j1, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "exact", owner: .localOperator)
            let p1 = await harness.waitForSpawn(at: 0)
            p1.emit("line-1\nline-2\nline-3\n")
            p1.finish(exitCode: 0)
            for _ in 0..<40 {
                if await service.job(id: j1.id)?.0.state.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }

            let exactResp = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "logs-exact", method: "build.logs", params: [
                    "job_id": .string(j1.id.uuidString),
                    "since_offset": .int(7),
                    "tail": .int(5_000),
                ]),
                peer: validPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(exactResp.ok)
            #expect(exactResp.result?["lines"]?.arrayValue?.compactMap(\.stringValue) == ["line-2", "line-3"])
            #expect(exactResp.result?["log_offset"]?.intValue == 21)
            #expect(exactResp.result?["complete"]?.boolValue == true)

            // 2. Line-limit trim reports `complete == false`.
            let cappedResp = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "logs-cap", method: "build.logs", params: [
                    "job_id": .string(j1.id.uuidString),
                    "since_offset": .int(7),
                    "tail": .int(1),
                ]),
                peer: validPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(cappedResp.ok)
            #expect(cappedResp.result?["lines"]?.arrayValue?.compactMap(\.stringValue) == ["line-3"])
            #expect(cappedResp.result?["complete"]?.boolValue == false)

            // 3. Truncated job reports `complete == false`.
            let (j2, _) = try await service.submit(command: ["swift", "build"], workingDirectory: ws.path, label: "trunc", owner: .localOperator)
            let p2 = await harness.waitForSpawn(at: 1)
            p2.emit(String(repeating: "abcdef0123456789\n", count: 20))
            p2.finish(exitCode: 1)
            for _ in 0..<40 {
                if await service.job(id: j2.id)?.0.state.isTerminal == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let truncResp = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "logs-trunc", method: "build.logs", params: [
                    "job_id": .string(j2.id.uuidString),
                    "since_offset": .int(0),
                    "tail": .int(5_000),
                ]),
                peer: validPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(truncResp.ok)
            #expect(truncResp.result?["complete"]?.boolValue == false)
            await service.shutdown()
        }

        // MARK: - Review Round 4 Regressions (P1-1 Startup PGID Recovery Fail-Closed)

        @Test("P1-1: Startup PGID registry read, decode, or type failure fails closed for operator auth and build mutations, while clean ENOENT succeeds")
        func startupPGIDRecoveryFailureFailsClosedAndCleanENOENTSucceeds() async throws {
            let ws = try Self.makeTempDir(prefix: "bq-r4-p11-ws")
            defer { try? FileManager.default.removeItem(at: ws) }

            let uid = getuid()
            let callerPeer = try #require(PluginIngressPeer.capture(peerPID: 9101, userID: uid) { pid in
                guard pid == 9101 else { return nil }
                return .init(processID: 9101, parentProcessID: 1, userID: uid, startSeconds: 500, startMicroseconds: 1, processGroupID: 9101)
            })

            func makeAuthorizer(for svc: SwiftBuildQueueService) -> CLICallerAuthorizer {
                CLICallerAuthorizer(
                    isOperatorCLIEnabled: { true },
                    managedAgents: {
                        ManagedAgentProcessSnapshot(
                            agents: [],
                            managedBuildProcesses: svc.activeBuildProcessesSnapshot(),
                            managedBuildRegistryError: svc.persistedBuildProcessRecoveryError()
                        )
                    }
                )
            }

            // 1. Corrupted JSON in `active-pgids.json` -> operator auth, build.submit, build.cancel, and direct submit all fail closed,
            // and the corrupted file is preserved on disk rather than silently overwritten.
            let corruptRoot = try Self.makeTempDir(prefix: "bq-r4-p11-json")
            defer { try? FileManager.default.removeItem(at: corruptRoot) }
            let corruptDir = corruptRoot.appendingPathComponent("build-queue", isDirectory: true)
            let corruptRegistry = corruptDir.appendingPathComponent("active-pgids.json")
            try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
            let badPayload = Data("{corrupted-json".utf8)
            try badPayload.write(to: corruptRegistry)

            let corruptSvc = SwiftBuildQueueService(
                stateRoot: corruptRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                executableResolver: Self.fakeTrustedResolver
            )
            #expect(corruptSvc.persistedBuildProcessRecoveryError() != nil)
            let corruptAuth = makeAuthorizer(for: corruptSvc)
            do {
                try await corruptAuth.authorize(.operatorStandard, peer: callerPeer)
                Issue.record("Expected operator auth to fail closed when PGID registry JSON is corrupted")
            } catch let authErr as CLICallerAuthorizationError {
                #expect(authErr.code == "operator_only")
            }
            let submitBlocked = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "s-corrupt", method: "build.submit", params: ["command": .array([.string("swift"), .string("build")]), "cwd": .string(ws.path)]),
                peer: callerPeer,
                service: corruptSvc,
                authorizer: corruptAuth,
                persistConfiguration: { _ in }
            )
            #expect(!submitBlocked.ok && submitBlocked.error?.code == "operator_only")
            let cancelBlocked = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "c-corrupt", method: "build.cancel", params: ["job_id": .string(UUID().uuidString)]),
                peer: callerPeer,
                service: corruptSvc,
                authorizer: corruptAuth,
                persistConfiguration: { _ in }
            )
            #expect(!cancelBlocked.ok && cancelBlocked.error?.code == "operator_only")
            do {
                _ = try await corruptSvc.submit(command: ["swift", "build"], workingDirectory: ws.path, owner: .localOperator)
                Issue.record("Expected direct submit to throw persistedRegistryUnavailable")
            } catch let err as SwiftBuildQueueError {
                #expect(err.code == "queue_unavailable")
            }
            #expect((try? Data(contentsOf: corruptRegistry)) == badPayload)
            await corruptSvc.shutdown()

            // 2. Unreadable `active-pgids.json` (`chmod 0o000`) -> operator auth fails closed (`operator_only`).
            let unreadableRoot = try Self.makeTempDir(prefix: "bq-r4-p11-perm")
            let unreadableDir = unreadableRoot.appendingPathComponent("build-queue", isDirectory: true)
            let unreadableRegistry = unreadableDir.appendingPathComponent("active-pgids.json")
            defer {
                _ = Darwin.chmod(unreadableRegistry.path, 0o600)
                try? FileManager.default.removeItem(at: unreadableRoot)
            }
            try FileManager.default.createDirectory(at: unreadableDir, withIntermediateDirectories: true)
            try Data("[]".utf8).write(to: unreadableRegistry)
            #expect(Darwin.chmod(unreadableRegistry.path, 0o000) == 0)

            let unreadableSvc = SwiftBuildQueueService(
                stateRoot: unreadableRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                executableResolver: Self.fakeTrustedResolver
            )
            #expect(unreadableSvc.persistedBuildProcessRecoveryError() != nil)
            let unreadableAuth = makeAuthorizer(for: unreadableSvc)
            do {
                try await unreadableAuth.authorize(.operatorStandard, peer: callerPeer)
                Issue.record("Expected operator auth to fail closed when PGID registry is unreadable")
            } catch let authErr as CLICallerAuthorizationError {
                #expect(authErr.code == "operator_only")
            }
            await unreadableSvc.shutdown()

            // 3. Non-regular `active-pgids.json` (replaced by directory) -> fails closed (`operator_only`).
            let dirRoot = try Self.makeTempDir(prefix: "bq-r4-p11-dir")
            defer { try? FileManager.default.removeItem(at: dirRoot) }
            try FileManager.default.createDirectory(
                at: dirRoot.appendingPathComponent("build-queue/active-pgids.json", isDirectory: true),
                withIntermediateDirectories: true
            )
            let dirSvc = SwiftBuildQueueService(
                stateRoot: dirRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                executableResolver: Self.fakeTrustedResolver
            )
            #expect(dirSvc.persistedBuildProcessRecoveryError() != nil)
            let dirAuth = makeAuthorizer(for: dirSvc)
            do {
                try await dirAuth.authorize(.operatorStandard, peer: callerPeer)
                Issue.record("Expected operator auth to fail closed when PGID registry is a directory")
            } catch let authErr as CLICallerAuthorizationError {
                #expect(authErr.code == "operator_only")
            }
            await dirSvc.shutdown()

            // 4. Preserved path: clean startup with missing `active-pgids.json` (`ENOENT`) succeeds cleanly.
            let cleanRoot = try Self.makeTempDir(prefix: "bq-r4-p11-clean")
            defer { try? FileManager.default.removeItem(at: cleanRoot) }
            let cleanSvc = SwiftBuildQueueService(
                stateRoot: cleanRoot,
                maxConcurrentJobs: 1,
                hostProcessorCount: 4,
                executableResolver: Self.fakeTrustedResolver
            )
            #expect(cleanSvc.persistedBuildProcessRecoveryError() == nil)
            let cleanAuth = makeAuthorizer(for: cleanSvc)
            try await cleanAuth.authorize(.operatorStandard, peer: callerPeer)
            await cleanSvc.shutdown()
        }
    }
#endif
