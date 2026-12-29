import ArgumentParser
import Darwin
import Foundation

// Async-signal-safe flag updated by POSIX signal handler during `ctrlx build run`.
private nonisolated(unsafe) var buildRunReceivedSignal: sig_atomic_t = 0

private func handleBuildRunSignal(_ sig: Int32) {
    buildRunReceivedSignal = sig
}

// MARK: - Root Command

struct BuildCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "build",
        abstract: "Queue and manage local Swift compilation tasks with bounded parallelism",
        subcommands: [
            BuildSubmitCommand.self,
            BuildRunCommand.self,
            BuildStatusCommand.self,
            BuildListCommand.self,
            BuildLogsCommand.self,
            BuildWaitCommand.self,
            BuildCancelCommand.self,
            BuildConfigCommand.self,
            BuildClearCompletedCommand.self,
        ]
    )
}

// MARK: - Shared Submit Options & Helpers

struct BuildSubmitOptions: ParsableArguments {
    @Option(name: .long, help: "Working directory for the build command (default: current directory)")
    var cwd: String?

    @Option(name: .long, help: "Override workspace exclusivity key (default: Git root or canonical cwd)")
    var workspaceKey: String?

    @Option(name: .long, help: "Human-readable label shown in queue status")
    var label: String?

    @Option(name: .long, help: "Override compiler jobs (-j / -jobs) for this build only")
    var compilerJobs: Int?

    @Option(name: .long, parsing: .singleValue, help: "Extra KEY=VALUE environment variable (repeatable)")
    var env: [String] = []

    @OptionGroup var options: GlobalOptions

    @Argument(parsing: .captureForPassthrough, help: "Build command after -- (swift build|test, xcodebuild, swiftc)")
    var command: [String] = []

    static let forwardedSafeEnvKeys: [String] = [
        "DEVELOPER_DIR",
        "SDKROOT",
        "TOOLCHAINS",
        "CLANG_MODULE_CACHE_PATH",
        "SWIFTPM_MODULECACHE_OVERRIDE",
        "SWIFT_DETERMINISTIC_HASHING",
        "TERM",
        "NO_COLOR",
        "CLICOLOR_FORCE",
    ]

    func normalizedCommand() throws -> [String] {
        let words = command.first == "--" ? Array(command.dropFirst()) : command
        guard !words.isEmpty else {
            throw ValidationError("Provide a build command after `--`, e.g. `ctrlx build run -- swift build`.")
        }
        return words
    }

    func resolvedWorkingDirectory() -> String {
        if let cwd, !cwd.isEmpty {
            return (cwd as NSString).expandingTildeInPath
        }
        return FileManager.default.currentDirectoryPath
    }

    func resolvedEnvironment(processEnv: [String: String] = ProcessInfo.processInfo.environment) throws -> [String: String] {
        var result: [String: String] = [:]
        for key in Self.forwardedSafeEnvKeys {
            if let value = processEnv[key], !value.isEmpty {
                result[key] = value
            }
        }
        for pair in env {
            guard let eq = pair.firstIndex(of: "=") else {
                throw ValidationError("Invalid --env entry '\(pair)': expected KEY=VALUE.")
            }
            let key = String(pair[..<eq])
            let value = String(pair[pair.index(after: eq)...])
            guard !key.isEmpty else {
                throw ValidationError("Invalid --env entry '\(pair)': key must not be empty.")
            }
            result[key] = value
        }
        return result
    }

    func buildSubmitParams(processEnv: [String: String] = ProcessInfo.processInfo.environment) throws -> [String: JSONValue] {
        let words = try normalizedCommand()
        if let compilerJobs, compilerJobs < 1 {
            throw ValidationError("--compiler-jobs must be a positive integer.")
        }
        let envMap = try resolvedEnvironment(processEnv: processEnv)
        var params: [String: JSONValue] = [
            "command": .array(words.map(JSONValue.string)),
            "cwd": .string(resolvedWorkingDirectory()),
        ]
        if let workspaceKey, !workspaceKey.isEmpty {
            params["workspace_key"] = .string(workspaceKey)
        }
        if let label, !label.isEmpty {
            params["label"] = .string(label)
        }
        if let compilerJobs {
            params["compiler_jobs"] = .int(compilerJobs)
        }
        if !envMap.isEmpty {
            params["env"] = .object(envMap.mapValues(JSONValue.string))
        }
        return params
    }
}

