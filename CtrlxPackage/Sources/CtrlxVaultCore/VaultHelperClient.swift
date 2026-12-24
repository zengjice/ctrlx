import CtrlxVaultProtocol
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

/// Handle to a pre-authorized `CtrlXVault serve-session` proxy running inside
/// `CtrlXVault.app`. Carries ONLY the loopback URL and ephemeral placeholder
/// token — real API keys never leave `CtrlXVault`.
public struct VaultAuthorizedSession: Sendable {
    public let localBaseURL: String
    public let placeholderToken: String
    /// One-shot Unix socket path used by `CtrlXVault exec-session` to bind the
    /// proxy lifetime strictly to the restarted Agent process.
    public let sessionSocketPath: String?
    /// Signals `serve-session` to expect attachment and waits until
    /// `exec-session` has connected to `sessionSocketPath`. Throws if binding
    /// fails so the Host cancels the proxy and surfaces an error.
    public let awaitAttach: @Sendable () async throws -> Void
    /// Cancels and tears down the authorized proxy if the subsequent launch
    /// fails before attachment completes.
    public let cancel: @Sendable () async -> Void

    public init(
        localBaseURL: String,
        placeholderToken: String,
        sessionSocketPath: String? = nil,
        awaitAttach: @escaping @Sendable () async throws -> Void = {},
        cancel: @escaping @Sendable () async -> Void
    ) {
        self.localBaseURL = localBaseURL
        self.placeholderToken = placeholderToken
        self.sessionSocketPath = sessionSocketPath
        self.awaitAttach = awaitAttach
        self.cancel = cancel
    }
}

/// Client used by `CtrlX` GUI and `CtrlxCLI` to invoke the separately signed
/// `CtrlXVault.app/Contents/MacOS/CtrlXVault` helper without touching Data
/// Protection Keychain directly and without ever passing secrets via argv.
@DependencyClient
public struct VaultHelperClient: Sendable {
    public var resolveBinaryURL: @Sendable () -> URL? = { nil }
    public var status: @Sendable () async -> VaultCapabilityStatus = { .unavailable(reason: .helperNotFound) }
    public var setSecret: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ allowedBaseURL: String,
        _ authHeader: VaultAuthHeader,
        _ secret: String
    ) async throws -> VaultProviderMetadata
    /// Conditionally creates a new Vault entry ONLY when no entry exists yet
    /// under `providers.lock` (`--if-absent`, `R36`); throws
    /// `VaultError.entryAlreadyExists` without touching Keychain if another
    /// writer committed first.
    public var setSecretIfAbsent: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ allowedBaseURL: String,
        _ authHeader: VaultAuthHeader,
        _ secret: String
    ) async throws -> VaultProviderMetadata = { _, _, _, _, _ in throw VaultError.unavailable(.helperNotFound) }
    public var removeSecret: @Sendable (_ pluginID: String, _ providerID: String) async throws -> Void
    /// Conditionally deletes a Vault entry ONLY when its committed metadata
    /// `revision` still matches `expectedRevision` under `providers.lock`.
    /// Returns `true` if deleted, `false` if a newer write superseded it.
    public var removeSecretIfRevision: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectedRevision: String
    ) async throws -> Bool = { _, _, _ in false }
    public var preflight: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectURL: String
    ) async throws -> Void = { _, _, _ in }
    /// Non-prompting check confirming BOTH a real Keychain item exists AND
    /// metadata matches `(expectedBaseURL, expectedAuthHeader)`.
    public var exists: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectedBaseURL: String,
        _ expectedAuthHeader: VaultAuthHeader
    ) async throws -> Bool = { _, _, _, _ in false }
    /// Same as `exists`, additionally requiring `metadata.revision == expectedRevision`
    /// when `expectedRevision != nil`.
    public var existsWithRevision: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectedBaseURL: String,
        _ expectedAuthHeader: VaultAuthHeader,
        _ expectedRevision: String?
    ) async throws -> Bool = { _, _, _, _, _ in false }
    /// Pre-authorizes a single Vault proxy session (one Touch ID prompt) BEFORE
    /// terminating an existing Agent during restart.
    public var authorizeSession: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectURL: String,
        _ timeout: Duration
    ) async throws -> VaultAuthorizedSession
}

