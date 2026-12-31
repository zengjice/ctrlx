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

/// Per-call stage tracker bound via `@TaskLocal` by `AgentForkService` so
/// side-effectful native Fork plugins can report exact pre-copy vs copy-dispatched
/// vs post-copy created-session boundaries without altering concrete error types
/// thrown to direct callers (such as `VaultWrappedError` or
/// `AgentResumeConfigurationError`, R7).
public final class AgentForkCopyTracker: @unchecked Sendable {
    public enum Stage: Sendable {
        case notTracked
        case beforeCopy
        case copyDispatched
        case copied(AgentForkCreatedSession)
    }

    @TaskLocal public static var current: AgentForkCopyTracker?

    private let lock = NSLock()
    private var _stage: Stage = .notTracked
    private var _preparedMutatingCopy = false
    private let beforeMutatingCopy: (@Sendable () async throws -> Void)?
    private let prepareMutatingCopy: (@Sendable () async throws -> Void)?
    private let checkCopyStillAuthorized: (@Sendable () throws -> Void)?

    public init(
        beforeMutatingCopy: (@Sendable () async throws -> Void)? = nil,
        prepareMutatingCopy: (@Sendable () async throws -> Void)? = nil,
        checkCopyStillAuthorized: (@Sendable () throws -> Void)? = nil
    ) {
        self.beforeMutatingCopy = beforeMutatingCopy
        self.prepareMutatingCopy = prepareMutatingCopy
        self.checkCopyStillAuthorized = checkCopyStillAuthorized
    }

    public var stage: Stage {
        lock.withLock { _stage }
    }

    public var didPrepareMutatingCopy: Bool {
        lock.withLock { _preparedMutatingCopy }
    }

    public func verifyBeforeMutatingCopy() async throws {
        try await beforeMutatingCopy?()
    }

    /// Persists a write-ahead anti-duplicate Fork guard immediately before an
    /// irreversible native copy RPC / clone is dispatched so subsequent storage
    /// failures or Host restarts still block duplicate Fork (R7).
    public func prepareForMutatingCopy() async throws {
        guard let prepareMutatingCopy else { return }
        try await prepareMutatingCopy()
        lock.withLock { _preparedMutatingCopy = true }
    }

    /// Synchronously confirms authorization has not been revoked between the
    /// write-ahead guard commit and the actual native copy dispatch / publish (R5).
    public func assertCopyStillAuthorizedSynchronously() throws {
        try checkCopyStillAuthorized?()
    }

    public func markBeforeCopy() {
        lock.withLock {
            if case .notTracked = _stage {
                _stage = .beforeCopy
            }
        }
    }

    public func markCopyDispatched() {
        lock.withLock {
            switch _stage {
            case .notTracked,
                 .beforeCopy:
                _stage = .copyDispatched
            case .copyDispatched,
                 .copied:
                break
            }
        }
    }

    public func markSessionCreated(_ session: AgentForkCreatedSession) {
        lock.withLock {
            _stage = .copied(session)
        }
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
