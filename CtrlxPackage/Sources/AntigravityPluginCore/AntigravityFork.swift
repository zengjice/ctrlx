import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AntigravityPluginCore: AgentSourceSessionForking, AgentProviderForking {
    public nonisolated var forkHasSideEffects: Bool {
        true
    }

    public func validateFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation?, inheriting: Bool, targetProviderID: String? = nil) async throws {
        _ = try await validatedForkPlan(sessionID, directory: projectPath, source: invocation, inherit: inheriting, targetProviderID: targetProviderID)
    }

    public func commandForFork(sessionID: String, projectPath: String, targetProviderID: String?) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: nil, inherit: false, targetProviderID: targetProviderID)
    }

    public func commandForFork(sessionID: String, projectPath: String, targetProviderID: String?, locatingWith invocation: AgentResumeInvocation?) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: invocation, inherit: false, targetProviderID: targetProviderID)
    }

    public func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: nil, inherit: false)
    }

    public func commandForFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: invocation, inherit: false)
    }

    public func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: invocation, inherit: true)
    }

    private func validatedForkPlan(
        _ sessionID: String,
        directory: String,
        source: AgentResumeInvocation?,
        inherit: Bool,
        targetProviderID: String? = nil
    ) async throws -> (executable: String, root: String, command: LaunchCommand) {
        let descriptor = try await recoveryDescriptor(sessionID: sessionID, projectPath: directory, invocation: source)
        if inherit, let reason = descriptor.automaticResumeUnavailableReason {
            throw AgentResumeConfigurationError(reason)
        }
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
        guard descriptor.configurationRoot == defaultRoot else { throw AgentResumeConfigurationError("The native agy terminal does not select alternate Gemini directories. Fork this configuration in its terminal.") }
        guard
            directory.hasPrefix("/"), !directory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
            source?.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else { throw AgentResumeConfigurationError("Choose an absolute Antigravity Fork directory and supported configuration.") }
        @Dependency(AntigravitySessionClient.self) var sessions
        @Dependency(ProcessRunner.self) var process
        let executable = descriptor.executable ?? command
        let version = try await process.run(executable, ["--version"], ["TMUX_PANE": ""], 10)
        guard version.isSuccess, supportsWorkflowCLI(version.stdoutString), VersionCompatibility.compare(version.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines), "1.5.26") != .orderedAscending else {
            throw AgentResumeConfigurationError("Native Fork requires agy 1.5.26 or later in the 1.5 release series.")
        }
        try await sessions.verify(descriptor.configurationRoot, sessionID)
        var arguments = inherit ? try Self.capture(source?.arguments ?? []) : Self.terminalLaunchArguments
        if inherit {
            let modelOverrides = source?.modelSelection.map(Self.nativeModelArguments(for:)) ?? []
            // Combined variant IDs (e.g. `claude-sonnet-5-5-high`) conflict with a separate
            // `--effort` flag in agy 1.5.26; strip any inherited `--effort` when overriding
            // with a variant or fixed-effort model selection.
            let stripsEffort = source?.modelSelection != nil && !modelOverrides.contains(where: { $0.0 == "--effort" })
            let ignored: Set<String> = stripsEffort ? ["--project", "--effort"] : ["--project"]
            arguments = try AgentResumeArguments.capture(arguments, values: ["--model", "--effort", "--mode", "--agent", "--add-dir", "--project", "--settings"], flags: ["--sandbox", "--dangerously-skip-permissions"], ignoredValues: ignored, ignoredFlags: [], valueOverrides: modelOverrides)
        }
        let id = inherit ? (descriptor.providerID ?? "cli") : (targetProviderID ?? nativeAuthentication)
        var environment = inherit ? try Self.authenticationEnvironment(descriptor) : [:]
        environment["ANTIGRAVITY_GEMINI_DIR"] = descriptor.configurationRoot
        let launch = try await authenticated(.init(command: executable, args: arguments, env: environment), providerID: id)
        return (executable, descriptor.configurationRoot, launch)
    }

    private func fork(_ sessionID: String, directory: String, source: AgentResumeInvocation?, inherit: Bool, targetProviderID: String? = nil) async throws -> AgentForkLaunch {
        let plan: (executable: String, root: String, command: LaunchCommand)
        do {
            plan = try await validatedForkPlan(sessionID, directory: directory, source: source, inherit: inherit, targetProviderID: targetProviderID)
        } catch where inherit {
            throw AgentForkPreflightError(error)
        }
        @Dependency(AntigravitySessionClient.self) var sessions
        @Dependency(AntigravityACPClient.self) var acp
        // ACP owns the database mutation. No file copying or writes to the source.
        let child = try await acp.fork(plan.executable, plan.root, sessionID, directory)
        try await sessions.verify(plan.root, child)
        return .init(command: .init(command: plan.executable, args: plan.command.args + ["--conversation", child], env: plan.command.env, unsetEnvironment: plan.command.unsetEnvironment))
    }
}
