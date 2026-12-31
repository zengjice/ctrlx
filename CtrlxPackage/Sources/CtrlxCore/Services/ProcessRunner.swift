import Dependencies
import DependenciesMacros
import Foundation
#if os(macOS)
    import Darwin
#endif

/// Result of a process execution
public struct ProcessResult: Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data
    public let outputTruncated: Bool

    public var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    public var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }

    public var isSuccess: Bool {
        exitCode == 0
    }

    public init(
        exitCode: Int32,
        stdout: Data,
        stderr: Data,
        outputTruncated: Bool = false
    ) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.outputTruncated = outputTruncated
    }
}

/// Errors that can occur during process execution
public enum ProcessRunnerError: Error, LocalizedError {
    case executableNotFound(path: String)
    case executionFailed(exitCode: Int32, stderr: String)
    case timeout
    case invalidOutputLimit

    public var errorDescription: String? {
        switch self {
        case let .executableNotFound(path):
            return "Executable not found at path: \(path)"
        case let .executionFailed(exitCode, stderr):
            return "Process exited with code \(exitCode): \(stderr)"
        case .timeout:
            return "Process execution timed out"
        case .invalidOutputLimit:
            return "Process output limit must be positive"
        }
    }
}

/// A dependency for running external processes asynchronously.
///
/// Wraps `Process` execution so it can be controlled in tests.
/// Use `@Dependency(ProcessRunner.self)` to access it.
@DependencyClient
public struct ProcessRunner: Sendable {
    /// Optional root PIDs (e.g., tmux pane shell PIDs) for which `liveValue`'s
    /// fast native `/bin/ps -eo pid,ppid,comm` implementation resolves full
    /// `KERN_PROCARGS2` `argv[0]` names instead of scanning every system process.
    @TaskLocal public static var nativeProcessTreeRoots: Set<String>?
    /// Runs a command and returns the result.
    public var run: @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String]?,
        _ timeout: TimeInterval?
    ) async throws -> ProcessResult

    /// Runs the synchronous process launch through the caller's final input
    /// authorization. Setup and executor hops must happen before this boundary.
    public var runWithLaunch: @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String]?,
        _ timeout: TimeInterval?,
        _ launch: @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void
    ) async throws -> ProcessResult = { _, _, _, _, _ in
        throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Guarded process launch is not configured")
    }

    /// Prepares the subprocess (executable check, environment, pipes) before
    /// running `prepare` on `@MainActor`, which can perform a final live check
    /// and update `(arguments, timeout)` immediately before entering the
    /// synchronous `launch` closure with zero executor hops between them.
    public var runWithPreparedLaunch: @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String]?,
        _ timeout: TimeInterval?,
        _ prepare: @escaping @MainActor @Sendable () async throws -> (arguments: [String], timeout: TimeInterval?)?,
        _ launch: @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void
    ) async throws -> ProcessResult = { _, _, _, _, _, _ in
        throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Prepared guarded process launch is not configured")
    }

    /// Retains the most recent maximumBytes from each stream while draining the process.
    public var runBounded: @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String]?,
        _ timeout: TimeInterval?,
        _ maximumBytes: Int
    ) async throws -> ProcessResult = { _, _, _, _, _ in
        throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Bounded process execution is not configured")
    }

    /// Retains bounded output and stops the owned process group on task cancellation.
    public var runBoundedCancellable: @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String]?,
        _ timeout: TimeInterval?,
        _ maximumBytes: Int
    ) async throws -> ProcessResult = { _, _, _, _, _ in
        throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Cancellable bounded process execution is not configured")
    }

    /// Streams stdout chunks in exact arrival order without buffering stdout in memory,
    /// retains bounded stderr (`maximumStderrBytes`), and stops the owned process group on cancellation.
    public var runStreamingCancellable: @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String]?,
        _ timeout: TimeInterval?,
        _ maximumStderrBytes: Int,
        _ onStdoutChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> ProcessResult = { _, _, _, _, _, _ in
        throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Streaming process execution is not configured")
    }

    /// Cancelling the task stops the owned command and its subprocesses, then waits for exit.
    public var runCancellable: @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String]?,
        _ timeout: TimeInterval?
    ) async throws -> ProcessResult = { _, _, _, _ in
        throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Cancellable process execution is not configured")
    }

    /// Runs a command with the supplied bytes on stdin. Used to hand secrets to
    /// a local helper without placing them in its process arguments.
    public var runWithInput: @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String]?,
        _ timeout: TimeInterval?,
        _ input: Data
    ) async throws -> ProcessResult = { _, _, _, _, _ in
        throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Process input is not configured")
    }

    /// Metadata probes reproduce the target process's environment without
    /// inheriting a different account/provider from the Host app.
    public var runWithExactEnvironment: @Sendable (
        _ executable: String, _ arguments: [String], _ environment: [String: String],
        _ timeout: TimeInterval, _ maximumBytes: Int, _ input: Data?
    ) async throws -> ProcessResult = { _, _, _, _, _, _ in
        throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Exact-environment process execution is not configured")
    }
}

