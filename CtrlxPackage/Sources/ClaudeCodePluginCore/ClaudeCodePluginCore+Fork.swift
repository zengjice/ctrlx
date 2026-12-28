import CryptoKit
import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation

struct ClaudeForkDefaultModelCacheEntry: Sendable {
    let model: String
    let resolvedExecutablePath: String
    let loginShellPath: String?
    let commandStamp: ClaudeForkDefaultModelCacheKey.FileStamp
    let expiresAt: ContinuousClock.Instant
}

struct ClaudeForkDefaultModelCacheKey: Hashable, Sendable {
    struct FileStamp: Hashable, Sendable {
        let path: String
        let exists: Bool
        let isRegularFile: Bool
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        static func read(_ path: String) -> Self {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            var info = stat()
            guard stat(resolved, &info) == 0 else {
                return Self(
                    path: resolved,
                    exists: false,
                    isRegularFile: false,
                    device: 0,
                    inode: 0,
                    size: 0,
                    modifiedSeconds: 0,
                    modifiedNanoseconds: 0,
                    changedSeconds: 0,
                    changedNanoseconds: 0
                )
            }
            return Self(
                path: resolved,
                exists: true,
                isRegularFile: (info.st_mode & S_IFMT) == S_IFREG,
                device: UInt64(info.st_dev),
                inode: UInt64(info.st_ino),
                size: Int64(info.st_size),
                modifiedSeconds: info.st_mtimespec.tv_sec,
                modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                changedSeconds: info.st_ctimespec.tv_sec,
                changedNanoseconds: info.st_ctimespec.tv_nsec
            )
        }
    }

    private static let processHMACKey = SymmetricKey(size: .bits256)

    let command: String
    let projectPath: String
    let shell: String
    let unsetEnvironment: [String]
    let environmentDigest: String
    let watchedFileStamps: [FileStamp]

    static func make(
        command: String,
        projectPath: String,
        shell: String,
        environment: [String: String],
        unsetEnvironment: [String],
        baseEnvironment: [String: String]
    ) -> Self {
        let home = baseEnvironment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        let zdotdir = baseEnvironment["ZDOTDIR"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? home
        let effectiveConfigRoot: String = if let override = environment["CLAUDE_CONFIG_DIR"], !override.isEmpty {
            override
        } else if !unsetEnvironment.contains("CLAUDE_CONFIG_DIR"),
                  let inherited = baseEnvironment["CLAUDE_CONFIG_DIR"], !inherited.isEmpty {
            inherited
        } else {
            "\(home)/.claude"
        }
        let stdProject = URL(fileURLWithPath: projectPath).standardizedFileURL.path

        var watchedPaths: [String] = [
            "\(zdotdir)/.zshenv",
            "\(zdotdir)/.zprofile",
            "\(zdotdir)/.zshrc",
            "\(zdotdir)/.zlogin",
            "\(home)/.bashrc",
            "\(home)/.bash_profile",
            "\(home)/.profile",
            "\(effectiveConfigRoot)/settings.json",
            "\(effectiveConfigRoot)/settings.local.json",
            "\(stdProject)/.claude/settings.json",
            "\(stdProject)/.claude/settings.local.json",
        ]
        watchedPaths = Array(Set(watchedPaths)).sorted()

        var hmacBytes = Data()
        for (key, value) in environment.sorted(by: { $0.key < $1.key }) {
            hmacBytes.append(contentsOf: "E:".utf8)
            hmacBytes.append(contentsOf: key.utf8)
            hmacBytes.append(0x3D)
            hmacBytes.append(contentsOf: value.utf8)
            hmacBytes.append(0x00)
        }
        for key in ["HOME", "ZDOTDIR", "PATH", "ANTHROPIC_MODEL", "CLAUDE_CONFIG_DIR"] {
            if let value = baseEnvironment[key] {
                hmacBytes.append(contentsOf: "B:".utf8)
                hmacBytes.append(contentsOf: key.utf8)
                hmacBytes.append(0x3D)
                hmacBytes.append(contentsOf: value.utf8)
                hmacBytes.append(0x00)
            }
        }
        let mac = HMAC<SHA256>.authenticationCode(for: hmacBytes, using: processHMACKey)
        let digest = mac.map { String(format: "%02x", $0) }.joined()

        return Self(
            command: command,
            projectPath: stdProject,
            shell: shell,
            unsetEnvironment: unsetEnvironment.sorted(),
            environmentDigest: digest,
            watchedFileStamps: watchedPaths.map(FileStamp.read)
        )
    }
}

extension ClaudeCodePluginCore {
    private static let forkDefaultModelCacheTTL: Duration = .seconds(300)

