import ArgumentParser
import Darwin
import Foundation

// Async-signal-safe flags updated by POSIX signal handlers during `ctrlx build run`.
private nonisolated(unsafe) var buildRunReceivedSignal: sig_atomic_t = 0
private nonisolated(unsafe) var buildRunReceivedCont: sig_atomic_t = 0

private func handleBuildRunSignal(_ sig: Int32) {
    if buildRunReceivedSignal == 0 {
        buildRunReceivedSignal = sig
    }
}

private func handleBuildRunCont(_: Int32) {
    buildRunReceivedCont = 1
}

// MARK: - Root Command (P2-3)

struct BuildCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "build",
        abstract: "Coordinate local build concurrency slots and compiler parallelism through CtrlX",
        subcommands: [
            BuildRunCommand.self,
            BuildStatusCommand.self,
            BuildListCommand.self,
            BuildCancelCommand.self,
            BuildConfigCommand.self,
            BuildClearCompletedCommand.self,
        ]
    )
}

// MARK: - Safe Command Summary & Parallelism Injection (P2-1)

enum BuildCommandSummary {
    private static let knownSwiftSubcommands: Set<String> = [
        "build", "test", "package", "run",
    ]

    private static let knownXcodebuildActions: [String] = [
        "archive", "build-for-testing", "test-without-building", "test", "build", "analyze", "clean",
    ]

    /// Produces a privacy-safe `(tool, label)` summary for Host display without ever
    /// transmitting arbitrary CLI arguments, file paths, or environment values (P2-1).
    static func makeSummary(command: [String], explicitLabel: String?) -> (tool: String, label: String) {
        let rawTool = command.first ?? "build"
        let baseTool = URL(fileURLWithPath: rawTool).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let tool = baseTool.isEmpty ? "build" : String(baseTool.prefix(64))

        if let explicit = explicitLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            let bounded = explicit.count > 120 ? String(explicit.prefix(117)) + "..." : explicit
            return (tool, bounded)
        }

        let prefixEnd = command.firstIndex(of: "--") ?? command.endIndex
        let args = command.count > 1 ? Array(command[1..<prefixEnd]) : []

        switch tool {
        case "swift":
            if let sub = args.first, knownSwiftSubcommands.contains(sub) {
                return (tool, "swift \(sub)")
            }
            return (tool, "swift")
        case "xcodebuild":
            if let action = knownXcodebuildActions.first(where: { args.contains($0) }) {
                return (tool, "xcodebuild \(action)")
            }
            return (tool, "xcodebuild")
        default:
            return (tool, tool)
        }
    }
}

enum BuildParallelismInjector {
    private static let swiftForwardedOptionFlags: Set<String> = [
        "-Xswiftc", "-Xcc", "-Xcxx", "-Xlinker", "-Xmanifest", "-Xbuild-tools-swiftc",
    ]

    private static let swiftcForwardedOptionFlags: Set<String> = [
        "-Xcc", "-Xlinker", "-Xfrontend", "-Xllvm", "-Xdriver",
    ]

    private static let swiftInfoFlags: Set<String> = [
        "-h", "--help", "-help", "--version", "-version", "--show-bin-path", "--skip-build",
    ]

    private static let swiftcInfoFlags: Set<String> = [
        "-h", "--help", "-help", "-version", "--version", "-print-target-info", "--print-target-info",
    ]

    private static let xcodebuildNonCompileFlags: Set<String> = [
        "-version", "-help", "-usage", "-license", "-showsdks", "-list",
        "-showBuildSettings", "-showdestinations", "-find-executable", "-find-library",
        "-exportArchive", "-exportNotarizedApp",
    ]

    /// Injects `-j N` / `-jobs N` ONLY for recognized direct Swift/Xcode compiler
    /// invocations that do not already specify explicit parallelism or query flags.
    /// Wrapper scripts and all other tools keep their exact argv unchanged.
    static func prepareCommand(
        _ command: [String],
        compilerJobs: Int?,
        noInjectJobs: Bool
    ) -> [String] {
        guard !noInjectJobs, let jobs = compilerJobs, jobs >= 1, !command.isEmpty else {
            return command
        }

        let tool = URL(fileURLWithPath: command[0]).lastPathComponent
        let prefixEnd = command.firstIndex(of: "--") ?? command.endIndex

        switch tool {
        case "swift":
            guard prefixEnd >= 2, command[1] == "build" || command[1] == "test" else {
                return command
            }
            let scan = Array(command[2..<prefixEnd])
            if hasSwiftInfoOrExplicitJobs(scan) {
                return command
            }
            var updated = command
            updated.insert(contentsOf: ["-j", "\(jobs)"], at: 2)
            return updated

        case "xcodebuild":
            let scan = prefixEnd > 1 ? Array(command[1..<prefixEnd]) : []
            if scan.contains(where: { xcodebuildNonCompileFlags.contains($0) }) {
                return command
            }
            if hasXcodebuildExplicitJobs(scan) {
                return command
            }
            var updated = command
            updated.insert(contentsOf: ["-jobs", "\(jobs)"], at: 1)
            return updated

        case "swiftc":
            guard prefixEnd > 1 else { return command }
            let scan = Array(command[1..<prefixEnd])
            if hasSwiftcInfoOrExplicitJobs(scan) {
                return command
            }
            var updated = command
            updated.insert(contentsOf: ["-j", "\(jobs)"], at: 1)
            return updated

        default:
            return command
        }
    }

    private static func hasSwiftInfoOrExplicitJobs(_ args: [String]) -> Bool {
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if swiftForwardedOptionFlags.contains(arg) {
                idx += 2
                continue
            }
            if swiftInfoFlags.contains(arg) {
                return true
            }
            if arg == "-j" || arg == "--jobs" || arg.hasPrefix("--jobs=") || isShortJobsFlag(arg) {
                return true
            }
            idx += 1
        }
        return false
    }

    private static func hasXcodebuildExplicitJobs(_ args: [String]) -> Bool {
        for arg in args {
            if
                arg == "-jobs"
                || arg.hasPrefix("-jobs=")
                || arg == "-IDEBuildOperationMaxNumberOfConcurrentCompileTasks"
                || arg.hasPrefix("-IDEBuildOperationMaxNumberOfConcurrentCompileTasks=")
                || arg == "IDEBuildOperationMaxNumberOfConcurrentCompileTasks"
                || arg.hasPrefix("IDEBuildOperationMaxNumberOfConcurrentCompileTasks=") {
                return true
            }
        }
        return false
    }

    private static func hasSwiftcInfoOrExplicitJobs(_ args: [String]) -> Bool {
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if swiftcForwardedOptionFlags.contains(arg) {
                idx += 2
                continue
            }
            if swiftcInfoFlags.contains(arg) {
                return true
            }
            if
                arg == "-j"
                || arg == "-num-threads"
                || arg.hasPrefix("-num-threads=")
                || isShortJobsFlag(arg) {
                return true
            }
            idx += 1
        }
        return false
    }

    private static func isShortJobsFlag(_ arg: String) -> Bool {
        guard arg.hasPrefix("-j"), arg.count > 2 else { return false }
        let suffix = arg.dropFirst(2)
        return suffix.allSatisfy(\.isNumber)
    }
}