public extension VaultHelperClient {
    static func defaultHelperURL() -> URL? {
        // 1. When running inside CtrlX.app (Host GUI)
        let bundleCandidate = VaultLaunchSpec.vaultBinaryURL(relativeToAppBundle: Bundle.main.bundleURL)
        if FileManager.default.isExecutableFile(atPath: bundleCandidate.path) {
            return bundleCandidate.resolvingSymlinksInPath()
        }
        // 2. When running as CtrlXCLI inside CtrlX.app/Contents/MacOS/CtrlXCLI
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            let cliURL = URL(fileURLWithPath: arg0).resolvingSymlinksInPath()
            let cliCandidate = VaultLaunchSpec.vaultBinaryURL(relativeToCLIBinary: cliURL)
            if FileManager.default.isExecutableFile(atPath: cliCandidate.path) {
                return cliCandidate.resolvingSymlinksInPath()
            }
        }
        // 3. Explicit override for local development or isolated E2E verification
        if
            let override = ProcessInfo.processInfo.environment["CTRLX_VAULT_BIN"],
            !override.isEmpty,
            FileManager.default.isExecutableFile(atPath: override) {
            return URL(fileURLWithPath: override).resolvingSymlinksInPath()
        }
        return nil
    }
}

extension VaultHelperClient: DependencyKey {
    public static let testValue = VaultHelperClient(
        resolveBinaryURL: { nil },
        status: { .unavailable(reason: .helperNotFound) },
        setSecret: { _, _, _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        setSecretIfAbsent: { _, _, _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        removeSecret: { _, _ in throw VaultError.unavailable(.helperNotFound) },
        removeSecretIfRevision: { _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        preflight: { _, _, _ in },
        exists: { _, _, _, _ in false },
        existsWithRevision: { _, _, _, _, _ in false },
        authorizeSession: { _, _, _, _ in throw VaultError.unavailable(.helperNotFound) }
    )

    public static let previewValue = VaultHelperClient(
        resolveBinaryURL: { URL(fileURLWithPath: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault") },
        status: { .available(accessGroup: "PREVIEW.com.gravtice.ctrlx.vault", teamID: "PREVIEW") },
        setSecret: { pluginID, providerID, url, auth, _ in
            VaultProviderMetadata(pluginID: pluginID, providerID: providerID, allowedBaseUrl: url, authHeader: auth)
        },
        setSecretIfAbsent: { pluginID, providerID, url, auth, _ in
            VaultProviderMetadata(pluginID: pluginID, providerID: providerID, allowedBaseUrl: url, authHeader: auth)
        },
        removeSecret: { _, _ in },
        removeSecretIfRevision: { _, _, _ in true },
        preflight: { _, _, _ in },
        exists: { _, _, _, _ in true },
        existsWithRevision: { _, _, _, _, _ in true },
        authorizeSession: { _, _, _, _ in
            VaultAuthorizedSession(
                localBaseURL: "http://127.0.0.1:49152",
                placeholderToken: "ctrlx-tok-preview",
                sessionSocketPath: "/tmp/ctrlx-preview.sock",
                awaitAttach: {},
                cancel: {}
            )
        }
    )

    public static let liveValue = makeLive(
        binaryURL: { defaultHelperURL() },
        metadataStore: { VaultMetadataStore() }
    )

    static func makeLive(
        binaryURL: @escaping @Sendable () -> URL?,
        metadataStore: @escaping @Sendable () -> VaultMetadataStore
    ) -> VaultHelperClient {
        VaultHelperClient(
            resolveBinaryURL: binaryURL,
            status: {
                guard let binary = binaryURL() else {
                    return .unavailable(reason: .helperNotFound)
                }
                do {
                    let output = try await runHelper(binary: binary, arguments: ["status", "--json"], stdinData: nil)
                    return try JSONDecoder().decode(VaultCapabilityStatus.self, from: output.stdout)
                } catch {
                    return .unavailable(reason: .missingProvisioningProfile)
                }
            },
            setSecret: { pluginID, providerID, allowedBaseURL, authHeader, secret in
                try await Self.runSetHelper(
                    binaryURL: binaryURL,
                    metadataStore: metadataStore,
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseURL: allowedBaseURL,
                    authHeader: authHeader,
                    secret: secret,
                    ifAbsent: false
                )
            },
            setSecretIfAbsent: { pluginID, providerID, allowedBaseURL, authHeader, secret in
                try await Self.runSetHelper(
                    binaryURL: binaryURL,
                    metadataStore: metadataStore,
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseURL: allowedBaseURL,
                    authHeader: authHeader,
                    secret: secret,
                    ifAbsent: true
                )
            },
            removeSecret: { pluginID, providerID in
                guard let binary = binaryURL() else {
                    throw VaultError.unavailable(.helperNotFound)
                }
                let output = try await runHelper(
                    binary: binary,
                    arguments: ["rm", "--plugin", pluginID, "--provider", providerID],
                    stdinData: nil
                )
                guard output.exitCode == 0 else {
                    throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
                }
                // Helper is the sole writer of `providers.json`.
            },
            removeSecretIfRevision: { pluginID, providerID, expectedRevision in
                guard let binary = binaryURL() else {
                    throw VaultError.unavailable(.helperNotFound)
                }
                let output = try await runHelper(
                    binary: binary,
                    arguments: ["rm", "--plugin", pluginID, "--provider", providerID, "--if-revision", expectedRevision],
                    stdinData: nil
                )
                if output.exitCode == 0 {
                    return true
                }
                let parsed = parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
                if case .revisionMismatch = parsed {
                    return false
                }
                throw parsed
            },
            preflight: { pluginID, providerID, expectURL in
                guard let binary = binaryURL() else {
                    throw VaultError.unavailable(.helperNotFound)
                }
                let normalized = try VaultLaunchSpec.normalizedBaseURLString(expectURL)
                let output = try await runHelper(
                    binary: binary,
                    arguments: [
                        "preflight",
                        "--plugin", pluginID,
                        "--provider", providerID,
                        "--expect-url", normalized,
                    ],
                    stdinData: nil
                )
                guard output.exitCode == 0 else {
                    throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
                }
            },
            exists: { pluginID, providerID, expectedBaseURL, expectedAuthHeader in
                try await Self.runExistsCheck(
                    binaryURL: binaryURL,
                    pluginID: pluginID,
                    providerID: providerID,
                    expectedBaseURL: expectedBaseURL,
                    expectedAuthHeader: expectedAuthHeader,
                    expectedRevision: nil
                )
            },
            existsWithRevision: { pluginID, providerID, expectedBaseURL, expectedAuthHeader, expectedRevision in
                try await Self.runExistsCheck(
                    binaryURL: binaryURL,
                    pluginID: pluginID,
                    providerID: providerID,
                    expectedBaseURL: expectedBaseURL,
                    expectedAuthHeader: expectedAuthHeader,
                    expectedRevision: expectedRevision
                )
            },
            authorizeSession: { pluginID, providerID, expectURL, timeout in
                guard let binary = binaryURL() else {
                    throw VaultError.unavailable(.helperNotFound)
                }
                let normalized = try VaultLaunchSpec.normalizedBaseURLString(expectURL)
                return try await startAuthorizedSession(
                    binary: binary,
                    pluginID: pluginID,
                    providerID: providerID,
                    expectURL: normalized,
                    timeout: timeout
                )
            }
        )
    }

    private struct HelperOutput: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    /// Canonical `CtrlXVault set` argument builder shared with tests (`R36`).
    public static func buildSetArguments(
        pluginID: String,
        providerID: String,
        normalizedURL: String,
        authHeader: VaultAuthHeader,
        ifAbsent: Bool
    ) -> [String] {
        var arguments = [
            "set",
            "--plugin", pluginID,
            "--provider", providerID,
            "--url", normalizedURL,
            "--auth", authHeader.rawValue,
            "--secret-stdin",
            "--json",
        ]
        if ifAbsent {
            arguments.append("--if-absent")
        }
        return arguments
    }

    /// Canonical `CtrlXVault` CLI flag parser shared by `CtrlxVault/main.swift`
    /// and tests so boolean flags (`--secret-stdin`, `--json`, `--if-absent`)
    /// are never silently dropped at any position (`R36`).
    public static func parseHelperFlags(_ args: [String]) -> (values: [String: String], flags: Set<String>) {
        var values: [String: String] = [:]
        var flags: Set<String> = []
        let booleanFlags: Set<String> = ["--secret-stdin", "--json", "--if-absent"]
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if booleanFlags.contains(arg) {
                flags.insert(arg)
                idx += 1
            } else if arg.hasPrefix("--"), idx + 1 < args.count {
                values[arg] = args[idx + 1]
                idx += 2
            } else {
                idx += 1
            }
        }
        return (values, flags)
    }

    private static func runSetHelper(
        binaryURL: @Sendable () -> URL?,
        metadataStore: @Sendable () -> VaultMetadataStore,
        pluginID: String,
        providerID: String,
        allowedBaseURL: String,
        authHeader: VaultAuthHeader,
        secret: String,
        ifAbsent: Bool
    ) async throws -> VaultProviderMetadata {
        guard let binary = binaryURL() else {
            throw VaultError.unavailable(.helperNotFound)
        }
        let normalized = try VaultLaunchSpec.normalizedBaseURLString(allowedBaseURL)
        let arguments = buildSetArguments(
            pluginID: pluginID,
            providerID: providerID,
            normalizedURL: normalized,
            authHeader: authHeader,
            ifAbsent: ifAbsent
        )
        let output = try await runHelper(
            binary: binary,
            arguments: arguments,
            stdinData: Data(secret.utf8)
        )
        guard output.exitCode == 0 else {
            throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
        }
        // Helper is the sole writer of `providers.json` and emits the exact
        // committed metadata (including its unique `revision`) on stdout so
        // concurrent writes never cross-read another revision.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let committed = try? decoder.decode(VaultProviderMetadata.self, from: output.stdout) {
            return committed
        }
        return metadataStore().metadata(pluginID: pluginID, providerID: providerID) ?? VaultProviderMetadata(
            pluginID: pluginID,
            providerID: providerID,
            allowedBaseUrl: normalized,
            authHeader: authHeader,
            updatedAt: Date()
        )
    }

    private static func runExistsCheck(
        binaryURL: @Sendable () -> URL?,
        pluginID: String,
        providerID: String,
        expectedBaseURL: String,
        expectedAuthHeader: VaultAuthHeader,
        expectedRevision: String?
    ) async throws -> Bool {
        guard let binary = binaryURL() else {
            throw VaultError.unavailable(.helperNotFound)
        }
        let normalized = try VaultLaunchSpec.normalizedBaseURLString(expectedBaseURL)
        var arguments = [
            "exists",
            "--plugin", pluginID,
            "--provider", providerID,
            "--url", normalized,
            "--auth", expectedAuthHeader.rawValue,
        ]
        if let expectedRevision, !expectedRevision.isEmpty {
            arguments += ["--expect-revision", expectedRevision]
        }
        let output = try await runHelper(
            binary: binary,
            arguments: arguments,
            stdinData: nil
        )
        guard output.exitCode == 0 else {
            throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
        }
        struct ExistsReply: Decodable {
            let exists: Bool
            let metadata_matches: Bool
        }
        guard let reply = try? JSONDecoder().decode(ExistsReply.self, from: output.stdout) else {
            throw VaultError.processFailure("CtrlXVault exists returned an invalid reply payload.")
        }
        return reply.exists && reply.metadata_matches
    }

    private struct SessionReadyReply: Decodable {
        let state: String
        let local_base_url: String
        let placeholder_token: String
        let session_socket: String?
    }

    private struct SessionAttachedReply: Decodable {
        let state: String
    }

    private static func startAuthorizedSession(
        binary: URL,
        pluginID: String,
        providerID: String,
        expectURL: String,
        timeout: Duration
    ) async throws -> VaultAuthorizedSession {
        let process = Process()
        process.executableURL = binary.resolvingSymlinksInPath()
        process.arguments = [
            "serve-session",
            "--plugin", pluginID,
            "--provider", providerID,
            "--expect-url", expectURL,
        ]
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()

        let stopHelper: @Sendable () -> Void = {
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            if process.isRunning {
                kill(process.processIdentifier, SIGTERM)
            }
        }

        let (replyData, residualData): (Data, Data)
        do {
            (replyData, residualData) = try await withTaskCancellationHandler {
                try await Task.detached {
                    let deadline = ContinuousClock.now.advanced(by: timeout)
                    let readFD = outPipe.fileHandleForReading.fileDescriptor
                    var buffer = Data()
                    while ContinuousClock.now < deadline {
                        if Task.isCancelled {
                            stopHelper()
                            throw CancellationError()
                        }
                        var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                        let ready = poll(&pfd, 1, 50)
                        if ready > 0 {
                            var chunk = [UInt8](repeating: 0, count: 4096)
                            let count = Darwin.read(readFD, &chunk, chunk.count)
                            if count <= 0 { break }
                            buffer.append(contentsOf: chunk[0..<count])
                            if let newline = buffer.firstIndex(of: 10) {
                                let line = Data(buffer[..<newline])
                                let rest = Data(buffer[buffer.index(after: newline)...])
                                return (line, rest)
                            }
                        } else if !process.isRunning {
                            break
                        }
                    }
                    if process.isRunning {
                        stopHelper()
                        throw VaultError.touchIDRequired(
                            "Timed out waiting for CtrlXVault Touch ID approval on the Mac Host."
                        )
                    }
                    process.waitUntilExit()
                    let stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    throw parseHelperError(stderr: stderrData, stdout: buffer, exitCode: process.terminationStatus)
                }.value
            } onCancel: {
                stopHelper()
            }
        } catch {
            stopHelper()
            try? errPipe.fileHandleForReading.close()
            throw error
        }

        try? errPipe.fileHandleForReading.close()

        guard
            let ready = try? JSONDecoder().decode(SessionReadyReply.self, from: replyData),
            ready.state == "ready",
            !ready.local_base_url.isEmpty,
            !ready.placeholder_token.isEmpty,
            let sessionSocket = ready.session_socket,
            !sessionSocket.isEmpty else {
            stopHelper()
            throw VaultError.processFailure("CtrlXVault serve-session returned an invalid readiness payload.")
        }

        let controlLock = NSLock()
        let controlClosed = LockedFlag()

        let cancelSession: @Sendable () -> Void = {
            controlLock.withLock {
                guard !controlClosed.value else { return }
                controlClosed.value = true
                try? inPipe.fileHandleForWriting.write(contentsOf: Data("cancel\n".utf8))
                try? inPipe.fileHandleForWriting.close()
                try? outPipe.fileHandleForReading.close()
                if process.isRunning {
                    kill(process.processIdentifier, SIGTERM)
                }
            }
        }

        return VaultAuthorizedSession(
            localBaseURL: ready.local_base_url,
            placeholderToken: ready.placeholder_token,
            sessionSocketPath: sessionSocket,
            awaitAttach: {
                let alreadyClosed = controlLock.withLock { () -> Bool in
                    if controlClosed.value { return true }
                    try? inPipe.fileHandleForWriting.write(contentsOf: Data("attach\n".utf8))
                    try? inPipe.fileHandleForWriting.close()
                    return false
                }
                guard !alreadyClosed else {
                    throw VaultError.processFailure("CtrlXVault proxy session was already closed before attach.")
                }

                do {
                    try await Task.detached {
                        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                        let readFD = outPipe.fileHandleForReading.fileDescriptor
                        var buffer = residualData
                        while true {
                            if let newline = buffer.firstIndex(of: 10) {
                                let line = Data(buffer[..<newline])
                                if let reply = try? JSONDecoder().decode(SessionAttachedReply.self, from: line) {
                                    if reply.state == "attached" {
                                        return
                                    }
                                    if reply.state == "spawn_failed" {
                                        throw VaultError.processFailure("Restarted Agent executable failed to launch.")
                                    }
                                }
                                throw VaultError.processFailure("CtrlXVault serve-session returned an unexpected attach response.")
                            }
                            guard ContinuousClock.now < deadline else {
                                throw VaultError.processFailure("Timed out waiting for restarted Agent to attach to CtrlXVault proxy.")
                            }
                            if Task.isCancelled {
                                throw CancellationError()
                            }
                            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                            let ready = poll(&pfd, 1, 50)
                            if ready > 0 {
                                var chunk = [UInt8](repeating: 0, count: 1024)
                                let count = Darwin.read(readFD, &chunk, chunk.count)
                                if count <= 0 {
                                    throw VaultError.processFailure("CtrlXVault proxy exited before the restarted Agent attached.")
                                }
                                buffer.append(contentsOf: chunk[0..<count])
                            } else if !process.isRunning {
                                throw VaultError.processFailure("CtrlXVault proxy exited before the restarted Agent attached.")
                            }
                        }
                    }.value
                    controlLock.withLock {
                        controlClosed.value = true
                        try? outPipe.fileHandleForReading.close()
                    }
                } catch {
                    cancelSession()
                    throw error
                }
            },
            cancel: {
                cancelSession()
            }
        )
    }

    private final class LockedFlag: @unchecked Sendable {
        var value = false
    }

    private static func runHelper(binary: URL, arguments: [String], stdinData: Data?) async throws -> HelperOutput {
        try await Task.detached {
            let process = Process()
            // Always invoke the resolved real bundle executable, never a symlink.
            process.executableURL = binary.resolvingSymlinksInPath()
            process.arguments = arguments

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let inPipe = Pipe()
            if stdinData != nil {
                process.standardInput = inPipe
            }

            try process.run()
            if let stdinData {
                try inPipe.fileHandleForWriting.write(contentsOf: stdinData)
                try inPipe.fileHandleForWriting.close()
            }
            let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
            let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return HelperOutput(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr)
        }.value
    }

    private static func parseHelperError(stderr: Data, stdout: Data, exitCode: Int32) -> VaultError {
        // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
        let message = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
        let fallback = String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = message.isEmpty ? fallback : message
        if text.contains("vault_touch_id_required") || text.contains("-25308") {
            return .touchIDRequired(text)
        }
        if text.contains("vault_cancelled") {
            return .userCancelled
        }
        if text.contains("vault_url_mismatch") {
            return .urlMismatch(expected: text, bound: "")
        }
        if text.contains("vault_not_found") {
            return .notFound(text)
        }
        if text.contains("vault_unavailable") || text.contains("provisioning profile") {
            return .unavailable(.missingProvisioningProfile)
        }
        if text.contains("vault_partial_commit") {
            return .partialCommit(text)
        }
        if text.contains("vault_revision_mismatch") {
            return .revisionMismatch(text)
        }
        if text.contains("vault_entry_exists") {
            return .entryAlreadyExists(text)
        }
        return .processFailure(text.isEmpty ? "CtrlXVault exited with status \(exitCode)." : text)
    }

    /// Maps a `VaultLaunchStatusEvent` written by `CtrlXVault proxy --status-file`
    /// into a structured `VaultError` (or `nil` when `state == "ready"`).
    public static func error(from event: VaultLaunchStatusEvent) -> VaultError? {
        guard !event.isReady else { return nil }
        let msg = event.message ?? "CtrlXVault launch failed."
        switch event.code {
        case "vault_touch_id_required":
            return .touchIDRequired(msg)
        case "vault_cancelled":
            return .userCancelled
        case "vault_url_mismatch":
            return .urlMismatch(expected: msg, bound: "")
        case "vault_not_found":
            return .notFound(msg)
        case "vault_unavailable":
            return .unavailable(.missingProvisioningProfile)
        case "vault_partial_commit":
            return .partialCommit(msg)
        case "vault_revision_mismatch":
            return .revisionMismatch(msg)
        case "vault_entry_exists":
            return .entryAlreadyExists(msg)
        default:
            return .processFailure(msg)
        }
    }
}

/// Coordinates a per-launch non-secret status handshake file (`ready` vs error)
/// between the Host (tmux launcher / restart service) and the out-of-process
/// `CtrlXVault proxy` helper so Touch ID failures propagate cleanly back to
/// Viewers, remote CLI (`--host`), and Workflows. Never carries secrets.
public enum VaultLaunchHandshake {
    public struct Handle: Sendable {
        public let directoryURL: URL
        public let statusFileURL: URL

        public func cleanup() {
            try? FileManager.default.removeItem(at: directoryURL)
        }
    }

    public static func prepare() throws -> Handle {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-vault-status-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return Handle(
            directoryURL: dir,
            statusFileURL: dir.appendingPathComponent("status.json")
        )
    }

    /// Confirms that the Host's status handshake directory is still present
    /// (i.e. the Host has not timed out or cancelled this launch).
    public static func verifyActive(statusFilePath: String) throws {
        let parentDir = URL(fileURLWithPath: statusFilePath).deletingLastPathComponent().path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parentDir, isDirectory: &isDir), isDir.boolValue else {
            throw VaultError.userCancelled
        }
    }

    /// Writes `event` atomically into an existing handshake directory without
    /// recreating a removed parent directory. Throws if the Host already
    /// cleaned up after timeout/cancellation.
    public static func writeStatusStrict(_ event: VaultLaunchStatusEvent, to statusFilePath: String) throws {
        try verifyActive(statusFilePath: statusFilePath)
        let targetURL = URL(fileURLWithPath: statusFilePath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(event)
        try data.write(to: targetURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
    }

    public static func waitForResult(
        _ handle: Handle,
        timeout: Duration = .seconds(45),
        pollInterval: Duration = .milliseconds(25),
        terminateChild: @escaping @Sendable (pid_t) -> Void = defaultTerminateChild
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let decoder = JSONDecoder()
        do {
            while true {
                try Task.checkCancellation()
                if let data = try? Data(contentsOf: handle.statusFileURL), !data.isEmpty,
                   let event = try? decoder.decode(VaultLaunchStatusEvent.self, from: data) {
                    handle.cleanup()
                    if let error = VaultHelperClient.error(from: event) {
                        throw error
                    }
                    return
                }
                guard ContinuousClock.now < deadline else { break }
                try await Task.sleep(for: pollInterval)
            }
        } catch is CancellationError {
            abortAndReapIfReady(handle, terminateChild: terminateChild)
            throw CancellationError()
        }
        abortAndReapIfReady(handle, terminateChild: terminateChild)
        throw VaultError.touchIDRequired(
            "Timed out waiting for CtrlXVault Touch ID approval on the Mac Host."
        )
    }

    /// Atomically moves the handshake directory aside before inspecting any
    /// final `status.json`. Either the helper's `writeStatusStrict` runs after
    /// the rename (failing `verifyActive` and reaping its child itself), or it
    /// completed before the rename and we inspect `child_pid` inside the moved
    /// directory and terminate it directly — guaranteeing a single terminal
    /// state ("started" vs "cancelled").
    private static func abortAndReapIfReady(
        _ handle: Handle,
        terminateChild: @Sendable (pid_t) -> Void
    ) {
        let abortDir = handle.directoryURL
            .deletingLastPathComponent()
            .appendingPathComponent(handle.directoryURL.lastPathComponent + ".aborting", isDirectory: true)
        if Darwin.rename(handle.directoryURL.path, abortDir.path) == 0 {
            let statusURL = abortDir.appendingPathComponent(handle.statusFileURL.lastPathComponent)
            if
                let data = try? Data(contentsOf: statusURL),
                !data.isEmpty,
                let event = try? JSONDecoder().decode(VaultLaunchStatusEvent.self, from: data),
                event.isReady,
                let pid = event.childPID,
                pid > 0,
                pid != getpid() {
                terminateChild(pid)
            }
            try? FileManager.default.removeItem(at: abortDir)
        } else {
            handle.cleanup()
        }
    }

    public static func defaultTerminateChild(_ pid: pid_t) {
        guard pid > 0, pid != getpid() else { return }
        _ = kill(pid, SIGTERM)
        for _ in 0..<20 {
            if kill(pid, 0) != 0 && errno == ESRCH {
                return
            }
            usleep(10_000)
        }
        _ = kill(pid, SIGKILL)
    }
}