public extension ProcessRunner {
    init(
        run: @Sendable @escaping (String, [String], [String: String]?, TimeInterval?) async throws -> ProcessResult,
        runBounded: @Sendable @escaping (String, [String], [String: String]?, TimeInterval?, Int) async throws -> ProcessResult = { _, _, _, _, _ in
            throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Bounded process execution is not configured")
        },
        runBoundedCancellable: @Sendable @escaping (String, [String], [String: String]?, TimeInterval?, Int) async throws -> ProcessResult = { _, _, _, _, _ in
            throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Cancellable bounded process execution is not configured")
        },
        runStreamingCancellable: @Sendable @escaping (String, [String], [String: String]?, TimeInterval?, Int, @escaping @Sendable (Data) -> Void) async throws -> ProcessResult = { _, _, _, _, _, _ in
            throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Streaming process execution is not configured")
        },
        runWithInput: @Sendable @escaping (String, [String], [String: String]?, TimeInterval?, Data) async throws -> ProcessResult = { _, _, _, _, _ in
            throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Process input is not configured")
        }
    ) {
        self.init(run: run, runWithLaunch: { _, _, _, _, _ in
            throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Guarded process launch is not configured")
        }, runWithPreparedLaunch: { _, _, _, _, _, _ in
            throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Prepared guarded process launch is not configured")
        }, runBounded: runBounded, runBoundedCancellable: runBoundedCancellable, runStreamingCancellable: runStreamingCancellable, runCancellable: run, runWithInput: runWithInput, runWithExactEnvironment: { _, _, _, _, _, _ in
            throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "Exact-environment process execution is not configured")
        })
    }
}

// MARK: - PATH helpers

public extension ProcessRunner {
    /// The PATH to use for a subprocess: the resolved login-shell PATH when
    /// available, else the inherited PATH with common install dirs prepended
    /// (so the most common CLIs still resolve if shell resolution failed).
    static func effectivePath(resolved: String?, inherited: String?) -> String {
        if let resolved, !resolved.isEmpty {
            return resolved
        }
        let commonDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            NSString(string: "~/.local/bin").expandingTildeInPath,
            NSString(string: "~/.npm-global/bin").expandingTildeInPath,
        ]
        let inheritedParts = (inherited ?? "").split(separator: ":").map(String.init)
        let existing = Set(inheritedParts)
        let prefix = commonDirs.filter { !existing.contains($0) }
        return (prefix + inheritedParts).joined(separator: ":")
    }
}

// MARK: - Convenience