// MARK: - `ctrlx build run` (P1-2, P2-1, P2-2, P2-3)

struct BuildRunCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Acquire a Host build slot and execute a build command locally with native stdio"
    )

    @Option(name: .long, help: "Working directory for the build command (default: current directory)")
    var cwd: String?

    @Option(name: .long, help: "Override workspace exclusivity key (default: Git root or canonical cwd)")
    var workspaceKey: String?

    @Option(name: .long, help: "Optional label shown in CtrlX Settings and `ctrlx build list`")
    var label: String?

    @Option(name: .long, help: "Override recommended compiler jobs (-j / -jobs) for this run")
    var compilerJobs: Int?

    @Flag(name: .long, help: "Do not auto-inject -j / -jobs into compiler arguments (still sets CTRLX_BUILD_JOBS)")
    var noInjectJobs = false

    @Option(name: .long, help: "Maximum duration in seconds (cancels wait or terminates local child and exits 124)")
    var timeout: Double?

    @Flag(
        name: .long,
        help: "Run locally without queueing ONLY if CtrlX cannot be reached or lacks build.acquire before launch"
    )
    var fallbackIfUnavailable = false

    @OptionGroup var options: GlobalOptions

    @Argument(parsing: .postTerminator, help: "Build command after `--`, e.g. `-- swift build`")
    var command: [String] = []

    func validateInputs() throws -> (command: [String], resolvedCWD: String) {
        try rejectRemoteHost(options, command: "build run")
        if options.json {
            throw ValidationError("`--json` is not supported on `ctrlx build run` because command stdio passes through directly. Use `ctrlx build status --json` or `list --json` for queue state.")
        }
        if let timeout, timeout <= 0 {
            throw ValidationError("--timeout must be > 0.")
        }
        if let compilerJobs, compilerJobs < 1 {
            throw ValidationError("--compiler-jobs must be a positive integer.")
        }
        guard !command.isEmpty else {
            throw ValidationError("Provide a build command after `--`, e.g. `ctrlx build run -- swift build`.")
        }

        let rawCWD = (cwd?.isEmpty == false)
            ? (cwd! as NSString).expandingTildeInPath
            : FileManager.default.currentDirectoryPath
        let expandedURL: URL = if rawCWD.hasPrefix("/") {
            URL(fileURLWithPath: rawCWD).standardizedFileURL
        } else {
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(rawCWD)
                .standardizedFileURL
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expandedURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw ValidationError("Working directory does not exist or is not a directory: '\(rawCWD)'.")
        }
        let canonicalCWD = expandedURL.resolvingSymlinksInPath().standardizedFileURL.path
        return (command, canonicalCWD)
    }

    func run() throws {
        let (rawCommand, resolvedCWD) = try validateInputs()
        let currentEnv = ProcessInfo.processInfo.environment
        let deadline = timeout.map { ContinuousClock.now.advanced(by: .seconds($0)) }

        buildRunReceivedSignal = 0
        let previousINT = signal(SIGINT, handleBuildRunSignal)
        let previousTERM = signal(SIGTERM, handleBuildRunSignal)
        let previousHUP = signal(SIGHUP, handleBuildRunSignal)
        defer {
            signal(SIGINT, previousINT)
            signal(SIGTERM, previousTERM)
            signal(SIGHUP, previousHUP)
            buildRunReceivedSignal = 0
        }

        // Fast-path nested self-deadlock avoidance when already inside an active lease env.
        if let existingLease = currentEnv["CTRLX_BUILD_LEASE_ID"], !existingLease.isEmpty {
            let envJobs = currentEnv["CTRLX_BUILD_JOBS"].flatMap { Int($0) }.flatMap { $0 >= 1 ? $0 : nil }
            let effectiveJobs = compilerJobs ?? envJobs
            try runDirectlyAndExit(
                command: rawCommand,
                cwd: resolvedCWD,
                effectiveCompilerJobs: effectiveJobs,
                leaseID: existingLease,
                deadline: deadline
            )
        }

        let summary = BuildCommandSummary.makeSummary(command: rawCommand, explicitLabel: label)
        var params: [String: JSONValue] = [
            "cwd": .string(resolvedCWD),
            "tool": .string(summary.tool),
            "label": .string(summary.label),
        ]
        if let workspaceKey, !workspaceKey.isEmpty {
            params["workspace_key"] = .string(workspaceKey)
        }
        if let compilerJobs {
            params["compiler_jobs"] = .int(compilerJobs)
        }

        let acquireOutcome = BuildLeaseSession.acquire(
            params: params,
            socketPath: options.socket,
            deadline: deadline,
            shouldCancel: { buildRunReceivedSignal != 0 }
        )

        switch acquireOutcome {
        case let .acquired(session, jobID, effectiveJobs):
            let finalCommand = BuildParallelismInjector.prepareCommand(
                rawCommand,
                compilerJobs: effectiveJobs,
                noInjectJobs: noInjectJobs
            )
            let execResult = LocalBuildExecutor.execute(
                command: finalCommand,
                cwd: resolvedCWD,
                baseEnvironment: currentEnv,
                leaseID: jobID,
                effectiveCompilerJobs: effectiveJobs,
                leaseSession: session,
                deadline: deadline,
                shouldCancel: { buildRunReceivedSignal != 0 },
                receivedSignal: { buildRunReceivedSignal }
            )

            // P1-2: Release the Host lease ONLY AFTER the local child process has been reaped.
            let (reportExitCode, reportState, reportReason) = Self.releaseReport(for: execResult)
            session.finishAndClose(
                socketPath: options.socket,
                jobID: jobID,
                exitCode: reportExitCode,
                state: reportState,
                reason: reportReason
            )
            try Self.exitForExecutionResult(execResult, commandName: finalCommand.first ?? "build")

        case let .nestedPassthrough(parentJobID, effectiveJobs):
            try runDirectlyAndExit(
                command: rawCommand,
                cwd: resolvedCWD,
                effectiveCompilerJobs: effectiveJobs,
                leaseID: parentJobID,
                deadline: deadline
            )

        case let .unavailable(code, message):
            if fallbackIfUnavailable {
                try runDirectlyAndExit(
                    command: rawCommand,
                    cwd: resolvedCWD,
                    effectiveCompilerJobs: compilerJobs,
                    leaseID: nil,
                    deadline: deadline
                )
            }
            try emitCLIError(code: code, message: message, json: false)

        case let .rejected(code, message):
            try emitCLIError(code: code, message: message, json: false)

        case let .cancelledWhileQueued(reason):
            FileHandle.standardError.write(Data("Error: Build queue slot cancelled while waiting (\(reason)).\n".utf8))
            throw ExitCode(130)

        case .hostDisconnectedWhileQueued:
            try emitCLIError(
                code: "host_disconnected",
                message: "CtrlX Host disconnected while waiting in the build queue; command was not started.",
                json: false
            )

        case .timedOutWhileQueued:
            try emitCLIError(
                code: "wait_timeout",
                message: "Timed out waiting for a CtrlX build queue slot.",
                json: false,
                exitCode: ExitCode(124)
            )

        case .interruptedWhileQueued:
            let sig = buildRunReceivedSignal
            throw ExitCode(sig > 0 ? 128 + sig : 130)
        }
    }

    private func runDirectlyAndExit(
        command rawCommand: [String],
        cwd: String,
        effectiveCompilerJobs: Int?,
        leaseID: String?,
        deadline: ContinuousClock.Instant?
    ) throws -> Never {
        let finalCommand = BuildParallelismInjector.prepareCommand(
            rawCommand,
            compilerJobs: effectiveCompilerJobs,
            noInjectJobs: noInjectJobs
        )
        // P1-2 & P2-5: Each `build run` layer isolates its own direct child pgrp (and
        // transfers TTY foreground control via `tcsetpgrp` when applicable) so outer
        // cancellation signals only this nested `build run` layer, which in turn delivers
        // exactly one SIGTERM to its child pgrp without duplicate-signal interruption.
        let execResult = LocalBuildExecutor.execute(
            command: finalCommand,
            cwd: cwd,
            baseEnvironment: ProcessInfo.processInfo.environment,
            leaseID: leaseID,
            effectiveCompilerJobs: effectiveCompilerJobs,
            leaseSession: nil,
            deadline: deadline,
            shouldCancel: { buildRunReceivedSignal != 0 },
            receivedSignal: { buildRunReceivedSignal }
        )
        try Self.exitForExecutionResult(execResult, commandName: finalCommand.first ?? "build")
        throw ExitCode.success
    }

    static func releaseReport(
        for result: LocalBuildExecutor.Result
    ) -> (exitCode: Int32, state: String, reason: String?) {
        switch result {
        case let .exited(code):
            return (code, code == 0 ? "succeeded" : "failed", nil)
        case .timedOut:
            return (124, "cancelled", "cli_timeout")
        case let .hostCancelled(reason):
            return (130, "cancelled", reason)
        case let .signalled(sig):
            let code: Int32 = sig > 0 ? (128 + sig) : 130
            return (code, "cancelled", "cli_interrupted")
        case let .spawnFailed(code):
            let exitCode: Int32 = code == ENOENT ? 127 : 126
            return (exitCode, "failed", nil)
        }
    }

    private static func exitForExecutionResult(
        _ result: LocalBuildExecutor.Result,
        commandName: String
    ) throws {
        switch result {
        case let .exited(code):
            if code != 0 {
                throw ExitCode(code)
            }
        case .timedOut:
            FileHandle.standardError.write(Data("Error: Build timed out and was terminated.\n".utf8))
            throw ExitCode(124)
        case let .hostCancelled(reason):
            FileHandle.standardError.write(Data("Error: Build cancelled by CtrlX (\(reason)).\n".utf8))
            throw ExitCode(130)
        case let .signalled(sig):
            throw ExitCode(sig > 0 ? 128 + sig : 130)
        case let .spawnFailed(err):
            let exitCode: Int32 = err == ENOENT ? 127 : 126
            FileHandle.standardError.write(Data("Error: Failed to execute '\(commandName)': \(String(cString: strerror(err))).\n".utf8))
            throw ExitCode(exitCode)
        }
    }
}

