import CtrlxNetworking
import Foundation

/// Explicit native Fork model/effort policy forwarded from Host/CLI/Viewers to
/// supporting plugins (Codex & Claude Code).
public struct AgentForkModelOptions: Sendable, Equatable {
    public let policy: AgentForkModelPolicy?
    public let selection: AgentModelSelection?
    public let customEffort: String?

    public init(
        policy: AgentForkModelPolicy? = nil,
        selection: AgentModelSelection? = nil,
        customEffort: String? = nil
    ) {
        self.policy = policy
        self.selection = selection
        self.customEffort = customEffort
    }

    public var hasExplicitCustomization: Bool {
        policy != nil || selection != nil || customEffort != nil
    }
}

/// Records a complete target session created during a cross-account native Fork
/// so if opening the tmux window/pane subsequently fails, the Host keeps the
/// intact target session and reports exact recovery details instead of rolling
/// it back or duplicating it on retry.
public struct AgentForkCreatedSession: Sendable, Equatable {
    public let pluginID: String
    public let targetAccountLabel: String
    public let targetConfigRoot: String
    public let targetUsesDefaultRoot: Bool
    public let sessionID: String
    public let projectPath: String
    public let recoveryCommand: String

    public init(
        pluginID: String,
        targetAccountLabel: String,
        targetConfigRoot: String,
        targetUsesDefaultRoot: Bool,
        sessionID: String,
        projectPath: String,
        recoveryCommand: String
    ) {
        self.pluginID = pluginID
        self.targetAccountLabel = targetAccountLabel
        self.targetConfigRoot = targetConfigRoot
        self.targetUsesDefaultRoot = targetUsesDefaultRoot
        self.sessionID = sessionID
        self.projectPath = projectPath
        self.recoveryCommand = recoveryCommand
    }
}

/// An inherited Fork failed before the native copy was attempted. Once the
/// copy is dispatched, even a lost reply must keep the request reserved.
public struct AgentForkPreflightError: LocalizedError, Sendable {
    public let underlying: any Error

    public init(_ error: any Error) {
        self.underlying = error
    }

    public var errorDescription: String? {
        underlying.localizedDescription
    }
}

/// Optional native capability. Sidecars keep the existing PluginCore wire contract.
public protocol AgentSessionForking: PluginCore {
    nonisolated var forkHasSideEffects: Bool { get }
    func forkHasSideEffects(for targetProviderID: String?, inheriting: Bool) async -> Bool
    func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch
    func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch
    func validateFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation?, inheriting: Bool, targetProviderID: String?) async throws
    func validateFork(
        sessionID: String,
        projectPath: String,
        locatingWith invocation: AgentResumeInvocation?,
        inheriting: Bool,
        targetProviderID: String?,
        modelOptions: AgentForkModelOptions?
    ) async throws
}

public extension AgentSessionForking {
    nonisolated var forkHasSideEffects: Bool {
        false
    }

    func forkHasSideEffects(for _: String?, inheriting _: Bool) async -> Bool {
        forkHasSideEffects
    }

    func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        throw AgentResumeConfigurationError("This Agent does not support inheriting its source configuration.")
    }

    func validateFork(sessionID _: String, projectPath _: String, locatingWith _: AgentResumeInvocation?, inheriting _: Bool, targetProviderID _: String?) async throws { }

    func validateFork(
        sessionID: String,
        projectPath: String,
        locatingWith invocation: AgentResumeInvocation?,
        inheriting: Bool,
        targetProviderID: String?,
        modelOptions: AgentForkModelOptions?
    ) async throws {
        if modelOptions?.hasExplicitCustomization == true {
            throw AgentForkError("This Agent does not support customizing Model and Reasoning Effort when Forking.")
        }
        try await validateFork(
            sessionID: sessionID,
            projectPath: projectPath,
            locatingWith: invocation,
            inheriting: inheriting,
            targetProviderID: targetProviderID
        )
    }
}

/// Locates source history without opting into source launch configuration.
public protocol AgentSourceSessionForking: AgentSessionForking {
    func commandForFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch
}

/// Native Fork also needs to preserve an unset default configuration root.
/// This capability does not change LaunchCommand's sidecar wire format.
public struct AgentForkLaunch: Sendable {
    public let command: LaunchCommand
    public let unsetEnvironment: [String]
    public let createdSession: AgentForkCreatedSession?
    public let expectedConversationID: String?

    public init(
        command: LaunchCommand,
        unsetEnvironment: [String] = [],
        createdSession: AgentForkCreatedSession? = nil,
        expectedConversationID: String? = nil
    ) {
        self.command = command
        self.unsetEnvironment = unsetEnvironment
        self.createdSession = createdSession
        self.expectedConversationID = expectedConversationID
    }
}
