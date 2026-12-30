import ArgumentParser
import Darwin
import Foundation
import Testing
@testable import CtrlxCLI

@Suite("BuildCommands")
struct BuildCommandsTests {
    // MARK: - P2-3: Subcommand Parsing, `.postTerminator`, and Validation

    @Test("P2-3: All 6 build subcommands parse cleanly and .postTerminator strictly separates CLI vs compiler args")
    func subcommandParsingAndPostTerminator() throws {
        let run = try #require(
            CtrlxCLI.parseNormalized([
                "--socket", "/tmp/test.sock",
                "build", "run",
                "--cwd", "/tmp",
                "--workspace-key", "ws-1",
                "--label", "Unit Tests",
                "--compiler-jobs", "4",
                "--no-inject-jobs",
                "--timeout", "120",
                "--fallback-if-unavailable",
                "--", "swift", "test", "--", "--filter", "MyTest",
            ]) as? BuildRunCommand
        )
        #expect(run.options.socket == "/tmp/test.sock")
        #expect(run.cwd == "/tmp")
        #expect(run.workspaceKey == "ws-1")
        #expect(run.label == "Unit Tests")
        #expect(run.compilerJobs == 4)
        #expect(run.noInjectJobs)
        #expect(run.timeout == 120)
        #expect(run.fallbackIfUnavailable)
        #expect(run.command == ["swift", "test", "--", "--filter", "MyTest"])
        let validated = try run.validateInputs()
        #expect(validated.command == ["swift", "test", "--", "--filter", "MyTest"])

