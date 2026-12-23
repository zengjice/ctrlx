import CtrlxVaultProtocol
import Darwin
import Dependencies
import Dispatch
import Foundation

/// Spawns an interactive child in the caller's foreground process group via
/// `posix_spawn` (without `POSIX_SPAWN_SETPGROUP`) so interactive TUIs inherit
/// controlling-terminal read access instead of stopping with `SIGTTIN`.
/// Signal forwarding uses GCD `DispatchSourceSignal` (100% async-signal-safe,
/// no locks inside C signal handlers).
public enum ForegroundProcessLauncher {
    private static func isExecutableRegularFile(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && access(path, X_OK) == 0
    }

    /// Resolves `command` against `environment["PATH"]` when it contains no `/`
    /// so missing bare commands fail cleanly BEFORE `posix_spawn` and BEFORE
    /// `onSpawned` / `ready` fires (instead of spawning `/usr/bin/env` and
    /// later exiting 127).
    public static func resolveExecutablePath(command: String, environment: [String: String]) throws -> String {
        guard !command.isEmpty else {
            throw VaultError.processFailure("Failed to launch empty command.")
        }
        if command.contains("/") {
            guard isExecutableRegularFile(command) else {
                throw VaultError.processFailure("Failed to launch '\(command)': executable not found or not executable.")
            }
            return command
        }
        let pathValue = environment["PATH"] ?? "/usr/bin:/bin"
        for segment in pathValue.split(separator: ":", omittingEmptySubsequences: false) {
            let dir = segment.isEmpty ? "." : String(segment)
            let candidate = dir == "."
                ? command
                : (dir.hasSuffix("/") ? dir + command : dir + "/" + command)
            if isExecutableRegularFile(candidate) {
                return candidate
            }
        }
        throw VaultError.processFailure("Failed to launch '\(command)': executable not found in PATH.")
    }

    /// Validates known CtrlX native launcher wrappers (`python3 [-I] …/native_chat.py launch <innerExe> ...`)
    /// BEFORE `posix_spawn` in the child's actual `PATH` (`R49`) so a missing
    /// inner Codex executable never reports `attached` / `ready` solely because
    /// `/usr/bin/python3` itself spawned.
    private static func validateWrappedLauncherTarget(
        command: String,
        arguments: [String],
        environment: [String: String]
    ) throws {
        let baseName = URL(fileURLWithPath: command).lastPathComponent.lowercased()
        guard baseName == "python3" || baseName.hasPrefix("python3.") else { return }
        var idx = 0
        while idx < arguments.count, arguments[idx].hasPrefix("-") {
            idx += 1
        }
        guard idx + 2 < arguments.count else { return }
        let scriptPath = arguments[idx]
        let subcommand = arguments[idx + 1]
        let innerCommand = arguments[idx + 2]
        guard URL(fileURLWithPath: scriptPath).lastPathComponent == "native_chat.py",
              subcommand == "launch" else {
            return
        }
        guard FileManager.default.isReadableFile(atPath: scriptPath) else {
            throw VaultError.processFailure("Failed to launch Codex native chat launcher: '\(scriptPath)' was not found.")
        }
        _ = try resolveExecutablePath(command: innerCommand, environment: environment)
    }