// MARK: - Persistent Socket Lease Client (`build.acquire` / `build.release`)

final class BuildLeaseSession: @unchecked Sendable {
    enum AcquireOutcome {
        case acquired(session: BuildLeaseSession, jobID: String, effectiveCompilerJobs: Int?)
        case nestedPassthrough(parentJobID: String, effectiveCompilerJobs: Int?)
        /// Strictly pre-launch unavailability (connect failure or `method_not_found`) eligible for `--fallback-if-unavailable`.
        case unavailable(code: String, message: String)
        /// Definitive Host rejection or uncertain transport error; NEVER eligible for fallback.
        case rejected(code: String, message: String)
        case cancelledWhileQueued(reason: String)
        case hostDisconnectedWhileQueued
        case timedOutWhileQueued
        case interruptedWhileQueued
    }

    enum LiveEvent: Equatable {
        case none
        case cancelRequested(reason: String)
        case hostDisconnected
    }

    private(set) var fd: Int32
    private var pending = Data()
    private let decoder = JSONDecoder()

    var hasPendingBytes: Bool {
        !pending.isEmpty
    }

    private init(fd: Int32, pending: Data) {
        self.fd = fd
        self.pending = pending
    }

    deinit {
        closeSocket()
    }

    func closeSocket() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    static func acquire(
        params: [String: JSONValue],
        socketPath: String?,
        handshakeTimeoutSeconds: TimeInterval = 15,
        deadline: ContinuousClock.Instant?,
        shouldCancel: (() -> Bool)?
    ) -> AcquireOutcome {
        let path = socketPath ?? SocketClient.socketPath
        let sockFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sockFD >= 0 else {
            return .unavailable(code: "socket_error", message: "Failed to create Unix socket.")
        }
        // P2-2: Only the lease control socket gets FD_CLOEXEC so child builds never inherit it,
        // while caller-inherited FDs (such as CTRLX_BUILD_LOCK_FD) remain untouched.
        _ = fcntl(sockFD, F_SETFD, FD_CLOEXEC)
        var noSIGPIPE: Int32 = 1
        setsockopt(sockFD, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout.size(ofValue: noSIGPIPE)))
        let flags = fcntl(sockFD, F_GETFL)
        guard flags >= 0, fcntl(sockFD, F_SETFL, flags | O_NONBLOCK) == 0 else {
            Darwin.close(sockFD)
            return .unavailable(code: "connection_failed", message: "Failed to configure CtrlX socket.")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(sockFD)
            return .rejected(code: "invalid_socket", message: "Socket path exceeds maximum length.")
        }
        path.withCString { ptr in
            withUnsafeMutablePointer(to: &addr.sun_path) { sunPath in
                UnsafeMutableRawPointer(sunPath).copyMemory(from: ptr, byteCount: path.utf8.count + 1)
            }
        }

