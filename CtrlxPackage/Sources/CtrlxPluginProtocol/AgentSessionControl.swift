import CtrlxNetworking
import Foundation

/// Four-state conversation identity for session control operations.
/// Never conflate `nil -> validID` with initial hydration: `/new`, `/resume`,
/// `/fork` and `thread/unsubscribe` also transition through an empty ID.
public enum AgentConversationIdentityState: Sendable, Equatable {
    /// Monotonic first-launch evidence exists (never bound or switched yet).
    case initialUnbound
    /// Process is actively switching conversations (`/new`, `/resume`, `/fork`, unsubscribe).
    case switching
    /// Identity unknown, ambiguous, or missing monotonic first-launch history.
    case unknown
    /// Verified active native conversation ID.
    case verified(String)

    public var verifiedConversationID: String? {
        guard case let .verified(id) = self, !id.isEmpty else { return nil }
        return id
    }
}

public struct AgentSessionControlContext: Sendable, Equatable {
    public let paneID: String
    public let workspacePane: WorkspacePaneIdentity
    public let pluginID: String
    public let processID: String
    public let runtimeID: String
    public let identityState: AgentConversationIdentityState
    public let workingDirectory: String
    /// Optional per-operation helper timeout budget supplied by the Host.
    public let timeout: Duration?

    public init(
        paneID: String,
        workspacePane: WorkspacePaneIdentity,
        pluginID: String,
        processID: String,
        runtimeID: String,
        identityState: AgentConversationIdentityState,
        workingDirectory: String,
        timeout: Duration? = nil
    ) {
        self.paneID = paneID
        self.workspacePane = workspacePane
        self.pluginID = pluginID
        self.processID = processID
        self.runtimeID = runtimeID
        self.identityState = identityState
        self.workingDirectory = workingDirectory
        self.timeout = timeout
    }
}

/// Seven-state outcome for control-plane writes.
/// - `.applied` requires authoritative readback verification.
/// - `.sent` is reserved for TUI inline commands delivered to the PTY without readback.
/// - `.uncertain` must NEVER auto-downgrade to TUI replay; only read-only readback is allowed.
public enum AgentControlWriteOutcome<Value: Sendable & Equatable>: Sendable, Equatable {
    case applied(Value)
    case sent(Value)
    case unsupported(reason: String)
    case notSent(reason: String, fallbackEligible: Bool = false)
    case deferred(reason: String, canRetry: Bool)
    case rejected(reason: String)
    case uncertain(reason: String)
}

/// Synchronous atomic launch gate executed on the MainActor immediately before
/// launching a native control write helper or emitting a mutating RPC.
public typealias AgentControlBeforeWrite = @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void

/// Thrown by a live pre-launch check or `AgentControlBeforeWrite` when the
/// caller's deadline expires before any write is launched.
public struct AgentControlDeferredError: Error, LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

/// Async live target verification (e.g., live tmux active pane and full window
/// title) and monotonic outer deadline scoped to a native control write.
/// Plugins invoke `verifyBeforeWrite` ONCE after async preparation finishes and
/// immediately before recomputing remaining timeout and entering the synchronous
/// atomic `AgentControlBeforeWrite` launch gate.
public enum AgentControlLiveCheck {
    @TaskLocal public static var verifyBeforeWrite: (@Sendable () async throws -> Void)?
    @TaskLocal public static var deadline: ContinuousClock.Instant?

    /// Recomputes remaining budget in seconds against the active monotonic
    /// `deadline` (clamped by `fallbackTimeout`), returning `<= 0` when expired.
    public static func remainingSeconds(fallbackTimeout: TimeInterval) -> TimeInterval {
        guard let deadline else { return fallbackTimeout }
        let delta = deadline - ContinuousClock.now
        let seconds = Double(delta.components.seconds) + Double(delta.components.attoseconds) / 1E18
        return min(fallbackTimeout, seconds)
    }
}

public struct AgentNativeModelState: Sendable, Equatable {
    public let models: [AgentModelOption]
    public let selection: AgentModelSelection?
    public let conversationID: String
    public let allowsSwitchWhileWorking: Bool

    public init(
        models: [AgentModelOption],
        selection: AgentModelSelection?,
        conversationID: String,
        allowsSwitchWhileWorking: Bool
    ) {
        self.models = models
        self.selection = selection
        self.conversationID = conversationID
        self.allowsSwitchWhileWorking = allowsSwitchWhileWorking
    }
}

public struct AgentNativeControlIdentity: Sendable, Equatable {
    public let state: AgentConversationIdentityState
    public let supportsWorkingModelSwitch: Bool
    public let supportsNativeRename: Bool

    public init(
        state: AgentConversationIdentityState,
        supportsWorkingModelSwitch: Bool = false,
        supportsNativeRename: Bool = false
    ) {
        self.state = state
        self.supportsWorkingModelSwitch = supportsWorkingModelSwitch
        self.supportsNativeRename = supportsNativeRename
    }
}

/// Optional capability for plugins that publish live out-of-band conversation
/// identity (independent of on-disk rollout files / `claudeSessionID`).
public protocol AgentNativeControlIdentityProviding: PluginCore {
    nonisolated func nativeControlIdentity(
        paneID: String,
        processID: Int32,
        runtimeID: String
    ) -> AgentNativeControlIdentity?
}