public extension ProcessRunner {
    /// Runs a command and throws if it fails.
    func runOrThrow(
        executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> ProcessResult {
        let result = try await run(executable, arguments, environment, timeout)

        if !result.isSuccess {
            throw ProcessRunnerError.executionFailed(
                exitCode: result.exitCode,
                stderr: result.stderrString
            )
        }

        return result
    }
}

// MARK: - DependencyKey

extension ProcessRunner: DependencyKey {
    public static var previewValue: ProcessRunner {
        ProcessRunner(
            run: { _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        )
    }

    public static var liveValue: ProcessRunner {
        #if os(macOS)
            return ProcessRunner(
                run: { executable, arguments, environment, timeout in
                    if
                        executable == "/bin/ps",
                        arguments == ["-eo", "pid,ppid,comm"],
                        environment == nil {
                        if let roots = nativeProcessTreeRoots {
                            if let output = try await readNativeProcessTreeOutput(resolveFullNameForRoots: roots) {
                                return ProcessResult(exitCode: 0, stdout: output, stderr: Data())
                            }
                        } else {
                            try Task.checkCancellation()
                            if
                                let fast = await Task.detached(priority: .userInitiated, operation: {
                                    DarwinProcessTable.psOutput()
                                }).value {
                                return ProcessResult(exitCode: 0, stdout: fast, stderr: Data())
                            }
                        }
                    }
                    return try await execute(executable, arguments, environment, timeout, maximumBytes: nil)
                },
                runWithLaunch: { executable, arguments, environment, timeout, launch in
                    try await execute(executable, arguments, environment, timeout, maximumBytes: nil, launch: launch)
                },
                runWithPreparedLaunch: { executable, arguments, environment, timeout, prepare, launch in
                    try await execute(executable, arguments, environment, timeout, maximumBytes: nil, prepare: prepare, launch: launch)
                },
                runBounded: { executable, arguments, environment, timeout, maximumBytes in
                    guard maximumBytes > 0 else { throw ProcessRunnerError.invalidOutputLimit }
                    return try await execute(executable, arguments, environment, timeout, maximumBytes: maximumBytes)
                },
                runBoundedCancellable: { executable, arguments, environment, timeout, maximumBytes in
                    guard maximumBytes > 0 else { throw ProcessRunnerError.invalidOutputLimit }
                    return try await execute(executable, arguments, environment, timeout, maximumBytes: maximumBytes, cancelOnTaskCancellation: true)
                },
                runStreamingCancellable: { executable, arguments, environment, timeout, maximumStderrBytes, onStdoutChunk in
                    guard maximumStderrBytes > 0 else { throw ProcessRunnerError.invalidOutputLimit }
                    return try await execute(
                        executable,
                        arguments,
                        environment,
                        timeout,
                        maximumBytes: maximumStderrBytes,
                        cancelOnTaskCancellation: true,
                        onStdoutChunk: onStdoutChunk
                    )
                },
                runCancellable: { executable, arguments, environment, timeout in
                    try await execute(executable, arguments, environment, timeout, maximumBytes: nil, cancelOnTaskCancellation: true)
                },
                runWithInput: { executable, arguments, environment, timeout, input in
                    try await execute(executable, arguments, environment, timeout, maximumBytes: nil, input: input)
                },
                runWithExactEnvironment: { executable, arguments, environment, timeout, maximumBytes, input in
                    guard maximumBytes > 0 else { throw ProcessRunnerError.invalidOutputLimit }
                    return try await execute(executable, arguments, environment, timeout, maximumBytes: maximumBytes, cancelOnTaskCancellation: true, input: input, inheritEnvironment: false)
                }
            )
        #else
            // `Process` (NSTask) is macOS-only. `ProcessRunner` is only invoked on
            // macOS (plugin cores, tmux, installers); it is never used on iOS, so the
            // live value fails loudly if (unexpectedly) called there.
            return ProcessRunner(
                run: { executable, _, _, _ in
                    throw ProcessRunnerError.executableNotFound(path: executable)
                },
                runBounded: { executable, _, _, _, _ in
                    throw ProcessRunnerError.executableNotFound(path: executable)
                },
                runStreamingCancellable: { executable, _, _, _, _, _ in
                    throw ProcessRunnerError.executableNotFound(path: executable)
                }
            )
        #endif
    }

    #if os(macOS)
        @MainActor
        private static func runPreparedLaunch(
            process: Process,
            currentTimeout: TimeInterval?,
            prepare: (@MainActor @Sendable () async throws -> (arguments: [String], timeout: TimeInterval?)?)?,
            launch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)?
        ) async throws -> TimeInterval? {
            var effectiveTimeout = currentTimeout
            if let prepare, let updated = try await prepare() {
                process.arguments = updated.arguments
                effectiveTimeout = updated.timeout
            }
            if let launch {
                try launch { try process.run() }
            } else {
                try process.run()
            }
            return effectiveTimeout
        }

