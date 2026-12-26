import CtrlxVaultProtocol
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

public struct AntigravityAccountProbeResult: Sendable, Equatable {
    public let loggedIn: Bool
    public let email: String?
    public let hint: String?
    public let identityKey: String?
    public let quotaSummary: String?

    public init(
        loggedIn: Bool,
        email: String?,
        hint: String?,
        identityKey: String?,
        quotaSummary: String? = nil
    ) {
        self.loggedIn = loggedIn
        self.email = email
        self.hint = hint
        self.identityKey = identityKey
        self.quotaSummary = quotaSummary
    }
}

/// Shared Antigravity isolation verification & non-secret identity probe used by
/// `AntigravityPluginCore`, `ManagedAccountLoginSheet`, and `CtrlxCLI` (D01, D08).
///
/// Never reads or parses raw OAuth tokens. Proves managed directory + file token
/// storage isolation empirically on the actual executable before any managed
/// account operation is allowed to proceed, caching positive proofs per resolved
/// executable vnode (`dev`, `ino`, `size`, `mtime`).
public enum AntigravityAccountProbe {
    private enum IsolationSlot: Hashable {
        case unified
        case legacyConsumerLogin
        case legacyConsumerRuntime
    }

    private struct ExecutableStamp: Hashable {
        let slot: IsolationSlot
        let path: String
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        static func read(_ path: String, slot: IsolationSlot = .unified) -> Self? {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            var info = stat()
            guard stat(resolved, &info) == 0 else { return nil }
            return Self(
                slot: slot,
                path: resolved,
                device: info.st_dev,
                inode: info.st_ino,
                size: info.st_size,
                modifiedSeconds: info.st_mtimespec.tv_sec,
                modifiedNanoseconds: info.st_mtimespec.tv_nsec
            )
        }
    }

    private final class VerificationCache: @unchecked Sendable {
        private let lock = NSLock()
        private var verified: Set<ExecutableStamp> = []

        func contains(_ stamp: ExecutableStamp) -> Bool {
            lock.withLock { verified.contains(stamp) }
        }

        func insert(_ stamp: ExecutableStamp) {
            lock.withLock {
                if verified.count > 32 {
                    verified.removeAll(keepingCapacity: true)
                }
                verified.insert(stamp)
            }
        }
    }

    private static let cache = VerificationCache()