        // Unknown flags BEFORE `--` MUST fail parsing (not silently become command tokens).
        #expect(throws: Error.self) {
            _ = try CtrlxCLI.parseNormalized(["build", "run", "--unknown-flag", "--", "swift", "build"])
        }

        // `--json` on `build run` MUST fail validation.
        let jsonRun = try #require(
            CtrlxCLI.parseNormalized(["--json", "build", "run", "--", "swift", "build"]) as? BuildRunCommand
        )
        #expect(throws: ValidationError.self) {
            _ = try jsonRun.validateInputs()
        }

        // Missing command after `--` fails validation.
        let emptyRun = try #require(CtrlxCLI.parseNormalized(["build", "run"]) as? BuildRunCommand)
        #expect(throws: ValidationError.self) {
            _ = try emptyRun.validateInputs()
        }

        // Legacy removed subcommands must NOT parse.
        for removed in [["build", "submit", "--", "swift", "build"], ["build", "logs", "job-1"], ["build", "wait", "job-1"]] {
            #expect(throws: Error.self) {
                _ = try CtrlxCLI.parseNormalized(removed)
            }
        }

        let status = try #require(CtrlxCLI.parseNormalized(["build", "status", "1234"]) as? BuildStatusCommand)
        #expect(status.jobID == "1234")
        let statusAll = try #require(CtrlxCLI.parseNormalized(["build", "status"]) as? BuildStatusCommand)
        #expect(statusAll.jobID == nil)

        let list = try #require(CtrlxCLI.parseNormalized(["build", "list", "--active-only"]) as? BuildListCommand)
        #expect(list.activeOnly)

        let cancel = try #require(CtrlxCLI.parseNormalized(["build", "cancel", "job-1", "--reason", "superseded"]) as? BuildCancelCommand)
        #expect(cancel.jobID == "job-1")
        #expect(cancel.reason == "superseded")

        let cfg = try #require(CtrlxCLI.parseNormalized(["build", "config", "--max-parallel", "2", "--compiler-jobs", "auto"]) as? BuildConfigCommand)
        #expect(cfg.maxParallel == 2)
        #expect(try cfg.parsedCompilerJobsParam() == .string("auto"))

        let cfgFixed = try #require(CtrlxCLI.parseNormalized(["build", "config", "--compiler-jobs", "6"]) as? BuildConfigCommand)
        #expect(try cfgFixed.parsedCompilerJobsParam() == .int(6))

        #expect(try CtrlxCLI.parseNormalized(["build", "clear-completed"]) is BuildClearCompletedCommand)
    }

    @Test("All build commands reject --host locally and build.* RPC methods are local-only")
    func remoteHostRejected() throws {
        #expect(isLocalOnlyRPCMethod("build.acquire"))
        #expect(isLocalOnlyRPCMethod("build.release"))
        #expect(isLocalOnlyRPCMethod("build.status"))
        #expect(isLocalOnlyRPCMethod("build.config.set"))

        let remoteInvocations: [[String]] = [
            ["build", "run", "--host", "pair-1", "--", "swift", "build"],
            ["build", "status", "--host", "pair-1"],
            ["build", "list", "--host", "pair-1"],
            ["build", "cancel", "job-1", "--host", "pair-1"],
            ["build", "config", "--host", "pair-1"],
            ["build", "clear-completed", "--host", "pair-1"],
        ]
        for args in remoteInvocations {
            var cmd = try CtrlxCLI.parseNormalized(args)
            #expect(throws: ValidationError.self) {
                try cmd.run()
            }
        }
    }

    // MARK: - P2-1 Privacy Summary & AC-3 Parallelism Injection

    @Test("P2-1: BuildCommandSummary strips raw CLI args, secrets, and paths while honoring explicit --label")
    func commandSummaryPrivacy() {
        let swiftBuild = BuildCommandSummary.makeSummary(
            command: ["/usr/bin/swift", "build", "-Xswiftc", "-DAPI_KEY=secret123", "--package-path", "/private/proj"],
            explicitLabel: nil
        )
        #expect(swiftBuild.tool == "swift")
        #expect(swiftBuild.label == "swift build")

        let xcodeArchive = BuildCommandSummary.makeSummary(
            command: ["/usr/bin/xcodebuild", "-scheme", "SecretApp", "SECRET_VAR=xyz", "archive"],
            explicitLabel: nil
        )
        #expect(xcodeArchive.tool == "xcodebuild")
        #expect(xcodeArchive.label == "xcodebuild archive")

        let script = BuildCommandSummary.makeSummary(
            command: ["./scripts/unit-tests.sh", "--target", "SecretTests"],
            explicitLabel: nil
        )
        #expect(script.tool == "unit-tests.sh")
        #expect(script.label == "unit-tests.sh")

        let explicit = BuildCommandSummary.makeSummary(
            command: ["swift", "test"],
            explicitLabel: "My Custom Build"
        )
        #expect(explicit.tool == "swift")
        #expect(explicit.label == "My Custom Build")
    }

    @Test("AC-3: BuildParallelismInjector injects -j/-jobs only on direct compiler calls without overriding explicit flags")
    func parallelismInjectionRules() {
        // Direct swift build / swift test / xcodebuild / swiftc get injected.
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "build", "--target", "App"], compilerJobs: 4, noInjectJobs: false)
                == ["swift", "build", "-j", "4", "--target", "App"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "test", "--", "--filter", "Foo"], compilerJobs: 3, noInjectJobs: false)
                == ["swift", "test", "-j", "3", "--", "--filter", "Foo"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["/usr/bin/xcodebuild", "-scheme", "App", "build"], compilerJobs: 5, noInjectJobs: false)
                == ["/usr/bin/xcodebuild", "-jobs", "5", "-scheme", "App", "build"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swiftc", "-", "-o", "/tmp/a.out"], compilerJobs: 2, noInjectJobs: false)
                == ["swiftc", "-j", "2", "-", "-o", "/tmp/a.out"]
        )

        // Forwarded `-Xswiftc -j` MUST NOT suppress SwiftPM `-j` injection!
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "build", "-Xswiftc", "-j", "-Xswiftc", "1"], compilerJobs: 4, noInjectJobs: false)
                == ["swift", "build", "-j", "4", "-Xswiftc", "-j", "-Xswiftc", "1"]
        )

        // Explicit parallelism flags always take precedence.
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "build", "-j", "2"], compilerJobs: 4, noInjectJobs: false)
                == ["swift", "build", "-j", "2"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "test", "--jobs=2"], compilerJobs: 4, noInjectJobs: false)
                == ["swift", "test", "--jobs=2"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["xcodebuild", "-jobs", "2", "build"], compilerJobs: 4, noInjectJobs: false)
                == ["xcodebuild", "-jobs", "2", "build"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swiftc", "-num-threads", "2", "main.swift"], compilerJobs: 4, noInjectJobs: false)
                == ["swiftc", "-num-threads", "2", "main.swift"]
        )

        // Help/version/export queries, `--no-inject-jobs`, and wrapper scripts keep exact argv.
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "build", "--show-bin-path"], compilerJobs: 4, noInjectJobs: false)
                == ["swift", "build", "--show-bin-path"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["xcodebuild", "-version"], compilerJobs: 4, noInjectJobs: false)
                == ["xcodebuild", "-version"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["xcodebuild", "-exportArchive", "-archivePath", "a"], compilerJobs: 4, noInjectJobs: false)
                == ["xcodebuild", "-exportArchive", "-archivePath", "a"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "build"], compilerJobs: 4, noInjectJobs: true)
                == ["swift", "build"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["./scripts/unit-tests.sh", "--target", "Foo"], compilerJobs: 4, noInjectJobs: false)
                == ["./scripts/unit-tests.sh", "--target", "Foo"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "package", "resolve"], compilerJobs: 4, noInjectJobs: false)
                == ["swift", "package", "resolve"]
        )

        // P2-7 regressions: verbose `swiftc -v`, forwarded `-Xcc`/`-Xlinker`, bare `xcodebuild`,
        // unprefixed `IDEBuildOperationMaxNumberOfConcurrentCompileTasks=N`, `-print-target-info`, `--skip-build`.
        #expect(
            BuildParallelismInjector.prepareCommand(["swiftc", "-v", "Task.swift"], compilerJobs: 2, noInjectJobs: false)
                == ["swiftc", "-j", "2", "-v", "Task.swift"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swiftc", "-Xcc", "-v", "Task.swift"], compilerJobs: 2, noInjectJobs: false)
                == ["swiftc", "-j", "2", "-Xcc", "-v", "Task.swift"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swiftc", "-Xcc", "-version", "Task.swift"], compilerJobs: 2, noInjectJobs: false)
                == ["swiftc", "-j", "2", "-Xcc", "-version", "Task.swift"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swiftc", "-print-target-info"], compilerJobs: 2, noInjectJobs: false)
                == ["swiftc", "-print-target-info"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["xcodebuild"], compilerJobs: 2, noInjectJobs: false)
                == ["xcodebuild", "-jobs", "2"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["xcodebuild", "IDEBuildOperationMaxNumberOfConcurrentCompileTasks=3", "build"], compilerJobs: 2, noInjectJobs: false)
                == ["xcodebuild", "IDEBuildOperationMaxNumberOfConcurrentCompileTasks=3", "build"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "test", "--skip-build"], compilerJobs: 2, noInjectJobs: false)
                == ["swift", "test", "--skip-build"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "test", "--list-tests", "--skip-build"], compilerJobs: 2, noInjectJobs: false)
                == ["swift", "test", "--list-tests", "--skip-build"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "test", "list", "--skip-build"], compilerJobs: 2, noInjectJobs: false)
                == ["swift", "test", "list", "--skip-build"]
        )
        // P2-6: All three test-listing forms WITHOUT `--skip-build` compile the test target and MUST inject `-j N`.
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "test", "-l"], compilerJobs: 2, noInjectJobs: false)
                == ["swift", "test", "-j", "2", "-l"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "test", "--list-tests"], compilerJobs: 2, noInjectJobs: false)
                == ["swift", "test", "-j", "2", "--list-tests"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "test", "list"], compilerJobs: 2, noInjectJobs: false)
                == ["swift", "test", "-j", "2", "list"]
        )
        #expect(
            BuildParallelismInjector.prepareCommand(["swift", "test", "--", "--skip-build"], compilerJobs: 2, noInjectJobs: false)
                == ["swift", "test", "-j", "2", "--", "--skip-build"]
        )
    }

    // MARK: - AC-3, AC-4, P1-2, P2-2: Real Process Execution, Cancel Ordering, Grandchild Cleanup, FD Inheritance

    private static func makeListeningSocket() throws -> (path: String, fd: Int32) {
        let sockPath = "/tmp/ctrlx-cli-lease-\(UUID().uuidString.prefix(8)).sock"
        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw POSIXError(.EMFILE) }
        _ = fcntl(listenFD, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        sockPath.withCString { ptr in
            withUnsafeMutablePointer(to: &address.sun_path) {
                UnsafeMutableRawPointer($0).copyMemory(from: ptr, byteCount: sockPath.utf8.count + 1)
            }
        }
        let rc = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0, listen(listenFD, 8) == 0 else {
            close(listenFD)
            unlink(sockPath)
            throw POSIXError(.EINVAL)
        }
        return (sockPath, listenFD)
    }

    private static func readLine(_ fd: Int32) -> Data {
        var data = Data()
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &byte, 1)
            if n == 1 {
                if byte == UInt8(ascii: "\n") { break }
                data.append(byte)
            } else if n < 0, errno == EINTR {
                continue
            } else {
                break
            }
        }
        return data
    }

    private static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let w = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if w <= 0 { break }
                offset += w
            }
        }
    }

    private static func encodeLine<T: Encodable>(_ value: T) -> Data {
        var data = (try? JSONEncoder().encode(value)) ?? Data()
        data.append(UInt8(ascii: "\n"))
        return data
    }

    @Test("AC-3 / P2-2: LocalBuildExecutor preserves extra inherited lock FD while keeping lease socket FD_CLOEXEC and reporting exit code")
    func localExecutorPreservesExtraFDAndIsolatesLeaseSocket() throws {
        let (sockPath, listenFD) = try Self.makeListeningSocket()
        defer {
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
            unlink(sockPath)
        }

        let jobID = UUID().uuidString
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("cli-exec-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let proofFile = tmpDir.appendingPathComponent("proof.txt")

        // Create an extra inherited FD (simulating `local_build.py`'s `CTRLX_BUILD_LOCK_FD` without FD_CLOEXEC).
        let lockFile = tmpDir.appendingPathComponent("operation.lock")
        let lockFD = Darwin.open(lockFile.path, O_CREAT | O_RDWR, 0o600)
        #expect(lockFD >= 0)
        defer { Darwin.close(lockFD) }

        Thread.detachNewThread {
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { close(clientFD) }
            let reqData = Self.readLine(clientFD)
            guard let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: reqData) else { return }
            let hs = JSONRPCResponse(
                id: req.id,
                result: ["job": .object(["id": .string(jobID), "state": .string("running"), "effective_compiler_jobs": .int(5)])],
                stream: true
            )
            Self.writeAll(clientFD, Self.encodeLine(hs))
            var b: UInt8 = 0
            _ = Darwin.read(clientFD, &b, 1)
        }

        let acquireOutcome = BuildLeaseSession.acquire(
            params: ["cwd": .string(tmpDir.path), "tool": .string("sh"), "label": .string("sh")],
            socketPath: sockPath,
            deadline: nil,
            shouldCancel: nil
        )
        guard case let .acquired(session, acquiredID, jobs) = acquireOutcome else {
            Issue.record("Expected acquired lease")
            return
        }
        defer { session.closeSocket() }
        #expect(acquiredID == jobID)
        #expect(jobs == 5)
        let leaseFD = session.fd

        var env = ProcessInfo.processInfo.environment
        env["CTRLX_BUILD_LOCK_FD"] = "\(lockFD)"
        env["TEST_LEASE_FD"] = "\(leaseFD)"
        env["TEST_CUSTOM_VAR"] = "preserved-value"

        // Verify inside child: lockFD IS open (inheritable), leaseFD is CLOSED (FD_CLOEXEC), env & exit code 42 preserved!
        let script = """
        python3 -c '
        import os, sys
        lock_fd = int(os.environ["CTRLX_BUILD_LOCK_FD"])
        lease_fd = int(os.environ["TEST_LEASE_FD"])
        lock_open = True
        try:
            os.fstat(lock_fd)
        except OSError:
            lock_open = False
        lease_open = True
        try:
            os.fstat(lease_fd)
        except OSError:
            lease_open = False
        jobs = os.environ.get("CTRLX_BUILD_JOBS")
        lease_id = os.environ.get("CTRLX_BUILD_LEASE_ID")
        custom = os.environ.get("TEST_CUSTOM_VAR")
        with open(sys.argv[1], "w") as f:
            f.write(f"lock={lock_open} lease={lease_open} jobs={jobs} lease_id={lease_id} custom={custom}")
        sys.exit(42)
        ' "\(proofFile.path)"
        """
        let result = LocalBuildExecutor.execute(
            command: ["/bin/sh", "-c", script],
            cwd: tmpDir.path,
            baseEnvironment: env,
            leaseID: acquiredID,
            effectiveCompilerJobs: jobs,
            leaseSession: session,
            deadline: nil,
            forceInteractiveTTY: false
        )
        #expect(result == .exited(42))
        let proof = try String(contentsOf: proofFile, encoding: .utf8)
        #expect(proof == "lock=True lease=False jobs=5 lease_id=\(jobID) custom=preserved-value")
    }

    @Test("P1-2: Host cancel (130), timeout (124), SIGINT (130), SIGTERM (143) wait for child + grandchild exit BEFORE releasing lease")
    func controlledCancelTimeoutAndSignalWaitForChildAndGrandchild() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("cli-p12-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Child script spawns a sleeping grandchild, records grandchild PID, traps SIGTERM for 120ms, then writes exited marker.
        let scriptFile = tmpDir.appendingPathComponent("slow-build.sh")
        let scriptBody = """
        #!/bin/sh
        pidfile="$1"
        exitfile="$2"
        sleep 30 &
        gc=$!
        printf '%s' "$gc" > "$pidfile"
        trap 'sleep 0.12; printf "exited" > "$exitfile"; exit 0' TERM
        while true; do sleep 0.05; done
        """
        try scriptBody.write(to: scriptFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptFile.path)

        // 1. Host `build.cancel_requested` -> child traps SIGTERM (120ms), exits, grandchild dies, ONLY THEN lease released!
        do {
            let (sockPath, listenFD) = try Self.makeListeningSocket()
            defer {
                shutdown(listenFD, SHUT_RDWR)
                close(listenFD)
                unlink(sockPath)
            }
            let jobID = UUID().uuidString
            let pidFile = tmpDir.appendingPathComponent("gc-cancel.pid")
            let exitFile = tmpDir.appendingPathComponent("child-cancel.exited")

            final class ReleaseCheck: @unchecked Sendable {
                private let lock = NSLock()
                var exitedMarkerPresentAtRelease = false
                var receivedReleaseState: String?
                var receivedExitCode: Int?
                func record(exitedPresent: Bool, state: String?, code: Int?) {
                    lock.lock()
                    exitedMarkerPresentAtRelease = exitedPresent
                    receivedReleaseState = state
                    receivedExitCode = code
                    lock.unlock()
                }
            }
            let check = ReleaseCheck()

            Thread.detachNewThread {
                let acqFD = accept(listenFD, nil, nil)
                guard acqFD >= 0 else { return }
                let reqData = Self.readLine(acqFD)
                guard let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: reqData) else {
                    close(acqFD)
                    return
                }
                let hs = JSONRPCResponse(
                    id: req.id,
                    result: ["job": .object(["id": .string(jobID), "state": .string("running"), "effective_compiler_jobs": .int(2)])],
                    stream: true
                )
                Self.writeAll(acqFD, Self.encodeLine(hs))

                // Wait until grandchild PID file exists, then send `build.cancel_requested`!
                for _ in 0..<100 {
                    if FileManager.default.fileExists(atPath: pidFile.path) { break }
                    usleep(10_000)
                }
                let cancelEv = JSONRPCStreamEvent(
                    id: req.id,
                    event: "build.cancel_requested",
                    seq: 1,
                    data: ["job_id": .string(jobID), "reason": .string("settings_cancelled")]
                )
                Self.writeAll(acqFD, Self.encodeLine(cancelEv))

                // Next connection MUST be `build.release`, and by that moment child MUST already have exited!
                let relFD = accept(listenFD, nil, nil)
                if relFD >= 0 {
                    let relData = Self.readLine(relFD)
                    let exitedAlready = FileManager.default.fileExists(atPath: exitFile.path)
                    if let relReq = try? JSONDecoder().decode(JSONRPCRequest.self, from: relData) {
                        check.record(
                            exitedPresent: exitedAlready,
                            state: relReq.params["state"]?.stringValue,
                            code: relReq.params["exit_code"]?.intValue
                        )
                        Self.writeAll(relFD, Self.encodeLine(JSONRPCResponse(id: relReq.id, result: ["already_terminal": .bool(false)])))
                    }
                    close(relFD)
                }
                close(acqFD)
            }

            let outcome = BuildLeaseSession.acquire(
                params: ["cwd": .string(tmpDir.path), "tool": .string("sh"), "label": .string("sh")],
                socketPath: sockPath,
                deadline: nil,
                shouldCancel: nil
            )
            guard case let .acquired(session, acquiredID, jobs) = outcome else {
                Issue.record("Expected acquired lease")
                return
            }
            let execResult = LocalBuildExecutor.execute(
                command: [scriptFile.path, pidFile.path, exitFile.path],
                cwd: tmpDir.path,
                baseEnvironment: ProcessInfo.processInfo.environment,
                leaseID: acquiredID,
                effectiveCompilerJobs: jobs,
                leaseSession: session,
                deadline: nil,
                cancelGraceSeconds: 0.5,
                forceInteractiveTTY: false
            )
            #expect(execResult == .hostCancelled(reason: "settings_cancelled"))
            let report = BuildRunCommand.releaseReport(for: execResult)
            #expect(report.exitCode == 130)
            #expect(report.state == "cancelled")
            session.finishAndClose(
                socketPath: sockPath,
                jobID: acquiredID,
                exitCode: report.exitCode,
                state: report.state,
                reason: report.reason
            )

            // Wait briefly for server thread to record release.
            usleep(50_000)
            #expect(check.exitedMarkerPresentAtRelease)
            #expect(check.receivedReleaseState == "cancelled")
            #expect(check.receivedExitCode == 130)

            // Verify grandchild process in isolated process group is dead!
            let gcPIDStr = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            if let gcPID = Int32(gcPIDStr), gcPID > 0 {
                // Allow kernel a brief moment to clean up SIGKILLed grandchild.
                var alive = true
                for _ in 0..<20 {
                    if Darwin.kill(gcPID, 0) != 0 {
                        alive = false
                        break
                    }
                    usleep(10_000)
                }
                #expect(!alive, "Grandchild PID \(gcPID) should have been terminated")
            }
        }

        // 2. Timeout (`124`), SIGINT (`130`), SIGTERM (`143`) exit codes & release reports + interactive TTY safe signaling.
        let pidTimeout = tmpDir.appendingPathComponent("gc-to.pid")
        let exitTimeout = tmpDir.appendingPathComponent("child-to.exited")
        let toResult = LocalBuildExecutor.execute(
            command: [scriptFile.path, pidTimeout.path, exitTimeout.path],
            cwd: tmpDir.path,
            baseEnvironment: ProcessInfo.processInfo.environment,
            leaseID: nil,
            effectiveCompilerJobs: nil,
            leaseSession: nil,
            deadline: ContinuousClock.now.advanced(by: .milliseconds(150)),
            cancelGraceSeconds: 0.4,
            forceInteractiveTTY: false
        )
        #expect(toResult == .timedOut)
        #expect(BuildRunCommand.releaseReport(for: toResult).exitCode == 124)
        #expect(FileManager.default.fileExists(atPath: exitTimeout.path))

        // SIGTERM report -> 143; SIGINT report -> 130; interactive TTY mode terminates child + grandchildren safely without signaling parent test pgrp!
        let sigtermResult = LocalBuildExecutor.execute(
            command: ["/bin/sleep", "10"],
            cwd: tmpDir.path,
            baseEnvironment: ProcessInfo.processInfo.environment,
            leaseID: nil,
            effectiveCompilerJobs: nil,
            leaseSession: nil,
            deadline: nil,
            cancelGraceSeconds: 0.2,
            forceInteractiveTTY: true,
            shouldCancel: { true },
            receivedSignal: { SIGTERM }
        )
        #expect(sigtermResult == .signalled(SIGTERM))
        #expect(BuildRunCommand.releaseReport(for: sigtermResult).exitCode == 143)
        #expect(BuildRunCommand.releaseReport(for: .signalled(SIGINT)).exitCode == 130)

        // 3. P1-2: Interactive TTY timeout stops grandchildren BEFORE returning (so lease is never released early)
        //    and NEVER signals our own shared parent process group!
        let ttyPIDFile = tmpDir.appendingPathComponent("tty-gc.pid")
        let ttyLeakFile = tmpDir.appendingPathComponent("tty-gc.leaked")
        let ttyTimeoutResult = LocalBuildExecutor.execute(
            command: [
                "/bin/sh", "-c",
                """
                (
                  sleep 1.4
                  printf "LEAKED" > "$2"
                ) &
                printf '%s' "$!" > "$1"
                wait
                """,
                "tty-gc",
                ttyPIDFile.path,
                ttyLeakFile.path,
            ],
            cwd: tmpDir.path,
            baseEnvironment: ProcessInfo.processInfo.environment,
            leaseID: nil,
            effectiveCompilerJobs: nil,
            leaseSession: nil,
            deadline: ContinuousClock.now.advanced(by: .milliseconds(700)),
            cancelGraceSeconds: 0.3,
            forceInteractiveTTY: true
        )
        #expect(ttyTimeoutResult == .timedOut)
        let ttyGCPIDStr = try String(contentsOf: ttyPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let ttyGCPID = try #require(Int32(ttyGCPIDStr))
        #expect(ttyGCPID > 0)
        #expect(!Self.isProcessRunningNonZombie(ttyGCPID), "Interactive TTY grandchild PID \(ttyGCPID) must be dead before return/release")
        // Wait past the grandchild's 1.4s mark to prove no detached descendant survived to write output.
        usleep(850_000)
        #expect(!FileManager.default.fileExists(atPath: ttyLeakFile.path))

        // 4. P1-2: Nested lease (`inheritProcessGroup: true`) AND detached-pgrp grandchild (`start_new_session=True`)
        //    are BOTH tracked and killed BEFORE `LocalBuildExecutor.execute` returns!
        let nestedPIDFile = tmpDir.appendingPathComponent("nested-gc.pid")
        let nestedLeakFile = tmpDir.appendingPathComponent("nested-gc.leaked")
        let nestedReadyAndCancel = { () -> Bool in
            guard FileManager.default.fileExists(atPath: nestedPIDFile.path) else { return false }
            guard let text = try? String(contentsOf: nestedPIDFile, encoding: .utf8), !text.isEmpty else { return false }
            return true
        }
        let nestedResult = LocalBuildExecutor.execute(
            command: [
                "/usr/bin/python3", "-c",
                """
                import os, subprocess, sys, time
                gc = subprocess.Popen(
                    ["/bin/sh", "-c", 'sleep 1.4; printf LEAKED > "$1"', "gc", sys.argv[2]],
                    start_new_session=True,
                )
                tmp = sys.argv[1] + ".tmp"
                with open(tmp, "w") as f:
                    f.write(str(gc.pid))
                os.replace(tmp, sys.argv[1])
                time.sleep(10)
                """,
                nestedPIDFile.path, nestedLeakFile.path,
            ],
            cwd: tmpDir.path,
            baseEnvironment: ProcessInfo.processInfo.environment,
            leaseID: "outer-lease",
            effectiveCompilerJobs: 2,
            leaseSession: nil,
            deadline: ContinuousClock.now.advanced(by: .seconds(5)),
            cancelGraceSeconds: 0.3,
            forceInteractiveTTY: false,
            inheritProcessGroup: true,
            shouldCancel: nestedReadyAndCancel,
            receivedSignal: { SIGTERM }
        )
        #expect(nestedResult == .signalled(SIGTERM))
        let nestedGCPIDStr = try String(contentsOf: nestedPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let nestedGCPID = try #require(Int32(nestedGCPIDStr))
        #expect(nestedGCPID > 0)
        #expect(!Self.isProcessRunningNonZombie(nestedGCPID), "Detached-pgrp nested grandchild PID \(nestedGCPID) must be dead before return/release")
        usleep(1_550_000)
        #expect(!FileManager.default.fileExists(atPath: nestedLeakFile.path))

        // 5. P1-2 (Round 2): Interactive TTY fast-exiting direct child (`bash` receives SIGINT and
        //    exits with WIFEXITED(129) BEFORE CLI's SIGINT handler is observed) still terminates its
        //    pre-tracked background grandchild BEFORE `LocalBuildExecutor.execute` returns and releases the lease!
        let fastPIDFile = tmpDir.appendingPathComponent("fast-gc.pid")
        let fastShellPIDFile = tmpDir.appendingPathComponent("fast-shell.pid")
        let fastLeakFile = tmpDir.appendingPathComponent("fast-gc.leaked")
        final class DelayedSignalFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var sig: Int32 = 0
            func set(_ value: Int32) {
                lock.lock()
                sig = value
                lock.unlock()
            }
            func get() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                return sig
            }
        }
        let delayedSig = DelayedSignalFlag()
        Thread.detachNewThread {
            for _ in 0..<200 {
                if
                    let shellText = try? String(contentsOf: fastShellPIDFile, encoding: .utf8),
                    let gcText = try? String(contentsOf: fastPIDFile, encoding: .utf8),
                    let shellPID = Int32(shellText.trimmingCharacters(in: .whitespacesAndNewlines)),
                    !gcText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    shellPID > 0 {
                    // Allow periodic descendant tracking (~80ms), then deliver SIGINT to bash FIRST
                    // and to CLI 10ms LATER so bash exits WIFEXITED(129) before CLI sees SIGINT!
                    usleep(80_000)
                    _ = Darwin.kill(shellPID, SIGINT)
                    usleep(10_000)
                    delayedSig.set(SIGINT)
                    return
                }
                usleep(10_000)
            }
        }
        let fastResult = LocalBuildExecutor.execute(
            command: [
                "/bin/bash", "-c",
                """
                printf '%s' "$$" > "$1"
                (sleep 0.7 && printf "LATE" > "$3") &
                printf '%s' "$!" > "$2"
                wait
                """,
                "fast-bash",
                fastShellPIDFile.path,
                fastPIDFile.path,
                fastLeakFile.path,
            ],
            cwd: tmpDir.path,
            baseEnvironment: ProcessInfo.processInfo.environment,
            leaseID: nil,
            effectiveCompilerJobs: nil,
            leaseSession: nil,
            deadline: ContinuousClock.now.advanced(by: .seconds(5)),
            cancelGraceSeconds: 0.3,
            forceInteractiveTTY: true,
            shouldCancel: { delayedSig.get() != 0 },
            receivedSignal: { delayedSig.get() }
        )
        #expect(fastResult == .signalled(SIGINT))
        let fastGCPIDStr = try String(contentsOf: fastPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let fastGCPID = try #require(Int32(fastGCPIDStr))
        #expect(fastGCPID > 0)
        #expect(!Self.isProcessRunningNonZombie(fastGCPID), "Background grandchild PID \(fastGCPID) must be dead after fast child SIGINT")
        usleep(850_000)
        #expect(!FileManager.default.fileExists(atPath: fastLeakFile.path))

        // 6. P2-5 (Round 3): Single SIGTERM delivery — child resets SIGTERM to SIG_DFL on first signal
        //    and runs 250ms cleanup; LocalBuildExecutor MUST deliver SIGTERM only ONCE and wait for
        //    cleanup to finish instead of interrupting with a duplicate SIGTERM or premature SIGKILL.
        let singleReady = tmpDir.appendingPathComponent("single-term.ready")
        let singleDone = tmpDir.appendingPathComponent("single-term.done")
        let singleTrigger = DelayedSignalFlag()
        Thread.detachNewThread {
            for _ in 0..<200 {
                if FileManager.default.fileExists(atPath: singleReady.path) {
                    usleep(20_000)
                    singleTrigger.set(SIGTERM)
                    return
                }
                usleep(10_000)
            }
        }
        let singleResult = LocalBuildExecutor.execute(
            command: [
                "/usr/bin/python3", "-c",
                """
                import signal, sys, time
                done = [False]
                def on_term(signum, frame):
                    # Reset to SIG_DFL so any duplicate SIGTERM immediately kills us before cleanup finishes!
                    signal.signal(signal.SIGTERM, signal.SIG_DFL)
                    done[0] = True
                signal.signal(signal.SIGTERM, on_term)
                with open(sys.argv[1], "w") as f:
                    f.write("ready")
                while not done[0]:
                    time.sleep(0.01)
                time.sleep(0.25)
                with open(sys.argv[2], "w") as f:
                    f.write("cleanup-ok")
                sys.exit(143)
                """,
                singleReady.path,
                singleDone.path,
            ],
            cwd: tmpDir.path,
            baseEnvironment: ProcessInfo.processInfo.environment,
            leaseID: nil,
            effectiveCompilerJobs: nil,
            leaseSession: nil,
            deadline: ContinuousClock.now.advanced(by: .seconds(5)),
            cancelGraceSeconds: 1.5,
            forceInteractiveTTY: false,
            shouldCancel: { singleTrigger.get() != 0 },
            receivedSignal: { singleTrigger.get() }
        )
        #expect(singleResult == .signalled(SIGTERM))
        #expect((try? String(contentsOf: singleDone, encoding: .utf8)) == "cleanup-ok")

        // 7. P1-2 (Round 4): Script with `trap "exit 1" INT` (custom exit code) leaves a background
        //    child in the isolated build pgrp; LocalBuildExecutor MUST drain that isolated pgrp
        //    BEFORE returning (regardless of exit code) while preserving the script's exit code `1`.
        let trapPIDFile = tmpDir.appendingPathComponent("trap-gc.pid")
        let trapShellPIDFile = tmpDir.appendingPathComponent("trap-shell.pid")
        let trapLeakFile = tmpDir.appendingPathComponent("trap-gc.leaked")
        Thread.detachNewThread {
            for _ in 0..<200 {
                if
                    let shellText = try? String(contentsOf: trapShellPIDFile, encoding: .utf8),
                    let gcText = try? String(contentsOf: trapPIDFile, encoding: .utf8),
                    let shellPID = Int32(shellText.trimmingCharacters(in: .whitespacesAndNewlines)),
                    !gcText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    shellPID > 0 {
                    usleep(10_000)
                    _ = Darwin.kill(shellPID, SIGINT)
                    return
                }
                usleep(10_000)
            }
        }
        let trapResult = LocalBuildExecutor.execute(
            command: [
                "/bin/bash", "-c",
                """
                trap 'exit 1' INT
                printf '%s' "$$" > "$1"
                (sleep 0.5 && printf "LATE" > "$3") &
                printf '%s' "$!" > "$2"
                wait
                """,
                "trap-bash",
                trapShellPIDFile.path,
                trapPIDFile.path,
                trapLeakFile.path,
            ],
            cwd: tmpDir.path,
            baseEnvironment: ProcessInfo.processInfo.environment,
            leaseID: nil,
            effectiveCompilerJobs: nil,
            leaseSession: nil,
            deadline: ContinuousClock.now.advanced(by: .seconds(5)),
            cancelGraceSeconds: 0.4,
            forceInteractiveTTY: false
        )
        #expect(trapResult == .exited(1))
        let trapGCPIDStr = try String(contentsOf: trapPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let trapGCPID = try #require(Int32(trapGCPIDStr))
        #expect(trapGCPID > 0)
        #expect(!Self.isProcessRunningNonZombie(trapGCPID), "Background grandchild PID \(trapGCPID) must be drained before return even on trap exit 1")
        usleep(650_000)
        #expect(!FileManager.default.fileExists(atPath: trapLeakFile.path))
    }

    private static func isProcessRunningNonZombie(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return false
        }
        return info.pbi_status != 5
    }

    @Test("P2-2 / AC-4: Unavailable vs rejected fallback classification and Host disconnect semantics")
    func fallbackClassificationAndHostDisconnectSemantics() throws {
        // 1. Missing socket -> `.unavailable` (eligible for `--fallback-if-unavailable`).
        let missingOutcome = BuildLeaseSession.acquire(
            params: ["cwd": .string("/tmp")],
            socketPath: "/tmp/nonexistent-ctrlx-\(UUID().uuidString).sock",
            deadline: nil,
            shouldCancel: nil
        )
        guard case .unavailable = missingOutcome else {
            Issue.record("Expected .unavailable for missing socket")
            return
        }

        // 2. Host returns `method_not_found` -> `.unavailable`; Host returns `host_shutting_down` -> `.rejected` (NO fallback!).
        for (errorCode, expectUnavailable) in [("method_not_found", true), ("host_shutting_down", false), ("caller_unverified", false)] {
            let (sockPath, listenFD) = try Self.makeListeningSocket()
            defer {
                shutdown(listenFD, SHUT_RDWR)
                close(listenFD)
                unlink(sockPath)
            }
            Thread.detachNewThread {
                let fd = accept(listenFD, nil, nil)
                guard fd >= 0 else { return }
                let reqData = Self.readLine(fd)
                if let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: reqData) {
                    Self.writeAll(fd, Self.encodeLine(JSONRPCResponse(id: req.id, error: .init(code: errorCode, message: "err"))))
                }
                close(fd)
            }
            let outcome = BuildLeaseSession.acquire(
                params: ["cwd": .string("/tmp")],
                socketPath: sockPath,
                deadline: nil,
                shouldCancel: nil
            )
            if expectUnavailable {
                guard case .unavailable = outcome else {
                    Issue.record("Expected .unavailable for \(errorCode)")
                    return
                }
            } else {
                guard case .rejected = outcome else {
                    Issue.record("Expected .rejected (no fallback) for \(errorCode)")
                    return
                }
            }
        }

        // 3. Host closes socket while queued -> `.hostDisconnectedWhileQueued` (never runs unqueued!).
        do {
            let (sockPath, listenFD) = try Self.makeListeningSocket()
            defer {
                shutdown(listenFD, SHUT_RDWR)
                close(listenFD)
                unlink(sockPath)
            }
            Thread.detachNewThread {
                let fd = accept(listenFD, nil, nil)
                guard fd >= 0 else { return }
                let reqData = Self.readLine(fd)
                if let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: reqData) {
                    let hs = JSONRPCResponse(
                        id: req.id,
                        result: ["job": .object(["id": .string(UUID().uuidString), "state": .string("queued"), "queue_position": .int(1)])],
                        stream: true
                    )
                    Self.writeAll(fd, Self.encodeLine(hs))
                }
                close(fd)
            }
            let outcome = BuildLeaseSession.acquire(
                params: ["cwd": .string("/tmp")],
                socketPath: sockPath,
                deadline: nil,
                shouldCancel: nil
            )
            guard case .hostDisconnectedWhileQueued = outcome else {
                Issue.record("Expected .hostDisconnectedWhileQueued")
                return
            }
        }

        // 4. Host closes socket AFTER grant while child is running -> child finishes normally with exit 0!
        do {
            let (sockPath, listenFD) = try Self.makeListeningSocket()
            defer {
                shutdown(listenFD, SHUT_RDWR)
                close(listenFD)
                unlink(sockPath)
            }
            let jobID = UUID().uuidString
            Thread.detachNewThread {
                let fd = accept(listenFD, nil, nil)
                guard fd >= 0 else { return }
                let reqData = Self.readLine(fd)
                if let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: reqData) {
                    let hs = JSONRPCResponse(
                        id: req.id,
                        result: ["job": .object(["id": .string(jobID), "state": .string("running"), "effective_compiler_jobs": .int(2)])],
                        stream: true
                    )
                    Self.writeAll(fd, Self.encodeLine(hs))
                }
                usleep(40_000)
                close(fd) // Host exits without sending build.cancel_requested!
            }
            let outcome = BuildLeaseSession.acquire(
                params: ["cwd": .string("/tmp")],
                socketPath: sockPath,
                deadline: nil,
                shouldCancel: nil
            )
            guard case let .acquired(session, acquiredID, jobs) = outcome else {
                Issue.record("Expected .acquired")
                return
            }
            defer { session.closeSocket() }
            let result = LocalBuildExecutor.execute(
                command: ["/bin/sh", "-c", "sleep 0.15; exit 0"],
                cwd: "/tmp",
                baseEnvironment: ProcessInfo.processInfo.environment,
                leaseID: acquiredID,
                effectiveCompilerJobs: jobs,
                leaseSession: session,
                deadline: nil,
                forceInteractiveTTY: false
            )
            #expect(result == .exited(0))
        }
    }

    private final class BundleAnchor {}

    private static func locateCtrlxCLIBinary() -> String? {
        var searchDirs: [URL] = [
            Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent(),
        ]
        for arg in ProcessInfo.processInfo.arguments where arg.contains(".xctest") {
            var current = URL(fileURLWithPath: arg)
            while current.path != "/" {
                if current.pathExtension == "xctest" {
                    searchDirs.append(current.deletingLastPathComponent())
                    break
                }
                current = current.deletingLastPathComponent()
            }
        }
        for dir in searchDirs {
            for name in ["CtrlxCLI", "CtrlXCLI"] {
                let candidate = dir.appendingPathComponent(name).path
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    @Test("P1-2 & P2-5 (Round 5): Real bash -m job-control PTY (& -> fg Ctrl-C and background nested timeout)")
    func shellJobControlPTYForegroundHandoffAndBackgroundNestedTimeout() throws {
        let cliPath = try #require(
            Self.locateCtrlxCLIBinary(),
            "Expected built CtrlxCLI binary beside CtrlxCLITests bundle"
        )
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-jobctl-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Helper python driver using a real PTY + `/bin/bash -m` with background master-FD draining.
        let driverPath = tmpDir.appendingPathComponent("pty-jobctl-driver.py")
        let driverSource = #"""
        import json, os, pty, select, subprocess, sys, termios, threading, time

        mode = sys.argv[1]
        cli = sys.argv[2]
        sock = sys.argv[3]
        workdir = sys.argv[4]

        master, slave = pty.openpty()
        attrs = termios.tcgetattr(slave)
        attrs[3] |= termios.ISIG
        termios.tcsetattr(slave, termios.TCSANOW, attrs)

        output_chunks = []
        output_lock = threading.Lock()
        stop_reader = threading.Event()

        def drain_master():
            while not stop_reader.is_set():
                try:
                    r, _, _ = select.select([master], [], [], 0.05)
                except (OSError, ValueError):
                    break
                if not r:
                    continue
                try:
                    data = os.read(master, 4096)
                    if not data:
                        break
                    with output_lock:
                        output_chunks.append(data.decode("utf-8", "replace"))
                except OSError:
                    break

        reader = threading.Thread(target=drain_master, daemon=True)
        reader.start()

        def combined_output():
            with output_lock:
                return "".join(output_chunks)

        def wait_for(predicate, timeout=6):
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                if predicate():
                    return True
                time.sleep(0.005)
            return False

        env = os.environ.copy()
        env.pop("CTRLX_BUILD_LEASE_ID", None)
        env.pop("CTRLX_BUILD_JOBS", None)
        env["PS1"] = "READY> "

        bash = subprocess.Popen(
            ["/bin/bash", "--noprofile", "--norc", "+H", "-i", "-m"],
            stdin=slave,
            stdout=slave,
            stderr=slave,
            cwd=workdir,
            env=env,
            preexec_fn=os.setsid,
            close_fds=True,
        )
        os.close(slave)

        try:
            assert wait_for(lambda: "READY>" in combined_output(), 5), f"bash prompt missing: {combined_output()!r}"
            rc_file = os.path.join(workdir, f"{mode}.rc")

            if mode in ("bg-fg-ctrlc", "bg-fg-trap"):
                started = os.path.join(workdir, f"{mode}.started")
                arm = os.path.join(workdir, f"{mode}.arm")
                ready = os.path.join(workdir, f"{mode}.ready")
                leak = os.path.join(workdir, f"{mode}.leak")
                trap_prefix = "trap 'exit 1' INT; " if mode == "bg-fg-trap" else ""
                inner = (
                    f"{trap_prefix}"
                    f"printf ok > '{started}'; "
                    f"while [ ! -f '{arm}' ]; do sleep 0.01; done; "
                    f"(sleep 0.5 && printf '%s%s' LATE _LEAK > '{leak}' && printf '%s%s\\n' LATE _LEAK) & "
                    f"printf ok > '{ready}'; "
                    f"wait"
                )
                cmd = f"'{cli}' --socket '{sock}' build run -- /bin/bash -c \"{inner}\" &\n"
                os.write(master, cmd.encode())
                assert wait_for(lambda: os.path.exists(started), 5), f"child never started: {combined_output()!r}"
                # Bring background job to foreground (`fg`), then arm grandchild fork and send Ctrl-C at ~2ms!
                os.write(master, f"fg; printf '%s' $? > '{rc_file}'\n".encode())
                time.sleep(0.06)
                with open(arm, "w") as f:
                    f.write("go")
                assert wait_for(lambda: os.path.exists(ready), 5), f"grandchild never armed: {combined_output()!r}"
                time.sleep(0.002)
                os.write(master, b"\x03")
                assert wait_for(lambda: os.path.exists(rc_file), 5), f"missing rc_file: {combined_output()!r}"
                # Wait past the grandchild's 0.5s window to confirm zero leaked output.
                time.sleep(0.65)
                os.write(master, b"exit\n")
                bash.wait(timeout=5)
                rc_val = int(open(rc_file).read().strip())
                leaked = os.path.exists(leak) or ("LATE_LEAK" in combined_output())
                print(json.dumps({"rc": rc_val, "output": combined_output(), "leaked": leaked}))
            elif mode == "bg-nested-timeout":
                ready = os.path.join(workdir, "nested.ready")
                done = os.path.join(workdir, "nested.done")
                child_py = os.path.join(workdir, "cleanup-child.py")
                with open(child_py, "w") as f:
                    f.write(
                        "import signal, sys, time\n"
                        "hits = [0]\n"
                        "def on_term(sig, frame):\n"
                        "    hits[0] += 1\n"
                        "    signal.signal(signal.SIGTERM, signal.SIG_DFL)\n"
                        "signal.signal(signal.SIGTERM, on_term)\n"
                        "open(sys.argv[1], 'w').write('ready')\n"
                        "while hits[0] == 0:\n"
                        "    time.sleep(0.01)\n"
                        "time.sleep(0.25)\n"
                        "open(sys.argv[2], 'w').write(f'cleanup-ok:{hits[0]}')\n"
                        "sys.exit(143)\n"
                    )
                cmd = (
                    f"'{cli}' --socket '{sock}' build run --timeout 0.45 -- "
                    f"'{cli}' --socket '{sock}' build run -- "
                    f"/usr/bin/python3 '{child_py}' '{ready}' '{done}' &\n"
                    f"bg_pid=$!; wait $bg_pid; printf '%s' $? > '{rc_file}'\n"
                )
                os.write(master, cmd.encode())
                assert wait_for(lambda: os.path.exists(ready), 5), f"nested child never ready: {combined_output()!r}"
                assert wait_for(lambda: os.path.exists(rc_file), 6), f"missing rc_file: {combined_output()!r}"
                os.write(master, b"exit\n")
                bash.wait(timeout=5)
                rc_val = int(open(rc_file).read().strip())
                done_text = open(done).read() if os.path.exists(done) else ""
                print(json.dumps({"rc": rc_val, "output": combined_output(), "done": done_text}))
            else:
                raise SystemExit(f"unknown mode {mode}")
        finally:
            stop_reader.set()
            try:
                os.close(master)
            except OSError:
                pass
            reader.join(timeout=1)
            if bash.poll() is None:
                bash.kill()
                bash.wait(timeout=2)
        """#
        try driverSource.write(to: driverPath, atomically: true, encoding: .utf8)

        final class ReleaseRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var state: String?
            var exitCode: Int?
            var doneTextAtRelease: String?
            func record(state: String?, exitCode: Int?, doneTextAtRelease: String?) {
                lock.lock()
                self.state = state
                self.exitCode = exitCode
                self.doneTextAtRelease = doneTextAtRelease
                lock.unlock()
            }
        }

        func runMode(
            _ mode: String,
            workdir: URL,
            doneFileToCheckAtRelease: URL? = nil
        ) throws -> (payload: [String: Any], release: ReleaseRecorder) {
            let (sockPath, listenFD) = try Self.makeListeningSocket()
            defer {
                shutdown(listenFD, SHUT_RDWR)
                close(listenFD)
                unlink(sockPath)
            }
            let jobID = UUID().uuidString
            let recorder = ReleaseRecorder()

            Thread.detachNewThread {
                let acqFD = accept(listenFD, nil, nil)
                guard acqFD >= 0 else { return }
                let reqData = Self.readLine(acqFD)
                guard let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: reqData) else {
                    close(acqFD)
                    return
                }
                let hs = JSONRPCResponse(
                    id: req.id,
                    result: ["job": .object(["id": .string(jobID), "state": .string("running"), "effective_compiler_jobs": .int(2)])],
                    stream: true
                )
                Self.writeAll(acqFD, Self.encodeLine(hs))

                let relFD = accept(listenFD, nil, nil)
                if relFD >= 0 {
                    let relData = Self.readLine(relFD)
                    let doneNow = doneFileToCheckAtRelease.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
                    if let relReq = try? JSONDecoder().decode(JSONRPCRequest.self, from: relData) {
                        recorder.record(
                            state: relReq.params["state"]?.stringValue,
                            exitCode: relReq.params["exit_code"]?.intValue,
                            doneTextAtRelease: doneNow
                        )
                        Self.writeAll(relFD, Self.encodeLine(JSONRPCResponse(id: relReq.id, result: ["already_terminal": .bool(false)])))
                    }
                    close(relFD)
                }
                close(acqFD)
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = [driverPath.path, mode, cliPath, sockPath, workdir.path]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let stderrText = String(data: errData, encoding: .utf8) ?? ""
            #expect(proc.terminationStatus == 0, "Driver failed for \(mode): \(stderrText)")
            let jsonObj = try #require(
                try JSONSerialization.jsonObject(with: outData) as? [String: Any],
                "Invalid driver JSON for \(mode): \(String(data: outData, encoding: .utf8) ?? "")"
            )
            usleep(30_000)
            return (jsonObj, recorder)
        }

        // 1. P1-2: `bash -m` `&` -> `fg` -> 2ms Ctrl-C on normal script (2 trials): exits 130, cancelled release, ZERO leaked output.
        for trial in 1...2 {
            let subDir = tmpDir.appendingPathComponent("bg-fg-ctrlc-\(trial)", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            let result = try runMode("bg-fg-ctrlc", workdir: subDir)
            let rcVal = result.payload["rc"] as? Int
            let leaked = result.payload["leaked"] as? Bool ?? true
            #expect(rcVal == 130, "Trial \(trial) expected rc=130, got: \(String(describing: rcVal))")
            #expect(!leaked, "Trial \(trial) leaked grandchild output after & -> fg Ctrl-C")
            #expect(result.release.state == "cancelled")
            #expect(result.release.exitCode == 130)
        }

        // 2. P1-2: `bash -m` `&` -> `fg` -> 2ms Ctrl-C with `trap 'exit 1' INT`: preserves exit 1, ZERO leaked output.
        let trapResult = try runMode("bg-fg-trap", workdir: tmpDir)
        #expect((trapResult.payload["rc"] as? Int) == 1)
        #expect((trapResult.payload["leaked"] as? Bool) == false)
        #expect(trapResult.release.exitCode == 1)

        // 3. P2-5: `bash -m` background (`&`) nested `build run --timeout 0.45` delivers SIGTERM ONCE to cleanup child.
        let doneURL = tmpDir.appendingPathComponent("nested.done")
        let nestedResult = try runMode("bg-nested-timeout", workdir: tmpDir, doneFileToCheckAtRelease: doneURL)
        let nestedDone = nestedResult.payload["done"] as? String ?? ""
        #expect((nestedResult.payload["rc"] as? Int) == 124)
        #expect(nestedDone == "cleanup-ok:1", "Expected single SIGTERM cleanup-ok:1, got: \(nestedDone)")
        #expect(nestedResult.release.state == "cancelled")
        #expect(nestedResult.release.exitCode == 124)
        #expect(nestedResult.release.doneTextAtRelease == "cleanup-ok:1")
    }
}