    public static func runAndWait(
        command: String,
        arguments: [String],
        environment: [String: String],
        redirectStdoutToStderr: Bool = false,
        beforeSpawn: (@Sendable () throws -> Void)? = nil,
        onSpawned: (@Sendable (pid_t) throws -> Void)? = nil
    ) async throws -> Int32 {
        let executablePath = try resolveExecutablePath(command: command, environment: environment)
        try validateWrappedLauncherTarget(command: command, arguments: arguments, environment: environment)
        let argvStrings = [command] + arguments

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw VaultError.processFailure("posix_spawn_file_actions_init failed.")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        if redirectStdoutToStderr {
            posix_spawn_file_actions_adddup2(&fileActions, STDERR_FILENO, STDOUT_FILENO)
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw VaultError.processFailure("posix_spawnattr_init failed.")
        }
        defer { posix_spawnattr_destroy(&attr) }

        // Ensure child always starts with default dispositions AND an empty
        // signal mask so blocked signals on Swift/GCD worker threads never
        // prevent the child from receiving SIGTERM/SIGINT/SIGHUP/SIGWINCH.
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGINT)
        sigaddset(&defaultSignals, SIGTERM)
        sigaddset(&defaultSignals, SIGHUP)
        sigaddset(&defaultSignals, SIGWINCH)
        sigaddset(&defaultSignals, SIGPIPE)
        posix_spawnattr_setsigdefault(&attr, &defaultSignals)

        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)

        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        try beforeSpawn?()

        var cArgv = argvStrings.map { strdup($0) }
        cArgv.append(nil)
        defer {
            for ptr in cArgv where ptr != nil {
                free(ptr)
            }
        }

        var cEnvp = environment.map { strdup("\($0.key)=\($0.value)") }
        cEnvp.append(nil)
        defer {
            for ptr in cEnvp where ptr != nil {
                free(ptr)
            }
        }

        var childPID: pid_t = 0
        let spawnStatus = executablePath.withCString { execCStr in
            posix_spawn(&childPID, execCStr, &fileActions, &attr, &cArgv, &cEnvp)
        }
        guard spawnStatus == 0 else {
            throw VaultError.processFailure(
                "Failed to launch '\(command)': \(String(cString: strerror(spawnStatus)))."
            )
        }

        do {
            try onSpawned?(childPID)
        } catch {
            // If the caller's post-spawn handshake aborted (e.g. Host timed out
            // or cancelled while Touch ID was pending), immediately terminate
            // and reap the child so no duplicate orphan instance survives.
            _ = kill(childPID, SIGTERM)
            _ = await waitForChildExit(pid: childPID)
            throw error
        }

        let inForegroundTTY = isatty(STDIN_FILENO) != 0 && tcgetpgrp(STDIN_FILENO) == getpgrp()
        let forwarder = DispatchSignalForwarder(
            childPID: childPID,
            forwardInterruptToChild: !inForegroundTTY
        )
        defer { forwarder.stop() }

        return await waitForChildExit(pid: childPID)
    }

    private static func waitForChildExit(pid: pid_t) async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var status: Int32 = 0
                while true {
                    let result = waitpid(pid, &status, 0)
                    if result < 0 && errno == EINTR {
                        continue
                    }
                    break
                }
                let exitCode: Int32
                let signalNum = status & 0x7F
                if signalNum == 0 {
                    exitCode = (status >> 8) & 0xFF
                } else if signalNum != 0x7F {
                    exitCode = 128 + signalNum
                } else {
                    exitCode = 1
                }
                continuation.resume(returning: exitCode)
            }
        }
    }
}

/// Async-signal-safe signal forwarder backed by GCD `DispatchSourceSignal`.
/// Never touches Swift locks or heap allocations inside a POSIX signal handler.
private final class DispatchSignalForwarder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.gravtice.ctrlx.vault.signals")
    private var sources: [DispatchSourceSignal] = []
    private var previousHandlers: [Int32: (@convention(c) (Int32) -> Void)?] = [:]

    init(childPID: pid_t, forwardInterruptToChild: Bool) {
        let handledSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP, SIGWINCH]
        for sig in handledSignals {
            let prev = signal(sig, SIG_IGN)
            previousHandlers[sig] = prev
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler {
                if sig == SIGINT && !forwardInterruptToChild {
                    // Kernel already delivered TTY Ctrl-C to the shared foreground process group.
                    return
                }
                if childPID > 0 {
                    _ = kill(childPID, sig)
                }
            }
            source.resume()
            sources.append(source)
        }
    }

    func stop() {
        for source in sources {
            source.cancel()
        }
        sources.removeAll()
        queue.sync { }
        for (sig, prev) in previousHandlers {
            if let prev {
                _ = signal(sig, prev)
            } else {
                _ = signal(sig, SIG_DFL)
            }
        }
        previousHandlers.removeAll()
    }
}

/// Supervises a single child Agent invocation behind `EphemeralSecretProxy`.
/// Handles Key-Origin Binding verification (`expectURL == allowedBaseUrl`),
/// `__CTRLX_VAULT_BASE_URL__` argument substitution, environment scrubbing,
/// signal forwarding, and fast `< 200ms` proxy teardown on child exit.
public struct VaultProcessSupervisor: Sendable {
    public struct ProxyLaunchRequest: Sendable, Equatable {
        public let pluginID: String
        public let providerID: String
        public let expectURL: String
        public let envKey: String
        public let baseURLEnvKey: String?
        public let unsetKeys: [String]
        public let targetCommand: String
        public let targetArguments: [String]
        public let allowLoopbackHTTPForTesting: Bool