        private static func execute(
            _ executable: String, _ arguments: [String], _ environment: [String: String]?,
            _ timeout: TimeInterval?, maximumBytes: Int?, cancelOnTaskCancellation: Bool = false,
            input: Data? = nil,
            prepare: (@MainActor @Sendable () async throws -> (arguments: [String], timeout: TimeInterval?)?)? = nil,
            launch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil,
            inheritEnvironment: Bool = true,
            onStdoutChunk: (@Sendable (Data) -> Void)? = nil
        ) async throws -> ProcessResult {
            if cancelOnTaskCancellation {
                try Task.checkCancellation()
            }
            // Verify executable exists
            guard FileManager.default.isExecutableFile(atPath: executable) else {
                throw ProcessRunnerError.executableNotFound(path: executable)
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            // Set up environment. A GUI app inherits launchd's minimal PATH,
            // so inject the user's real login-shell PATH (resolved once,
            // cached) before the caller's overrides — otherwise `/usr/bin/env
            // <cmd>` can't find CLIs in ~/.local/bin, Homebrew, mise/nvm, etc.
            @Dependency(LoginShellPath.self) var loginShellPath
            var env = inheritEnvironment ? ProcessInfo.processInfo.environment : [:]
            if inheritEnvironment {
                env["PATH"] = effectivePath(resolved: loginShellPath.resolve(), inherited: env["PATH"])
            }
            if let additionalEnv = environment {
                for (key, value) in additionalEnv {
                    env[key] = value
                }
            }
            process.environment = env

            // Set up pipes for stdout and stderr
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            let inputPipe = input.map { _ in Pipe() }
            if let inputPipe {
                process.standardInput = inputPipe
            }

            // Launch before entering the continuation so that ObjC exceptions
            // from NSTask (e.g. invalid launch path, already-launched task) are
            // caught by Swift's do/try/catch instead of crashing with SIGABRT.
            let outputCollector = OutputCollector(maximumBytes: maximumBytes, onStdoutChunk: onStdoutChunk)

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                outputCollector.collectStdout(from: handle)
            }

            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                outputCollector.collectStderr(from: handle)
            }

            let effectiveTimeout: TimeInterval?
            do {
                if prepare != nil || launch != nil {
                    effectiveTimeout = try await runPreparedLaunch(
                        process: process,
                        currentTimeout: timeout,
                        prepare: prepare,
                        launch: launch
                    )
                } else {
                    try process.run()
                    effectiveTimeout = timeout
                }
            } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                throw error
            }

            if let input, let inputPipe {
                do {
                    try inputPipe.fileHandleForWriting.write(contentsOf: input)
                    try inputPipe.fileHandleForWriting.close()
                } catch {
                    process.terminate()
                    throw error
                }
            }

            // Set up timeout if specified.
            // Reads `\.continuousClock` from the surrounding dependency context
            // so a `TestClock` injected via `withDependencies` can drive timeout
            // behaviour deterministically without burning wall-clock seconds.
            // Read-and-capture must happen here, OUTSIDE the `Task`. Unstructured
            // tasks don't propagate `DependencyValues` task-locals, so reading
            // `@Dependency` inside the `Task` body would silently fall back to
            // the live clock. Any future dependency this closure needs must be
            // captured the same way (or routed through `withEscapedDependencies`).
            let timeoutTask: Task<Void, Never>?
            if let effectiveTimeout {
                @Dependency(\.continuousClock) var clock
                timeoutTask = Task { [clock, outputCollector] in
                    try? await clock.sleep(for: .seconds(effectiveTimeout))
                    if process.isRunning {
                        // Record that the kill was a timeout so the caller
                        // gets `.timeout`, not a generic non-zero failure.
                        outputCollector.markTimedOut()
                        process.terminate()
                    }
                }
            } else {
                timeoutTask = nil
            }