    func forkDefaultModel(command: String, projectPath: String, environment: [String: String], unsetEnvironment: [String]) async throws -> String {
        @Dependency(ProcessRunner.self) var runner
        #if os(macOS)
            let shell = LoginShellPath.resolveUserShell()
        #else
            let shell = "/bin/sh"
        #endif
        var probeEnvironment = ProcessInfo.processInfo.environment
        for key in [
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC",
            "DISABLE_AUTOUPDATER",
            "DISABLE_TELEMETRY",
            "DISABLE_ERROR_REPORTING",
        ] where probeEnvironment[key] == nil {
            probeEnvironment[key] = "1"
        }

        let cacheKey = ClaudeForkDefaultModelCacheKey.make(
            command: command,
            projectPath: projectPath,
            shell: shell,
            environment: environment,
            unsetEnvironment: unsetEnvironment,
            baseEnvironment: probeEnvironment
        )
        let now = ContinuousClock.now
        if let cached = forkDefaultModelCache[cacheKey] {
            // R09: Re-verify both (a) the exact regular executable vnode stamp AND
            // (b) for bare commands, that no newly installed executable earlier in
            // the login shell's PATH now shadows `resolvedExecutablePath`.
            let pathPriorityMatches: Bool = if command.contains("/") {
                true
            } else if let shellPath = cached.loginShellPath {
                ClaudeForkDefaultModel.firstExecutablePath(
                    command: command,
                    pathEnv: shellPath,
                    workingDirectory: projectPath
                ) == URL(fileURLWithPath: cached.resolvedExecutablePath).resolvingSymlinksInPath().path
            } else {
                false
            }
            if now < cached.expiresAt,
               pathPriorityMatches,
               cached.commandStamp.exists,
               cached.commandStamp.isRegularFile,
               ClaudeForkDefaultModelCacheKey.FileStamp.read(cached.resolvedExecutablePath) == cached.commandStamp {
                return cached.model
            }
            forkDefaultModelCache.removeValue(forKey: cacheKey)
        }

        let arguments = ClaudeForkDefaultModel.probeArguments(command: command, shell: shell, projectPath: projectPath, environment: environment, unsetEnvironment: unsetEnvironment)
        // Same metadata-only transport as model discovery: no prompt, hooks,
        // MCP servers or persisted conversation. Let the CLI merge its settings.
        let input = Data("""
        {"type":"control_request","request_id":"ctrlx-fork-initialize","request":{"subtype":"initialize"}}
        {"type":"control_request","request_id":"ctrlx-fork-defaults","request":{"subtype":"get_settings"}}

        """.utf8)
        // Interactive login shells need a terminal even when invoked with `-c`.
        // Without one, zsh can be stopped by job control and ignore the probe's
        // timeout signal. `script` supplies a PTY while preserving startup files.
        let probe = ["-q", "/dev/null", "/usr/bin/env"] + arguments
        let result = try await runner.runWithExactEnvironment("/usr/bin/script", probe, probeEnvironment, 15, 2 * 1_024 * 1_024, input)
        guard result.isSuccess, !result.outputTruncated else {
            throw AgentForkError("Claude Code could not read the default model for Fork. Check the CLI configuration and retry.")
        }
        let resolvedModel = try ClaudeForkDefaultModel.parse(result.stdout)

        // R09: Cache ONLY when the exact executed regular file path is confirmed
        // (reported by `command -v` inside the login shell, or explicit absolute
        // `command` path on disk when a test stub omits the shell marker). Never
        // cache shell functions/aliases or unresolvable/missing commands.
        let executedPath: String? = if let fromShell = ClaudeForkDefaultModel.parseResolvedCommand(result.stdout) {
            fromShell.hasPrefix("/") ? fromShell : nil
        } else if command.hasPrefix("/") {
            command
        } else {
            nil
        }
        let resolvedShellPath = ClaudeForkDefaultModel.parseResolvedPath(result.stdout)
        let barePathVerified: Bool = if command.contains("/") {
            true
        } else if let executedPath, let resolvedShellPath {
            ClaudeForkDefaultModel.firstExecutablePath(
                command: command,
                pathEnv: resolvedShellPath,
                workingDirectory: projectPath
            ) == URL(fileURLWithPath: executedPath).resolvingSymlinksInPath().path
        } else {
            false
        }
        if let executedPath, barePathVerified {
            let commandStamp = ClaudeForkDefaultModelCacheKey.FileStamp.read(executedPath)
            let afterKey = ClaudeForkDefaultModelCacheKey.make(
                command: command,
                projectPath: projectPath,
                shell: shell,
                environment: environment,
                unsetEnvironment: unsetEnvironment,
                baseEnvironment: probeEnvironment
            )
            if commandStamp.exists, commandStamp.isRegularFile, afterKey == cacheKey {
                if forkDefaultModelCache.count >= 32 {
                    forkDefaultModelCache = forkDefaultModelCache.filter { now < $0.value.expiresAt }
                    if forkDefaultModelCache.count >= 32 {
                        forkDefaultModelCache.removeAll(keepingCapacity: true)
                    }
                }
                forkDefaultModelCache[cacheKey] = ClaudeForkDefaultModelCacheEntry(
                    model: resolvedModel,
                    resolvedExecutablePath: executedPath,
                    loginShellPath: resolvedShellPath,
                    commandStamp: commandStamp,
                    expiresAt: ContinuousClock.now + Self.forkDefaultModelCacheTTL
                )
            }
        }
        return resolvedModel
    }
}

enum ClaudeForkDefaultModel {
    static let commandMarker = Data("\0CTRLX_FORK_CMD\0".utf8)
    static let pathMarker = Data("\0CTRLX_FORK_PATH\0".utf8)
    static let environmentMarker = Data("\0CTRLX_FORK_MODEL\0".utf8)