// MARK: - `ctrlx build submit`

struct BuildSubmitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "submit",
        abstract: "Submit a Swift compilation task to the local Host build queue and return its job ID immediately"
    )

    @OptionGroup var submit: BuildSubmitOptions

    func run() throws {
        try rejectRemoteHost(submit.options, command: "build submit")
        let params = try submit.buildSubmitParams()
        let response = try executeRequest(method: "build.submit", params: params, options: submit.options)
        if submit.options.json {
            printResponse(response, json: true)
            return
        }
        if case let .object(job) = response.result?["job"] {
            print(BuildHumanFormatter.formatJobSummary(job))
        } else {
            printResponse(response, json: false)
        }
    }
}

// MARK: - `ctrlx build run`

struct BuildRunCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Submit a Swift compilation task, stream logs until completion, and exit with the build's exit code"
    )

    @Option(name: .long, help: "Maximum wait time in seconds (timeout exits 124 without cancelling the build)")
    var timeout: Double?

    @Flag(name: .long, help: "Suppress live build logs in human output mode")
    var quiet = false

    @OptionGroup var submit: BuildSubmitOptions

    func run() throws {
        try rejectRemoteHost(submit.options, command: "build run")
        if let timeout, timeout <= 0 {
            throw ValidationError("--timeout must be > 0.")
        }

        let params = try submit.buildSubmitParams()
        let response = try executeRequest(method: "build.submit", params: params, options: submit.options)
        guard
            case let .object(job) = response.result?["job"],
            let jobID = job["id"]?.stringValue else {
            try emitCLIError(
                id: response.id,
                code: "invalid_response",
                message: "Host did not return a build job ID.",
                json: submit.options.json
            )
        }

        if !submit.options.json, !quiet {
            let state = job["state"]?.stringValue ?? "queued"
            let posSuffix = job["queue_position"]?.intValue.map { " (#\($0) in queue)" } ?? ""
            FileHandle.standardError.write(Data("[ctrlx build] \(jobID) \(state)\(posSuffix)\n".utf8))
        }

        // Install POSIX signal handlers so Ctrl-C / SIGTERM cancels the Host build job cleanly.
        buildRunReceivedSignal = 0
        let previousINT = signal(SIGINT, handleBuildRunSignal)
        let previousTERM = signal(SIGTERM, handleBuildRunSignal)
        defer {
            signal(SIGINT, previousINT)
            signal(SIGTERM, previousTERM)
            buildRunReceivedSignal = 0
        }

        let waitOutcome = try BuildStreamRunner.waitForJob(
            jobID: jobID,
            followLogs: !quiet,
            tailLines: 200,
            timeoutSeconds: timeout,
            options: submit.options,
            shouldCancel: { buildRunReceivedSignal != 0 }
        )

        switch waitOutcome {
        case let .completed(finalJob):
            if submit.options.json {
                let envelope = JSONRPCResponse(id: UUID().uuidString, result: ["job": .object(finalJob)])
                printResponse(envelope, json: true)
            } else if !quiet {
                let state = finalJob["state"]?.stringValue ?? "unknown"
                let codeStr = finalJob["exit_code"]?.intValue.map { " exit=\($0)" } ?? ""
                FileHandle.standardError.write(Data("[ctrlx build] \(jobID) \(state)\(codeStr)\n".utf8))
            }
            try BuildStreamRunner.exitForTerminalJob(finalJob)

        case .interrupted:
            let sig = buildRunReceivedSignal
            let cancelReq = JSONRPCRequest(
                id: UUID().uuidString,
                method: "build.cancel",
                params: ["job_id": .string(jobID), "reason": .string("cli_interrupted")]
            )
            let cancelResp: JSONRPCResponse?
            let transportError: String?
            do {
                cancelResp = try SocketClient.send(cancelReq, socketPath: submit.options.socket, timeoutSeconds: 5)
                transportError = nil
            } catch {
                cancelResp = nil
                transportError = (error as? CLIError)?.description ?? error.localizedDescription
            }
            if submit.options.json {
                if let cancelResp {
                    printResponse(cancelResp, json: true)
                } else {
                    let message = Self.formatInterruptedCancelMessage(
                        jobID: jobID,
                        response: nil,
                        transportError: transportError
                    )
                    printResponse(
                        .init(id: UUID().uuidString, error: .init(code: "cancel_failed", message: message)),
                        json: true
                    )
                }
            } else {
                let message = Self.formatInterruptedCancelMessage(
                    jobID: jobID,
                    response: cancelResp,
                    transportError: transportError
                )
                FileHandle.standardError.write(Data("[ctrlx build] \(message)\n".utf8))
            }
            let exitCode: Int32 = sig == SIGTERM ? 143 : 130
            throw ExitCode(exitCode)

        case .timedOut:
            try emitCLIError(
                code: "wait_timeout",
                message: "Timed out waiting for build \(jobID). The job remains in the Host queue; check `ctrlx build status \(jobID)` or cancel with `ctrlx build cancel \(jobID)`.",
                json: submit.options.json,
                exitCode: ExitCode(124)
            )
        }
    }

    static func formatInterruptedCancelMessage(
        jobID: String,
        response: JSONRPCResponse?,
        transportError: String?
    ) -> String {
        if let response {
            if response.ok {
                return "Interrupted; cancelled \(jobID)."
            }
            let detail = response.error?.message ?? "Host rejected cancellation."
            return "Interrupted; failed to cancel \(jobID): \(detail) The build may still be running."
        }
        let detail = transportError ?? "Could not reach CtrlX Host."
        return "Interrupted; failed to cancel \(jobID): \(detail) The build may still be running."
    }
}