            let result: ProcessResult = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    process.terminationHandler = { [outputCollector, timeoutTask] _ in
                        // Cancel the timeout sleep eagerly so it doesn't sit on a
                        // virtual deadline after the process has already exited.
                        timeoutTask?.cancel()

                        // Clean up handlers
                        stdoutPipe.fileHandleForReading.readabilityHandler = nil
                        stderrPipe.fileHandleForReading.readabilityHandler = nil

                        // Serialize the final drain with in-flight callbacks,
                        // including data already read but not yet appended.
                        outputCollector.collectStdout(from: stdoutPipe.fileHandleForReading, toEnd: true)
                        outputCollector.collectStderr(from: stderrPipe.fileHandleForReading, toEnd: true)

                        // A timed-out process was killed by us, so its non-zero
                        // termination status is meaningless — surface `.timeout`
                        // so callers can distinguish it from a real failure.
                        if outputCollector.timedOut {
                            continuation.resume(throwing: ProcessRunnerError.timeout)
                            return
                        }

                        let result = ProcessResult(
                            exitCode: process.terminationStatus,
                            stdout: outputCollector.stdout,
                            stderr: outputCollector.stderr,
                            outputTruncated: outputCollector.outputTruncated
                        )
                        continuation.resume(returning: result)
                    }
                }
            } onCancel: {
                guard cancelOnTaskCancellation, process.isRunning else { return }
                let pid = process.processIdentifier
                // Foundation launches a private process group; stop xcrun children too.
                if getpgid(pid) == pid {
                    kill(-pid, SIGKILL)
                } else {
                    process.terminate()
                }
            }
            if cancelOnTaskCancellation {
                try Task.checkCancellation()
            }
            return result
        }
    #endif
}

