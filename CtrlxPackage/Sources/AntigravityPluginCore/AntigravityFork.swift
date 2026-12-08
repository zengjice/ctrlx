import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AntigravityPluginCore: AgentSourceSessionForking {
    public func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: nil, inherit: false)
    }

    public func commandForFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: invocation, inherit: false)
    }

    public func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: invocation, inherit: true)
    }

    private func fork(_ sessionID: String, directory: String, source: AgentResumeInvocation?, inherit: Bool) async throws -> AgentForkLaunch {
        let descriptor = try await recoveryDescriptor(sessionID: sessionID, projectPath: directory, invocation: source)
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
        guard descriptor.configurationRoot == defaultRoot else { throw AgentResumeConfigurationError("The native agy terminal does not select alternate Gemini directories. Fork this configuration in its terminal.") }
        guard
            directory.hasPrefix("/"), !directory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
            source?.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else { throw AgentResumeConfigurationError("Choose an absolute Antigravity Fork directory and supported configuration.") }
        @Dependency(AntigravitySessionClient.self) var sessions
        @Dependency(AntigravityACPClient.self) var acp
        @Dependency(ProcessRunner.self) var process
        let executable = descriptor.executable ?? command
        let version = try await process.run(executable, ["--version"], ["TMUX_PANE": ""], 10)
        guard version.isSuccess, supportsWorkflowCLI(version.stdoutString), VersionCompatibility.compare(version.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines), "1.5.26") != .orderedAscending else {
            throw AgentResumeConfigurationError("Native Fork requires agy 1.5.26 or later in the 1.5 release series.")
        }
        try await sessions.verify(descriptor.configurationRoot, sessionID)
        var arguments = inherit ? try Self.capture(source?.arguments ?? []) : Self.terminalLaunchArguments
        if inherit {
            let modelOverrides = source?.forkModelSelection.map { model in
                [("--model", model.model)] + (model.effort.map { [("--effort", $0)] } ?? [])
            } ?? []
            arguments = try AgentResumeArguments.capture(arguments, values: ["--model", "--effort", "--mode", "--agent", "--add-dir", "--project", "--settings"], flags: ["--sandbox", "--dangerously-skip-permissions"], ignoredValues: ["--project"], ignoredFlags: [], valueOverrides: modelOverrides)
        }
        // ACP owns the database mutation. No file copying or writes to the source.
        let child = try await acp.fork(executable, descriptor.configurationRoot, sessionID, directory)
        try await sessions.verify(descriptor.configurationRoot, child)
        return .init(command: .init(command: executable, args: arguments + ["--conversation", child], env: ["ANTIGRAVITY_GEMINI_DIR": descriptor.configurationRoot]))
    }
}