// MARK: - `ctrlx build status`

struct BuildStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show status of a specific build job or the overall build queue"
    )

    @Argument(help: "Optional build job UUID")
    var jobID: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "build status")
        var params: [String: JSONValue] = [:]
        if let jobID, !jobID.isEmpty {
            params["job_id"] = .string(jobID)
        }
        let response = try executeRequest(method: "build.status", params: params, options: options)
        if options.json {
            printResponse(response, json: true)
            return
        }
        guard let result = response.result else { return }
        if case let .object(job) = result["job"] {
            print(BuildHumanFormatter.formatJobDetail(job))
        } else {
            print(BuildHumanFormatter.formatQueueOverview(result))
        }
    }
}

// MARK: - `ctrlx build list`

struct BuildListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List running, queued, and recent completed build jobs"
    )

    @Flag(name: .long, help: "Only show running and queued jobs")
    var activeOnly = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "build list")
        let response = try executeRequest(
            method: "build.list",
            params: ["include_completed": .bool(!activeOnly)],
            options: options
        )
        if options.json {
            printResponse(response, json: true)
            return
        }
        if let result = response.result {
            print(BuildHumanFormatter.formatQueueOverview(result))
        }
    }
}

// MARK: - `ctrlx build logs`

struct BuildLogsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "logs",
        abstract: "Read or stream logs for a build job"
    )

    @Argument(help: "Build job UUID")
    var jobID: String

    @Option(name: .long, help: "Number of trailing log lines to show (default 200)")
    var tail: Int = 200

    @Flag(name: .long, help: "Stream live log output until the build finishes")
    var follow = false

    @Option(name: .long, help: "Optional maximum follow duration in seconds")
    var timeout: Double?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "build logs")
        guard tail >= 0 else {
            throw ValidationError("--tail must be >= 0.")
        }
        if let timeout, timeout <= 0 {
            throw ValidationError("--timeout must be > 0.")
        }

        if !follow {
            let response = try executeRequest(
                method: "build.logs",
                params: ["job_id": .string(jobID), "tail": .int(tail)],
                options: options
            )
            if options.json {
                printResponse(response, json: true)
                return
            }
            if let lines = response.result?["lines"]?.arrayValue?.compactMap(\.stringValue) {
                for line in lines {
                    print(line)
                }
            }
            return
        }

        let request = JSONRPCRequest(
            id: UUID().uuidString,
            method: "build.logs.stream",
            params: ["job_id": .string(jobID), "tail": .int(tail)]
        )
        let encoder = JSONEncoder()
        var sawCompleted = false
        let termination: SocketClient.StreamTermination
        do {
            termination = try SocketClient.stream(
                request,
                socketPath: options.socket,
                totalTimeoutSeconds: timeout,
                onHandshake: { response in
                    if !response.ok {
                        try emitCLIError(
                            id: response.id,
                            code: response.error?.code ?? "build_logs_failed",
                            message: response.error?.message ?? "Failed to stream build logs.",
                            json: options.json
                        )
                    }
                    if options.json {
                        printResponse(response, json: true)
                        fflush(stdout)
                    } else if let lines = response.result?["lines"]?.arrayValue?.compactMap(\.stringValue) {
                        for line in lines {
                            print(line)
                        }
                        fflush(stdout)
                    }
                    return true
                },
                onEvent: { event in
                    if event.event == "build.completed" {
                        sawCompleted = true
                    }
                    if options.json {
                        if let data = try? encoder.encode(event), let str = String(data: data, encoding: .utf8) {
                            print(str)
                            fflush(stdout)
                        }
                    } else if event.event == "build.log", let lines = event.data?["lines"]?.arrayValue?.compactMap(\.stringValue) {
                        for line in lines {
                            print(line)
                        }
                        fflush(stdout)
                    }
                    return event.event != "build.completed"
                }
            )
        } catch CLIError.responseTimeout where timeout != nil {
            return
        }

        try Self.verifyStreamTermination(termination, sawCompleted: sawCompleted, jobID: jobID, json: options.json)
    }

    static func verifyStreamTermination(
        _ termination: SocketClient.StreamTermination,
        sawCompleted: Bool,
        jobID: String,
        json: Bool
    ) throws {
        switch termination {
        case .ended("completed"), .stoppedByHandshake, .cancelled:
            return
        case .stoppedByEvent where sawCompleted:
            return
        case .stoppedByEvent:
            try emitCLIError(
                code: "stream_stopped",
                message: "Build log stream stopped before completion. Use `ctrlx build logs \(jobID)` to read saved logs.",
                json: json
            )
        case let .ended(reason):
            try emitCLIError(
                code: reason ?? "stream_ended",
                message: "Build log stream ended before completion (reason: \(reason ?? "unknown")). Use `ctrlx build logs \(jobID)` to read saved logs.",
                json: json
            )
        case .unexpectedEOF:
            try emitCLIError(
                code: "stream_closed",
                message: "Build log stream closed unexpectedly before completion.",
                json: json
            )
        }
    }
}

