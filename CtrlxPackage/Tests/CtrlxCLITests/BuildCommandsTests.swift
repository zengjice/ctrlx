import ArgumentParser
import Darwin
import Foundation
import Testing
@testable import CtrlxCLI

@Suite("BuildCommands")
struct BuildCommandsTests {
    @Test("All ctrlx build subcommands parse cleanly including -- passthrough and leading global options")
    func subcommandParsing() throws {
        let submit = try #require(
            CtrlxCLI.parseNormalized([
                "--socket", "/tmp/test.sock",
                "--json",
                "build", "submit",
                "--cwd", "/tmp/proj",
                "--workspace-key", "ws-1",
                "--label", "Build App",
                "--compiler-jobs", "4",
                "--env", "FOO=bar",
                "--", "swift", "test", "--", "--filter", "MyTest",
            ]) as? BuildSubmitCommand
        )
        #expect(submit.submit.options.socket == "/tmp/test.sock")
        #expect(submit.submit.options.json)
        #expect(submit.submit.cwd == "/tmp/proj")
        #expect(submit.submit.workspaceKey == "ws-1")
        #expect(submit.submit.label == "Build App")
        #expect(submit.submit.compilerJobs == 4)
        #expect(try submit.submit.normalizedCommand() == ["swift", "test", "--", "--filter", "MyTest"])
        let env = try submit.submit.resolvedEnvironment(processEnv: ["DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer", "SECRET_TOKEN": "nope"])
        #expect(env["FOO"] == "bar")
        #expect(env["DEVELOPER_DIR"] == "/Applications/Xcode.app/Contents/Developer")
        #expect(env["SECRET_TOKEN"] == nil)