        let defaultHandshakeDeadline = ContinuousClock.now.advanced(by: .seconds(handshakeTimeoutSeconds))
        let handshakeDeadline = deadline.map { min($0, defaultHandshakeDeadline) } ?? defaultHandshakeDeadline

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(sockFD, sockPtr, addrLen)
            }
        }
        if connected != 0 {
            let connectErrno = errno
            if connectErrno == EINPROGRESS {
                switch waitPoll(fd: sockFD, events: Int16(POLLOUT), deadline: handshakeDeadline, shouldCancel: shouldCancel) {
                case .ready:
                    var failure: Int32 = 0
                    var size = socklen_t(MemoryLayout.size(ofValue: failure))
                    guard getsockopt(sockFD, SOL_SOCKET, SO_ERROR, &failure, &size) == 0, failure == 0 else {
                        Darwin.close(sockFD)
                        return .unavailable(code: "connection_failed", message: "Failed to connect to CtrlX (is it running?)")
                    }
                case .timedOut:
                    Darwin.close(sockFD)
                    return deadline != nil && ContinuousClock.now >= deadline!
                        ? .timedOutWhileQueued
                        : .unavailable(code: "connection_failed", message: "Timed out connecting to CtrlX.")
                case .cancelled:
                    Darwin.close(sockFD)
                    return .interruptedWhileQueued
                case let .error(code):
                    Darwin.close(sockFD)
                    return .unavailable(code: "connection_failed", message: "Failed to connect to CtrlX (errno \(code)).")
                }
            } else {
                Darwin.close(sockFD)
                return .unavailable(code: "connection_failed", message: "Failed to connect to CtrlX (is it running?)")
            }
        }

        let request = JSONRPCRequest(id: UUID().uuidString, method: "build.acquire", params: params)
        guard var requestData = try? JSONEncoder().encode(request) else {
            Darwin.close(sockFD)
            return .rejected(code: "encode_failed", message: "Failed to encode build.acquire request.")
        }
        requestData.append(UInt8(ascii: "\n"))

        var sentOffset = 0
        while sentOffset < requestData.count {
            switch waitPoll(fd: sockFD, events: Int16(POLLOUT), deadline: handshakeDeadline, shouldCancel: shouldCancel) {
            case .ready:
                let written: Int = requestData.withUnsafeBytes { raw in
                    Darwin.write(sockFD, raw.baseAddress!.advanced(by: sentOffset), requestData.count - sentOffset)
                }
                if written < 0 {
                    let err = errno
                    if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                    Darwin.close(sockFD)
                    return sentOffset == 0
                        ? .unavailable(code: "connection_failed", message: "Failed to send request to CtrlX (errno \(err)).")
                        : .rejected(code: "transport_error", message: "Interrupted while writing build.acquire request (errno \(err)); no retry performed.")
                }
                guard written > 0 else {
                    Darwin.close(sockFD)
                    return .rejected(code: "transport_error", message: "CtrlX closed connection during build.acquire write.")
                }
                sentOffset += written
            case .timedOut:
                Darwin.close(sockFD)
                return .timedOutWhileQueued
            case .cancelled:
                Darwin.close(sockFD)
                return .interruptedWhileQueued
            case let .error(code):
                Darwin.close(sockFD)
                return .rejected(code: "transport_error", message: "Socket error during build.acquire write (errno \(code)).")
            }
        }

        let session = BuildLeaseSession(fd: sockFD, pending: Data())

        // Read Phase-1 handshake response.
        guard let handshakeLine = session.readLineBlocking(deadline: handshakeDeadline, shouldCancel: shouldCancel) else {
            session.closeSocket()
            return .rejected(code: "empty_response", message: "CtrlX closed connection before confirming build.acquire handshake.")
        }
        switch handshakeLine {
        case .timedOut:
            session.closeSocket()
            return .timedOutWhileQueued
        case .cancelled:
            session.closeSocket()
            return .interruptedWhileQueued
        case .eof:
            session.closeSocket()
            return .rejected(code: "empty_response", message: "CtrlX closed connection before confirming build.acquire handshake.")
        case let .error(code):
            session.closeSocket()
            return .rejected(code: "transport_error", message: "Failed reading build.acquire handshake (errno \(code)).")
        case let .line(data):
            guard let handshake = try? session.decoder.decode(JSONRPCResponse.self, from: data) else {
                session.closeSocket()
                return .rejected(code: "invalid_response", message: "Invalid JSON handshake returned by CtrlX.")
            }
            if !handshake.ok {
                let code = handshake.error?.code ?? "build_acquire_failed"
                let message = handshake.error?.message ?? "CtrlX rejected build slot acquisition."
                session.closeSocket()
                if code == "method_not_found" {
                    return .unavailable(
                        code: code,
                        message: "CtrlX Host does not support `build.acquire`. Upgrade CtrlX to use build queue coordination."
                    )
                }
                return .rejected(code: code, message: message)
            }
            guard handshake.stream == true, let result = handshake.result else {
                session.closeSocket()
                return .rejected(code: "invalid_response", message: "Unexpected non-streaming handshake for build.acquire.")
            }
            if result["nested"]?.boolValue == true {
                let parentID = result["parent_job_id"]?.stringValue ?? ""
                let jobs = result["effective_compiler_jobs"]?.intValue
                session.closeSocket()
                return .nestedPassthrough(parentJobID: parentID, effectiveCompilerJobs: jobs)
            }
            guard
                case let .object(job) = result["job"],
                let jobID = job["id"]?.stringValue,
                let state = job["state"]?.stringValue else {
                session.closeSocket()
                return .rejected(code: "invalid_response", message: "CtrlX did not return a valid build lease record.")
            }

            if state == "running" {
                return .acquired(
                    session: session,
                    jobID: jobID,
                    effectiveCompilerJobs: job["effective_compiler_jobs"]?.intValue
                )
            }
            if state == "cancelled" {
                let reason = job["cancellation_reason"]?.stringValue ?? "cancelled"
                session.closeSocket()
                return .cancelledWhileQueued(reason: reason)
            }

            // Wait in queue until `build.granted`, `build.cancelled`, timeout, signal, or EOF.
            while true {
                guard let frame = session.readLineBlocking(deadline: deadline, shouldCancel: shouldCancel) else {
                    session.closeSocket()
                    return .hostDisconnectedWhileQueued
                }
                switch frame {
                case .timedOut:
                    session.closeSocket()
                    return .timedOutWhileQueued
                case .cancelled:
                    session.closeSocket()
                    return .interruptedWhileQueued
                case .eof, .error:
                    session.closeSocket()
                    return .hostDisconnectedWhileQueued
                case let .line(lineData):
                    if lineData.isEmpty { continue }
                    guard let event = try? session.decoder.decode(JSONRPCStreamEvent.self, from: lineData) else {
                        continue
                    }
                    switch event.event {
                    case "build.granted":
                        let grantedJob = event.data?["job"]?.objectValue
                        let grantedJobs = grantedJob?["effective_compiler_jobs"]?.intValue
                        return .acquired(session: session, jobID: jobID, effectiveCompilerJobs: grantedJobs)
                    case "build.cancelled":
                        let cancelledJob = event.data?["job"]?.objectValue
                        let reason = cancelledJob?["cancellation_reason"]?.stringValue ?? "cancelled"
                        session.closeSocket()
                        return .cancelledWhileQueued(reason: reason)
                    case "stream.end":
                        session.closeSocket()
                        if event.reason == "cancelled" {
                            return .cancelledWhileQueued(reason: "cancelled")
                        }
                        return .hostDisconnectedWhileQueued
                    default:
                        continue
                    }
                }
            }
        }
    }

    /// Non-blocking drain of the live lease socket while the local build child is running.
    /// Distinguishes explicit Host cancellation (`build.cancel_requested`) from ordinary
    /// socket EOF (Host exit/restart), which lets an already-running local build finish.
    func pollEventNonBlocking() -> LiveEvent {
        guard fd >= 0 else { return .hostDisconnected }
        var sawEOF = false
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                pending.append(contentsOf: buffer[0..<n])
            } else if n == 0 {
                sawEOF = true
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { break }
                sawEOF = true
                break
            }
        }

        while let nl = pending.firstIndex(of: 10) {
            let line = Data(pending.prefix(upTo: nl))
            pending.removeSubrange(...nl)
            guard !line.isEmpty, let event = try? decoder.decode(JSONRPCStreamEvent.self, from: line) else {
                continue
            }
            if event.event == "build.cancel_requested" {
                let reason = event.data?["reason"]?.stringValue ?? "user_cancelled"
                return .cancelRequested(reason: reason)
            }
            if event.event == "build.cancelled" {
                let reason = event.data?["job"]?.objectValue?["cancellation_reason"]?.stringValue ?? "cancelled"
                return .cancelRequested(reason: reason)
            }
        }

        return sawEOF ? .hostDisconnected : .none
    }

    /// Best-effort completion report via `build.release` followed by closing the lease socket.
    /// Must only be invoked AFTER the local build child process has exited (P1-2).
    func finishAndClose(
        socketPath: String?,
        jobID: String,
        exitCode: Int32,
        state: String,
        reason: String?
    ) {
        var params: [String: JSONValue] = [
            "job_id": .string(jobID),
            "exit_code": .int(Int(exitCode)),
            "state": .string(state),
        ]
        if let reason, !reason.isEmpty {
            params["reason"] = .string(reason)
        }
        let req = JSONRPCRequest(id: UUID().uuidString, method: "build.release", params: params)
        _ = try? SocketClient.send(req, socketPath: socketPath, timeoutSeconds: 1)
        closeSocket()
    }

    private enum PollStatus {
        case ready
        case timedOut
        case cancelled
        case error(Int32)
    }

    private enum ReadLineStatus {
        case line(Data)
        case eof
        case timedOut
        case cancelled
        case error(Int32)
    }

    private static func waitPoll(
        fd: Int32,
        events: Int16,
        deadline: ContinuousClock.Instant?,
        shouldCancel: (() -> Bool)?
    ) -> PollStatus {
        while true {
            if shouldCancel?() == true { return .cancelled }
            var timeoutMs: Int32 = 100
            if let deadline {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining <= .zero { return .timedOut }
                let c = remaining.components
                let ms = ceil(Double(c.seconds) * 1_000 + Double(c.attoseconds) / 1E15)
                timeoutMs = Int32(min(100, max(1, ms)))
            }
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let rc = Darwin.poll(&pfd, 1, timeoutMs)
            if rc < 0 {
                let err = errno
                if err == EINTR {
                    if shouldCancel?() == true { return .cancelled }
                    continue
                }
                return .error(err)
            }
            if rc == 0 { continue }
            return .ready
        }
    }

    private func readLineBlocking(
        deadline: ContinuousClock.Instant?,
        shouldCancel: (() -> Bool)?
    ) -> ReadLineStatus? {
        let maxFrameBytes = 1_048_576
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            if shouldCancel?() == true { return .cancelled }
            if let nl = pending.firstIndex(of: 10) {
                let line = Data(pending.prefix(upTo: nl))
                pending.removeSubrange(...nl)
                return .line(line)
            }
            if pending.count > maxFrameBytes {
                return .error(EMSGSIZE)
            }
            switch Self.waitPoll(fd: fd, events: Int16(POLLIN), deadline: deadline, shouldCancel: shouldCancel) {
            case .ready:
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n > 0 {
                    pending.append(contentsOf: buffer[0..<n])
                } else if n == 0 {
                    if !pending.isEmpty {
                        let trailing = pending
                        pending.removeAll(keepingCapacity: false)
                        return .line(trailing)
                    }
                    return .eof
                } else {
                    let err = errno
                    if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                    return .error(err)
                }
            case .timedOut:
                return .timedOut
            case .cancelled:
                return .cancelled
            case let .error(code):
                return .error(code)
            }
        }
    }
}