    private static func needsConsumerRuntimeIsolation(
        configRoot: String?,
        environment baseEnvironment: [String: String]
    ) -> Bool {
        let rawRoot = configRoot ?? baseEnvironment[ManagedAccountPlugin.antigravity.homeEnvironmentVariable]
        guard let trimmed = rawRoot?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return false
        }
        let unifiedSessionMarker = URL(fileURLWithPath: trimmed)
            .appendingPathComponent("antigravity-cli/antigravity-oauth-token-unified-session")
            .path
        return !FileManager.default.fileExists(atPath: unifiedSessionMarker)
    }

    /// Non-blocking cache lookup (`R15`): returns `true` only if `executable`'s
    /// exact current vnode stamp has already passed `verifyManagedIsolation`
    /// (including `.legacyConsumerRuntime` when the target managed directory
    /// lacks a unified session marker). Never spawns a subprocess or sleeps on
    /// the calling thread.
    public static func isIsolationVerifiedCached(
        executable: String,
        environment baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let resolvedPath = resolveExecutablePath(executable, pathEnv: baseEnvironment["PATH"]) ?? executable
        guard let unifiedStamp = ExecutableStamp.read(resolvedPath, slot: .unified),
              cache.contains(unifiedStamp) else {
            return false
        }
        if needsConsumerRuntimeIsolation(configRoot: nil, environment: baseEnvironment) {
            guard let runtimeStamp = ExecutableStamp.read(resolvedPath, slot: .legacyConsumerRuntime) else {
                return false
            }
            return cache.contains(runtimeStamp)
        }
        return true
    }

    private static func lineContainsBoundedPath(_ line: String, path: String) -> Bool {
        var searchStart = line.startIndex
        while let range = line.range(of: path, range: searchStart..<line.endIndex) {
            if range.upperBound == line.endIndex {
                return true
            }
            let nextChar = line[range.upperBound]
            if nextChar == ":" || nextChar == "\"" || nextChar == "'" || nextChar == ")"
                || nextChar == "," || nextChar == "/" || nextChar.isWhitespace {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    /// Verifies that `executable` actually honors BOTH `--gemini_dir` AND
    /// `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` without falling back to `~/.gemini`
    /// or macOS Keychain (D01).
    ///
    /// Method: creates an isolated temp directory containing the unified session
    /// marker and a **directory** at `antigravity-oauth-token-unified`. When
    /// `agy` genuinely isolates both the directory and file token storage,
    /// `agy --gemini_dir <probe> login --status` fails attempting to read that
    /// exact probe path (echoing `<probe>/antigravity-cli/antigravity-oauth-token-unified`
    /// in stderr) rather than returning unknown flag, reading real Keychain, or
    /// touching `$HOME`.
    public static func verifyManagedIsolation(
        executable: String,
        environment baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        configRoot: String? = nil,
        timeout: TimeInterval = 10
    ) throws {
        try verifyIsolation(slot: .unified, executable: executable, environment: baseEnvironment, timeout: timeout)
        if needsConsumerRuntimeIsolation(configRoot: configRoot, environment: baseEnvironment) {
            try verifyIsolation(
                slot: .legacyConsumerRuntime,
                executable: executable,
                environment: baseEnvironment,
                timeout: timeout
            )
        }
    }

    /// Verifies that `executable` isolates BOTH:
    /// 1. `AGY_UNIFIED_LOGIN=0` login mode (switching away from unified session
    ///    markers to `<probe>/antigravity-cli/antigravity-oauth-token`), AND
    /// 2. Free-account runtime mode (no `-unified-session` marker and no
    ///    `AGY_UNIFIED_LOGIN`, still reading `<probe>/antigravity-cli/antigravity-oauth-token`
    ///    without touching `$HOME` or macOS Keychain).
    public static func verifyLegacyConsumerIsolation(
        executable: String,
        environment baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 10
    ) throws {
        try verifyIsolation(slot: .legacyConsumerLogin, executable: executable, environment: baseEnvironment, timeout: timeout)
        try verifyIsolation(slot: .legacyConsumerRuntime, executable: executable, environment: baseEnvironment, timeout: timeout)
    }

    private static func verifyIsolation(
        slot: IsolationSlot,
        executable: String,
        environment baseEnvironment: [String: String],
        timeout: TimeInterval
    ) throws {
        let resolvedPath = resolveExecutablePath(executable, pathEnv: baseEnvironment["PATH"]) ?? executable
        let stamp = ExecutableStamp.read(resolvedPath, slot: slot)
        if let stamp, cache.contains(stamp) {
            return
        }

        let fm = FileManager.default
        let probeRoot = fm.temporaryDirectory
            .appendingPathComponent("ctrlx-agy-iso-\(UUID().uuidString)", isDirectory: true)
        let probeHome = probeRoot.appendingPathComponent("home", isDirectory: true)
        let probeGemini = probeRoot.appendingPathComponent("gemini", isDirectory: true)
        let probeAppDir = probeGemini.appendingPathComponent("antigravity-cli", isDirectory: true)
        let sessionFlag = probeAppDir.appendingPathComponent("antigravity-oauth-token-unified-session")
        let tokenDir = probeAppDir.appendingPathComponent("antigravity-oauth-token-unified", isDirectory: true)
        let legacyTokenDir = probeAppDir.appendingPathComponent("antigravity-oauth-token", isDirectory: true)

        defer {
            try? fm.removeItem(at: probeRoot)
        }
        do {
            try fm.createDirectory(at: probeHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: legacyTokenDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if slot != .legacyConsumerRuntime {
                try fm.createDirectory(at: tokenDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try Data("1\n".utf8).write(to: sessionFlag)
            }
        } catch {
            throw VaultError.processFailure(
                "Could not prepare Antigravity isolation verification probe: \(error.localizedDescription)"
            )
        }

        let canonicalProbeGemini = probeGemini.resolvingSymlinksInPath().path
        var env = baseEnvironment
        ManagedAccountPlugin.antigravity.applySubscriptionEnvironment(
            to: &env,
            configDirectoryPath: canonicalProbeGemini,
            usesDefaultDirectory: false
        )
        switch slot {
        case .unified,
             .legacyConsumerRuntime:
            env.removeValue(forKey: ManagedAccountPlugin.antigravityUnifiedLoginKey)
        case .legacyConsumerLogin:
            env[ManagedAccountPlugin.antigravityUnifiedLoginKey] = "0"
        }
        env["HOME"] = probeHome.resolvingSymlinksInPath().path
        env["TMUX_PANE"] = ""

        let result = runCaptured(
            command: resolvedPath,
            arguments: ManagedAccountPlugin.antigravity.managedDirectoryPrefixArguments(configDirectoryPath: canonicalProbeGemini) + ["login", "--status"],
            environment: env,
            timeout: timeout
        )
        let combined = result.stderr + "\n" + result.stdout
        let tokenMarkers: [String] = switch slot {
        case .unified:
            [
                canonicalProbeGemini + "/antigravity-cli/antigravity-oauth-token-unified",
                canonicalProbeGemini + "/antigravity-cli/antigravity-oauth-token",
                probeGemini.path + "/antigravity-cli/antigravity-oauth-token-unified",
                probeGemini.path + "/antigravity-cli/antigravity-oauth-token",
            ]
        case .legacyConsumerLogin,
             .legacyConsumerRuntime:
            [
                canonicalProbeGemini + "/antigravity-cli/antigravity-oauth-token",
                probeGemini.path + "/antigravity-cli/antigravity-oauth-token",
            ]
        }
        // Strict proof (R01): a single output line must both reference the exact
        // planted token directory (never `-session` or another file) AND report
        // a directory-read error (`is a directory` / `EISDIR`), without timeout
        // or touching $HOME.
        let hitPlantedTokenReadError = combined.split(whereSeparator: \.isNewline).contains { rawLine in
            let line = String(rawLine)
            let lowerLine = line.lowercased()
            guard lowerLine.contains("is a directory") || lowerLine.contains("eisdir") else {
                return false
            }
            return tokenMarkers.contains { Self.lineContainsBoundedPath(line, path: $0) }
        }
        let homeUntouched = ((try? fm.contentsOfDirectory(atPath: probeHome.path)) ?? []).isEmpty
        guard
            !result.timedOut,
            result.exitCode != 0,
            homeUntouched,
            !combined.localizedCaseInsensitiveContains("flags provided but not defined"),
            hitPlantedTokenReadError else {
            let detail = combined.trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = detail.isEmpty ? "" : " (\(String(detail.prefix(240))))"
            let modeLabel: String = switch slot {
            case .unified: ""
            case .legacyConsumerLogin: " (standard consumer OAuth login mode)"
            case .legacyConsumerRuntime: " (free-account consumer runtime mode)"
            }
            throw VaultError.processFailure(
                "This Antigravity CLI executable ('\(resolvedPath)') did not prove isolated --gemini_dir file token storage\(modeLabel). Managed multi-account operations are blocked to protect your default ~/.gemini login; existing managed account directories are preserved.\(suffix)"
            )
        }
        if let stamp {
            cache.insert(stamp)
        }
    }

    /// Builds sanitized process arguments + environment for an Antigravity CLI
    /// invocation targeting either Default (`~/.gemini`) or a managed root
    /// (`~/.ctrlx/a/gN`).
    public static func isolatedInvocation(
        subcommandArguments: [String],
        configRoot: String,
        isDefault: Bool,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (arguments: [String], environment: [String: String]) {
        var env = baseEnvironment
        ManagedAccountPlugin.antigravity.applySubscriptionEnvironment(
            to: &env,
            configDirectoryPath: configRoot,
            usesDefaultDirectory: isDefault
        )
        if !isDefault {
            env.removeValue(forKey: ManagedAccountPlugin.antigravityUnifiedLoginKey)
        }
        env["TMUX_PANE"] = ""
        let prefix = isDefault
            ? []
            : ManagedAccountPlugin.antigravity.managedDirectoryPrefixArguments(configDirectoryPath: configRoot)
        return (prefix + subcommandArguments, env)
    }

    private static func stripANSIEscapes(_ text: String) -> String {
        let withoutCSI = text.replacingOccurrences(
            of: "\u{001B}\\[[0-9;?]*[A-Za-z]",
            with: "",
            options: .regularExpression
        )
        return withoutCSI.replacingOccurrences(
            of: "\u{001B}\\][^\u{0007}\u{001B}]*(?:\u{0007}|\u{001B}\\\\)",
            with: "",
            options: .regularExpression
        )
    }

    /// Extracts the most specific CLI error line from login output so GUI banners
    /// surface real causes instead of only a generic exit code.
    public static func extractLoginFailureSummary(from output: String) -> String? {
        let lines = stripANSIEscapes(output)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }

        let nonURLLines = lines.filter { line in
            let lower = line.lowercased()
            return !lower.hasPrefix("http://") && !lower.hasPrefix("https://")
        }
        if let errorLine = nonURLLines.last(where: { line in
            let lower = line.lowercased()
            return lower.hasPrefix("error:") || lower.contains("error: ")
        }) {
            if let range = errorLine.range(of: "error:", options: [.caseInsensitive, .backwards]) {
                let extracted = String(errorLine[range.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return String(extracted.prefix(280))
            }
            return String(errorLine.prefix(280))
        }

        let boilerplatePrefixes = [
            "opening your browser",
            "if the browser doesn't open",
            "open this url",
            "waiting for sign-in",
        ]
        let meaningful = nonURLLines.last(where: { line in
            let lower = line.lowercased()
            return !boilerplatePrefixes.contains(where: { lower.hasPrefix($0) })
        })
        return meaningful.map { String($0.prefix(280)) }
    }

    private static func nonURLOutputLines(from output: String) -> [String] {
        stripANSIEscapes(output)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                guard !line.isEmpty else { return false }
                let lower = line.lowercased()
                return !lower.hasPrefix("http://") && !lower.hasPrefix("https://")
            }
    }

    /// Returns `true` when CLI login output indicates the user or caller
    /// explicitly cancelled sign-in. Checked ahead of plan-discovery errors so
    /// mixed output never misclassifies a cancelled attempt as a fallback candidate.
    public static func loginOutputIndicatesCancellation(_ output: String) -> Bool {
        let cues = [
            "login cancelled",
            "login canceled",
            "sign-in cancelled",
            "sign-in canceled",
            "cancelled by user",
            "canceled by user",
            "user cancelled",
            "user canceled",
            "context canceled",
            "context cancelled",
        ]
        return nonURLOutputLines(from: output).contains { line in
            let lower = line.lowercased()
            return cues.contains(where: { lower.contains($0) })
        }
    }

    /// Returns `true` when `agy 1.6+` unified login succeeded in Google OAuth
    /// but failed during `DiscoverUnifiedPlans` (e.g. free personal account with
    /// zero paid plans, or custom/Workspace domain whose organization plans could
    /// not be loaded), making standard consumer OAuth (`AGY_UNIFIED_LOGIN=0`) the
    /// recommended recovery path. Returns `false` if cancellation is also present.
    public static func loginOutputIndicatesUnifiedPlanFailure(_ output: String) -> Bool {
        guard !loginOutputIndicatesCancellation(output) else { return false }
        let cues = [
            "no plan found for this account",
            "couldn't load the plans from your organization",
            "could not load the plans from your organization",
            "could not check your plan",
            "failed to check available plans",
            "no plan selected",
            "billing plan selection is required",
        ]
        return nonURLOutputLines(from: output).contains { line in
            let lower = line.lowercased()
            return cues.contains(where: { lower.contains($0) })
        }
    }

    /// Compatibility alias for `loginOutputIndicatesUnifiedPlanFailure(_:)`.
    public static func loginOutputIndicatesNoPlanFound(_ output: String) -> Bool {
        loginOutputIndicatesUnifiedPlanFailure(output)
    }

    public enum LoginInteractivePromptKind: String, Sendable, Equatable {
        /// Non-sensitive interactive choice such as a plan number or `[y/n]`.
        case selection
        /// Sensitive OAuth authorization or verification code that must be
        /// entered via a secure field and never echoed to diagnostic logs.
        case sensitiveCode
    }

    /// Classifies the latest CLI login output line when the CLI is actively
    /// waiting for stdin input, distinguishing sensitive auth/verification
    /// codes from non-sensitive plan/confirmation selections (`R02`/`R03`).
    public static func loginInteractivePromptKind(in output: String) -> LoginInteractivePromptKind? {
        let lines = stripANSIEscapes(output)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let lastLine = lines.last?.lowercased() else { return nil }
        if lastLine.hasPrefix("error:") || lastLine.contains("error: ")
            || lastLine.hasPrefix("signed in")
            || lastLine.hasPrefix("logged in") {
            return nil
        }
        let sensitiveCues = [
            "paste the authorization code",
            "enter verification code",
            "enter code",
        ]
        if sensitiveCues.contains(where: { lastLine.contains($0) }) {
            return .sensitiveCode
        }
        let selectionCues = [
            "enter plan number",
            "[y/n]",
        ]
        if selectionCues.contains(where: { lastLine.contains($0) }) {
            return .selection
        }
        return nil
    }

    /// Returns `true` when the latest CLI login output line is actively waiting
    /// for a line of stdin input (such as `agy`'s multi-plan selector prompt).
    public static func loginOutputIndicatesInteractivePrompt(_ output: String) -> Bool {
        loginInteractivePromptKind(in: output) != nil
    }

    /// Probes non-secret sign-in state and optional email identity via
    /// `agy [--gemini_dir <root>] login --status`. When `includeQuotas` is true,
    /// verifies login identity BEFORE and AFTER `agy usage --json` so a
    /// mid-probe account switch never mixes quotas across accounts (D08).
    public static func probe(
        command: String,
        configRoot: String,
        isDefault: Bool,
        includeQuotas: Bool = false,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 15
    ) -> AntigravityAccountProbeResult {
        if !isDefault {
            do {
                try verifyManagedIsolation(
                    executable: command,
                    environment: baseEnvironment,
                    configRoot: configRoot,
                    timeout: min(timeout, 10)
                )
            } catch {
                return AntigravityAccountProbeResult(loggedIn: false, email: nil, hint: nil, identityKey: nil)
            }
        }
        let statusInvocation = isolatedInvocation(
            subcommandArguments: ["login", "--status"],
            configRoot: configRoot,
            isDefault: isDefault,
            baseEnvironment: baseEnvironment
        )
        let beforeOut = runCaptured(
            command: command,
            arguments: statusInvocation.arguments,
            environment: statusInvocation.environment,
            timeout: min(timeout, 10)
        )
        let before = parseLoginStatus(stdout: beforeOut.stdout, stderr: beforeOut.stderr, exitCode: beforeOut.exitCode)
        guard before.loggedIn else {
            return before
        }
        guard includeQuotas else {
            return before
        }

        let usageInvocation = isolatedInvocation(
            subcommandArguments: ["usage", "--json"],
            configRoot: configRoot,
            isDefault: isDefault,
            baseEnvironment: baseEnvironment
        )
        let usageOut = runCaptured(
            command: command,
            arguments: usageInvocation.arguments,
            environment: usageInvocation.environment,
            timeout: timeout
        )
        let afterOut = runCaptured(
            command: command,
            arguments: statusInvocation.arguments,
            environment: statusInvocation.environment,
            timeout: min(timeout, 10)
        )
        let after = parseLoginStatus(stdout: afterOut.stdout, stderr: afterOut.stderr, exitCode: afterOut.exitCode)
        guard after.loggedIn, identitiesConsistent(before: before, after: after) else {
            return AntigravityAccountProbeResult(
                loggedIn: after.loggedIn,
                email: after.email,
                hint: after.hint,
                identityKey: after.identityKey,
                quotaSummary: nil
            )
        }
        let quotaSummary = usageOut.exitCode == 0 ? parseUsageSummary(usageOut.stdout) : nil
        return AntigravityAccountProbeResult(
            loggedIn: true,
            email: after.email ?? before.email,
            hint: after.hint ?? before.hint,
            identityKey: after.identityKey ?? before.identityKey,
            quotaSummary: quotaSummary
        )
    }

    public static func identitiesConsistent(
        before: AntigravityAccountProbeResult,
        after: AntigravityAccountProbeResult
    ) -> Bool {
        guard before.loggedIn && after.loggedIn else { return false }
        if let lhs = before.identityKey, let rhs = after.identityKey {
            return AccountRegistry.identityKeysMatch(lhs, rhs)
        }
        if let lhs = before.email, let rhs = after.email {
            return lhs.caseInsensitiveCompare(rhs) == .orderedSame
        }
        return before.identityKey == after.identityKey && before.email == after.email
    }

    public static func parseLoginStatus(
        stdout: String,
        stderr: String,
        exitCode: Int32
    ) -> AntigravityAccountProbeResult {
        guard exitCode == 0 else {
            return AntigravityAccountProbeResult(loggedIn: false, email: nil, hint: nil, identityKey: nil)
        }
        let combined = [stdout, stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let lower = combined.lowercased()
        let negativePhrases = [
            "not logged in",
            "not signed in",
            "logged out",
            "signed out",
            "unauthenticated",
            "no active session",
            "not authenticated",
            "login required",
        ]
        if combined.isEmpty || negativePhrases.contains(where: { lower.contains($0) }) {
            return AntigravityAccountProbeResult(loggedIn: false, email: nil, hint: nil, identityKey: nil)
        }
        let email = extractEmail(from: combined)
        let hasPositiveCue = email != nil
            || lower.contains("logged in")
            || lower.contains("signed in")
            || lower.contains("authenticated")
        guard hasPositiveCue else {
            return AntigravityAccountProbeResult(loggedIn: false, email: nil, hint: nil, identityKey: nil)
        }
        let identityKey = email.map { "google::\($0.lowercased())" }
        let hint: String? = if let email {
            email
        } else {
            combined.split(separator: "\n").first.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        return AntigravityAccountProbeResult(
            loggedIn: true,
            email: email,
            hint: hint?.isEmpty == false ? hint : nil,
            identityKey: identityKey
        )
    }

    /// Extracts an email address from `agy login --status` output such as
    /// `"Signed in as alice@example.com."`, `"Signed in as alice@example.com (Pro)."`,
    /// or `"Signed in as: alice@example.com"`.
    public static func extractEmail(from text: String) -> String? {
        guard let match = text.firstMatch(of: #/[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/#) else {
            return nil
        }
        return String(match.0).lowercased()
    }

    public static func parseUsageSummary(_ text: String) -> String? {
        let data = Data(text.utf8)
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let command = root["command"] as? [String: Any],
            let payload = command["data"] as? [String: Any],
            let groups = payload["groups"] as? [[String: Any]] else {
            return nil
        }
        var parts: [String] = []
        for group in groups {
            let groupName = (group["name"] as? String) ?? ""
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            for bucket in buckets {
                guard let remaining = bucket["remaining_fraction"] as? Double, remaining.isFinite, (0...1).contains(remaining) else {
                    continue
                }
                let pct = Int((remaining * 100).rounded())
                let window = (bucket["window"] as? String) ?? (bucket["name"] as? String) ?? ""
                let label = [groupName, window].filter { !$0.isEmpty }.joined(separator: " ")
                parts.append(label.isEmpty ? "\(pct)% left" : "\(label): \(pct)% left")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private static func resolveExecutablePath(_ command: String, pathEnv: String?) -> String? {
        if command.hasPrefix("/") {
            return FileManager.default.isExecutableFile(atPath: command) ? command : nil
        }
        let paths = (pathEnv ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin")
            .split(separator: ":")
            .map(String.init)
        for dir in paths where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(command).path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        let localBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/\(command)").path
        if FileManager.default.isExecutableFile(atPath: localBin) {
            return localBin
        }
        return nil
    }

    private static func runCaptured(
        command: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) -> (exitCode: Int32, stdout: String, stderr: String, timedOut: Bool) {
        let process = Process()
        if command.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: command)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [command] + arguments
        }
        process.environment = environment
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return (127, "", error.localizedDescription, false)
        }
        final class PipeBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = Data()
            func set(_ data: Data) { lock.withLock { storage = data } }
            var data: Data { lock.withLock { storage } }
        }
        let stdoutBox = PipeBuffer()
        let stderrBox = PipeBuffer()
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            drainGroup.leave()
        }
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            drainGroup.leave()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        var timedOut = false
        if process.isRunning {
            timedOut = true
            process.terminate()
            let grace = Date().addingTimeInterval(0.5)
            while process.isRunning && Date() < grace {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        _ = drainGroup.wait(timeout: .now() + 2)
        // Keep readable CLI output when it contains malformed UTF-8.
        // swiftlint:disable:next optional_data_string_conversion
        let stdout = String(decoding: stdoutBox.data, as: UTF8.self)
        // swiftlint:disable:next optional_data_string_conversion
        let stderr = String(decoding: stderrBox.data, as: UTF8.self)
        return (process.terminationStatus, stdout, stderr, timedOut)
    }
}

/// Injectable dependency client for Antigravity isolation verification & identity
/// probing so unit tests remain deterministic and never touch the developer's
/// real `~/.gemini` or `agy` binary.
@DependencyClient
public struct AntigravityAccountProbeClient: Sendable {
    public var verifyManagedIsolation: @Sendable (_ executable: String, _ environment: [String: String]) throws -> Void = { _, _ in }
    public var supportsIsolatedNewerVersion: @Sendable (_ executable: String, _ environment: [String: String]) -> Bool = { _, _ in false }
    /// Non-blocking cache-only check (`R15`) safe to call synchronously on `@MainActor`.
    public var isIsolatedNewerVersionCached: @Sendable (_ executable: String, _ environment: [String: String]) -> Bool = { _, _ in false }
    public var probeLoginStatus: @Sendable (
        _ executable: String,
        _ configRoot: String,
        _ isDefault: Bool,
        _ baseEnvironment: [String: String]
    ) -> AntigravityAccountProbeResult? = { _, _, _, _ in nil }
}

extension AntigravityAccountProbeClient: DependencyKey {
    public static let liveValue = Self(
        verifyManagedIsolation: { executable, environment in
            try AntigravityAccountProbe.verifyManagedIsolation(executable: executable, environment: environment)
        },
        supportsIsolatedNewerVersion: { executable, environment in
            (try? AntigravityAccountProbe.verifyManagedIsolation(executable: executable, environment: environment)) != nil
        },
        isIsolatedNewerVersionCached: { executable, environment in
            AntigravityAccountProbe.isIsolationVerifiedCached(executable: executable, environment: environment)
        },
        probeLoginStatus: { executable, configRoot, isDefault, baseEnvironment in
            AntigravityAccountProbe.probe(
                command: executable,
                configRoot: configRoot,
                isDefault: isDefault,
                includeQuotas: false,
                baseEnvironment: baseEnvironment
            )
        }
    )

    public static let testValue = Self(
        verifyManagedIsolation: { _, _ in },
        supportsIsolatedNewerVersion: { _, _ in false },
        isIsolatedNewerVersionCached: { _, _ in false },
        probeLoginStatus: { _, _, _, _ in nil }
    )
}