// MARK: - `ctrlx build wait`

struct BuildWaitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "Wait for a build job to finish without polling (timeout does not cancel the job)"
    )

    @Argument(help: "Build job UUID")
    var jobID: String

    @Option(name: .long, help: "Maximum wait time in seconds (timeout exits 124 without cancelling the job)")
    var timeout: Double?

    @Flag(name: .long, help: "Stream job logs while waiting")
    var followLogs = false

    @Option(name: .long, help: "Initial trailing log lines when --follow-logs is set")
    var tail: Int = 200

    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "build wait")
        if let timeout, timeout <= 0 {
            throw ValidationError("--timeout must be > 0.")
        }
        guard tail >= 0 else {
            throw ValidationError("--tail must be >= 0.")
        }

        let outcome = try BuildStreamRunner.waitForJob(
            jobID: jobID,
            followLogs: followLogs,
            tailLines: tail,
            timeoutSeconds: timeout,
            options: options,
            shouldCancel: nil
        )
        switch outcome {
        case let .completed(finalJob):
            if options.json {
                printResponse(JSONRPCResponse(id: UUID().uuidString, result: ["job": .object(finalJob)]), json: true)
            } else {
                print(BuildHumanFormatter.formatJobSummary(finalJob))
            }
            try BuildStreamRunner.exitForTerminalJob(finalJob)
        case .timedOut:
            try emitCLIError(
                code: "wait_timeout",
                message: "Timed out waiting for build \(jobID). The job was not cancelled.",
                json: options.json,
                exitCode: ExitCode(124)
            )
        case .interrupted:
            throw ExitCode(130)
        }
    }
}

