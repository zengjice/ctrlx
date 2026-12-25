import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension OpenCodePluginCore: AgentSourceSessionForking, AgentSessionResuming {
    static let configurationNames: Set = ["OPENCODE_CONFIG_DIR", "OPENCODE_CONFIG", "OPENCODE_DB", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"]

    static func configuration(_ values: [String: String]) throws -> [String: String] {
        guard values.allSatisfy({ configurationNames.contains($0.key) && $0.value.hasPrefix("/") && !$0.value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else {
            throw AgentResumeConfigurationError("OpenCode configuration locations must be verified absolute paths.")
        }
        return values
    }

    static func capture(_ arguments: [String], model: String? = nil) throws -> [String] {
        try AgentResumeArguments.capture(arguments, values: ["--model", "--agent", "--replay-limit"], flags: ["--auto", "--mini", "--pure", "--no-replay"], ignoredValues: ["--session", "--prompt"], ignoredFlags: ["--continue", "--fork"], aliases: ["-m": "--model", "-s": "--session", "-c": "--continue"], valueOverrides: model.map { [("--model", $0)] } ?? [])
    }

    private func verifySession(_ id: String, executable: String, environment: [String: String]) async throws -> String {
        guard id.wholeMatch(of: /ses_[A-Za-z0-9]{1,128}/) != nil else { throw AgentResumeConfigurationError("Invalid OpenCode conversation ID.") }
        @Dependency(ProcessRunner.self) var process
        var environment = environment
        environment["TMUX_PANE"] = ""
        let version = try await process.run(executable, ["--version"], environment, 10)
        guard version.isSuccess, supportsWorkflowCLI(version.stdoutString) else { throw AgentResumeConfigurationError("Fork and Resume require OpenCode 1.18.x.") }
        let result = try await process.run(executable, ["export", "--pure", id], environment, 20)
        struct Info: Decodable { let id: String
            let directory: String
            let parentID: String?
        }
        struct Export: Decodable { let info: Info }
        guard
            result.isSuccess, !result.outputTruncated,
            let data = result.stdoutString.data(using: .utf8), let exported = try? JSONDecoder().decode(Export.self, from: data),
            exported.info.id == id, exported.info.directory.hasPrefix("/"), exported.info.parentID == nil else {
            throw AgentResumeConfigurationError("The native OpenCode conversation is unavailable or is not a root session. Check its configuration and data directory.")
        }
        return exported.info.directory
    }

    public func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
        try await fork(sessionID: sessionID, projectPath: projectPath, source: nil, inherit: false)
    }

    public func commandForFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID: sessionID, projectPath: projectPath, source: invocation, inherit: false)
    }

    public func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID: sessionID, projectPath: projectPath, source: invocation, inherit: true)
    }

    private func fork(sessionID: String, projectPath: String, source: AgentResumeInvocation?, inherit: Bool) async throws -> AgentForkLaunch {
        guard projectPath.hasPrefix("/") else { throw AgentResumeConfigurationError("Choose an absolute Host directory.") }
        let environment = try Self.configuration((source?.configurationRoots ?? [:]).filter { Self.configurationNames.contains($0.key) })
        let executable = source?.executable ?? command
        if let version = source?.version, !supportsWorkflowCLI(version) {
            throw AgentResumeConfigurationError("OpenCode Fork requires a verified 1.18.x CLI.")
        }
        let sourceDirectory = try await verifySession(sessionID, executable: executable, environment: environment)
        guard URL(fileURLWithPath: sourceDirectory).standardizedFileURL == URL(fileURLWithPath: projectPath).standardizedFileURL else {
            throw AgentResumeConfigurationError("OpenCode 1.18 Fork keeps the source conversation directory. Use current-directory Fork; other-directory and worktree Fork are not supported by this CLI.")
        }
        let options = try inherit ? Self.capture(source?.arguments ?? [], model: source?.modelSelection?.model) : []
        return .init(command: .init(command: executable, args: options + ["--session", sessionID, "--fork"], env: environment))
    }

    public func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?) async throws -> AgentResumeDescriptor {
        let roots = try Self.configuration((invocation?.configurationRoots ?? [:]).filter { Self.configurationNames.contains($0.key) })
        let root = roots["OPENCODE_CONFIG_DIR"] ?? URL(fileURLWithPath: roots["XDG_CONFIG_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config").path).appendingPathComponent("opencode").path
        return try .init(pluginID: Self.pluginID, sessionID: sessionID, projectPath: projectPath, configurationRoot: root, usesDefaultConfiguration: roots.isEmpty, executable: invocation?.executable ?? command, cliVersion: invocation?.version, arguments: Self.capture(invocation?.arguments ?? []), automaticResumeUnavailableReason: invocation == nil ? "The OpenCode startup configuration has not been recorded." : nil, configurationRoots: roots)
    }

    public func manualResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, unavailableCaptureReason _: String?) async -> String? {
        descriptor.automaticResumeUnavailableReason
    }

    public func commandForResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        guard descriptor.pluginID == Self.pluginID, descriptor.projectPath.hasPrefix("/"), descriptor.configurationRoot.hasPrefix("/") else {
            throw AgentResumeConfigurationError("Invalid OpenCode recovery configuration.")
        }
        if let reason = descriptor.automaticResumeUnavailableReason {
            throw AgentResumeConfigurationError(reason)
        }
        let executable = descriptor.executable ?? command
        let environment = try Self.configuration(descriptor.configurationRoots ?? ["OPENCODE_CONFIG_DIR": descriptor.configurationRoot])
        let sourceDirectory = try await verifySession(descriptor.sessionID, executable: executable, environment: environment)
        guard URL(fileURLWithPath: sourceDirectory).standardizedFileURL == URL(fileURLWithPath: descriptor.projectPath).standardizedFileURL else {
            throw AgentResumeConfigurationError("The OpenCode conversation directory changed. Resume it in its native directory.")
        }
        return try .init(command: .init(command: executable, args: Self.capture(descriptor.arguments) + ["--session", descriptor.sessionID], env: environment))
    }
}
