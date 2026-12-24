import Foundation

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
    func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch
    func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch
    func validateFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation?, inheriting: Bool, targetProviderID: String?) async throws
}

public extension AgentSessionForking {
    nonisolated var forkHasSideEffects: Bool {
        false
    }

    func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        throw AgentResumeConfigurationError("This Agent does not support inheriting its source configuration.")
    }

    func validateFork(sessionID _: String, projectPath _: String, locatingWith _: AgentResumeInvocation?, inheriting _: Bool, targetProviderID _: String?) async throws { }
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
    public let expectedConversationID: String?

    public init(command: LaunchCommand, unsetEnvironment: [String] = [], expectedConversationID: String? = nil) {
        self.command = command
        self.unsetEnvironment = unsetEnvironment
        self.expectedConversationID = expectedConversationID
    }
}