// MARK: - `ctrlx build cancel`

struct BuildCancelCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cancel",
        abstract: "Cancel a queued or running build job and terminate its process group"
    )

    @Argument(help: "Build job UUID")
    var jobID: String

    @Option(name: .long, help: "Optional cancellation reason")
    var reason: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "build cancel")
        var params: [String: JSONValue] = ["job_id": .string(jobID)]
        if let reason, !reason.isEmpty {
            params["reason"] = .string(reason)
        }
        let response = try executeRequest(method: "build.cancel", params: params, options: options)
        if options.json {
            printResponse(response, json: true)
            return
        }
        if case let .object(job) = response.result?["job"] {
            let already = response.result?["already_terminal"]?.boolValue == true
            let prefix = already ? "Already finished: " : "Cancelled: "
            print(prefix + BuildHumanFormatter.formatJobSummary(job))
        }
    }
}

// MARK: - `ctrlx build config`

struct BuildConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Inspect or update local Host Swift build queue parallelism settings"
    )

    @Option(name: .long, help: "Maximum concurrent build jobs (1...CPU cores)")
    var maxParallel: Int?

    @Option(name: .long, help: "Compiler threads per build: 'auto' or a positive integer")
    var compilerJobs: String?

    @OptionGroup var options: GlobalOptions

    func parsedCompilerJobsParam() throws -> JSONValue? {
        guard let compilerJobs else { return nil }
        let trimmed = compilerJobs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "auto" {
            return .string("auto")
        }
        guard let count = Int(trimmed), count >= 1 else {
            throw ValidationError("--compiler-jobs must be 'auto' or a positive integer.")
        }
        return .int(count)
    }

    func run() throws {
        try rejectRemoteHost(options, command: "build config")
        if let maxParallel, maxParallel < 1 {
            throw ValidationError("--max-parallel must be a positive integer.")
        }
        let parsedCompilerJobs = try parsedCompilerJobsParam()

        let response: JSONRPCResponse
        if maxParallel == nil, parsedCompilerJobs == nil {
            response = try executeRequest(method: "build.config.get", params: [:], options: options)
        } else {
            var params: [String: JSONValue] = [:]
            if let maxParallel {
                params["max_parallel"] = .int(maxParallel)
            }
            if let parsedCompilerJobs {
                params["compiler_jobs"] = parsedCompilerJobs
            }
            response = try executeRequest(method: "build.config.set", params: params, options: options)
        }

        if options.json {
            printResponse(response, json: true)
            return
        }
        if let result = response.result {
            print(BuildHumanFormatter.formatConfig(result))
        }
    }
}

// MARK: - `ctrlx build clear-completed`

struct BuildClearCompletedCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clear-completed",
        abstract: "Remove retained completed build records and their log files"
    )

    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "build clear-completed")
        let response = try executeRequest(method: "build.clear_completed", params: [:], options: options)
        if options.json {
            printResponse(response, json: true)
            return
        }
        let cleared = response.result?["cleared"]?.intValue ?? 0
        print("Cleared \(cleared) completed build job(s).")
    }
}

// MARK: - Stream Waiter with Lag/Reconnect Recovery (P2-3)

enum BuildStreamRunner {
    enum Outcome {
        case completed([String: JSONValue])
        case timedOut
        case interrupted
    }

    struct TerminalLogRecovery: Equatable {
        let lines: [String]
        let warning: String?
    }