// MARK: - Local Native Process Executor (P1-2, P2-2)

enum LocalBuildExecutor {
    enum Result: Equatable {
        case exited(Int32)
        case timedOut
        case hostCancelled(reason: String)
        case signalled(Int32)
        case spawnFailed(Int32)
    }

    private struct ReapedStatus: Sendable {
        let exitCode: Int32
        let terminatingSignal: Int32?
    }

    private final class ExitBox: @unchecked Sendable {
        private let lock = NSLock()
        private var status: ReapedStatus?

        func store(_ value: ReapedStatus) {
            lock.lock()
            status = value
            lock.unlock()
        }

        func load() -> ReapedStatus? {
            lock.lock()
            defer { lock.unlock() }
            return status
        }
    }

    private struct TrackedProcess: Hashable {
        let pid: pid_t
        let startSeconds: UInt64
        let startMicroseconds: UInt64

        func startedAtOrAfter(_ parent: Self) -> Bool {
            startSeconds > parent.startSeconds
                || (startSeconds == parent.startSeconds && startMicroseconds >= parent.startMicroseconds)
        }
    }

    private static func inspectOwnedProcess(_ pid: pid_t, uid: uid_t) -> (ppid: pid_t, identity: TrackedProcess)? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize) == expectedSize else {
            return nil
        }
        // Exclude zombies (`SZOMB == 5`) and processes owned by other UIDs.
        guard info.pbi_uid == uid, info.pbi_start_tvsec > 0, info.pbi_status != 5 else {
            return nil
        }
        return (
            ppid: Int32(info.pbi_ppid),
            identity: TrackedProcess(
                pid: pid,
                startSeconds: info.pbi_start_tvsec,
                startMicroseconds: info.pbi_start_tvusec
            )
        )
    }

    private static func listChildPIDs(of ppid: pid_t) -> [pid_t] {
        // Darwin `proc_listchildpids(ppid, buf, byteSize)` returns the number of `pid_t`
        // entries written (NOT bytes) when `buf` is non-nil.
        let estimated = proc_listchildpids(ppid, nil, 0)
        var capacity = max(Int(estimated) + 16, 64)
        for _ in 0..<2 {
            var buffer = [pid_t](repeating: 0, count: capacity)
            let actualCount = buffer.withUnsafeMutableBytes { raw -> Int32 in
                proc_listchildpids(ppid, raw.baseAddress, Int32(raw.count))
            }
            guard actualCount > 0 else { return [] }
            let count = min(Int(actualCount), buffer.count)
            if count < buffer.count {
                return Array(buffer[0..<count]).filter { $0 > 1 }
            }
            capacity *= 2
        }
        return []
    }

    private static func collectTrackedDescendants(
        into tracked: inout Set<TrackedProcess>,
        root: TrackedProcess?,
        uid: uid_t
    ) {
        var queue: [TrackedProcess] = []
        if let root, isSameProcessAlive(root, uid: uid) {
            queue.append(root)
        }
        for existing in tracked where isSameProcessAlive(existing, uid: uid) {
            queue.append(existing)
        }
        var visited = Set<pid_t>(queue.map(\.pid))
        var index = 0
        while index < queue.count {
            let parent = queue[index]
            index += 1
            guard isSameProcessAlive(parent, uid: uid) else { continue }
            for childPID in listChildPIDs(of: parent.pid) where !visited.contains(childPID) {
                guard
                    let inspected = inspectOwnedProcess(childPID, uid: uid),
                    inspected.ppid == parent.pid,
                    inspected.identity.startedAtOrAfter(parent) else {
                    continue
                }
                visited.insert(childPID)
                tracked.insert(inspected.identity)
                queue.append(inspected.identity)
            }
        }
    }

    private static func isSameProcessAlive(_ process: TrackedProcess, uid: uid_t) -> Bool {
        guard let current = inspectOwnedProcess(process.pid, uid: uid) else {
            return false
        }
        return current.identity == process
    }

    static func execute(
        command: [String],
        cwd: String?,
        baseEnvironment: [String: String],
        leaseID: String?,
        effectiveCompilerJobs: Int?,
        leaseSession: BuildLeaseSession?,
        deadline: ContinuousClock.Instant?,
        cancelGraceSeconds: TimeInterval = 2,
        forceInteractiveTTY: Bool? = nil,
        inheritProcessGroup: Bool = false,
        shouldCancel: (() -> Bool)? = nil,
        receivedSignal: (() -> Int32)? = nil
    ) -> Result {
        guard let executable = command.first, !executable.isEmpty else {
            return .spawnFailed(EINVAL)
        }

        var exitPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&exitPipe) == 0 else {
            return .spawnFailed(errno)
        }
        let exitReadFD = exitPipe[0]
        let exitWriteFD = exitPipe[1]
        _ = fcntl(exitReadFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(exitWriteFD, F_SETFD, FD_CLOEXEC)
        let readFlags = fcntl(exitReadFD, F_GETFL)
        if readFlags >= 0 {
            _ = fcntl(exitReadFD, F_SETFL, readFlags | O_NONBLOCK)
        }
        defer { Darwin.close(exitReadFD) }

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            Darwin.close(exitWriteFD)
            return .spawnFailed(errno)
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        if let cwd, !cwd.isEmpty {
            posix_spawn_file_actions_addchdir_np(&fileActions, cwd)
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            Darwin.close(exitWriteFD)
            return .spawnFailed(errno)
        }
        defer { posix_spawnattr_destroy(&attr) }

        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGINT)
        sigaddset(&defaultSignals, SIGTERM)
        sigaddset(&defaultSignals, SIGHUP)
        sigaddset(&defaultSignals, SIGPIPE)
        sigaddset(&defaultSignals, SIGTTOU)
        sigaddset(&defaultSignals, SIGTTIN)
        sigaddset(&defaultSignals, SIGCONT)
        posix_spawnattr_setsigdefault(&attr, &defaultSignals)

        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)

        // P1-2 & P2-5: Always isolate each `build run` child into its own process group
        // (unless explicitly opted out via `inheritProcessGroup`), covering non-TTY,
        // foreground TTY, AND background/non-foreground TTY (`&`) launches alike.
        // On a real TTY, foreground ownership is transferred via `tcsetpgrp` immediately
        // when owned at launch OR dynamically if a shell later brings the job to the
        // foreground (`fg` / `SIGCONT`). This eliminates both the grandchild polling race
        // after `&` -> `fg` Ctrl-C and duplicate SIGTERM in background nested `build run`.
        let stdinIsRealTTY = isatty(STDIN_FILENO) != 0
        let isInteractiveTTY = forceInteractiveTTY ?? stdinIsRealTTY
        let isolateProcessGroup = !inheritProcessGroup
        let watchTTYForeground = isInteractiveTTY && isolateProcessGroup && stdinIsRealTTY
        var spawnFlags: Int32 = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        if isolateProcessGroup {
            posix_spawnattr_setpgroup(&attr, 0)
            spawnFlags |= POSIX_SPAWN_SETPGROUP
        }
        // NOTE (P2-2): Intentionally omit `POSIX_SPAWN_CLOEXEC_DEFAULT` so caller-inherited FDs
        // (including stdin/stdout/stderr and `CTRLX_BUILD_LOCK_FD`) pass through untouched.
        // Both `leaseSession.fd` and `exitPipe` already have `FD_CLOEXEC`.
        posix_spawnattr_setflags(&attr, Int16(truncatingIfNeeded: spawnFlags))

        var env = baseEnvironment
        if let leaseID, !leaseID.isEmpty {
            env["CTRLX_BUILD_LEASE_ID"] = leaseID
        }
        if let effectiveCompilerJobs, effectiveCompilerJobs >= 1 {
            env["CTRLX_BUILD_JOBS"] = "\(effectiveCompilerJobs)"
        }

        var cArgv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) }
        cArgv.append(nil)
        defer {
            for ptr in cArgv where ptr != nil {
                free(ptr)
            }
        }

        let envEntries = env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envEntries.map { strdup($0) }
        cEnvp.append(nil)
        defer {
            for ptr in cEnvp where ptr != nil {
                free(ptr)
            }
        }

        if watchTTYForeground {
            buildRunReceivedCont = 0
        }
        let previousTTOU = watchTTYForeground ? signal(SIGTTOU, SIG_IGN) : nil
        let previousTTIN = watchTTYForeground ? signal(SIGTTIN, SIG_IGN) : nil
        let previousCont = watchTTYForeground ? signal(SIGCONT, handleBuildRunCont) : nil
        var originalTTYPGID: pid_t = -1
        var transferredTTY = false
        defer {
            if transferredTTY, originalTTYPGID > 0 {
                _ = Darwin.tcsetpgrp(STDIN_FILENO, originalTTYPGID)
            }
            if watchTTYForeground {
                signal(SIGCONT, previousCont)
                buildRunReceivedCont = 0
                signal(SIGTTOU, previousTTOU)
                signal(SIGTTIN, previousTTIN)
            }
        }

        var childPID: pid_t = 0
        let spawnRC = executable.withCString { execCStr in
            cArgv.withUnsafeMutableBufferPointer { argvBuf in
                cEnvp.withUnsafeMutableBufferPointer { envpBuf in
                    posix_spawnp(&childPID, execCStr, &fileActions, &attr, argvBuf.baseAddress, envpBuf.baseAddress)
                }
            }
        }
        guard spawnRC == 0, childPID > 0 else {
            Darwin.close(exitWriteFD)
            return .spawnFailed(spawnRC)
        }

        let spawnedPID = childPID
        func transferForegroundIfOwned() {
            guard watchTTYForeground, !transferredTTY else { return }
            let myPGID = Darwin.getpgrp()
            let currentFG = Darwin.tcgetpgrp(STDIN_FILENO)
            guard currentFG > 0, currentFG == myPGID else { return }
            if Darwin.tcsetpgrp(STDIN_FILENO, spawnedPID) == 0 {
                originalTTYPGID = myPGID
                transferredTTY = true
                _ = Darwin.kill(-spawnedPID, SIGCONT)
            }
        }
        if shouldCancel?() != true {
            transferForegroundIfOwned()
        }
        let currentUID = getuid()
        let rootIdentity = inspectOwnedProcess(spawnedPID, uid: currentUID)?.identity
        var trackedDescendants = Set<TrackedProcess>()
        var signaledTermDescendants = Set<TrackedProcess>()
        var signaledKillDescendants = Set<TrackedProcess>()

        let exitBox = ExitBox()
        Thread.detachNewThread {
            var status: Int32 = 0
            while true {
                let reaped = Darwin.waitpid(spawnedPID, &status, 0)
                if reaped < 0, errno == EINTR {
                    continue
                }
                break
            }
            let decodedExit: Int32
            let termSignal: Int32?
            if (status & 0x7F) == 0 {
                decodedExit = (status >> 8) & 0xFF
                termSignal = nil
            } else {
                let sig = status & 0x7F
                decodedExit = 128 + sig
                termSignal = sig
            }
            exitBox.store(ReapedStatus(exitCode: decodedExit, terminatingSignal: termSignal))
            var doneByte: UInt8 = 1
            _ = Darwin.write(exitWriteFD, &doneByte, 1)
            Darwin.close(exitWriteFD)
        }

        enum TerminationTrigger {
            case timedOut
            case hostCancelled(String)
            case signalled(Int32)
        }

        var trigger: TerminationTrigger?
        var killEscalationDeadline: ContinuousClock.Instant?
        var escalatedToKill = false
        var pollLease = (leaseSession?.fd ?? -1) >= 0

        func signalTrackedDescendants(_ sig: Int32, forceAll: Bool = false) {
            collectTrackedDescendants(into: &trackedDescendants, root: rootIdentity, uid: currentUID)
            for descendant in trackedDescendants {
                if isolateProcessGroup, Darwin.getpgid(descendant.pid) == spawnedPID {
                    // Already signaled atomically via `kill(-spawnedPID, sig)` — never double-signal (P2-5)!
                    continue
                }
                if sig == SIGTERM, !forceAll, signaledTermDescendants.contains(descendant) {
                    continue
                }
                if sig == SIGKILL, !forceAll, signaledKillDescendants.contains(descendant) {
                    continue
                }
                guard isSameProcessAlive(descendant, uid: currentUID) else { continue }
                _ = Darwin.kill(descendant.pid, sig)
                if sig == SIGTERM {
                    signaledTermDescendants.insert(descendant)
                } else if sig == SIGKILL {
                    signaledKillDescendants.insert(descendant)
                }
            }
        }

        func signalTarget(_ sig: Int32) {
            // Snapshot descendants BEFORE signaling `spawnedPID` so grandchildren that
            // detached into another pgrp or nested `build run` pgrps are already tracked.
            collectTrackedDescendants(into: &trackedDescendants, root: rootIdentity, uid: currentUID)
            if isolateProcessGroup {
                _ = Darwin.kill(-spawnedPID, sig)
                // P2-5: Do NOT spray SIGTERM into child pgrps (such as nested `build run`) while
                // `-spawnedPID` is still alive and owns forwarding to its own child pgrp.
                // Escalated SIGKILL sweeps any surviving escaped descendants.
                if sig == SIGKILL {
                    signalTrackedDescendants(SIGKILL, forceAll: true)
                }
            } else {
                if let rootIdentity, isSameProcessAlive(rootIdentity, uid: currentUID) {
                    // Non-foreground TTY / inherited pgrp: NEVER signal a shared foreground process group!
                    _ = Darwin.kill(spawnedPID, sig)
                } else if rootIdentity == nil {
                    _ = Darwin.kill(spawnedPID, sig)
                }
                signalTrackedDescendants(sig, forceAll: sig == SIGKILL)
            }
        }

        func startTermination(_ reason: TerminationTrigger) {
            guard trigger == nil else { return }
            trigger = reason
            signalTarget(SIGTERM)
            killEscalationDeadline = ContinuousClock.now.advanced(by: .seconds(max(0.05, cancelGraceSeconds)))
        }

        // P1-2: When running without an isolated process group, periodically track live
        // descendants BEFORE cancellation arrives so a fast-exiting direct child cannot
        // orphan grandchildren out of the ancestry tree.
        let continuousDescendantTracking = !isolateProcessGroup
        var lastDescendantPrune = ContinuousClock.now

        if continuousDescendantTracking {
            collectTrackedDescendants(into: &trackedDescendants, root: rootIdentity, uid: currentUID)
        }

        while exitBox.load() == nil {
            if watchTTYForeground, buildRunReceivedCont != 0 {
                buildRunReceivedCont = 0
            }
            if pollLease, let session = leaseSession, session.hasPendingBytes {
                switch session.pollEventNonBlocking() {
                case .none:
                    break
                case let .cancelRequested(reason):
                    startTermination(.hostCancelled(reason))
                case .hostDisconnected:
                    pollLease = false
                }
            }
            if trigger == nil {
                if shouldCancel?() == true {
                    let sig = receivedSignal?() ?? SIGINT
                    startTermination(.signalled(sig))
                } else if let deadline, ContinuousClock.now >= deadline {
                    startTermination(.timedOut)
                } else {
                    transferForegroundIfOwned()
                    if continuousDescendantTracking {
                        collectTrackedDescendants(into: &trackedDescendants, root: rootIdentity, uid: currentUID)
                        if lastDescendantPrune.duration(to: .now) >= .milliseconds(250) {
                            trackedDescendants = trackedDescendants.filter { isSameProcessAlive($0, uid: currentUID) }
                            lastDescendantPrune = .now
                        }
                    }
                }
            } else {
                // Keep descendant snapshot fresh during termination; only signal directly when not
                // isolated (or once escalated to SIGKILL) so nested `build run` pgrps receive one SIGTERM.
                if isolateProcessGroup {
                    collectTrackedDescendants(into: &trackedDescendants, root: rootIdentity, uid: currentUID)
                } else {
                    signalTrackedDescendants(escalatedToKill ? SIGKILL : SIGTERM)
                }
                if !escalatedToKill, let escDeadline = killEscalationDeadline, ContinuousClock.now >= escDeadline {
                    escalatedToKill = true
                    signalTarget(SIGKILL)
                }
            }

            if exitBox.load() != nil { break }

            let currentPollIntervalMs: Int32 = if continuousDescendantTracking {
                20
            } else if watchTTYForeground, !transferredTTY {
                10
            } else {
                50
            }
            var pfds: [pollfd] = [pollfd(fd: exitReadFD, events: Int16(POLLIN), revents: 0)]
            if pollLease, let leaseFD = leaseSession?.fd, leaseFD >= 0 {
                pfds.append(pollfd(fd: leaseFD, events: Int16(POLLIN), revents: 0))
            }
            let rc = pfds.withUnsafeMutableBufferPointer { buf in
                Darwin.poll(buf.baseAddress, nfds_t(buf.count), currentPollIntervalMs)
            }
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc > 0, pfds.count > 1, (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                if let event = leaseSession?.pollEventNonBlocking() {
                    switch event {
                    case .none:
                        break
                    case let .cancelRequested(reason):
                        startTermination(.hostCancelled(reason))
                    case .hostDisconnected:
                        // Host exited without requesting cancel: stop polling socket and let build finish.
                        pollLease = false
                    }
                }
            }
        }

        // Wait until reaper thread has recorded exit status (guaranteed immediate once exitReadFD fired).
        var reapedStatus = exitBox.load()
        while reapedStatus == nil {
            var pfd = pollfd(fd: exitReadFD, events: Int16(POLLIN), revents: 0)
            _ = Darwin.poll(&pfd, 1, 50)
            reapedStatus = exitBox.load()
        }

        // P1-2: Promote termination if the direct child exited via signal/timeout, AND
        // unconditionally drain any surviving members in our isolated build process group
        // `-spawnedPID` regardless of script exit code (e.g. `trap "exit 1" INT` or
        // `trap "exit 0" INT` catching Ctrl-C while background grandchildren remain alive).
        var mustDrainIsolatedGroup = false
        if trigger == nil {
            let pgrpStillAlive = isolateProcessGroup && (Darwin.kill(-spawnedPID, 0) == 0 || errno != ESRCH)
            if shouldCancel?() == true {
                let sig = receivedSignal?() ?? SIGINT
                trigger = .signalled(sig)
            } else if let deadline, ContinuousClock.now >= deadline {
                trigger = .timedOut
            } else if let termSig = reapedStatus?.terminatingSignal,
                      termSig == SIGINT || termSig == SIGTERM || termSig == SIGHUP {
                trigger = .signalled(termSig)
            } else if transferredTTY,
                      let code = reapedStatus?.exitCode,
                      pgrpStillAlive,
                      code == 128 + SIGINT || code == 128 + SIGTERM || code == 128 + SIGHUP {
                // Foreground TTY child caught Ctrl-C and exited via WIFEXITED (including macOS
                // bash 3.2 exiting 129 during `wait` on SIGINT) while background grandchildren
                // remain alive in the isolated foreground pgrp `-spawnedPID`.
                if code == 128 + SIGTERM {
                    trigger = .signalled(SIGTERM)
                } else if code == 128 + SIGHUP, Darwin.tcgetpgrp(STDIN_FILENO) < 0 {
                    trigger = .signalled(SIGHUP)
                } else {
                    trigger = .signalled(SIGINT)
                }
            } else if continuousDescendantTracking || pgrpStillAlive,
                      let code = reapedStatus?.exitCode,
                      code == 128 + SIGINT || code == 128 + SIGTERM || code == 128 + SIGHUP,
                      pgrpStillAlive || !trackedDescendants.isEmpty {
                for _ in 0..<10 {
                    if shouldCancel?() == true { break }
                    usleep(5_000)
                }
                if shouldCancel?() == true {
                    let sig = receivedSignal?() ?? SIGINT
                    trigger = .signalled(sig)
                }
            }

            if trigger != nil {
                killEscalationDeadline = ContinuousClock.now.advanced(by: .seconds(max(0.05, cancelGraceSeconds)))
                if isolateProcessGroup {
                    _ = Darwin.kill(-spawnedPID, SIGTERM)
                } else {
                    signalTrackedDescendants(SIGTERM)
                }
            } else if pgrpStillAlive {
                // Script exited with a custom exit code (such as `trap "exit 1" INT` or
                // `trap "exit 0" INT`) while background children still occupy this build's
                // isolated process group. Stop and await them BEFORE releasing the lease
                // while preserving the script's own exit code.
                mustDrainIsolatedGroup = true
                killEscalationDeadline = ContinuousClock.now.advanced(by: .seconds(max(0.05, cancelGraceSeconds)))
                _ = Darwin.kill(-spawnedPID, SIGTERM)
            }
        }

        // P1-2 & P2-5: Wait for all cancelled/timed-out (or orphaned isolated-pgrp) descendants
        // to exit cleanly before restoring TTY foreground and releasing the Host lease.
        if trigger != nil || mustDrainIsolatedGroup {
            let hardDrainDeadline = ContinuousClock.now.advanced(
                by: .seconds(max(0.5, cancelGraceSeconds) + 2)
            )
            while ContinuousClock.now < hardDrainDeadline {
                collectTrackedDescendants(into: &trackedDescendants, root: rootIdentity, uid: currentUID)
                let stillAlive = trackedDescendants.filter { isSameProcessAlive($0, uid: currentUID) }
                let pgrpAlive = isolateProcessGroup && (Darwin.kill(-spawnedPID, 0) == 0 || errno != ESRCH)
                if stillAlive.isEmpty, !pgrpAlive {
                    break
                }
                if !escalatedToKill, let escDeadline = killEscalationDeadline, ContinuousClock.now >= escDeadline {
                    escalatedToKill = true
                    if isolateProcessGroup {
                        _ = Darwin.kill(-spawnedPID, SIGKILL)
                    }
                    signalTrackedDescendants(SIGKILL, forceAll: true)
                } else if !pgrpAlive {
                    // Once `-spawnedPID` itself (including any nested `build run`) has exited,
                    // any remaining tracked descendants are orphaned escaped-pgrp processes (e.g.
                    // direct `setsid()`) and must now receive SIGTERM/SIGKILL cleanly.
                    signalTrackedDescendants(escalatedToKill ? SIGKILL : SIGTERM)
                }
                usleep(20_000)
            }
            // Final SIGKILL sweep if anything remained alive at the hard drain deadline.
            let finalPgrpAlive = isolateProcessGroup && (Darwin.kill(-spawnedPID, 0) == 0 || errno != ESRCH)
            if finalPgrpAlive {
                _ = Darwin.kill(-spawnedPID, SIGKILL)
            }
            signalTrackedDescendants(SIGKILL, forceAll: true)
        }

        switch trigger {
        case .none:
            return .exited(reapedStatus?.exitCode ?? 1)
        case .timedOut:
            return .timedOut
        case let .hostCancelled(reason):
            return .hostCancelled(reason: reason)
        case let .signalled(sig):
            return .signalled(sig)
        }
    }
}