        let run = try #require(
            CtrlxCLI.parseNormalized([
                "build", "run", "--timeout", "120", "--quiet", "--", "xcodebuild", "-scheme", "CtrlxServer", "build",
            ]) as? BuildRunCommand
        )
        #expect(run.timeout == 120)
        #expect(run.quiet)
        #expect(try run.submit.normalizedCommand() == ["xcodebuild", "-scheme", "CtrlxServer", "build"])

        let status = try #require(CtrlxCLI.parseNormalized(["build", "status", "1234"]) as? BuildStatusCommand)
        #expect(status.jobID == "1234")
        let statusAll = try #require(CtrlxCLI.parseNormalized(["build", "status"]) as? BuildStatusCommand)
        #expect(statusAll.jobID == nil)

        let list = try #require(CtrlxCLI.parseNormalized(["build", "list", "--active-only"]) as? BuildListCommand)
        #expect(list.activeOnly)

        let logs = try #require(CtrlxCLI.parseNormalized(["build", "logs", "job-1", "--tail", "50", "--follow"]) as? BuildLogsCommand)
        #expect(logs.jobID == "job-1")
        #expect(logs.tail == 50)
        #expect(logs.follow)

        let wait = try #require(CtrlxCLI.parseNormalized(["build", "wait", "job-1", "--timeout", "10", "--follow-logs"]) as? BuildWaitCommand)
        #expect(wait.jobID == "job-1")
        #expect(wait.timeout == 10)
        #expect(wait.followLogs)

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
        #expect(isLocalOnlyRPCMethod("build.submit"))
        #expect(isLocalOnlyRPCMethod("build.status"))
        #expect(isLocalOnlyRPCMethod("build.wait"))
        #expect(isLocalOnlyRPCMethod("build.config.set"))

        let remoteInvocations: [[String]] = [
            ["build", "submit", "--host", "pair-1", "--", "swift", "build"],
            ["build", "run", "--host", "pair-1", "--", "swift", "build"],
            ["build", "status", "--host", "pair-1"],
            ["build", "list", "--host", "pair-1"],
            ["build", "logs", "job-1", "--host", "pair-1"],
            ["build", "wait", "job-1", "--host", "pair-1"],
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

    @Test("Invalid compiler-jobs and env syntax fail validation")
    func validationErrors() throws {
        let badConfig = try #require(CtrlxCLI.parseNormalized(["build", "config", "--compiler-jobs", "0"]) as? BuildConfigCommand)
        #expect(throws: ValidationError.self) {
            _ = try badConfig.parsedCompilerJobsParam()
        }

        let badConfigText = try #require(CtrlxCLI.parseNormalized(["build", "config", "--compiler-jobs", "fast"]) as? BuildConfigCommand)
        #expect(throws: ValidationError.self) {
            _ = try badConfigText.parsedCompilerJobsParam()
        }

        let badEnv = try #require(
            CtrlxCLI.parseNormalized(["build", "submit", "--env", "NO_EQUALS", "--", "swift", "build"]) as? BuildSubmitCommand
        )
        #expect(throws: ValidationError.self) {
            _ = try badEnv.submit.buildSubmitParams()
        }

        let emptyCommand = try #require(
            CtrlxCLI.parseNormalized(["build", "submit"]) as? BuildSubmitCommand
        )
        #expect(throws: ValidationError.self) {
            _ = try emptyCommand.submit.normalizedCommand()
        }
    }

    @Test("Human formatter renders config and job overview cleanly")
    func humanFormatting() {
        let cfgText = BuildHumanFormatter.formatConfig([
            "max_parallel": .int(2),
            "host_processor_count": .int(8),
            "compiler_jobs": .string("auto"),
            "compiler_jobs_mode": .string("auto"),
            "effective_compiler_jobs": .int(4),
            "parallelism_note": .string("Controls -j / -jobs."),
        ])
        #expect(cfgText.contains("max_parallel: 2 (host cores: 8)"))
        #expect(cfgText.contains("auto (4 / build)"))
        #expect(cfgText.contains("Controls -j / -jobs."))

        let detail = BuildHumanFormatter.formatJobDetail([
            "id": .string("job-1"),
            "state": .string("succeeded"),
            "log_bytes": .int(0),
            "log_error": .string("Disk full"),
        ])
        #expect(detail.contains("log_error: Disk full"))
    }

    @Test("P2-5: build run interrupted message reports rejected or unreachable cancel accurately")
    func interruptedCancelMessageReporting() {
        let okResp = JSONRPCResponse(id: "1", result: ["already_terminal": .bool(false)])
        let okMsg = BuildRunCommand.formatInterruptedCancelMessage(jobID: "job-1", response: okResp, transportError: nil)
        #expect(okMsg == "Interrupted; cancelled job-1.")

        let deniedResp = JSONRPCResponse(
            id: "2",
            error: .init(code: "operator_disabled", message: "Operator CLI mutations are disabled in CtrlX Settings.")
        )
        let deniedMsg = BuildRunCommand.formatInterruptedCancelMessage(jobID: "job-1", response: deniedResp, transportError: nil)
        #expect(deniedMsg.contains("failed to cancel job-1"))
        #expect(deniedMsg.contains("Operator CLI mutations are disabled"))
        #expect(!deniedMsg.contains("Interrupted; cancelled"))

        let errMsg = BuildRunCommand.formatInterruptedCancelMessage(jobID: "job-1", response: nil, transportError: "Failed to connect")
        #expect(errMsg.contains("failed to cancel job-1"))
        #expect(errMsg.contains("Failed to connect"))
    }

    @Test("P3-2: build logs --follow fails non-zero on stream_lagged and other abnormal terminations")
    func logsFollowStreamTermination() throws {
        // Normal completions succeed
        try BuildLogsCommand.verifyStreamTermination(.ended(reason: "completed"), sawCompleted: true, jobID: "j1", json: true)
        try BuildLogsCommand.verifyStreamTermination(.stoppedByEvent, sawCompleted: true, jobID: "j1", json: true)
        try BuildLogsCommand.verifyStreamTermination(.stoppedByHandshake, sawCompleted: false, jobID: "j1", json: true)

        // Abnormal terminations must fail non-zero
        for bad in [
            SocketClient.StreamTermination.ended(reason: "stream_lagged"),
            .ended(reason: "closed"),
            .ended(reason: "shutdown"),
            .ended(reason: nil),
            .unexpectedEOF,
        ] {
            #expect(throws: ExitCode.self) {
                try BuildLogsCommand.verifyStreamTermination(bad, sawCompleted: false, jobID: "j1", json: true)
            }
        }
        #expect(throws: ExitCode.self) {
            try BuildLogsCommand.verifyStreamTermination(.stoppedByEvent, sawCompleted: false, jobID: "j1", json: true)
        }
    }

    @Test("P2-8: Terminal log recovery helper handles complete recovery, truncation, storage error, and failed RPC")
    func terminalLogRecoveryHelper() {
        let terminalJob: [String: JSONValue] = [
            "id": .string("job-lag"),
            "state": .string("failed"),
            "exit_code": .int(42),
            "log_path": .string("/tmp/build-job-lag.log"),
        ]

        // Complete recovery -> emits missed lines with no warning.
        let completeResp = JSONRPCResponse(id: "1", result: [
            "lines": .array([.string("tail-1"), .string("tail-2")]),
            "log_offset": .int(20),
            "complete": .bool(true),
        ])
        let okRecovery = BuildStreamRunner.recoverTerminalLogsAfterStreamDrop(
            jobID: "job-lag",
            job: terminalJob,
            termination: .ended(reason: "stream_lagged"),
            printedLogOffset: 7,
            logsResponse: completeResp
        )
        #expect(okRecovery.lines == ["tail-1", "tail-2"])
        #expect(okRecovery.warning == nil)

        // Incomplete recovery (`complete: false`) -> emits available lines AND explicit warning.
        let partialResp = JSONRPCResponse(id: "2", result: [
            "lines": .array([.string("tail-last")]),
            "log_offset": .int(20),
            "complete": .bool(false),
        ])
        let partialRecovery = BuildStreamRunner.recoverTerminalLogsAfterStreamDrop(
            jobID: "job-lag",
            job: terminalJob,
            termination: .ended(reason: "stream_lagged"),
            printedLogOffset: 7,
            logsResponse: partialResp
        )
        #expect(partialRecovery.lines == ["tail-last"])
        #expect(partialRecovery.warning?.contains("stream_lagged") == true)
        #expect(partialRecovery.warning?.contains("ctrlx build logs job-lag") == true)

        // Truncated job -> still warns even if `complete` was absent or true.
        var truncatedJob = terminalJob
        truncatedJob["log_truncated"] = .bool(true)
        let truncRecovery = BuildStreamRunner.recoverTerminalLogsAfterStreamDrop(
            jobID: "job-lag",
            job: truncatedJob,
            termination: .ended(reason: "stream_lagged"),
            printedLogOffset: 7,
            logsResponse: completeResp
        )
        #expect(truncRecovery.warning != nil)

        // Unreachable `build.logs` RPC -> emits explicit warning without crashing.
        let failedRecovery = BuildStreamRunner.recoverTerminalLogsAfterStreamDrop(
            jobID: "job-lag",
            job: terminalJob,
            termination: .ended(reason: "stream_lagged"),
            printedLogOffset: 7,
            logsResponse: nil
        )
        #expect(failedRecovery.lines.isEmpty)
        #expect(failedRecovery.warning?.contains("stream_lagged") == true)
    }

    @Test("P2-8: BuildStreamRunner recovers missed terminal logs or warns on lag while preserving real exit code and quiet/json paths")
    func streamRunnerTerminalLagRecoveryAndPreservedPaths() throws {
        struct MockBuildSocket {
            let path: String
            let fd: Int32
            let recordedRequests: LockBox<[JSONRPCRequest]>

            final class LockBox<T>: @unchecked Sendable {
                private let lock = NSLock()
                private var storage: T
                init(_ value: T) { self.storage = value }
                func withLock<R>(_ body: (inout T) -> R) -> R {
                    lock.lock()
                    defer { lock.unlock() }
                    return body(&storage)
                }
            }

            init(
                expectedConnections: Int,
                handler: @escaping @Sendable (JSONRPCRequest) -> [Data]
            ) throws {
                let sockPath = "/tmp/ctrlx-cli-bq-\(UUID().uuidString.prefix(8)).sock"
                let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
                guard listenFD >= 0 else { throw POSIXError(.EMFILE) }
                _ = fcntl(listenFD, F_SETFD, FD_CLOEXEC)
                var address = sockaddr_un()
                address.sun_family = sa_family_t(AF_UNIX)
                sockPath.withCString { pointer in
                    withUnsafeMutablePointer(to: &address.sun_path) {
                        UnsafeMutableRawPointer($0).copyMemory(from: pointer, byteCount: sockPath.utf8.count + 1)
                    }
                }
                let rc = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                guard rc == 0, listen(listenFD, 16) == 0 else {
                    close(listenFD)
                    unlink(sockPath)
                    throw POSIXError(.EINVAL)
                }
                let box = LockBox<[JSONRPCRequest]>([])
                self.path = sockPath
                self.fd = listenFD
                self.recordedRequests = box
                Thread.detachNewThread {
                    let decoder = JSONDecoder()
                    for _ in 0..<expectedConnections {
                        let clientFD = accept(listenFD, nil, nil)
                        guard clientFD >= 0 else { break }
                        defer { close(clientFD) }
                        var reqData = Data()
                        var byte: UInt8 = 0
                        while true {
                            let n = Darwin.read(clientFD, &byte, 1)
                            if n == 1 {
                                if byte == UInt8(ascii: "\n") { break }
                                reqData.append(byte)
                            } else if n < 0, errno == EINTR {
                                continue
                            } else {
                                break
                            }
                        }
                        if let req = try? decoder.decode(JSONRPCRequest.self, from: reqData) {
                            box.withLock { $0.append(req) }
                            for frame in handler(req) {
                                frame.withUnsafeBytes { ptr in
                                    var offset = 0
                                    while offset < ptr.count {
                                        let w = Darwin.write(clientFD, ptr.baseAddress!.advanced(by: offset), ptr.count - offset)
                                        if w <= 0 { break }
                                        offset += w
                                    }
                                }
                            }
                        }
                    }
                }
            }

            func stop() {
                shutdown(fd, SHUT_RDWR)
                close(fd)
                unlink(path)
            }
        }

        let jobID = UUID().uuidString
        let failedTerminalJob: [String: JSONValue] = [
            "id": .string(jobID),
            "state": .string("failed"),
            "exit_code": .int(42),
            "log_path": .string("/tmp/build-job-\(jobID).log"),
        ]

        // 1. Follow logs (`build run` / `build wait --follow-logs`) + `stream_lagged` + terminal job ->
        // calls `build.logs` with exact `since_offset: 7`, outputs missed lines, preserves exit code 42.
        let mockComplete = try MockBuildSocket(expectedConnections: 3) { req in
            switch req.method {
            case "build.wait":
                let runningJob: [String: JSONValue] = ["id": .string(jobID), "state": .string("running")]
                let hs = JSONRPCResponse(id: req.id, result: ["job": .object(runningJob), "log_offset": .int(0), "lines": .array([])], stream: true)
                let logEv = JSONRPCStreamEvent(
                    id: req.id,
                    event: "build.log",
                    seq: 1,
                    data: ["lines": .array([.string("line-1")]), "offset": .int(7)]
                )
                let endEv = JSONRPCStreamEvent(id: req.id, event: "stream.end", reason: "stream_lagged")
                return [Self.encodeLine(hs), Self.encodeLine(logEv), Self.encodeLine(endEv)]
            case "build.status":
                return [Self.encodeLine(JSONRPCResponse(id: req.id, result: ["job": .object(failedTerminalJob)]))]
            case "build.logs":
                return [Self.encodeLine(JSONRPCResponse(id: req.id, result: [
                    "job": .object(failedTerminalJob),
                    "lines": .array([.string("line-2"), .string("error: failed")]),
                    "log_offset": .int(28),
                    "complete": .bool(true),
                ]))]
            default:
                return []
            }
        }
        defer { mockComplete.stop() }

        var stdout1: [String] = []
        var stderr1: [String] = []
        let opts1 = try GlobalOptions.parse(["--socket", mockComplete.path])
        let outcome1 = try BuildStreamRunner.waitForJob(
            jobID: jobID,
            followLogs: true,
            tailLines: 200,
            timeoutSeconds: 5,
            options: opts1,
            shouldCancel: nil,
            emitStdoutLine: { stdout1.append($0) },
            emitStderrLine: { stderr1.append($0) }
        )
        guard case let .completed(finalJob1) = outcome1 else {
            Issue.record("Expected completed outcome after terminal lag recovery")
            return
        }
        #expect(stdout1 == ["line-1", "line-2", "error: failed"])
        #expect(stderr1.isEmpty)
        let reqs1 = mockComplete.recordedRequests.withLock { $0 }
        #expect(reqs1.map(\.method) == ["build.wait", "build.status", "build.logs"])
        #expect(reqs1[2].params["since_offset"]?.intValue == 7)
        do {
            try BuildStreamRunner.exitForTerminalJob(finalJob1)
            Issue.record("Expected non-zero exit code 42")
        } catch let exitCode as ExitCode {
            #expect(exitCode.rawValue == 42)
        }

        // 2. Unrecoverable lag (`complete: false`) -> prints available tail, emits explicit stderr warning,
        // and STILL preserves real exit code 42!
        let mockIncomplete = try MockBuildSocket(expectedConnections: 3) { req in
            switch req.method {
            case "build.wait":
                let runningJob: [String: JSONValue] = ["id": .string(jobID), "state": .string("running")]
                let hs = JSONRPCResponse(id: req.id, result: ["job": .object(runningJob), "log_offset": .int(0), "lines": .array([])], stream: true)
                let endEv = JSONRPCStreamEvent(id: req.id, event: "stream.end", reason: "stream_lagged")
                return [Self.encodeLine(hs), Self.encodeLine(endEv)]
            case "build.status":
                return [Self.encodeLine(JSONRPCResponse(id: req.id, result: ["job": .object(failedTerminalJob)]))]
            case "build.logs":
                return [Self.encodeLine(JSONRPCResponse(id: req.id, result: [
                    "job": .object(failedTerminalJob),
                    "lines": .array([.string("partial-tail")]),
                    "log_offset": .int(20),
                    "complete": .bool(false),
                ]))]
            default:
                return []
            }
        }
        defer { mockIncomplete.stop() }

        var stdout2: [String] = []
        var stderr2: [String] = []
        let opts2 = try GlobalOptions.parse(["--socket", mockIncomplete.path])
        let outcome2 = try BuildStreamRunner.waitForJob(
            jobID: jobID,
            followLogs: true,
            tailLines: 200,
            timeoutSeconds: 5,
            options: opts2,
            shouldCancel: nil,
            emitStdoutLine: { stdout2.append($0) },
            emitStderrLine: { stderr2.append($0) }
        )
        guard case let .completed(finalJob2) = outcome2 else {
            Issue.record("Expected completed outcome on unrecoverable lag")
            return
        }
        #expect(stdout2 == ["partial-tail"])
        #expect(stderr2.count == 1)
        #expect(stderr2[0].contains("stream_lagged"))
        #expect(stderr2[0].contains("ctrlx build logs \(jobID)"))
        do {
            try BuildStreamRunner.exitForTerminalJob(finalJob2)
            Issue.record("Expected non-zero exit code 42")
        } catch let exitCode as ExitCode {
            #expect(exitCode.rawValue == 42)
        }

        // 3. Preserved paths: `followLogs: false` (`--quiet` / plain `build wait`) and `--json`
        // do NOT invoke `build.logs` and emit zero stdout/stderr log lines.
        let mockPreserved = try MockBuildSocket(expectedConnections: 4) { req in
            switch req.method {
            case "build.wait":
                let runningJob: [String: JSONValue] = ["id": .string(jobID), "state": .string("running")]
                let hs = JSONRPCResponse(id: req.id, result: ["job": .object(runningJob), "log_offset": .int(0)], stream: true)
                let endEv = JSONRPCStreamEvent(id: req.id, event: "stream.end", reason: "stream_lagged")
                return [Self.encodeLine(hs), Self.encodeLine(endEv)]
            case "build.status":
                let okJob: [String: JSONValue] = ["id": .string(jobID), "state": .string("succeeded"), "exit_code": .int(0)]
                return [Self.encodeLine(JSONRPCResponse(id: req.id, result: ["job": .object(okJob)]))]
            default:
                return []
            }
        }
        defer { mockPreserved.stop() }

        var stdoutQuiet: [String] = []
        var stderrQuiet: [String] = []
        let optsQuiet = try GlobalOptions.parse(["--socket", mockPreserved.path])
        let outQuiet = try BuildStreamRunner.waitForJob(
            jobID: jobID,
            followLogs: false,
            tailLines: 200,
            timeoutSeconds: 5,
            options: optsQuiet,
            shouldCancel: nil,
            emitStdoutLine: { stdoutQuiet.append($0) },
            emitStderrLine: { stderrQuiet.append($0) }
        )
        guard case .completed = outQuiet else {
            Issue.record("Expected completed outcome for quiet wait")
            return
        }
        #expect(stdoutQuiet.isEmpty && stderrQuiet.isEmpty)

        var stdoutJSON: [String] = []
        var stderrJSON: [String] = []
        let optsJSON = try GlobalOptions.parse(["--socket", mockPreserved.path, "--json"])
        let outJSON = try BuildStreamRunner.waitForJob(
            jobID: jobID,
            followLogs: true,
            tailLines: 200,
            timeoutSeconds: 5,
            options: optsJSON,
            shouldCancel: nil,
            emitStdoutLine: { stdoutJSON.append($0) },
            emitStderrLine: { stderrJSON.append($0) }
        )
        guard case .completed = outJSON else {
            Issue.record("Expected completed outcome for json wait")
            return
        }
        #expect(stdoutJSON.isEmpty && stderrJSON.isEmpty)
        let reqsPreserved = mockPreserved.recordedRequests.withLock { $0 }
        #expect(reqsPreserved.map(\.method) == ["build.wait", "build.status", "build.wait", "build.status"])

        // 4. P2-8 Round 4: Stream closes MID-JSON-FRAME without trailing newline after handshake + 1 log event ->
        // `SocketClient.stream` surfaces `.unexpectedEOF` (never raw `DecodingError`), `BuildStreamRunner` runs
        // `build.status` + `build.logs(since_offset: 7)`, recovers missed lines (or warns if incomplete), and
        // preserves real exit code 42!
        let mockMidFrame = try MockBuildSocket(expectedConnections: 3) { req in
            switch req.method {
            case "build.wait":
                let runningJob: [String: JSONValue] = ["id": .string(jobID), "state": .string("running")]
                let hs = JSONRPCResponse(id: req.id, result: ["job": .object(runningJob), "log_offset": .int(0), "lines": .array([])], stream: true)
                let logEv = JSONRPCStreamEvent(
                    id: req.id,
                    event: "build.log",
                    seq: 1,
                    data: ["lines": .array([.string("line-1")]), "offset": .int(7)]
                )
                // Truncated second JSON frame without trailing newline right before EOF!
                let truncatedSecondFrame = Data("{\"id\":\"\(req.id)\",\"event\":\"build.lo".utf8)
                return [Self.encodeLine(hs), Self.encodeLine(logEv), truncatedSecondFrame]
            case "build.status":
                return [Self.encodeLine(JSONRPCResponse(id: req.id, result: ["job": .object(failedTerminalJob)]))]
            case "build.logs":
                return [Self.encodeLine(JSONRPCResponse(id: req.id, result: [
                    "job": .object(failedTerminalJob),
                    "lines": .array([.string("line-2"), .string("fatal: build failed")]),
                    "log_offset": .int(34),
                    "complete": .bool(true),
                ]))]
            default:
                return []
            }
        }
        defer { mockMidFrame.stop() }

        var stdoutMid: [String] = []
        var stderrMid: [String] = []
        let optsMid = try GlobalOptions.parse(["--socket", mockMidFrame.path])
        let outMid = try BuildStreamRunner.waitForJob(
            jobID: jobID,
            followLogs: true,
            tailLines: 200,
            timeoutSeconds: 5,
            options: optsMid,
            shouldCancel: nil,
            emitStdoutLine: { stdoutMid.append($0) },
            emitStderrLine: { stderrMid.append($0) }
        )
        guard case let .completed(finalMid) = outMid else {
            Issue.record("Expected completed outcome after mid-frame EOF recovery")
            return
        }
        #expect(stdoutMid == ["line-1", "line-2", "fatal: build failed"])
        #expect(stderrMid.isEmpty)
        let reqsMid = mockMidFrame.recordedRequests.withLock { $0 }
        #expect(reqsMid.map(\.method) == ["build.wait", "build.status", "build.logs"])
        #expect(reqsMid[2].params["since_offset"]?.intValue == 7)
        do {
            try BuildStreamRunner.exitForTerminalJob(finalMid)
            Issue.record("Expected non-zero exit code 42 after mid-frame EOF recovery")
        } catch let exitCode as ExitCode {
            #expect(exitCode.rawValue == 42)
        }

        // 5. Preserved strict protocol errors: truncated handshake JSON and newline-terminated malformed event frame
        // MUST still throw `DecodingError`.
        let mockBadHandshake = try MockBuildSocket(expectedConnections: 1) { _ in
            [Data("{\"id\":\"bad\",\"ok\":tr".utf8)]
        }
        defer { mockBadHandshake.stop() }
        #expect(throws: DecodingError.self) {
            _ = try SocketClient.stream(
                JSONRPCRequest(id: "bad-hs", method: "build.wait", params: ["job_id": .string(jobID)]),
                socketPath: mockBadHandshake.path,
                onHandshake: { _ in true },
                onEvent: { _ in true }
            )
        }

        let mockMalformedNewlineFrame = try MockBuildSocket(expectedConnections: 1) { req in
            let runningJob: [String: JSONValue] = ["id": .string(jobID), "state": .string("running")]
            let hs = JSONRPCResponse(id: req.id, result: ["job": .object(runningJob), "log_offset": .int(0)], stream: true)
            return [Self.encodeLine(hs), Data("{not-valid-json\n".utf8)]
        }
        defer { mockMalformedNewlineFrame.stop() }
        #expect(throws: DecodingError.self) {
            _ = try SocketClient.stream(
                JSONRPCRequest(id: "bad-ev", method: "build.wait", params: ["job_id": .string(jobID)]),
                socketPath: mockMalformedNewlineFrame.path,
                onHandshake: { _ in true },
                onEvent: { _ in true }
            )
        }
    }

    private static func encodeLine<T: Encodable>(_ value: T) -> Data {
        var data = (try? JSONEncoder().encode(value)) ?? Data()
        data.append(UInt8(ascii: "\n"))
        return data
    }
}
