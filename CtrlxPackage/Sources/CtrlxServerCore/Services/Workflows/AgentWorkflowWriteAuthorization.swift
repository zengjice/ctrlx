import CtrlxNetworking
import Foundation
import Synchronization

/// Revocation and the process launch share one synchronous boundary.
/// Once launched, input is in flight and pause/end cannot retract it.
final package class AgentWorkflowWriteAuthorization: Sendable {
    private struct State {
        package var remaining: Int
        package var configuring = false
        package var configurationLaunched = false
        package var beforeFirstConfigurationWrite: (@Sendable () throws -> Void)?
        package var dispatched = false
    }

    private let state: Mutex<State>
    private let numberOfWrites: Int
    private let expiresAt: Date
    private let now: @Sendable () -> Date
    package let approval: AgentWorkflowApproval?
    package let validateBeforeSubmit: (@Sendable () async throws -> Void)?

    package init(
        expiresAt: Date, numberOfWrites: Int = 1, approval: AgentWorkflowApproval? = nil,
        validateBeforeSubmit: (@Sendable () async throws -> Void)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.approval = approval
        self.validateBeforeSubmit = validateBeforeSubmit
        self.expiresAt = min(expiresAt, approval?.expiresAt ?? expiresAt)
        self.numberOfWrites = numberOfWrites
        self.now = now
        self.state = Mutex(State(remaining: numberOfWrites))
    }

    package func perform(_ launch: () throws -> Void) throws {
        try state.withLock { value in
            guard value.remaining > 0, !value.configuring, expiresAt > now() else {
                throw AgentWorkflowError("The workflow is no longer authorized to submit this input.")
            }
            value.remaining -= 1
            try launch()
            value.dispatched = true
        }
    }

    package func beginConfiguration() throws {
        try state.withLock { value in
            guard value.remaining == numberOfWrites, expiresAt > now() else {
                throw AgentWorkflowError("The workflow is no longer authorized to configure this step.")
            }
            value.configuring = true
            value.configurationLaunched = false
            value.beforeFirstConfigurationWrite = nil
        }
    }

    package func setBeforeFirstConfigurationWrite(_ check: (@Sendable () throws -> Void)?) {
        state.withLock { value in
            guard value.configuring else { return }
            value.beforeFirstConfigurationWrite = check
        }
    }

    package func performConfiguration(_ launch: () throws -> Void) throws {
        try state.withLock { value in
            guard value.configuring, value.remaining > 0, expiresAt > now() else {
                throw AgentWorkflowError("The workflow is no longer authorized to configure this step.")
            }
            if !value.configurationLaunched {
                try value.beforeFirstConfigurationWrite?()
            }
            try launch()
            value.configurationLaunched = true
        }
    }

    package func endConfiguration() {
        state.withLock {
            $0.configuring = false
            $0.beforeFirstConfigurationWrite = nil
        }
    }

    package var isStaging: Bool {
        state.withLock { $0.remaining > 0 && ($0.configuring || $0.remaining < numberOfWrites) && expiresAt > now() }
    }

    /// A prepared prompt may be checked again until its first command launch.
    /// Revocation and uncertain launch failures must never restore this right.
    package var isUnused: Bool {
        state.withLock { $0.remaining == numberOfWrites && !$0.configuring && expiresAt > now() }
    }

    package var wasDispatched: Bool {
        state.withLock { $0.dispatched }
    }

    @discardableResult
    package func revoke() -> Bool {
        state.withLock { value in
            let dispatched = value.dispatched || value.remaining < numberOfWrites
            value.remaining = 0
            value.configuring = false
            value.beforeFirstConfigurationWrite = nil
            return dispatched
        }
    }
}