        public init(
            pluginID: String,
            providerID: String,
            expectURL: String,
            envKey: String,
            baseURLEnvKey: String? = nil,
            unsetKeys: [String] = [],
            targetCommand: String,
            targetArguments: [String],
            allowLoopbackHTTPForTesting: Bool = false
        ) {
            self.pluginID = pluginID
            self.providerID = providerID
            self.expectURL = expectURL
            self.envKey = envKey
            self.baseURLEnvKey = baseURLEnvKey
            self.unsetKeys = unsetKeys
            self.targetCommand = targetCommand
            self.targetArguments = targetArguments
            self.allowLoopbackHTTPForTesting = allowLoopbackHTTPForTesting
        }
    }

    public init() { }

    /// Verifies that the requested display URL matches the Keychain-bound URL
    /// after canonical normalization. Throws `VaultError.urlMismatch` on any
    /// drift or tampering.
    public static func verifyOriginBinding(
        expectURL: String,
        record: VaultProviderSecretRecord,
        allowLoopbackHTTPForTesting: Bool = false
    ) throws {
        let normalizedExpected = try VaultLaunchSpec.normalizedBaseURLString(
            expectURL,
            allowLoopbackHTTP: allowLoopbackHTTPForTesting
        )
        let normalizedBound = try VaultLaunchSpec.normalizedBaseURLString(
            record.allowedBaseUrl,
            allowLoopbackHTTP: allowLoopbackHTTPForTesting
        )
        guard normalizedExpected == normalizedBound else {
            throw VaultError.urlMismatch(expected: normalizedExpected, bound: normalizedBound)
        }
    }

    public static func prepareChildInvocation(
        request: ProxyLaunchRequest,
        localBaseURL: String,
        placeholderToken: String,
        inheritedEnvironment: [String: String]
    ) -> (executable: String, arguments: [String], environment: [String: String]) {
        var env = inheritedEnvironment
        for key in request.unsetKeys {
            env.removeValue(forKey: key)
        }
        env[request.envKey] = placeholderToken
        if let baseURLEnvKey = request.baseURLEnvKey, !baseURLEnvKey.isEmpty {
            env[baseURLEnvKey] = localBaseURL
        }
        // Preserve CTRLX_AGENT_PROVIDER_ID so WorkspaceAgentProcessClient
        // identifies the active provider for Fork, Resume, and Model discovery.
        if env["CTRLX_AGENT_PROVIDER_ID"] == nil {
            env["CTRLX_AGENT_PROVIDER_ID"] = request.providerID
        }
        let rewrittenArgs = request.targetArguments.map { arg in
            arg.replacingOccurrences(of: VaultLaunchSpec.baseURLPlaceholder, with: localBaseURL)
        }
        return (request.targetCommand, rewrittenArgs, env)
    }

    public func run(
        _ request: ProxyLaunchRequest,
        keychain: VaultKeychainClient,
        beforeSpawn: (@Sendable () throws -> Void)? = nil,
        onReady: (@Sendable (pid_t) throws -> Void)? = nil
    ) async throws -> Int32 {
        let promptReason = "Unlock \(request.pluginID) API key '\(request.providerID)' for \(request.expectURL)"
        let record = try await keychain.load(request.pluginID, request.providerID, promptReason)
        try Self.verifyOriginBinding(
            expectURL: request.expectURL,
            record: record,
            allowLoopbackHTTPForTesting: request.allowLoopbackHTTPForTesting
        )

        let proxy = try EphemeralSecretProxy(
            configuration: .init(
                allowedBaseURL: record.allowedBaseUrl,
                authHeader: record.authHeader,
                allowLoopbackHTTPForTesting: request.allowLoopbackHTTPForTesting
            ),
            secret: record.secret
        )
        _ = try await proxy.start()
        let localURL = await proxy.localBaseURL
        let placeholder = proxy.placeholderToken

        let childSpec = Self.prepareChildInvocation(
            request: request,
            localBaseURL: localURL,
            placeholderToken: placeholder,
            inheritedEnvironment: ProcessInfo.processInfo.environment
        )

        do {
            let exitCode = try await ForegroundProcessLauncher.runAndWait(
                command: childSpec.executable,
                arguments: childSpec.arguments,
                environment: childSpec.environment,
                beforeSpawn: beforeSpawn,
                onSpawned: { childPID in
                    try onReady?(childPID)
                }
            )
            await proxy.stop()
            return exitCode
        } catch {
            await proxy.stop()
            throw error
        }
    }
}
