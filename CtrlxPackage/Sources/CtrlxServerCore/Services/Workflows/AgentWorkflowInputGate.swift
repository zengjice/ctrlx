import CtrlxNetworking
import Foundation
import os.lock

/// Only a writer which has not submitted any bytes (or received an explicit
/// tmux rejection before paste) may use this proof to keep an input retryable.
package struct AgentWorkflowInputNotWritten: LocalizedError, Sendable {
    package let reason: String
    package let isTransientBusy: Bool

    package init(reason: String, isTransientBusy: Bool = false) {
        self.reason = reason
        self.isTransientBusy = isTransientBusy
    }

    package var errorDescription: String? {
        reason
    }
}

/// Serializes terminal mutations from local keys, Viewer input and workflow
/// submissions. Human input remains available while workflows run.
final package class AgentWorkflowInputGate: Sendable {
    /// Host receipt time follows the whole input batch, including a delayed
    /// Return, through either tmux transport. Never use a Viewer timestamp.
    @TaskLocal package static var receivedAt: ContinuousClock.Instant?

    package struct Claim: Sendable {
        package let paneID: String
        package let generation: UInt64

        package init(paneID: String, generation: UInt64) {
            self.paneID = paneID
            self.generation = generation
        }
    }

    private struct Tail {
        package let id: UUID
        package let task: Task<Void, Never>
    }

    private enum RestartPhase { case preparing, exiting }

    private struct State {
        var workflowAgents: Set<AgentID> = []
        var delegatedWorkflowExpiries: [AgentID: Date] = [:]
        var delegatedActiveInvocationAgents: Set<AgentID> = []
        var pendingLocalClaims: [UUID: Set<AgentID>] = [:]
        var pendingDelegatedClaims: [UUID: Set<AgentID>] = [:]
        var activeMessageClaims: [UUID: AgentID] = [:]
        var generations: [String: UInt64] = [:]
        var tails: [String: Tail] = [:]
        var restarts: [String: RestartPhase] = [:]
        var lastExit: [String: ContinuousClock.Instant] = [:]
        var stepModelDeliveries: [String: UUID] = [:]
        var lastHumanEditAt: [String: Date] = [:]
        var reservationEpochByAgent: [AgentID: UInt64] = [:]
        var onHumanEdit: (@Sendable (String) -> Void)?
        var additionalHumanEditObservers: [UUID: @Sendable (String) -> Void] = [:]

        func allHumanEditHandlers() -> [@Sendable (String) -> Void] {
            var handlers: [@Sendable (String) -> Void] = []
            if let onHumanEdit {
                handlers.append(onHumanEdit)
            }
            handlers.append(contentsOf: additionalHumanEditObservers.values)
            return handlers
        }

        mutating func bumpReservationEpoch(for agents: some Sequence<AgentID>) {
            for agentID in agents {
                reservationEpochByAgent[agentID, default: 0] &+= 1
            }
        }

        func isLocallyReserved(_ agentID: AgentID) -> Bool {
            workflowAgents.contains(agentID)
                || pendingLocalClaims.values.contains { $0.contains(agentID) }
        }

        package func isDelegatedReserved(_ agentID: AgentID, now refTime: Date) -> Bool {
            delegatedActiveInvocationAgents.contains(agentID)
                || (delegatedWorkflowExpiries[agentID].map { $0 > refTime } ?? false)
                || pendingDelegatedClaims.values.contains { $0.contains(agentID) }
        }

        package func isReserved(_ agentID: AgentID, now refTime: Date) -> Bool {
            isLocallyReserved(agentID) || isDelegatedReserved(agentID, now: refTime)
        }
    }

    package static let stepModelDeliveryActiveMessage = "This Workflow step is applying its model and submitting its task. Try again in a moment."

    private let now: @Sendable () -> Date
    private let state = OSAllocatedUnfairLock(initialState: State())

    package init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    package func setOnHumanEdit(_ handler: (@Sendable (String) -> Void)?) {
        state.withLock { $0.onHumanEdit = handler }
    }

    @discardableResult
    package func addOnHumanEdit(_ handler: @escaping @Sendable (String) -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.additionalHumanEditObservers[id] = handler }
        return id
    }

    package func removeOnHumanEdit(_ id: UUID) {
        state.withLock { _ = $0.additionalHumanEditObservers.removeValue(forKey: id) }
    }

    package func reserveWorkflowAgents(_ agents: Set<AgentID>) {
        state.withLock { state in
            let added = agents.subtracting(state.workflowAgents)
            if !added.isEmpty {
                state.bumpReservationEpoch(for: added)
            }
            state.workflowAgents = agents
        }
    }

    package func reserveDelegatedWorkflowAgents(_ agents: Set<AgentID>) {
        let expiries = Dictionary(uniqueKeysWithValues: agents.map { ($0, Date.distantFuture) })
        let refTime = now()
        state.withLock { state in
            let previous = Set(state.delegatedWorkflowExpiries.compactMap { $0.value > refTime ? $0.key : nil })
            let added = agents.subtracting(previous)
            if !added.isEmpty {
                state.bumpReservationEpoch(for: added)
            }
            state.delegatedWorkflowExpiries = expiries
            state.delegatedActiveInvocationAgents = []
        }
    }

    /// Updates delegated cross-Host reservations with per-Agent expiry timestamps and active
    /// invocation occupancy so expired idle reservations release local occupancy automatically (#5a).
    package func reserveDelegatedWorkflowAgents(expiries: [AgentID: Date], activeInvocations: Set<AgentID>) {
        let refTime = now()
        state.withLock { state in
            let previous = Set(state.delegatedWorkflowExpiries.compactMap { $0.value > refTime ? $0.key : nil })
                .union(state.delegatedActiveInvocationAgents)
            let updated = Set(expiries.compactMap { $0.value > refTime ? $0.key : nil })
                .union(activeInvocations)
            let added = updated.subtracting(previous)
            if !added.isEmpty {
                state.bumpReservationEpoch(for: added)
            }
            state.delegatedWorkflowExpiries = expiries
            state.delegatedActiveInvocationAgents = activeInvocations
        }
    }

    /// Atomically reserves `agents` for an in-flight local workflow start/bind,
    /// rejecting if any requested Agent is currently reserved by a delegated
    /// cross-Host workflow or another concurrent start (#3).
    package func tryClaimLocalWorkflowAgents(_ agents: Set<AgentID>, claimID: UUID) -> Bool {
        guard !agents.isEmpty else { return true }
        let refTime = now()
        return state.withLock { state in
            for agentID in agents {
                if state.isDelegatedReserved(agentID, now: refTime) {
                    return false
                }
                if state.pendingLocalClaims.contains(where: { $0.key != claimID && $0.value.contains(agentID) }) {
                    return false
                }
            }
            state.pendingLocalClaims[claimID] = agents
            state.bumpReservationEpoch(for: agents)
            return true
        }
    }

    package func releaseLocalWorkflowClaim(claimID: UUID) {
        state.withLock { _ = $0.pendingLocalClaims.removeValue(forKey: claimID) }
    }

    /// Atomically reserves `agents` for an in-flight delegated cross-Host reservation,
    /// rejecting if any requested Agent is currently reserved by a local workflow
    /// or another concurrent reservation (#3).
    package func tryClaimDelegatedWorkflowAgents(_ agents: Set<AgentID>, claimID: UUID) -> Bool {
        guard !agents.isEmpty else { return true }
        return state.withLock { state in
            for agentID in agents {
                if state.isLocallyReserved(agentID) {
                    return false
                }
                if state.pendingDelegatedClaims.contains(where: { $0.key != claimID && $0.value.contains(agentID) }) {
                    return false
                }
            }
            state.pendingDelegatedClaims[claimID] = agents
            state.bumpReservationEpoch(for: agents)
            return true
        }
    }

    package func releaseDelegatedWorkflowClaim(claimID: UUID) {
        state.withLock { _ = $0.pendingDelegatedClaims.removeValue(forKey: claimID) }
    }

    /// Synchronously marks an ordinary Agent chat/message submission as active for `agentID`
    /// and bumps its reservation epoch so concurrent auto-recycle aborts before `killPane` (R3).
    package func beginMessageClaim(agentID: AgentID, claimID: UUID) {
        state.withLock { state in
            state.activeMessageClaims[claimID] = agentID
            state.bumpReservationEpoch(for: [agentID])
        }
    }

    package func endMessageClaim(claimID: UUID) {
        state.withLock { _ = $0.activeMessageClaims.removeValue(forKey: claimID) }
    }

    /// Synchronously latches a verified human interaction (such as an Agent Chat submission)
    /// into `lastHumanEditAt` and optionally fires `onHumanEdit` so delayed auto-recycle
    /// retries never close a tab the user has taken over (#2).
    /// Intentionally does not bump `generations[paneID]` so fast failure events for the
    /// same submission do not invalidate their own `AgentMessageAutoRetry` claim.
    package func recordHumanInteraction(paneID: String, notifyHandler: Bool = true) {
        let refTime = now()
        let handler: (@Sendable (String) -> Void)? = state.withLock { state in
            state.lastHumanEditAt[paneID] = refTime
            return notifyHandler ? state.onHumanEdit : nil
        }
        handler?(paneID)
    }

    /// Synchronously verifies human-edit, claim, reservation-epoch, and active message/workflow
    /// occupancy under `state.withLockUnchecked` right around `start()` (`Process.run()`),
    /// eliminating any race between check and physical auto-recycle close (R3).
    package func launchPhysicalClose(
        paneID: String,
        interactionCutoff: Date,
        agentID: AgentID?,
        paneClaim: Claim?,
        expectedReservationEpoch: UInt64?,
        start: () throws -> Void
    ) throws {
        try state.withLockUnchecked { state in
            if let editedAt = state.lastHumanEditAt[paneID], editedAt >= interactionCutoff {
                throw AgentWorkflowInputNotWritten(reason: "Kept open because you interacted with this Agent tab.")
            }
            if state.stepModelDeliveries[paneID] != nil || state.restarts[paneID] != nil {
                throw AgentWorkflowInputNotWritten(reason: "Kept open because another active workflow or submission is using this Agent.")
            }
            if let agentID {
                if state.pendingLocalClaims.values.contains(where: { $0.contains(agentID) })
                    || state.pendingDelegatedClaims.values.contains(where: { $0.contains(agentID) })
                    || state.activeMessageClaims.values.contains(agentID) {
                    throw AgentWorkflowInputNotWritten(reason: "Kept open because another active workflow or submission is using this Agent.")
                }
                if let expectedReservationEpoch, state.reservationEpochByAgent[agentID, default: 0] != expectedReservationEpoch {
                    throw AgentWorkflowInputNotWritten(reason: "Kept open because another active workflow reserved this Agent.")
                }
            }
            if let paneClaim {
                guard state.generations[paneClaim.paneID, default: 0] == paneClaim.generation else {
                    throw AgentWorkflowInputNotWritten(reason: "Kept open because terminal input changed before closing this Agent tab.")
                }
            }
            try start()
        }
    }

    package func isWorkflowReserved(_ agentID: AgentID?) -> Bool {
        guard let agentID else { return false }
        let refTime = now()
        return state.withLock { $0.isReserved(agentID, now: refTime) }
    }

    package func hasHumanEdit(paneID: String, since: Date) -> Bool {
        state.withLock { state in
            guard let editedAt = state.lastHumanEditAt[paneID] else { return false }
            return editedAt >= since
        }
    }

    package func reservationEpoch(for agentID: AgentID) -> UInt64 {
        state.withLock { $0.reservationEpochByAgent[agentID, default: 0] }
    }

    package func hasPendingClaimOrActiveOperation(paneID: String, agentID: AgentID?) -> Bool {
        state.withLock { state in
            if state.stepModelDeliveries[paneID] != nil || state.restarts[paneID] != nil {
                return true
            }
            if let agentID {
                if state.pendingLocalClaims.values.contains(where: { $0.contains(agentID) })
                    || state.pendingDelegatedClaims.values.contains(where: { $0.contains(agentID) })
                    || state.activeMessageClaims.values.contains(agentID) {
                    return true
                }
            }
            return false
        }
    }

    package func beginStepModelDelivery(paneID: String) -> UUID {
        let token = UUID()
        state.withLock { $0.stepModelDeliveries[paneID] = token }
        return token
    }

    package func endStepModelDelivery(paneID: String, token: UUID) {
        state.withLock { state in
            if state.stepModelDeliveries[paneID] == token {
                state.stepModelDeliveries.removeValue(forKey: paneID)
            }
        }
    }

    package func isStepModelDeliveryActive(paneID: String) -> Bool {
        state.withLock { $0.stepModelDeliveries[paneID] != nil }
    }

    package static let workflowReservedMessage = "A Workflow is using this Agent. Wait for it to finish before changing its settings."
    package static let terminalInputChangedMessage = "Terminal input changed before submission. Nothing was submitted by the workflow."
    package static let terminalInputChangedBeforeSubmissionMessage = "The terminal input changed before submission. Nothing was sent."

    /// Atomically verifies workflow reservation, active step-model delivery, and
    /// restart posture before launching an out-of-band native control write for
    /// an ordinary user action. Does not increment the pane's terminal input generation.
    package func performNativeControl(
        agentID: AgentID?,
        paneID: String,
        rejectDuringStepModelDelivery: Bool = false,
        write: () throws -> Void
    ) throws {
        let refTime = now()
        try state.withLockUnchecked { state in
            if let agentID, state.isReserved(agentID, now: refTime) {
                throw AgentWorkflowError(Self.workflowReservedMessage)
            }
            if rejectDuringStepModelDelivery, state.stepModelDeliveries[paneID] != nil {
                throw AgentWorkflowError(Self.stepModelDeliveryActiveMessage)
            }
            guard state.restarts[paneID] == nil else { throw Self.rejectedInput }
            if let receivedAt = Self.receivedAt, let lastExit = state.lastExit[paneID], receivedAt <= lastExit {
                throw Self.rejectedInput
            }
            try write()
        }
    }

    package func checkChatNavigation(_ instance: AgentWorkflowInstance) throws {
        try performChatNavigation(instance, write: { })
    }

    /// Chat navigation never revokes a Workflow's prepared write.
    package func performChatNavigation(_ instance: AgentWorkflowInstance, write: () throws -> Void) throws {
        let refTime = now()
        try state.withLockUnchecked { state in
            guard !state.isReserved(instance.agentID, now: refTime) else {
                throw AgentWorkflowError("A Workflow is using this Agent. Use its Terminal for manual input.")
            }
            guard state.restarts[instance.paneID] == nil else { throw Self.rejectedInput }
            if let receivedAt = Self.receivedAt, let lastExit = state.lastExit[instance.paneID], receivedAt <= lastExit {
                throw Self.rejectedInput
            }
            try write()
        }
    }

    package func claim(paneID: String) -> Claim {
        state.withLock { .init(paneID: paneID, generation: $0.generations[paneID, default: 0]) }
    }

    package func currentGenerationsSnapshot() -> [String: UInt64] {
        state.withLock { $0.generations }
    }

    /// Pure availability check that never mutates the pane's input generation.
    package func canAcceptEdit(paneID: String) -> Bool {
        state.withLock { $0.restarts[paneID] != .exiting }
    }

    /// Revoke a pending exit before the edit can be held behind an earlier
    /// event in the keyboard or Viewer queue. SIGTERM uses this same lock.
    package func admitEdit(paneID: String, receivedAt: ContinuousClock.Instant = .now) -> Bool {
        let refTime = now()
        let (admitted, handlers): (Bool, [@Sendable (String) -> Void]) = state.withLock { state in
            // A delayed request for the previous reader must not revoke a fresh claim.
            if let lastExit = state.lastExit[paneID], receivedAt <= lastExit {
                return (false, [])
            }
            state.generations[paneID, default: 0] &+= 1
            let allowed = state.restarts[paneID] != .exiting
            if allowed {
                state.lastHumanEditAt[paneID] = refTime
            }
            return (allowed, allowed ? state.allHumanEditHandlers() : [])
        }
        for handler in handlers {
            handler(paneID)
        }
        return admitted
    }

    package static let rejectedInput = AgentRestartError("The Agent terminal is changing. Input was not sent. Check the terminal before trying again.")

    package func human<Value: Sendable>(
        paneID: String,
        editsInput: Bool = true,
        deadline: ContinuousClock.Instant? = nil,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await enqueue(
            paneID: paneID,
            invalidatesGeneration: editsInput,
            notifyHumanEdit: editsInput,
            receivedAt: Self.receivedAt,
            deadline: deadline
        ) { _ in try await operation() }
    }

    package func chatNavigation<Value: Sendable>(
        _ instance: AgentWorkflowInstance,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await enqueue(
            paneID: instance.paneID,
            invalidatesGeneration: true,
            notifyHumanEdit: true,
            receivedAt: Self.receivedAt,
            navigationAgent: instance.agentID
        ) { _ in
            try await operation()
        }
    }

    package func workflow<Value: Sendable>(
        _ claim: Claim,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await enqueue(paneID: claim.paneID) { _ in
            try self.validate(claim)
            return try await operation()
        }
    }

    package func restart(
        paneID: String, inputClaim: Claim?,
        operation: @escaping @Sendable (Claim) async throws -> Void
    ) async throws {
        if let inputClaim, inputClaim.paneID != paneID {
            throw AgentRestartError("The recovery input claim belongs to another terminal.")
        }
        try await enqueue(paneID: paneID, invalidatesGeneration: inputClaim == nil) { queued in
            // A manual restart must not adopt edits queued behind it while it waited.
            let claim = inputClaim ?? queued
            try self.validate(claim)
            self.state.withLock { $0.restarts[paneID] = .preparing }
            defer {
                self.state.withLock { state in
                    if state.restarts.removeValue(forKey: paneID) == .exiting {
                        state.lastExit[paneID] = .now
                    }
                }
            }
            try await operation(claim)
        }
    }

    package func validate(_ claim: Claim) throws {
        guard state.withLock({ $0.generations[claim.paneID, default: 0] == claim.generation }) else {
            throw AgentWorkflowError("Terminal input changed before submission. Nothing was submitted by the workflow.")
        }
    }

    package func perform(
        _ claim: Claim,
        beginsAgentExit: Bool = false,
        checkingWorkflowAgent agentID: AgentID? = nil,
        checkingRestart: Bool = false,
        write: () throws -> Void
    ) throws {
        // This nonescaping callback runs on its caller's executor while the
        // lock keeps the generation check, workflow reservation check, and
        // actual write indivisible inside a single unfair lock acquisition.
        let refTime = now()
        try state.withLockUnchecked { state in
            guard state.generations[claim.paneID, default: 0] == claim.generation else {
                throw AgentWorkflowError(Self.terminalInputChangedMessage)
            }
            if let agentID, state.isReserved(agentID, now: refTime) {
                throw AgentWorkflowError(Self.workflowReservedMessage)
            }
            if checkingRestart || agentID != nil {
                guard state.restarts[claim.paneID] == nil else { throw Self.rejectedInput }
            }
            try write()
            if beginsAgentExit {
                state.restarts[claim.paneID] = .exiting
            }
        }
    }

    private func enqueue<Value: Sendable>(
        paneID: String,
        invalidatesGeneration: Bool = false,
        notifyHumanEdit: Bool = false,
        receivedAt: ContinuousClock.Instant? = nil,
        navigationAgent: AgentID? = nil,
        deadline: ContinuousClock.Instant? = nil,
        operation: @escaping @Sendable (Claim) async throws -> Value
    ) async throws -> Value {
        if let deadline, ContinuousClock.now >= deadline {
            throw AgentPaneConfigWriteLockTimeoutError()
        }
        let id = UUID()
        let refTime = now()
        let (work, humanEditHandlers): (Task<Value, Error>, [@Sendable (String) -> Void]) = try state.withLock { state in
            if let navigationAgent, state.isReserved(navigationAgent, now: refTime) {
                throw AgentWorkflowError("A Workflow is using this Agent. Use its Terminal for manual input.")
            }
            if let receivedAt {
                if let previousExit = state.lastExit[paneID], receivedAt <= previousExit {
                    throw Self.rejectedInput
                }
                // A focus/scroll report must neither cancel a restart nor
                // block subsequent edits in the Viewer's ordered input queue.
                if !invalidatesGeneration, state.restarts[paneID] != nil {
                    throw Self.rejectedInput
                }
            }
            if invalidatesGeneration {
                state.generations[paneID, default: 0] &+= 1
                // Revoke Resume, but never let the tty buffer this edit for the
                // next reader, even if the signalled Agent is still alive.
                guard state.restarts[paneID] != .exiting else { throw Self.rejectedInput }
            }
            if notifyHumanEdit {
                state.lastHumanEditAt[paneID] = refTime
            }
            let queued = Claim(paneID: paneID, generation: state.generations[paneID, default: 0])
            let previous = state.tails[paneID]?.task
            let work = Task {
                if let previous {
                    if let deadline {
                        try await DeadlineWaiter.wait(previous, until: deadline) {
                            AgentPaneConfigWriteLockTimeoutError()
                        }
                    } else {
                        await previous.value
                    }
                }
                try Task.checkCancellation()
                if let deadline, ContinuousClock.now >= deadline {
                    throw AgentPaneConfigWriteLockTimeoutError()
                }
                if let receivedAt, let lastExit = self.state.withLock({ $0.lastExit[paneID] }), receivedAt <= lastExit {
                    throw Self.rejectedInput
                }
                return try await operation(queued)
            }
            // Wait for both `previous` and `work` before clearing `state.tails[paneID]`
            // so a timed-out waiter never lets subsequent queued work overlap `previous`.
            let chainTail = Task<Void, Never> { [weak self] in
                await previous?.value
                _ = await work.result
                self?.state.withLock { state in
                    if state.tails[paneID]?.id == id {
                        state.tails.removeValue(forKey: paneID)
                    }
                }
            }
            state.tails[paneID] = Tail(id: id, task: chainTail)
            return (work, notifyHumanEdit ? state.allHumanEditHandlers() : [])
        }
        for handler in humanEditHandlers {
            handler(paneID)
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// Viewing events do not invalidate a prepared automatic submission.
    package static func editsInput(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8), text.hasPrefix("\u{1b}[") else { return true }
        return text.components(separatedBy: "\u{1b}[").dropFirst().contains { report in
            if report == "I" || report == "O" {
                return false
            }
            guard report.first == "<", report.last == "M" || report.last == "m" else { return true }
            let fields = report.dropFirst().dropLast().split(separator: ";", omittingEmptySubsequences: false)
            guard fields.count == 3, let button = UInt(fields[0]), UInt(fields[1]) != nil, UInt(fields[2]) != nil else { return true }
            return button & 64 == 0 && button & 32 == 0
        }
    }
}
