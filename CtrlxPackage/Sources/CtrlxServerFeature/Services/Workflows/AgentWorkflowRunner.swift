import Clocks
import CtrlxNetworking
import Foundation

/// Only a writer which has not submitted any bytes (or received an explicit
/// tmux rejection before paste) may use this proof to keep an input retryable.
struct AgentWorkflowInputNotWritten: LocalizedError, Sendable {
    let reason: String
    var errorDescription: String? {
        reason
    }
}

/// Signals that an automatic retry was cancelled before writing any terminal bytes
/// because a newer manual turn already took over the Agent's conversation.
struct AgentWorkflowAutomaticRetrySuppressedError: LocalizedError, Sendable {
    let reason: String
    var errorDescription: String? {
        reason
    }
}

/// Internal signal raised at the synchronous pre-launch boundary when the native
/// transcript changed after asynchronous preflight validation, before any bytes were sent.
struct AgentWorkflowTranscriptChangedBeforeLaunch: Error, Sendable {}

/// Signals that an automatic retry could not confirm a settled transcript before
/// writing any terminal bytes (for example, a concurrent metadata flush). The run
/// stays `.running` with its retry invocation `.pending` for the next scheduling cycle.
struct AgentWorkflowRetryDeferredError: LocalizedError, Sendable {
    let reason: String
    var errorDescription: String? {
        reason
    }
}

/// Agent-specific preparation may register a hook correlation, but must not
/// write terminal input. The writer must recheck process identity and the input
/// generation in the same ordered path used by human terminal input.
struct AgentWorkflowTransport: Sendable {
    var inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    var prepare: @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance) async throws -> Void
    var write: @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance) async throws -> Void
    var discard: @Sendable (UUID) async -> Void = { _ in }
}

/// Outcome returned when a lazily auto-created workflow role becomes ready to bind.
/// `launchedModelSelection` is populated only when verified directly against the
/// live OS process (`CTRLX_WORKFLOW_LAUNCH_ID` / `CTRLX_WORKFLOW_LAUNCH_MODEL`).
struct AgentWorkflowProvisionedResult: Sendable, Equatable {
    let instance: AgentWorkflowInstance
    let launchedModelSelection: AgentModelSelection?

    init(instance: AgentWorkflowInstance, launchedModelSelection: AgentModelSelection? = nil) {
        self.instance = instance
        self.launchedModelSelection = launchedModelSelection
    }
}