// MARK: - `ctrlx build status`

struct BuildStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show status of a specific build lease or the overall build queue"
    )

    @Argument(help: "Optional build lease UUID")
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
        abstract: "List running, queued, and recent completed build leases"
    )

    @Flag(name: .long, help: "Only show running and queued leases")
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

// MARK: - `ctrlx build cancel`

struct BuildCancelCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cancel",
        abstract: "Cancel a queued build slot or request cancellation of a running local build"
    )

    @Argument(help: "Build lease UUID")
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
            let state = job["state"]?.stringValue ?? ""
            let prefix = already
                ? "Already finished: "
                : (state == "running" ? "Cancellation requested: " : "Cancelled: ")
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

    @Option(name: .long, help: "Maximum concurrent build slots (1...CPU cores)")
    var maxParallel: Int?

    @Option(name: .long, help: "Recommended compiler threads per build: 'auto' or a positive integer")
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
        abstract: "Remove retained recent completed build lease records from Host memory"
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
        print("Cleared \(cleared) completed build lease(s).")
    }
}

// MARK: - Human Formatters (P2-1: No Raw Command Arguments)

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
        if let code = job["exit_code"]?.intValue {
            append("exit_code", "\(code)")
        }
        append("cancellation_reason", job["cancellation_reason"]?.stringValue)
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
