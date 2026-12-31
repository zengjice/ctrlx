import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import os

/// Caller-scoped lease tying automatic folder-trust eligibility to an earlier
/// deadline or active launch operation (e.g. Handoff 20s, Workflow provision 45s).
final public class AgentPromptFolderTrustLease: Sendable {
    public typealias Verify = @Sendable () async throws -> Void

    private let revoked = OSAllocatedUnfairLock(initialState: false)
    public let deadline: ContinuousClock.Instant?
    public let verify: Verify?
    package let writeAuthorization: AgentWorkflowWriteAuthorization?

    public init(deadline: ContinuousClock.Instant? = nil, verify: Verify? = nil) {
        self.deadline = deadline
        self.verify = verify
        self.writeAuthorization = nil
    }

    package init(
        deadline: ContinuousClock.Instant? = nil,
        verify: Verify? = nil,
        writeAuthorization: AgentWorkflowWriteAuthorization?
    ) {
        self.deadline = deadline
        self.verify = verify
        self.writeAuthorization = writeAuthorization
    }

    public var isValid: Bool {
        guard !revoked.withLock({ $0 }) else { return false }
        if let deadline, ContinuousClock.now >= deadline {
            return false
        }
        if let writeAuthorization, !writeAuthorization.isUnused {
            return false
        }
        return true
    }

    public func validate() async throws {
        guard isValid else { throw AgentPromptTrustRevokedError() }
        if let verify {
            do {
                try await verify()
            } catch {
                revoke()
                throw AgentPromptTrustRevokedError()
            }
        }
        guard isValid else { throw AgentPromptTrustRevokedError() }
    }

    public func revoke() {
        revoked.withLock { $0 = true }
        writeAuthorization?.revoke()
    }
}

/// Sentinel thrown by a folder-trust pre-write check when trust eligibility is
/// revoked without necessarily cancelling unrelated startup prompt actions.
package struct AgentPromptTrustRevokedError: Error {
    package init() { }
}

package typealias AgentPromptAuthorizeFolder = @Sendable (AgentProcessBinding) async throws -> Bool

package struct AgentPromptFolderTrust: Sendable {
    package let original: AgentWorkflowInstance?
    package let mode: AgentFolderTrustLaunchMode
    package let lease: AgentPromptFolderTrustLease?
    package let authorize: AgentPromptAuthorizeFolder
    package let checkWrite: @MainActor @Sendable (AgentProcessBinding) throws -> Void

    package init(
        original: AgentWorkflowInstance? = nil,
        mode: AgentFolderTrustLaunchMode? = nil,
        lease: AgentPromptFolderTrustLease? = nil,
        authorize: @escaping AgentPromptAuthorizeFolder,
        checkWrite: @escaping @MainActor @Sendable (AgentProcessBinding) throws -> Void = { _ in }
    ) {
        self.original = original
        self.mode = mode ?? original.map { .resume(conversationID: $0.conversationID) } ?? .fresh
        self.lease = lease
        self.authorize = authorize
        self.checkWrite = checkWrite
    }
}