    static func probeArguments(command: String, shell: String, projectPath: String, environment: [String: String], unsetEnvironment: [String]) -> [String] {
        let executable = command.range(of: #"^[A-Za-z0-9_./-]+$"#, options: .regularExpression) != nil
            ? command : quote(command)
        let arguments = [
            "-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
            "--no-session-persistence", "--settings", "{\"disableAllHooks\":true}",
            "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}",
        ]
        // Match Fork: startup files run in the target directory before Provider
        // overrides. Keep bare command names so shell aliases/functions still apply.
        let script = (unsetEnvironment.map { "unset \(quote($0))" }
            + environment.sorted { $0.key < $1.key }.map { "export \($0.key)=\(quote($0.value))" }
            + [
                "unset CLAUDECODE",
                "printf '\\000CTRLX_FORK_CMD\\000%s\\000' \"$(command -v \(executable) 2>/dev/null || true)\"",
                "printf '\\000CTRLX_FORK_PATH\\000%s\\000' \"${PATH-}\"",
                "printf '\\000CTRLX_FORK_MODEL\\000%s\\000' \"${ANTHROPIC_MODEL-}\"",
                ([executable] + arguments.map(quote)).joined(separator: " "),
            ]).joined(separator: "\n")
        return ["-C", projectPath, shell, "-ilc", script]
    }

    static func parseResolvedCommand(_ data: Data) -> String? {
        parseMarkerValue(commandMarker, in: data)
    }

    static func parseResolvedPath(_ data: Data) -> String? {
        parseMarkerValue(pathMarker, in: data)
    }

    static func firstExecutablePath(command: String, pathEnv: String, workingDirectory: String) -> String? {
        guard !command.isEmpty, !command.contains("/") else { return nil }
        let fm = FileManager.default
        let baseDirectoryURL: URL? = workingDirectory.hasPrefix("/")
            ? URL(fileURLWithPath: workingDirectory, isDirectory: true)
            : nil
        for rawEntry in pathEnv.split(separator: ":", omittingEmptySubsequences: false) {
            let directoryURL: URL
            if rawEntry.hasPrefix("/") {
                directoryURL = URL(fileURLWithPath: String(rawEntry), isDirectory: true)
            } else {
                guard let baseDirectoryURL else { return nil }
                directoryURL = rawEntry.isEmpty
                    ? baseDirectoryURL
                    : URL(fileURLWithPath: String(rawEntry), isDirectory: true, relativeTo: baseDirectoryURL).standardizedFileURL
            }
            let candidate = directoryURL.appendingPathComponent(command).path
            if fm.isExecutableFile(atPath: candidate) {
                var info = stat()
                let resolved = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
                if stat(resolved, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
                    return resolved
                }
            }
        }
        return nil
    }

    private static func parseMarkerValue(_ markerBytes: Data, in data: Data) -> String? {
        guard
            let marker = data.range(of: markerBytes),
            let end = data[marker.upperBound...].firstIndex(of: 0),
            let resolved = String(data: data[marker.upperBound..<end], encoding: .utf8) else {
            return nil
        }
        let trimmed = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    static func parse(_ data: Data) throws -> String {
        // Ignore startup output and read only the model variable, not the full
        // shell environment (which can contain credentials). NUL preserves bytes.
        guard
            let marker = data.range(of: environmentMarker),
            let end = data[marker.upperBound...].firstIndex(of: 0),
            let shellModel = String(data: data[marker.upperBound..<end], encoding: .utf8) else {
            throw AgentForkError("The login shell did not return the model configuration for Fork.")
        }
        for line in String(decoding: data[(end + 1)...], as: UTF8.self).split(separator: "\n") {
            guard
                let message = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                message["type"] as? String == "control_response",
                let envelope = message["response"] as? [String: Any],
                envelope["request_id"] as? String == "ctrlx-fork-defaults",
                envelope["subtype"] as? String == "success",
                let response = envelope["response"] as? [String: Any],
                let effective = response["effective"] as? [String: Any] else { continue }
            let environment = effective["env"] as? [String: Any]
            // Claude applies settings.env over the launch environment. Keep the
            // selector, including opusplan; applied.model is only the current phase.
            let model = environment?["ANTHROPIC_MODEL"] as? String ?? shellModel
            if !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return model
            }
            if let configured = effective["model"] as? String, !configured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return configured
            }
            // ANTHROPIC_MODEL treats "default" literally, unlike --model.
            // With no selector, use the CLI's resolved fresh-launch model.
            if
                let applied = response["applied"] as? [String: Any],
                let resolved = applied["model"] as? String,
                !resolved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                resolved != "default" {
                return resolved
            }
            break
        }
        throw AgentForkError("Claude Code did not return its default model for Fork. Update the CLI and retry.")
    }
}