    static func waitForJob(
        jobID: String,
        followLogs: Bool,
        tailLines: Int,
        timeoutSeconds: Double?,
        options: GlobalOptions,
        shouldCancel: (() -> Bool)?,
        emitStdoutLine: ((String) -> Void)? = nil,
        emitStderrLine: ((String) -> Void)? = nil
    ) throws -> Outcome {
        let writeStdout: ([String]) -> Void = { lines in
            guard !lines.isEmpty else { return }
            if let emitStdoutLine {
                for line in lines {
                    emitStdoutLine(line)
                }
            } else {
                for line in lines {
                    print(line)
                }
                fflush(stdout)
            }
        }
        let writeStderr: (String) -> Void = { line in
            if let emitStderrLine {
                emitStderrLine(line)
            } else {
                FileHandle.standardError.write(Data("\(line)\n".utf8))
            }
        }
        let overallDeadline = timeoutSeconds.map { ContinuousClock.now.advanced(by: .seconds($0)) }
        var printedLogOffset = 0
        var reconnectAttempts = 0
        let maxReconnectAttempts = 5

        while true {
            if shouldCancel?() == true {
                return .interrupted
            }
            let remainingTimeout: TimeInterval?
            if let overallDeadline {
                let remaining = ContinuousClock.now.duration(to: overallDeadline)
                if remaining <= .zero {
                    return .timedOut
                }
                let components = remaining.components
                remainingTimeout = max(0.05, Double(components.seconds) + Double(components.attoseconds) / 1E18)
            } else {
                remainingTimeout = nil
            }

            let request = JSONRPCRequest(
                id: UUID().uuidString,
                method: "build.wait",
                params: [
                    "job_id": .string(jobID),
                    "follow_logs": .bool(followLogs),
                    "tail": .int(printedLogOffset == 0 ? tailLines : 0),
                ]
            )

            var handshakeAccepted = false
            var completedJob: [String: JSONValue]?
            let termination: SocketClient.StreamTermination
            do {
                termination = try SocketClient.stream(
                    request,
                    socketPath: options.socket,
                    totalTimeoutSeconds: remainingTimeout,
                    shouldCancel: shouldCancel,
                    onHandshake: { response in
                        if !response.ok {
                            try emitCLIError(
                                id: response.id,
                                code: response.error?.code ?? "build_wait_failed",
                                message: response.error?.message ?? "Failed to wait for build job.",
                                json: options.json
                            )
                        }
                        if followLogs, !options.json, printedLogOffset == 0 {
                            if let lines = response.result?["lines"]?.arrayValue?.compactMap(\.stringValue) {
                                writeStdout(lines)
                            }
                            if let offset = response.result?["log_offset"]?.intValue {
                                printedLogOffset = max(printedLogOffset, offset)
                            }
                        }
                        if
                            case let .object(job) = response.result?["job"],
                            isTerminalState(job["state"]?.stringValue) {
                            completedJob = job
                            return false
                        }
                        handshakeAccepted = true
                        return true
                    },
                    onEvent: { event in
                        switch event.event {
                        case "build.log":
                            if followLogs, !options.json {
                                let offset = event.data?["offset"]?.intValue ?? 0
                                if offset > printedLogOffset || offset == 0 {
                                    if let lines = event.data?["lines"]?.arrayValue?.compactMap(\.stringValue) {
                                        writeStdout(lines)
                                    }
                                    printedLogOffset = max(printedLogOffset, offset)
                                }
                            }
                            return true
                        case "build.completed":
                            if case let .object(job) = event.data?["job"] {
                                completedJob = job
                            }
                            return false
                        default:
                            return true
                        }
                    }
                )
            } catch CLIError.responseTimeout where overallDeadline != nil {
                return .timedOut
            } catch CLIError.readFailed where handshakeAccepted {
                // Mid-stream socket reset after handshake succeeded: fall through to status/log
                // recovery and exit-code preservation just like `.unexpectedEOF` (P2-8).
                termination = .unexpectedEOF
            }

            if let completedJob {
                return .completed(completedJob)
            }
            if termination == .cancelled || shouldCancel?() == true {
                return .interrupted
            }

            // P2-3 / P2-8 resilience: if the subscriber stream was dropped (e.g. `stream_lagged`
            // or transient EOF), check authoritative job status and either recover missed logs
            // on terminal completion or reconnect if still active.
            if let statusResp = try? SocketClient.send(
                JSONRPCRequest(id: UUID().uuidString, method: "build.status", params: ["job_id": .string(jobID)]),
                socketPath: options.socket,
                timeoutSeconds: 5
            ), statusResp.ok, case let .object(job) = statusResp.result?["job"] {
                if isTerminalState(job["state"]?.stringValue) {
                    if followLogs, !options.json {
                        let logsResp = try? SocketClient.send(
                            JSONRPCRequest(
                                id: UUID().uuidString,
                                method: "build.logs",
                                params: [
                                    "job_id": .string(jobID),
                                    "since_offset": .int(printedLogOffset),
                                    "tail": .int(5_000),
                                ]
                            ),
                            socketPath: options.socket,
                            timeoutSeconds: 5
                        )
                        let recovery = recoverTerminalLogsAfterStreamDrop(
                            jobID: jobID,
                            job: job,
                            termination: termination,
                            printedLogOffset: printedLogOffset,
                            logsResponse: logsResp
                        )
                        writeStdout(recovery.lines)
                        if let warning = recovery.warning {
                            writeStderr(warning)
                        }
                    }
                    return .completed(job)
                }
                reconnectAttempts += 1
                if reconnectAttempts <= maxReconnectAttempts {
                    if followLogs, !options.json {
                        let isLag: Bool = if case let .ended(reason) = termination, reason == "stream_lagged" {
                            true
                        } else {
                            false
                        }
                        let notice = isLag
                            ? "[ctrlx build] Log stream lagged; reattaching (use `ctrlx build logs \(jobID)` for complete output)."
                            : "[ctrlx build] Log stream interrupted; reattaching (use `ctrlx build logs \(jobID)` for complete output)."
                        writeStderr(notice)
                    }
                    continue
                }
            }

            try emitCLIError(
                code: "stream_closed",
                message: "Build stream ended before job \(jobID) completed. Check `ctrlx build status \(jobID)`.",
                json: options.json
            )
        }
    }