#if os(macOS)
    /// Thread-safe output collector for process output
    final private class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private let stdoutLock = NSLock()
        private let stderrLock = NSLock()
        private var _stdout = Data()
        private var _stderr = Data()
        private var _timedOut = false
        private let maximumBytes: Int?
        private let onStdoutChunk: (@Sendable (Data) -> Void)?
        private var stdoutTruncated = false
        private var stderrTruncated = false

        package init(maximumBytes: Int?, onStdoutChunk: (@Sendable (Data) -> Void)? = nil) {
            self.maximumBytes = maximumBytes
            self.onStdoutChunk = onStdoutChunk
        }

        package var outputTruncated: Bool {
            stdoutLock.withLock { stdoutTruncated } || stderrLock.withLock { stderrTruncated }
        }

        package var stdout: Data {
            stdoutLock.withLock { _stdout }
        }

        package var stderr: Data {
            stderrLock.withLock { _stderr }
        }

        /// Set when the timeout task terminated the process, so the termination
        /// handler can distinguish a timeout from a genuine non-zero exit.
        package var timedOut: Bool {
            lock.withLock { _timedOut }
        }

        package func collectStdout(from handle: FileHandle, toEnd: Bool = false) {
            stdoutLock.withLock {
                if let onStdoutChunk {
                    repeat {
                        let chunk = toEnd ? handle.readData(ofLength: 64 * 1_024) : handle.availableData
                        guard !chunk.isEmpty else { return }
                        onStdoutChunk(chunk)
                    } while toEnd
                    return
                }
                collect(from: handle, toEnd: toEnd, into: &_stdout, truncated: &stdoutTruncated)
            }
        }

        package func collectStderr(from handle: FileHandle, toEnd: Bool = false) {
            stderrLock.withLock {
                collect(from: handle, toEnd: toEnd, into: &_stderr, truncated: &stderrTruncated)
            }
        }

        private func collect(
            from handle: FileHandle,
            toEnd: Bool,
            into output: inout Data,
            truncated: inout Bool
        ) {
            guard let maximumBytes else {
                output.append(toEnd ? handle.readDataToEndOfFile() : handle.availableData)
                return
            }
            repeat {
                let chunk = toEnd ? handle.readData(ofLength: 64 * 1_024) : handle.availableData
                guard !chunk.isEmpty else { return }
                output.append(chunk)
                if output.count > maximumBytes {
                    output = Data(output.suffix(maximumBytes))
                    truncated = true
                }
            } while toEnd
        }

        package func markTimedOut() {
            lock.withLock { _timedOut = true }
        }
    }

    /// Fast in-process equivalent of `/bin/ps -eo pid,ppid,comm` backed by
    /// Darwin `sysctl(KERN_PROC_ALL)`. Used when callers do not supply explicit
    /// `ProcessRunner.nativeProcessTreeRoots`; avoids spawning `/bin/ps` while
    /// preserving `argv[0]` / `process.title` fidelity via `KERN_PROCARGS2` for
    /// terminal/tmux-attached process subtrees.
    package enum DarwinProcessTable {
        package static func psOutput() -> Data? {
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
            var procs: [kinfo_proc] = []
            var actualCount = 0

            for _ in 0..<3 {
                var size = 0
                guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
                let stride = MemoryLayout<kinfo_proc>.stride
                let capacity = (size / stride) + 64
                procs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
                var actualSize = capacity * stride
                if sysctl(&mib, 4, &procs, &actualSize, nil, 0) == 0 {
                    actualCount = actualSize / stride
                    break
                }
                if errno != ENOMEM {
                    return nil
                }
            }
            guard actualCount > 0 else { return nil }

            struct Entry {
                let pid: Int32
                let ppid: Int32
                let uid: uid_t
                let hasTTY: Bool
                let pcomm: String
            }

            var entries: [Entry] = []
            entries.reserveCapacity(actualCount)
            var childrenOf: [Int32: [Int32]] = [:]
            childrenOf.reserveCapacity(actualCount)
            var rootPIDs: [Int32] = []
            rootPIDs.reserveCapacity(128)

            for i in 0..<actualCount {
                let pid = procs[i].kp_proc.p_pid
                let ppid = procs[i].kp_eproc.e_ppid
                let uid = procs[i].kp_eproc.e_ucred.cr_uid
                let hasTTY = procs[i].kp_eproc.e_tdev != -1
                let pcomm = withUnsafeBytes(of: procs[i].kp_proc.p_comm) { raw -> String in
                    let bytes = raw.prefix { $0 != 0 }
                    // Preserve readable process text when the OS returns malformed UTF-8.
                    // swiftlint:disable:next optional_data_string_conversion
                    return String(decoding: bytes, as: UTF8.self)
                }
                entries.append(Entry(pid: pid, ppid: ppid, uid: uid, hasTTY: hasTTY, pcomm: pcomm))
                childrenOf[ppid, default: []].append(pid)
                if hasTTY || pcomm == "tmux" || pcomm.hasPrefix("tmux:") {
                    rootPIDs.append(pid)
                }
            }

            // Mark every process attached to a TTY or descended from a TTY/tmux
            // process (including children that called `setsid()`). Only those
            // same-UID PIDs need `KERN_PROCARGS2` to resolve `argv[0]` / Node
            // `process.title` overrides such as `pi` or `claude`.
            var resolveArgv0: Set<Int32> = []
            resolveArgv0.reserveCapacity(rootPIDs.count * 2)
            var stack = rootPIDs
            while let pid = stack.popLast() {
                guard resolveArgv0.insert(pid).inserted else { continue }
                if let children = childrenOf[pid] {
                    stack.append(contentsOf: children)
                }
            }

            // Only resolve `KERN_PROCARGS2` for same-UID TTY/tmux-subtree processes
            // whose kernel `p_comm` can differ from `argv[0]` / `process.title`
            // (interpreters/runtimes such as `node`/`bun`/`MainThread`, `/bin/sh`
            // running as `bash`, versioned native binaries such as Claude Code's
            // `versions/2.1.x`, or `p_comm` truncated at MAXCOMLEN-1 = 15 bytes).
            let mayOverrideArgv0: Set = [
                "node", "bun", "deno", "python", "python3", "ruby", "perl",
                "env", "bash", "sh", "MainThread", "Electron",
            ]
            let myUID = getuid()
            var output = "  PID  PPID COMM\n"
            output.reserveCapacity(actualCount * 28)
            for entry in entries {
                var comm = entry.pcomm
                if
                    entry.uid == myUID,
                    resolveArgv0.contains(entry.pid),
                    entry.pcomm.utf8.count >= 15
                    || mayOverrideArgv0.contains(entry.pcomm)
                    || isVersionedBinaryName(entry.pcomm),
                    let resolved = ProcessRunner.readProcessArgv0(entry.pid) {
                    comm = resolved
                }
                if comm.isEmpty {
                    comm = "-"
                }
                output += "\(entry.pid) \(entry.ppid) \(comm)\n"
            }
            return Data(output.utf8)
        }

        private static func isVersionedBinaryName(_ name: String) -> Bool {
            guard let first = name.utf8.first else { return false }
            if first >= 0x30, first <= 0x39 {
                return true
            }
            if first == 0x76 || first == 0x56, name.utf8.count >= 2 {
                let second = name.utf8[name.utf8.index(after: name.utf8.startIndex)]
                return second >= 0x30 && second <= 0x39
            }
            return false
        }
    }

    extension ProcessRunner {
        package enum NativeProcessShortInfo: Sendable {
            case info(ppid: pid_t, shortComm: String)
            case exited
            case failed(Int32)
        }

        package struct NativeProcessTreeSyscalls: Sendable {
            package let listAllPIDs: @Sendable () -> (pids: [pid_t], truncated: Bool)?
            package let shortInfo: @Sendable (_ pid: pid_t) -> NativeProcessShortInfo
            package let isLiveOwnedProcess: @Sendable (_ pid: pid_t) -> Bool
            package let argv0: @Sendable (_ pid: pid_t) -> String?

            package static let live = Self(
                listAllPIDs: {
                    let estimated = proc_listallpids(nil, 0)
                    guard estimated > 0 else { return nil }
                    var pids = [pid_t](repeating: 0, count: max(Int(estimated) * 2, 2_048))
                    var count: Int32 = 0
                    for _ in 0..<3 {
                        count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
                        if count <= 0 {
                            return nil
                        }
                        if Int(count) < pids.count {
                            return (Array(pids.prefix(Int(count))), false)
                        }
                        pids = [pid_t](repeating: 0, count: pids.count * 2)
                    }
                    return (Array(pids.prefix(min(Int(count), pids.count))), true)
                },
                shortInfo: { pid in
                    var info = proc_bsdshortinfo()
                    let size = Int32(MemoryLayout<proc_bsdshortinfo>.stride)
                    errno = 0
                    let readBytes = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size)
                    guard readBytes == size else {
                        let code = errno
                        // XNU returns `ESRCH` for both exited processes and unreaped `<defunct>` zombies.
                        return code == ESRCH ? .exited : .failed(code)
                    }
                    let shortComm = withUnsafeBytes(of: info.pbsi_comm) { buffer -> String in
                        let bytes = buffer.bindMemory(to: UInt8.self)
                        let length = bytes.firstIndex(of: 0) ?? bytes.count
                        // Preserve readable process text when the OS returns malformed UTF-8.
                        // swiftlint:disable:next optional_data_string_conversion
                        return String(decoding: bytes.prefix(length), as: UTF8.self)
                    }
                    return .info(ppid: pid_t(info.pbsi_ppid), shortComm: shortComm)
                },
                isLiveOwnedProcess: { pid in
                    // `kill(pid, 0)` returns 0 only for processes owned by the current user;
                    // other users' processes fail with EPERM and exited processes fail with ESRCH.
                    kill(pid, 0) == 0
                },
                argv0: { pid in
                    ProcessRunner.readProcessArgv0(pid)
                }
            )
        }

        @concurrent
        package static func readNativeProcessTreeOutput(
            resolveFullNameForRoots: Set<String>?,
            syscalls: NativeProcessTreeSyscalls = .live
        ) async throws -> Data? {
            try Task.checkCancellation()
            guard let listed = syscalls.listAllPIDs(), !listed.truncated else { return nil }
            struct RawProcess {
                let pid: pid_t
                let ppid: pid_t
                let shortComm: String
            }
            var raw: [RawProcess] = []
            raw.reserveCapacity(listed.pids.count)
            var seenPIDs: Set<pid_t> = []
            seenPIDs.reserveCapacity(listed.pids.count)
            var childrenOf: [pid_t: [pid_t]] = [:]
            var parentOf: [pid_t: pid_t] = [:]
            for pid in listed.pids {
                guard pid > 0 else { continue }
                switch syscalls.shortInfo(pid) {
                case let .info(ppid, shortComm):
                    raw.append(RawProcess(pid: pid, ppid: ppid, shortComm: shortComm))
                    seenPIDs.insert(pid)
                    childrenOf[ppid, default: []].append(pid)
                    parentOf[pid] = ppid
                case .exited:
                    continue
                case .failed:
                    // If a same-user non-zombie process is still alive yet `proc_pidinfo` failed,
                    // reject the partial snapshot so callers fall back to `/bin/ps`
                    // instead of treating a live Agent as exited.
                    if syscalls.isLiveOwnedProcess(pid) {
                        return nil
                    }
                    continue
                }
            }
            guard !raw.isEmpty else { return nil }

            let pidsNeedingArgv0: Set<pid_t>?
            if let roots = resolveFullNameForRoots {
                var needed: Set<pid_t> = []
                var stack: [pid_t] = []
                for root in roots {
                    guard let rootPID = pid_t(root), rootPID > 0 else { continue }
                    if !seenPIDs.contains(rootPID) {
                        switch syscalls.shortInfo(rootPID) {
                        case .exited:
                            continue
                        case .info:
                            return nil
                        case .failed:
                            if syscalls.isLiveOwnedProcess(rootPID) {
                                return nil
                            }
                            continue
                        }
                    }
                    if needed.insert(rootPID).inserted {
                        stack.append(rootPID)
                    }
                    if let parent = parentOf[rootPID], parent > 0 {
                        needed.insert(parent)
                    }
                }
                while let current = stack.popLast() {
                    for child in childrenOf[current] ?? [] where needed.insert(child).inserted {
                        stack.append(child)
                    }
                }
                pidsNeedingArgv0 = needed
            } else {
                pidsNeedingArgv0 = nil
            }

            var output = "PID PPID COMM\n"
            output.reserveCapacity(raw.count * 24)
            for item in raw {
                try Task.checkCancellation()
                let resolved: String
                if
                    pidsNeedingArgv0 == nil || pidsNeedingArgv0?.contains(item.pid) == true,
                    let argv0 = syscalls.argv0(item.pid), !argv0.isEmpty {
                    let lastToken = argv0.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? argv0
                    resolved = lastToken
                } else {
                    resolved = item.shortComm
                }
                let basename = resolved.split(separator: "/").last.map(String.init) ?? resolved
                guard !basename.isEmpty else { continue }
                output += "\(item.pid) \(item.ppid) \(basename)\n"
            }
            return Data(output.utf8)
        }

        package static func readProcessArgv0(_ pid: pid_t) -> String? {
            var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 4, size <= 2 * 1_024 * 1_024 else {
                return nil
            }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0, size > 4 else {
                return nil
            }
            // KERN_PROCARGS2 layout: int32 argc, exec_path\0, NUL padding, argv[0]\0
            var index = 4
            while index < size, buffer[index] != 0 {
                index += 1
            }
            while index < size, buffer[index] == 0 {
                index += 1
            }
            let start = index
            while index < size, buffer[index] != 0 {
                index += 1
            }
            guard index > start else { return nil }
            // Never allow control-character line breaks in argv[0] to inject fake rows.
            for byte in buffer[start..<index] where byte == 0x0A || byte == 0x0D {
                return nil
            }
            // Preserve readable process text when the OS returns malformed UTF-8.
            // swiftlint:disable:next optional_data_string_conversion
            let raw = String(decoding: buffer[start..<index], as: UTF8.self)
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : raw
        }
    }
#endif