actor AgentWorkflowRunner {
    /// Provisions a lazily created workflow role on demand.
    /// - `verifyBeforeLaunch()` revalidates that the run is still running, unpaused, non-expired,
    ///   and retains the same controlRevision right before creating a new tmux tab/Room.
    /// - `onPaneCreated(paneID, serverID, workingDirectory)` persists the newly launched pane
    ///   before waiting for readiness so crashes/Continue adopt it without duplicating tabs.
    typealias RoleProvisioner = @Sendable (
        _ run: AgentWorkflowRun,
        _ roleID: UUID,
        _ spec: AgentWorkflowAgentLaunchSpec,
        _ record: AgentWorkflowProvisionedRole,
        _ verifyBeforeLaunch: @escaping @Sendable () async throws -> Void,
        _ onPaneCreated: @escaping @Sendable (String, String, String?) async throws -> Void
    ) async throws -> AgentWorkflowProvisionedResult

    private let store: AgentWorkflowStore
    private let transport: AgentWorkflowTransport
    private let provisionRole: RoleProvisioner
    private let now: @Sendable () -> Date
    private let acceptanceTimeout: Duration
    private let clock: AnyClock<Duration>
    private let onFailure: @Sendable (String) -> Void
    private var pumps: [UUID: Task<Void, Never>] = [:]
    private var deliveries: [UUID: Task<Void, Never>] = [:]
    private var busyWaits: [UUID: Set<UUID>] = [:]
    private var provisioning: [String: Task<Void, Never>] = [:]
    private var acknowledgements: [UUID: Task<Void, Never>] = [:]
    private var requestedPumps: Set<UUID> = []
    private var halted = false

    init(
        store: AgentWorkflowStore,
        transport: AgentWorkflowTransport,
        provisionRole: @escaping RoleProvisioner = { _, _, _, _, _, _ in
            throw AgentWorkflowError("Runtime Agent auto-creation is unavailable on this Host.")
        },
        // Native context compaction can precede the submission receipt.
        acceptanceTimeout: Duration = .seconds(5 * 60),
        clock: AnyClock<Duration> = AnyClock(ContinuousClock()),
        now: @escaping @Sendable () -> Date = { Date() },
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.transport = transport
        self.provisionRole = provisionRole
        self.acceptanceTimeout = acceptanceTimeout
        self.clock = clock
        self.now = now
        self.onFailure = onFailure
    }

    /// Safe to repeat, including when two completed branches request a join.
    func schedule(runID: UUID) {
        guard !halted else { return }
        requestedPumps.insert(runID)
        guard pumps[runID] == nil else { return }
        pumps[runID] = Task { await self.pump(runID: runID) }
    }

    func accepted(runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String, transcriptPath: String? = nil, bindFirstConversation: Bool = false) async throws {
        try await store.accept(runID: runID, invocationID: invocationID, instance: instance, nativeTurnID: nativeTurnID, transcriptPath: transcriptPath, bindFirstConversation: bindFirstConversation)
        acknowledgements.removeValue(forKey: invocationID)?.cancel()
    }

    func succeeded(
        runID: UUID, result: AgentWorkflowResult, instance: AgentWorkflowInstance,
        nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd? = nil
    ) async throws {
        var verifiedResult = result
        if
            !AgentAuthenticationFailure.matches(pluginID: instance.pluginID, text: result.text),
            let run = try await store.snapshot().runs.first(where: { $0.id == runID }),
            let call = run.invocations.first(where: { $0.id == result.invocationID }) {
            do {
                if try await run.verifyCandidateResult(result.text, fromNode: call.nodeID, invocationID: call.id) {
                    verifiedResult.candidateVerified = true
                }
            } catch {
                guard let turnID = result.nativeTurnID, !turnID.isEmpty else { throw error }
                try await failed(
                    runID: runID,
                    invocationID: call.id,
                    instance: instance,
                    nativeTurnID: turnID,
                    reason: error.localizedDescription,
                    nativeEnd: nativeEnd
                )
                return
            }
        }
        try await store.recordVerifiedAnswer(runID: runID, result: verifiedResult, instance: instance, nativeEnd: nativeEnd, now: now())
        acknowledgements.removeValue(forKey: result.invocationID)?.cancel()
        schedule(runID: runID)
    }

    func failed(
        runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String, reason: String,
        nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd? = nil,
        suppressAutomaticRetry: Bool = false
    ) async throws {
        try await store.update(runID: runID) {
            try nativeEnd?.validate()
            try $0.fail(
                invocationID: invocationID,
                instance: instance,
                nativeTurnID: nativeTurnID,
                reason: reason,
                suppressAutomaticRetry: suppressAutomaticRetry
            )
        }
        acknowledgements.removeValue(forKey: invocationID)?.cancel()
    }

    func interrupted(runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String, reason: String, nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd?) async throws {
        try await store.update(runID: runID) {
            try nativeEnd?.validate()
            try $0.interrupt(invocationID: invocationID, instance: instance, nativeTurnID: nativeTurnID, reason: reason)
        }
        acknowledgements.removeValue(forKey: invocationID)?.cancel()
    }

    var busyWaitRunIDs: Set<UUID> {
        Set(busyWaits.keys)
    }

    func clearBusyWaits(for runID: UUID) {
        busyWaits.removeValue(forKey: runID)
    }

    private func pruneBusyWaits(using runs: [AgentWorkflowRun]) {
        guard !busyWaits.isEmpty else { return }
        let runningIDs = Set(runs.lazy.filter { $0.status == .running }.map(\.id))
        busyWaits = busyWaits.filter { runningIDs.contains($0.key) }
    }

    /// Only queued work is cancelled. Already-written inputs remain recorded
    /// and are reconciled, never automatically replayed, after Host restart.
    func shutdown() async {
        let tasks = Array(pumps.values) + Array(deliveries.values) + Array(provisioning.values) + Array(acknowledgements.values)
        cancelScheduling()
        for task in tasks {
            await task.value
        }
    }

    private func cancelScheduling() {
        halted = true
        requestedPumps.removeAll()
        busyWaits.removeAll()
        for task in pumps.values {
            task.cancel()
        }
        for task in deliveries.values {
            task.cancel()
        }
        for task in provisioning.values {
            task.cancel()
        }
        for task in acknowledgements.values {
            task.cancel()
        }
    }

    private func pump(runID: UUID) async {
        defer { pumps.removeValue(forKey: runID) }
        while !halted, !Task.isCancelled, requestedPumps.remove(runID) != nil {
            do {
                let snapshot = try await store.snapshot()
                pruneBusyWaits(using: snapshot.runs)
                guard let current = snapshot.runs.first(where: { $0.id == runID }), current.status == .running else {
                    busyWaits.removeValue(forKey: runID)
                    continue
                }
                let timestamp = now()
                let controlRevision = current.controlRevision ?? 0
                guard current.authorizationExpiresAt > timestamp else {
                    try await pauseIfActive(runID: runID, expectedControlRevision: controlRevision, reason: "Workflow authorization expired. No further tasks will be sent.")
                    continue
                }
                let initialExecution = try AgentWorkflowExecution(validating: current)
                var rolesToProvision: [UUID] = []
                var readyToPrepare: [UUID] = []
                for nodeID in initialExecution.readyNodeIDs {
                    if let roleID = initialExecution.unprovisionedRoleID(for: nodeID) {
                        if !rolesToProvision.contains(roleID) {
                            rolesToProvision.append(roleID)
                        }
                    } else {
                        readyToPrepare.append(nodeID)
                    }
                }
                for roleID in rolesToProvision {
                    let key = "\(runID.uuidString):\(roleID.uuidString)"
                    guard provisioning[key] == nil else { continue }
                    provisioning[key] = Task { await self.provision(runID: runID, roleID: roleID) }
                }
                let nodesToPrepare = readyToPrepare
                let prepared: AgentWorkflowRun
                if nodesToPrepare.isEmpty {
                    prepared = current
                } else {
                    do {
                        prepared = try await store.update(runID: runID) { execution in
                            for nodeID in nodesToPrepare where execution.readyNodeIDs.contains(nodeID) && execution.unprovisionedRoleID(for: nodeID) == nil {
                                _ = try execution.prepareInvocation(nodeID: nodeID, now: timestamp)
                            }
                        }
                    } catch let error as AgentWorkflowError {
                        try await pauseIfActive(runID: runID, expectedControlRevision: controlRevision, reason: error.localizedDescription)
                        continue
                    }
                }
                guard !halted, !Task.isCancelled else { return }
                // Content outputs are committed with their invocation. Pump
                // newly ready downstream nodes only after that durable commit.
                let nextExecution = try AgentWorkflowExecution(validating: prepared)
                if nextExecution.readyNodeIDs.contains(where: { nextExecution.unprovisionedRoleID(for: $0) == nil }) {
                    requestedPumps.insert(runID)
                } else if
                    nextExecution.readyNodeIDs.contains(where: {
                        guard let roleID = nextExecution.unprovisionedRoleID(for: $0) else { return false }
                        return provisioning["\(runID.uuidString):\(roleID.uuidString)"] == nil
                    }) {
                    requestedPumps.insert(runID)
                }
                let pendingIDs = Set(prepared.invocations.lazy.filter { $0.status == .pending }.map(\.id))
                if var runBusyWaits = busyWaits[runID] {
                    runBusyWaits.formIntersection(pendingIDs)
                    busyWaits[runID] = runBusyWaits.isEmpty ? nil : runBusyWaits
                }
                for invocation in prepared.invocations where invocation.status == .pending {
                    guard
                        let binding = prepared.instance(for: invocation),
                        let live = prepared.instances.first(where: { $0.agentID == binding.agentID }),
                        live.readiness != .unavailable else { continue }
                    if live.readiness == .busy, busyWaits[runID]?.contains(invocation.id) == true {
                        continue
                    }
                    if var runBusyWaits = busyWaits[runID], runBusyWaits.remove(invocation.id) != nil {
                        busyWaits[runID] = runBusyWaits.isEmpty ? nil : runBusyWaits
                    }
                    guard deliveries[invocation.id] == nil else { continue }
                    deliveries[invocation.id] = Task { await self.deliver(runID: runID, invocationID: invocation.id) }
                }
            } catch {
                haltAfterStorageFailure(error)
            }
        }
    }

    private func provision(runID: UUID, roleID: UUID) async {
        let key = "\(runID.uuidString):\(roleID.uuidString)"
        defer {
            provisioning.removeValue(forKey: key)
            // Resume can arrive while an older provisioning task is unwinding.
            // Recheck after releasing the slot so a superseded run is never stranded.
            if !halted, !Task.isCancelled {
                schedule(runID: runID)
            }
        }
        do {
            guard
                !halted, !Task.isCancelled,
                let current = try await store.snapshot().runs.first(where: { $0.id == runID }),
                current.status == .running,
                current.definition.instance(for: roleID, in: current.instances) == nil,
                let spec = current.definition.agentLaunchSpecs?[roleID] else { return }
            let timestamp = now()
            let initialControlRevision = current.controlRevision ?? 0
            guard current.authorizationExpiresAt > timestamp else {
                try await pauseIfActive(runID: runID, expectedControlRevision: initialControlRevision, reason: "Workflow authorization expired. No further tasks will be sent.")
                return
            }
            let initialExecution = try AgentWorkflowExecution(validating: current)
            var mutableSpec = spec
            if let initialModel = initialExecution.initialLaunchModelSelection(for: roleID) {
                mutableSpec.modelSelection = initialModel
            }
            let effectiveSpec = mutableSpec
            let resolvedDir = current.pinnedAutoCreateDirectories?[roleID]
                ?? current.definition.resolvedWorkingDirectory(for: roleID, in: current.instances)
                ?? spec.workingDirectory
                ?? ""
            let updatedRun: AgentWorkflowRun
            do {
                updatedRun = try await store.update(runID: runID) { execution in
                    _ = try execution.beginProvisioningRole(
                        roleID: roleID,
                        creationID: UUID(),
                        pluginID: effectiveSpec.pluginID,
                        workingDirectory: resolvedDir,
                        now: timestamp
                    )
                }
            } catch let error as AgentWorkflowError {
                try await pauseIfActive(runID: runID, expectedControlRevision: initialControlRevision, reason: error.localizedDescription)
                return
            }
            guard let record = updatedRun.provisionedRoles?[roleID] else { return }
            let expectedControlRevision = updatedRun.controlRevision ?? 0
            let creationID = record.creationID
            try Task.checkCancellation()
            let provisioned: AgentWorkflowProvisionedResult
            do {
                provisioned = try await provisionRole(
                    updatedRun,
                    roleID,
                    effectiveSpec,
                    record,
                    { [store, now] in
                        let latest = try await store.snapshot().runs.first(where: { $0.id == runID })
                        guard
                            let latest,
                            latest.status == .running,
                            (latest.controlRevision ?? 0) == expectedControlRevision,
                            latest.authorizationExpiresAt > now(),
                            latest.provisionedRoles?[roleID]?.creationID == creationID else {
                            throw CancellationError()
                        }
                    },
                    { [store] paneID, serverID, directory in
                        let recorded = try await store.recordProvisionedRolePaneIfActive(
                            runID: runID,
                            roleID: roleID,
                            expectedCreationID: creationID,
                            paneID: paneID,
                            serverID: serverID,
                            workingDirectory: directory
                        )
                        guard recorded else { throw CancellationError() }
                    }
                )
            } catch is CancellationError {
                return
            } catch {
                if !halted, !Task.isCancelled {
                    try await pauseIfActive(runID: runID, expectedControlRevision: expectedControlRevision, reason: error.localizedDescription)
                }
                return
            }
            guard !halted, !Task.isCancelled else { return }
            let bound: AgentWorkflowRun?
            do {
                bound = try await store.bindProvisionedRoleIfRunning(
                    runID: runID,
                    roleID: roleID,
                    expectedCreationID: creationID,
                    instance: provisioned.instance,
                    launchedModelSelection: provisioned.launchedModelSelection
                )
            } catch let error as AgentWorkflowError {
                try await pauseIfActive(runID: runID, expectedControlRevision: expectedControlRevision, reason: error.localizedDescription)
                return
            }
            guard bound != nil else { return }
        } catch is CancellationError {
            return
        } catch {
            haltAfterStorageFailure(error)
        }
    }

    private func deliver(runID: UUID, invocationID: UUID) async {
        defer {
            deliveries.removeValue(forKey: invocationID)
            // Resume can arrive while discard awaits I/O. Recheck after releasing
            // this delivery, otherwise that earlier pump can miss a pending input.
            schedule(runID: runID)
        }
        await deliverAttempt(runID: runID, invocationID: invocationID)
        await transport.discard(invocationID)
    }

    private func deliverAttempt(runID: UUID, invocationID: UUID) async {
        do {
            guard !halted, !Task.isCancelled else { return }
            let snapshot = try await store.snapshot()
            pruneBusyWaits(using: snapshot.runs)
            guard
                let run = snapshot.runs.first(where: { $0.id == runID }), run.status == .running,
                let invocation = run.invocations.first(where: { $0.id == invocationID }), invocation.status == .pending,
                let binding = run.instance(for: invocation) else { return }
            let live: AgentWorkflowInstance
            do {
                live = try await transport.inspect(binding)
                guard binding.matchesBinding(live) else {
                    throw AgentWorkflowError("\(binding.displayName): the Agent identity changed. Nothing was sent.")
                }
            } catch {
                try await store.update(runID: runID) { $0.waitForAgent(binding, reason: error.localizedDescription) }
                return
            }
            if live.readiness == .unavailable {
                try await store.update(runID: runID) { $0.waitForAgent(binding, reason: live.capabilityIssue ?? live.inputIssue ?? "Its input is not available yet.") }
                return
            }
            if live.readiness == .busy {
                busyWaits[runID, default: []].insert(invocationID)
                try await store.update(runID: runID) { $0.waitForAgent(binding, reason: "The Agent is still working.", readiness: .busy) }
                return
            }
            do {
                guard live.readiness == .ready else {
                    let reason = switch live.readiness {
                    case .busy: "The Agent is still working."
                    case .draft: "The Agent has an unsent draft."
                    case .awaitingHuman: "A question or permission request needs a response."
                    case .unavailable: live.capabilityIssue ?? live.inputIssue ?? "The terminal's empty input could not be verified after refresh."
                    case .ready: "The Agent is ready."
                    }
                    throw AgentWorkflowError("\(binding.displayName): \(reason) Nothing was sent.")
                }
                try Task.checkCancellation()
                try await transport.prepare(invocation, live)
                if let request = run.approvalRequest(for: invocation.nodeID) {
                    do {
                        try run.validateApprovedAction(invocation, instance: live, now: now())
                        try await run.verifyCandidate(for: request)
                    } catch {
                        guard !halted, !Task.isCancelled else { return }
                        let reason = error.localizedDescription
                        try await store.update(runID: runID) {
                            try $0.invalidateProtectedAction(invocationID: invocationID, reason: reason)
                        }
                        return
                    }
                }
                try Task.checkCancellation()
            } catch let error as AgentWorkflowAutomaticRetrySuppressedError {
                if !halted {
                    try await store.update(runID: runID) { $0.suppressAutomaticRetry(reason: error.reason) }
                }
                return
            } catch let error as AgentWorkflowRetryDeferredError {
                if !halted {
                    try await store.update(runID: runID) { $0.waitForAgent(binding, reason: error.reason) }
                }
                return
            } catch {
                if !halted {
                    try await pause(runID: runID, reason: error.localizedDescription)
                }
                return
            }
            guard !halted else { return }
            let timestamp = now()
            do {
                try await store.update(runID: runID) {
                    try $0.beginWriting(invocationID: invocationID, instance: live, now: timestamp)
                }
            } catch let error as AgentWorkflowError {
                try await pause(runID: runID, reason: error.localizedDescription)
                return
            }
            // From this durable point onwards, cancellation/errors can no longer
            // prove that the terminal did not receive part of the input.
            do {
                if Task.isCancelled {
                    throw AgentWorkflowInputNotWritten(reason: "Submission was cancelled before writing terminal input.")
                }
                try await transport.write(invocation, live)
            } catch let error as AgentWorkflowAutomaticRetrySuppressedError {
                try await store.update(runID: runID) {
                    try $0.didNotWrite(invocationID: invocationID, reason: error.reason, suppressAutomaticRetry: true)
                }
                return
            } catch let error as AgentWorkflowRetryDeferredError {
                try await store.update(runID: runID) {
                    try $0.didNotWrite(invocationID: invocationID, reason: error.reason, pauseRun: false)
                }
                return
            } catch let error as AgentWorkflowInputNotWritten {
                try await store.update(runID: runID) { try $0.didNotWrite(invocationID: invocationID, reason: error.reason) }
                return
            } catch {
                let reason = "Terminal submission could not be confirmed: \(error.localizedDescription)"
                try await store.update(runID: runID) { try $0.writeUncertain(invocationID: invocationID, reason: reason) }
                return
            }
            let afterWrite = try await store.update(runID: runID) { try $0.didWrite(invocationID: invocationID) }
            if !halted, afterWrite.invocations.first(where: { $0.id == invocationID })?.status == .awaitingAcceptance {
                acknowledgements[invocationID] = Task {
                    do {
                        try await clock.sleep(for: acceptanceTimeout)
                        try await store.update(runID: runID) {
                            try $0.writeUncertain(invocationID: invocationID, reason: "The Agent did not confirm task acceptance. Verify it before continuing; do not resend.")
                        }
                    } catch is CancellationError {
                        // A verified acceptance or Host shutdown cancels this wait.
                    } catch {
                        haltAfterStorageFailure(error)
                    }
                    acknowledgements.removeValue(forKey: invocationID)
                }
            }
        } catch {
            haltAfterStorageFailure(error)
        }
    }

    private func pause(runID: UUID, reason: String) async throws {
        try await store.update(runID: runID) { $0.pause(reason: reason) }
    }

    private func pauseIfActive(runID: UUID, expectedControlRevision: Int, reason: String) async throws {
        _ = try await store.pauseIfRunning(runID: runID, expectedControlRevision: expectedControlRevision, reason: reason)
    }

    private func haltAfterStorageFailure(_ error: any Error) {
        cancelScheduling()
        onFailure("Workflow scheduling stopped because its state could not be saved: \(error.localizedDescription)")
    }
}