    static func recoverTerminalLogsAfterStreamDrop(
        jobID: String,
        job: [String: JSONValue],
        termination: SocketClient.StreamTermination,
        printedLogOffset: Int,
        logsResponse: JSONRPCResponse?
    ) -> TerminalLogRecovery {
        let reason: String = switch termination {
        case let .ended(r): r ?? "stream_ended"
        case .unexpectedEOF: "stream_closed"
        default: "stream_interrupted"
        }
        let logPathHint = job["log_path"]?.stringValue.map { " or inspect \($0)" } ?? ""
        let incompleteWarning = "[ctrlx build] Warning: log stream ended (\(reason)) before completion and remaining output could not be fully recovered; run `ctrlx build logs \(jobID)`\(logPathHint)."

        guard let logsResponse, logsResponse.ok, let result = logsResponse.result else {
            return TerminalLogRecovery(lines: [], warning: incompleteWarning)
        }
        let lines = result["lines"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let logOffset = result["log_offset"]?.intValue ?? 0
        let complete = result["complete"]?.boolValue ?? false
        let jobTruncated = job["log_truncated"]?.boolValue == true
        let jobLogError = job["log_error"]?.stringValue
        if !complete || jobTruncated || jobLogError != nil || logOffset < printedLogOffset {
            return TerminalLogRecovery(lines: lines, warning: incompleteWarning)
        }
        return TerminalLogRecovery(lines: lines, warning: nil)
    }

    static func isTerminalState(_ state: String?) -> Bool {
        switch state {
        case "succeeded", "failed", "cancelled": true
        default: false
        }
    }

    static func exitForTerminalJob(_ job: [String: JSONValue]) throws {
        let state = job["state"]?.stringValue ?? "failed"
        switch state {
        case "succeeded":
            return
        case "cancelled":
            let code = job["exit_code"]?.intValue.flatMap { $0 != 0 ? Int32($0) : nil } ?? 130
            throw ExitCode(code)
        default:
            let code = job["exit_code"]?.intValue.flatMap { $0 != 0 ? Int32($0) : nil } ?? 1
            throw ExitCode(code)
        }
    }
}

// MARK: - Human Formatters

enum BuildHumanFormatter {
    static func formatConfig(_ config: [String: JSONValue]) -> String {
        let maxParallel = config["max_parallel"]?.intValue ?? 1
        let hostCores = config["host_processor_count"]?.intValue ?? 1
        let mode = config["compiler_jobs_mode"]?.stringValue ?? "auto"
        let effective = config["effective_compiler_jobs"]?.intValue ?? 1
        let compilerDesc: String = if mode == "auto" {
            "auto (\(effective) / build)"
        } else {
            "\(config["compiler_jobs"]?.intValue ?? effective) (fixed)"
        }
        var lines = [
            "max_parallel: \(maxParallel) (host cores: \(hostCores))",
            "compiler_jobs: \(compilerDesc)",
        ]
        if let note = config["parallelism_note"]?.stringValue, !note.isEmpty {
            lines.append("note: \(note)")
        }
        return lines.joined(separator: "\n")
    }

