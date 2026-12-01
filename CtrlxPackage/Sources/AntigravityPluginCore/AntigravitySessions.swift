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
    static func capture(_ arguments: [String]) throws -> [String] {
        try AgentResumeArguments.capture(arguments, values: ["--model", "--effort", "--mode", "--agent", "--add-dir", "--project"], flags: ["--sandbox", "--dangerously-skip-permissions"], ignoredValues: ["--conversation", "--prompt-interactive", "--print", "--prompt"], ignoredFlags: ["--continue"], aliases: ["-r": "--conversation", "--resume": "--conversation", "-c": "--continue", "-p": "--print", "-i": "--prompt-interactive"])
    }

    public func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?) async throws -> AgentResumeDescriptor {
        let root = invocation?.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
        guard invocation?.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else { throw AgentResumeConfigurationError("Custom Antigravity app-data directories must be resumed in the terminal.") }
        let arguments = try Self.capture(invocation?.arguments ?? [])
        return .init(pluginID: Self.pluginID, sessionID: sessionID, projectPath: projectPath, configurationRoot: root, usesDefaultConfiguration: invocation?.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] == nil, executable: invocation?.executable ?? command, cliVersion: invocation?.version, arguments: arguments, automaticResumeUnavailableReason: invocation == nil ? "The Antigravity CLI startup options have not been verified." : nil)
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
        let environment = ["ANTIGRAVITY_GEMINI_DIR": descriptor.configurationRoot]
        // Read-only native metadata verifies availability before the old terminal
        // is stopped. The native CLI remains the owner of the SQLite history.
        let check = try await process.run(executable, ["--version"], environment, 10)
        guard check.isSuccess, supportsWorkflowCLI(check.stdoutString) else {
            throw AgentResumeConfigurationError("Resume requires a verified agy 1.5.x executable.")
        }
        return try .init(command: .init(command: executable, args: Self.capture(descriptor.arguments) + ["--conversation", descriptor.sessionID], env: environment))
    }
}
