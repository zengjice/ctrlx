import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
public struct AntigravitySessionClient: Sendable {
    public var verify: @Sendable (_ root: String, _ id: String) async throws -> Void
}

extension AntigravitySessionClient: DependencyKey {
    public static let liveValue = Self(verify: { root, id in
        guard UUID(uuidString: id) != nil else { throw AgentResumeConfigurationError("Invalid Antigravity conversation identity.") }
        let directory = URL(fileURLWithPath: root).appendingPathComponent("antigravity-cli/conversations").resolvingSymlinksInPath()
        let file = directory.appendingPathComponent(id + ".db").resolvingSymlinksInPath()
        guard file.deletingLastPathComponent() == directory else { throw AgentResumeConfigurationError("Antigravity conversation escapes its configuration directory.") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 16) == Data("SQLite format 3\0".utf8) else { throw AgentResumeConfigurationError("The native Antigravity conversation database is unavailable.") }
    })
}

extension AntigravityPluginCore: AgentSessionResuming {
    public func automaticResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, currentVersion: String?) async -> String? {
        if let reason = descriptor.automaticResumeUnavailableReason {
            return reason
        }
        guard descriptor.executable != nil else {
            return "The original process invocation was not recorded. Choose Resume to reopen it explicitly."
        }
        guard let recorded = descriptor.cliVersion, supportsWorkflowCLI(recorded) else {
            return "The saved Antigravity CLI version is unknown or unsupported. Choose Resume to reopen it explicitly."
        }
        guard let currentVersion, supportsWorkflowCLI(currentVersion) else {
            return "Automatic resume supports agy 1.5.x; found \(currentVersion ?? "unknown version"). Choose Resume to reopen it explicitly."
        }
        return nil
    }

    static func capture(_ arguments: [String]) throws -> [String] {
        let flags: Set = ["--sandbox", "--dangerously-skip-permissions"]
        let captured = try AgentResumeArguments.capture(arguments, values: ["--model", "--effort", "--mode", "--agent", "--add-dir", "--project", "--settings"], flags: flags, ignoredValues: ["--conversation", "--prompt-interactive", "--print", "--prompt"], ignoredFlags: ["--continue"], aliases: ["-r": "--conversation", "--resume": "--conversation", "-c": "--continue", "-p": "--print", "-i": "--prompt-interactive"])
        var options = captured[...]
        var hasDisplayOverride = false
        while let key = options.popFirst() {
            if flags.contains(key) {
                continue
            }
            guard let value = options.popFirst() else { break }
            if key == "--settings" {
                // Persist only display/authentication selectors. Keys remain in
                // Host Keychain; arbitrary settings can contain credentials.
                guard
                    let settings = Self.safeInlineSettings(value) else {
                    throw AgentResumeConfigurationError("Custom Antigravity startup settings must be resumed in the terminal.")
                }
                hasDisplayOverride = hasDisplayOverride || settings["altScreenMode"] != nil
            }
        }
        return (hasDisplayOverride ? [] : terminalLaunchArguments) + captured
    }

    public func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?) async throws -> AgentResumeDescriptor {
        let root = invocation?.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
        guard invocation?.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else { throw AgentResumeConfigurationError("Custom Antigravity app-data directories must be resumed in the terminal.") }
        let arguments = try Self.capture(invocation?.arguments ?? [])
        let unmanagedKey = invocation?.providerID != "gemini" && arguments.contains(where: { Self.safeInlineSettings($0)?["modelProvider"] == "gemini" })
        let credentialLocations = invocation?.providerID == "adc" ? invocation?.configurationRoots.filter { ["GOOGLE_APPLICATION_CREDENTIALS", "XDG_CONFIG_HOME"].contains($0.key) } : nil
        return .init(pluginID: Self.pluginID, sessionID: sessionID, projectPath: projectPath, configurationRoot: root, usesDefaultConfiguration: invocation?.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] == nil, executable: invocation?.executable ?? command, cliVersion: invocation?.version, arguments: arguments, automaticResumeUnavailableReason: invocation == nil ? "The Antigravity CLI startup options have not been verified." : unmanagedKey ? "This Gemini API key was not configured by CtrlX. Resume it in its original terminal environment." : nil, providerID: invocation?.providerID, configurationRoots: credentialLocations)
    }

    public func commandForResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        if let reason = descriptor.automaticResumeUnavailableReason {
            throw AgentResumeConfigurationError(reason)
        }
        guard descriptor.pluginID == Self.pluginID, UUID(uuidString: descriptor.sessionID) != nil, descriptor.configurationRoot.hasPrefix("/"), descriptor.projectPath.hasPrefix("/") else {
            throw AgentResumeConfigurationError("Invalid Antigravity CLI recovery identity or configuration directory.")
        }
        @Dependency(ProcessRunner.self) var process
        @Dependency(AntigravitySessionClient.self) var sessions
        try await sessions.verify(descriptor.configurationRoot, descriptor.sessionID)
        let executable = descriptor.executable ?? command
        var environment = try Self.authenticationEnvironment(descriptor)
        environment["ANTIGRAVITY_GEMINI_DIR"] = descriptor.configurationRoot
        // Read-only native metadata verifies availability before the old terminal
        // is stopped. The native CLI remains the owner of the SQLite history.
        let check = try await process.run(executable, ["--version"], environment, 10)
        guard check.isSuccess, supportsWorkflowCLI(check.stdoutString) else {
            throw AgentResumeConfigurationError("Resume requires a verified agy 1.5.x executable.")
        }
        let arguments = try Self.capture(descriptor.arguments)
        let launch = try await authenticated(.init(command: executable, args: arguments + ["--conversation", descriptor.sessionID], env: environment), providerID: descriptor.providerID ?? "cli")
        return .init(command: launch)
    }
}