    static func formatJobSummary(_ job: [String: JSONValue]) -> String {
        let id = job["id"]?.stringValue ?? "?"
        let state = job["state"]?.stringValue ?? "?"
        let label = job["label"]?.stringValue ?? ""
        var parts = [id, state]
        if let pos = job["queue_position"]?.intValue {
            parts.append("#\(pos)")
        }
        if let jobs = job["effective_compiler_jobs"]?.intValue {
            parts.append("-j \(jobs)")
        }
        if let code = job["exit_code"]?.intValue {
            parts.append("exit=\(code)")
        }
        if let reason = job["cancellation_reason"]?.stringValue, !reason.isEmpty {
            parts.append("reason=\(reason)")
        }
        if !label.isEmpty {
            parts.append(label)
        }
        return parts.joined(separator: "\t")
    }

    static func formatJobDetail(_ job: [String: JSONValue]) -> String {
        var lines: [String] = []
        func append(_ key: String, _ value: String?) {
            if let value, !value.isEmpty {
                lines.append("\(key): \(value)")
            }
        }
        append("id", job["id"]?.stringValue)
        append("state", job["state"]?.stringValue)
        if let pos = job["queue_position"]?.intValue {
            append("queue_position", "\(pos)")
        }
        append("label", job["label"]?.stringValue)
        append("tool", job["tool"]?.stringValue)
        append("cwd", job["cwd"]?.stringValue)
        append("workspace_key", job["workspace_key"]?.stringValue)
        if let jobs = job["effective_compiler_jobs"]?.intValue {
            let source = job["compiler_jobs_source"]?.stringValue ?? ""
            append("compiler_jobs", source.isEmpty ? "\(jobs)" : "\(jobs) (\(source))")
        }
        if let pid = job["pid"]?.intValue {
            append("pid", "\(pid)")
        }
        if let code = job["exit_code"]?.intValue {
            append("exit_code", "\(code)")
        }
        append("cancellation_reason", job["cancellation_reason"]?.stringValue)
        append("error", job["error"]?.stringValue)
        append("log_path", job["log_path"]?.stringValue)
        if let bytes = job["log_bytes"]?.intValue {
            let truncated = job["log_truncated"]?.boolValue == true ? " (truncated)" : ""
            append("log_bytes", "\(bytes)\(truncated)")
        }
        append("log_error", job["log_error"]?.stringValue)
        if let cmd = job["effective_command"]?.arrayValue?.compactMap(\.stringValue), !cmd.isEmpty {
            append("effective_command", cmd.joined(separator: " "))
        } else if let cmd = job["command"]?.arrayValue?.compactMap(\.stringValue), !cmd.isEmpty {
            append("command", cmd.joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    }

    static func formatQueueOverview(_ payload: [String: JSONValue]) -> String {
        var lines: [String] = []
        if case let .object(config) = payload["config"] {
            lines.append(formatConfig(config))
        }
        let running = payload["running"]?.arrayValue ?? []
        let queued = payload["queued"]?.arrayValue ?? []
        let completed = payload["completed"]?.arrayValue ?? []
        lines.append("counts: running=\(running.count) queued=\(queued.count) completed=\(completed.count)")

        func appendSection(_ title: String, _ items: [JSONValue]) {
            guard !items.isEmpty else { return }
            lines.append("")
            lines.append("\(title):")
            for item in items {
                if case let .object(job) = item {
                    lines.append("  " + formatJobSummary(job))
                }
            }
        }
        appendSection("Running", running)
        appendSection("Queued", queued)
        appendSection("Completed", completed)
        return lines.joined(separator: "\n")
    }
}
