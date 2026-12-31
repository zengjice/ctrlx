#if os(macOS)
    import CtrlxCore
    import CtrlxNetworking
    import Dependencies
    import DependenciesMacros
    import Foundation

    /// Bundled CLIs with a verified official native installer, not plugin IDs in general.
    package enum InstallableAgentCLI: String, CaseIterable, Identifiable, Sendable {
        case codex
        case claudeCode = "claude-code"
        case antigravity

        package var id: String {
            rawValue
        }

        package var name: String {
            switch self { case .codex: "Codex"
            case .claudeCode: "Claude Code"
            case .antigravity: "Antigravity CLI" }
        }

        package var cliDisplayName: String {
            name.hasSuffix(" CLI") ? name : "\(name) CLI"
        }

        package var command: String {
            switch self { case .codex: "codex"
            case .claudeCode: "claude"
            case .antigravity: "agy" }
        }

        package var installerURL: String {
            switch self { case .codex: "https://chatgpt.com/codex/install.sh"
            case .claudeCode: "https://claude.ai/install.sh"
            case .antigravity: "https://antigravity.google/cli/install.sh" }
        }

        package var installerShell: String {
            self == .codex ? "/bin/sh" : "/bin/bash"
        }

        package var latestVersionURL: URL? {
            switch self {
            case .codex:
                URL(string: "https://registry.npmjs.org/@openai%2Fcodex/latest")
            case .claudeCode:
                URL(string: "https://registry.npmjs.org/@anthropic-ai%2Fclaude-code/latest")
            case .antigravity:
                #if arch(arm64)
                    URL(string: "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/darwin_arm64.json")
                #else
                    URL(string: "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/darwin_amd64.json")
                #endif
            }
        }

        package func nativePath(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
            home.appendingPathComponent(".local/bin/\(command)").path
        }
    }

    package struct AgentCLIReleaseSource: Equatable, Sendable {
        package enum Format: Equatable, Sendable {
            case jsonVersion
            case plainText
        }

        package let url: URL
        package let format: Format
    }

    package enum AgentCLIVersion {
        package static func number(in value: String) -> String? {
            value.range(of: #"\d+(?:\.\d+)+"#, options: .regularExpression).map { String(value[$0]) }
        }

        package static func isNewer(_ candidate: String, than installed: String) -> Bool {
            guard
                let candidate = number(in: candidate),
                let installed = number(in: installed)
            else { return false }
            return VersionCompatibility.compare(candidate, installed) == .orderedDescending
        }
    }

    package enum AgentCLIAvailability: Equatable, Sendable {
        case missing
        case available(path: String, version: String, requiresPathRepair: Bool = false)
        case unavailable(String)

        package var isMissing: Bool {
            self == .missing
        }
    }

    package struct AgentCLIError: LocalizedError, Sendable {
        package let message: String

        package init(message: String) {
            self.message = message
        }

        package var errorDescription: String? {
            message
        }
    }

    package enum AgentCLIInstallEvent: Sendable {
        case phase(String)
        case output(String)
    }

    @DependencyClient
    package struct AgentCLIClient: Sendable {
        package var inspect: @Sendable (InstallableAgentCLI, _ command: String) async -> AgentCLIAvailability = { _, _ in
            .unavailable("CLI detection is not configured.")
        }

        package var install: @Sendable (InstallableAgentCLI, _ event: @Sendable (AgentCLIInstallEvent) async -> Void) async throws -> Void
        package var managedInstallation: @Sendable (InstallableAgentCLI, _ command: String) async -> AgentCLIManagedInstallation? = { _, _ in nil }
        package var maintain: @Sendable (AgentCLIMaintenanceAction, AgentCLIManagedInstallation, _ event: @Sendable (AgentCLIInstallEvent) async -> Void) async throws -> Void
        package var latestVersion: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) async throws -> String = { _, _ in
            throw AgentCLIError(message: "Update checks are not configured.")
        }

        package var releaseSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
            AgentCLIClient.releaseSource(for: agent, installation: installation)
        }

        package var latestVersionForSource: (@Sendable (InstallableAgentCLI, AgentCLIReleaseSource) async throws -> String)?
        package var resolveExecutable: (@Sendable (InstallableAgentCLI, _ command: String) async -> String?)?
    }

    extension AgentCLIClient {
        package init(
            inspect: @escaping @Sendable (InstallableAgentCLI, _ command: String) async -> AgentCLIAvailability,
            install: @escaping @Sendable (InstallableAgentCLI, _ event: @Sendable (AgentCLIInstallEvent) async -> Void) async throws -> Void,
            managedInstallation: @escaping @Sendable (InstallableAgentCLI, _ command: String) async -> AgentCLIManagedInstallation?,
            maintain: @escaping @Sendable (AgentCLIMaintenanceAction, AgentCLIManagedInstallation, _ event: @Sendable (AgentCLIInstallEvent) async -> Void) async throws -> Void,
            latestVersion: @escaping @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) async throws -> String
        ) {
            self.init(
                inspect: inspect,
                install: install,
                managedInstallation: managedInstallation,
                maintain: maintain,
                latestVersion: latestVersion,
                releaseSource: { agent, installation in
                    Self.releaseSource(for: agent, installation: installation)
                },
                latestVersionForSource: nil,
                resolveExecutable: nil
            )
        }

        package init(
            inspect: @escaping @Sendable (InstallableAgentCLI, _ command: String) async -> AgentCLIAvailability,
            install: @escaping @Sendable (InstallableAgentCLI, _ event: @Sendable (AgentCLIInstallEvent) async -> Void) async throws -> Void,
            managedInstallation: @escaping @Sendable (InstallableAgentCLI, _ command: String) async -> AgentCLIManagedInstallation?,
            maintain: @escaping @Sendable (AgentCLIMaintenanceAction, AgentCLIManagedInstallation, _ event: @Sendable (AgentCLIInstallEvent) async -> Void) async throws -> Void,
            latestVersion: @escaping @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) async throws -> String,
            releaseSource: @escaping @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource?
        ) {
            self.init(
                inspect: inspect,
                install: install,
                managedInstallation: managedInstallation,
                maintain: maintain,
                latestVersion: latestVersion,
                releaseSource: releaseSource,
                latestVersionForSource: nil,
                resolveExecutable: nil
            )
        }
    }

    extension AgentCLIClient: DependencyKey {
        package static var liveValue: Self {
            Self(
                inspect: { agent, command in
                    @Dependency(LoginShellPath.self) var loginPath
                    let path = ProcessRunner.effectivePath(resolved: loginPath.resolve(), inherited: ProcessInfo.processInfo.environment["PATH"])
                    return await inspect(agent, command: command, searchPath: path)
                },
                install: { agent, event in
                    try await AgentCLIMaintenance.installOfficial(agent, event: event)
                    guard let installation = AgentCLIManagedInstallation.discover(agent, launcherPath: agent.nativePath()) else {
                        throw AgentCLIError(message: "Installer finished, but its native installation layout could not be verified.")
                    }
                    try await AgentCLIMaintenance.repair(installation, event: event)
                },
                managedInstallation: { agent, command in
                    @Dependency(LoginShellPath.self) var loginPath
                    let path = ProcessRunner.effectivePath(resolved: loginPath.resolve(), inherited: ProcessInfo.processInfo.environment["PATH"])
                    guard let executable = executable(agent, command: command, searchPath: path)?.path else { return nil }
                    return AgentCLIManagedInstallation.discover(agent, launcherPath: executable)
                },
                maintain: { action, installation, event in
                    try await AgentCLIMaintenance.perform(action, installation: installation, event: event)
                },
                latestVersion: { agent, installation in
                    try await latestVersion(for: agent, installation: installation)
                },
                releaseSource: { agent, installation in
                    releaseSource(for: agent, installation: installation)
                },
                latestVersionForSource: { agent, source in
                    try await latestVersion(for: agent, source: source)
                },
                resolveExecutable: { agent, command in
                    await resolveExecutablePath(agent, command: command)
                }
            )
        }

        @concurrent
        private static func resolveExecutablePath(_ agent: InstallableAgentCLI, command: String) async -> String? {
            @Dependency(LoginShellPath.self) var loginPath
            let path = ProcessRunner.effectivePath(resolved: loginPath.resolve(), inherited: ProcessInfo.processInfo.environment["PATH"])
            return executable(agent, command: command, searchPath: path)?.path
        }

        private static let claudeManagedControlKeys: Set = [
            "managedSourcesBehavior",
            "wslInheritsWindowsSettings",
        ]

        package static func releaseSource(
            for agent: InstallableAgentCLI,
            installation: AgentCLIManagedInstallation? = nil,
            environment: [String: String] = ProcessInfo.processInfo.environment,
            managedSettingsDirectory: URL = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode"),
            managedPreferencesDirectory: URL = URL(fileURLWithPath: "/Library/Managed Preferences"),
            userName: String = NSUserName()
        ) -> AgentCLIReleaseSource? {
            switch (agent, installation?.source) {
            case (.claudeCode, .homebrew(_, "claude-code")):
                return URL(string: "https://formulae.brew.sh/api/cask/claude-code.json")
                    .map { .init(url: $0, format: .jsonVersion) }
            case (.claudeCode, .homebrew(_, "claude-code@latest")):
                return URL(string: "https://formulae.brew.sh/api/cask/claude-code@latest.json")
                    .map { .init(url: $0, format: .jsonVersion) }
            case (.codex, .homebrew(_, "codex")):
                return URL(string: "https://formulae.brew.sh/api/cask/codex.json")
                    .map { .init(url: $0, format: .jsonVersion) }
            case let (.claudeCode, .nativeClaude(homePath)):
                let channel = claudeAutoUpdatesChannel(
                    home: URL(fileURLWithPath: homePath),
                    environment: environment,
                    managedSettingsDirectory: managedSettingsDirectory,
                    managedPreferencesDirectory: managedPreferencesDirectory,
                    userName: userName
                )
                let endpoint = channel == "stable"
                    ? "https://downloads.claude.ai/claude-code-releases/stable"
                    : "https://downloads.claude.ai/claude-code-releases/latest"
                return URL(string: endpoint).map { .init(url: $0, format: .plainText) }
            default:
                return agent.latestVersionURL.map { .init(url: $0, format: .jsonVersion) }
            }
        }

        package static func claudeAutoUpdatesChannel(
            home: URL,
            environment: [String: String] = ProcessInfo.processInfo.environment,
            managedSettingsDirectory: URL = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode"),
            managedPreferencesDirectory: URL = URL(fileURLWithPath: "/Library/Managed Preferences"),
            userName: String = NSUserName()
        ) -> String? {
            if let managedPrefs = readClaudeManagedPreferences(directory: managedPreferencesDirectory, userName: userName) {
                let hasPolicyKey = managedPrefs.contains { key, value in
                    !claudeManagedControlKeys.contains(key) && !(value is NSNull)
                }
                if let channel = normalizedClaudeChannel(managedPrefs["autoUpdatesChannel"]) {
                    return channel
                }
                let behavior = (managedPrefs["managedSourcesBehavior"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if hasPolicyKey, behavior != "merge" {
                    return readUserClaudeChannel(home: home, environment: environment)
                }
            }
            if let managedFileChannel = readClaudeManagedSettingsChannel(directory: managedSettingsDirectory) {
                return managedFileChannel
            }
            return readUserClaudeChannel(home: home, environment: environment)
        }

        private static func readUserClaudeChannel(home: URL, environment: [String: String]) -> String? {
            let configDir: URL
            if let configured = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !configured.isEmpty {
                if configured == "~" {
                    configDir = home
                } else if configured.hasPrefix("~/") {
                    configDir = home.appendingPathComponent(String(configured.dropFirst(2)))
                } else {
                    configDir = URL(fileURLWithPath: configured)
                }
            } else {
                configDir = home.appendingPathComponent(".claude")
            }
            let settings = readJSONObject(at: configDir.appendingPathComponent("settings.json"))
            return normalizedClaudeChannel(settings?["autoUpdatesChannel"])
        }

        private static func readClaudeManagedPreferences(directory: URL, userName: String) -> [String: Any]? {
            var candidates = [directory.appendingPathComponent("com.anthropic.claudecode.plist")]
            if !userName.isEmpty {
                candidates.append(
                    directory
                        .appendingPathComponent(userName)
                        .appendingPathComponent("com.anthropic.claudecode.plist")
                )
            }
            var merged: [String: Any] = [:]
            var loadedAny = false
            for candidate in candidates {
                guard let plist = readPropertyListDictionary(at: candidate) else { continue }
                loadedAny = true
                for (key, value) in plist {
                    merged[key] = value
                }
            }
            return loadedAny ? merged : nil
        }

        private static func readClaudeManagedSettingsChannel(directory: URL) -> String? {
            var files = [directory.appendingPathComponent("managed-settings.json")]
            let dropInDirectory = directory.appendingPathComponent("managed-settings.d")
            if let names = try? FileManager.default.contentsOfDirectory(atPath: dropInDirectory.path) {
                let dropIns = names
                    .filter { !$0.hasPrefix(".") && $0.hasSuffix(".json") }
                    .sorted()
                    .map { dropInDirectory.appendingPathComponent($0) }
                files.append(contentsOf: dropIns)
            }
            var resolved: String?
            for file in files {
                guard
                    let object = readJSONObject(at: file),
                    let channel = normalizedClaudeChannel(object["autoUpdatesChannel"])
                else { continue }
                resolved = channel
            }
            return resolved
        }

        private static func normalizedClaudeChannel(_ raw: Any?) -> String? {
            guard let value = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                return nil
            }
            return (value == "stable" || value == "latest") ? value : nil
        }

        private static func readBoundedRegularFile(at url: URL, maxBytes: Int = 1_048_576) -> Data? {
            let resolvedURL = url.resolvingSymlinksInPath()
            guard
                let attributes = try? FileManager.default.attributesOfItem(atPath: resolvedURL.path),
                (attributes[.type] as? FileAttributeType) == .typeRegular,
                let size = attributes[.size] as? NSNumber,
                size.intValue <= maxBytes
            else {
                return nil
            }
            return try? Data(contentsOf: resolvedURL)
        }

        private static func readJSONObject(at url: URL) -> [String: Any]? {
            guard
                let data = readBoundedRegularFile(at: url),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                return nil
            }
            return object
        }

        private static func readPropertyListDictionary(at url: URL) -> [String: Any]? {
            guard
                let data = readBoundedRegularFile(at: url),
                let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
            else {
                return nil
            }
            return plist
        }

        package static func parseLatestVersion(
            from data: Data,
            format: AgentCLIReleaseSource.Format,
            agent: InstallableAgentCLI
        ) throws -> String {
            let maxBytes = format == .jsonVersion ? 1_048_576 : 1_024
            guard data.count <= maxBytes else {
                throw AgentCLIError(message: "The \(agent.name) release response is unexpectedly large.")
            }
            switch format {
            case .jsonVersion:
                struct Release: Decodable { let version: String }
                let release = try JSONDecoder().decode(Release.self, from: data)
                guard let version = AgentCLIVersion.number(in: release.version) else {
                    throw AgentCLIError(message: "The \(agent.name) release source returned an invalid version.")
                }
                return version
            case .plainText:
                guard let decoded = String(bytes: data, encoding: .utf8) else {
                    throw AgentCLIError(message: "The \(agent.name) release source returned an invalid version.")
                }
                let raw = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                guard
                    !raw.isEmpty,
                    raw.count <= 64,
                    raw.wholeMatch(of: /^v?\d+(?:\.\d+)+(?:-[0-9A-Za-z.-]+)?$/) != nil,
                    let version = AgentCLIVersion.number(in: raw)
                else {
                    throw AgentCLIError(message: "The \(agent.name) release source returned an invalid version.")
                }
                return version
            }
        }

        package static func latestVersion(
            for agent: InstallableAgentCLI,
            source: AgentCLIReleaseSource
        ) async throws -> String {
            var request = URLRequest(url: source.url)
            request.timeoutInterval = 15
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue(source.format == .jsonVersion ? "application/json" : "text/plain", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
                throw AgentCLIError(message: "The \(agent.name) release source did not respond successfully.")
            }
            return try parseLatestVersion(from: data, format: source.format, agent: agent)
        }

        package static func latestVersion(
            for agent: InstallableAgentCLI,
            installation: AgentCLIManagedInstallation? = nil,
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) async throws -> String {
            guard let source = releaseSource(for: agent, installation: installation, environment: environment) else {
                throw AgentCLIError(message: "The release source for \(agent.name) is invalid.")
            }
            return try await latestVersion(for: agent, source: source)
        }

        /// An explicitly configured command is authoritative. A broken command is not a missing installation.
        package static func inspect(
            _ agent: InstallableAgentCLI, command: String, searchPath: String,
            home: URL = FileManager.default.homeDirectoryForCurrentUser
        ) async -> AgentCLIAvailability {
            guard let resolved = executable(agent, command: command, searchPath: searchPath, home: home) else {
                return .missing
            }
            let executable = resolved.path
            guard FileManager.default.isExecutableFile(atPath: executable) else {
                return .unavailable("Configured command is missing or not executable: \(command). Check its path in Agents settings.")
            }
            do {
                let output = VersionOutput()
                let exit = try await AgentCLIProcess.run(executable: executable, arguments: ["--version"], environment: ["PATH": searchPath], timeout: 5, output: { await output.append($0) })
                let version = await output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard exit == 0, !version.isEmpty else {
                    return .unavailable("\(executable) could not report its version (exit \(exit)). Check the command in Agents settings.")
                }
                return .available(path: executable, version: String(version.prefix(200)), requiresPathRepair: resolved.requiresPathRepair)
            } catch {
                return .unavailable("Cannot run \(executable): \(error.localizedDescription)")
            }
        }

        private static func executable(
            _ agent: InstallableAgentCLI, command: String, searchPath: String,
            home: URL = FileManager.default.homeDirectoryForCurrentUser
        ) -> (path: String, requiresPathRepair: Bool)? {
            let explicitPath = command.contains("/")
            let commandCandidates = explicitPath ? [NSString(string: command).expandingTildeInPath]
                : searchPath.split(separator: ":").map { URL(fileURLWithPath: String($0)).appendingPathComponent(command).path }
            var candidates = commandCandidates
            if command == agent.command {
                candidates += [agent.nativePath(home: home), "/opt/homebrew/bin/\(command)", "/usr/local/bin/\(command)"]
                if agent == .claudeCode {
                    candidates.append(home.appendingPathComponent(".claude/local/claude").path)
                }
            }
            guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                if command == agent.command, !candidates.contains(where: { FileManager.default.fileExists(atPath: $0) }) {
                    return nil
                }
                return (candidates.first ?? command, false)
            }
            return (executable, !commandCandidates.contains(executable))
        }

        private actor VersionOutput {
            package var text = ""
            package func append(_ value: String) {
                text = String((text + value).suffix(8_192))
            }
        }
    }
#endif
