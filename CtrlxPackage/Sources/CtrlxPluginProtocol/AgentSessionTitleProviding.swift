import Foundation

/// Read-only lookup parameters for resolving an active Agent session's
/// native title from its authoritative local storage or control channel.
public struct AgentSessionTitleQuery: Sendable {
    public let sessionID: String
    public let projectPath: String?
    public let paneID: String?
    public let processID: String?
    public let runtimeID: String?
    public let invocation: AgentResumeInvocation?

    public init(
        sessionID: String,
        projectPath: String? = nil,
        paneID: String? = nil,
        processID: String? = nil,
        runtimeID: String? = nil,
        invocation: AgentResumeInvocation? = nil
    ) {
        self.sessionID = sessionID
        self.projectPath = projectPath
        self.paneID = paneID
        self.processID = processID
        self.runtimeID = runtimeID
        self.invocation = invocation
    }
}

/// Optional protocol adopted by plugin cores (or Host adapters) that can read
/// an Agent's verified native session title without mutating Agent state.
public protocol AgentSessionTitleProviding: Sendable {
    /// Returns the verified native session title for `query`, or `nil` when
    /// unavailable, not yet generated, explicitly cleared, or unverifiable.
    ///
    /// Implementations must be read-only, account-isolated, reject subagent
    /// sessions, and never fall back to raw user prompts or placeholders.
    func nativeSessionTitle(for query: AgentSessionTitleQuery) async -> String?
}
