import CtrlxServerCore
import Clocks
import CtrlxNetworking
import Foundation

/// Signals that an automatic retry was cancelled before writing any terminal bytes
/// because a newer manual turn already took over the Agent's conversation.
package struct AgentWorkflowAutomaticRetrySuppressedError: LocalizedError, Sendable {
    package let reason: String

    package init(reason: String) {
        self.reason = reason
    }

    package var errorDescription: String? {
        reason
    }
}

/// Internal signal raised at the synchronous pre-launch boundary when the native
/// transcript changed after asynchronous preflight validation, before any bytes were sent.
package struct AgentWorkflowTranscriptChangedBeforeLaunch: Error, Sendable {}

/// Signals that delivery could not confirm a settled ready target before writing
/// any terminal bytes (e.g. a concurrent redraw, metadata flush, or Agent becoming busy).
/// The run stays `.running` with its invocation `.pending` for the next scheduling cycle.
package struct AgentWorkflowRetryDeferredError: LocalizedError, Sendable {
    package let reason: String
    package let readiness: AgentWorkflowReadiness

    package init(reason: String, readiness: AgentWorkflowReadiness = .unavailable) {
        self.reason = reason
        self.readiness = readiness
    }

    package var errorDescription: String? {
        reason
    }
}

/// Agent-specific preparation may register a hook correlation, but must not
/// write terminal input. The writer must recheck process identity and the input
/// generation in the same ordered path used by human terminal input.
package struct AgentWorkflowTransport: Sendable {
    package typealias DeadlineCheck = @Sendable () throws -> Void

    package var inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    package var prepare: @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance) async throws -> Void
    package var write: @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance) async throws -> Void
    package var writeWithDeadlineCheck: (@Sendable (AgentWorkflowInvocation, AgentWorkflowInstance, DeadlineCheck?) async throws -> Void)?
    package var discard: @Sendable (UUID) async -> Void = { _ in }

    package func deliver(
        _ invocation: AgentWorkflowInvocation,
        instance: AgentWorkflowInstance,
        beforeSubmit: DeadlineCheck?
    ) async throws {
        if let writeWithDeadlineCheck {
            try await writeWithDeadlineCheck(invocation, instance, beforeSubmit)
        } else {
            try await write(invocation, instance)
        }
    }
}

/// Outcome returned when a lazily auto-created workflow role becomes ready to bind.
/// `launchedModelSelection` is populated only when verified directly against the
/// live OS process (`CTRLX_WORKFLOW_LAUNCH_ID` / `CTRLX_WORKFLOW_LAUNCH_MODEL`).
package struct AgentWorkflowProvisionedResult: Sendable, Equatable {
    package let instance: AgentWorkflowInstance
    package let launchedModelSelection: AgentModelSelection?

    package init(instance: AgentWorkflowInstance, launchedModelSelection: AgentModelSelection? = nil) {
        self.instance = instance
        self.launchedModelSelection = launchedModelSelection
    }
}

package actor AgentWorkflowRunner {
    /// Provisions a lazily created workflow role on demand.
    /// - `verifyBeforeLaunch()` revalidates that the run is still running, unpaused, non-expired,
    ///   and retains the same controlRevision right before creating a new tmux tab/Room.
    /// - `onPaneCreated(paneID, serverID, workingDirectory)` persists the newly launched pane
    ///   before waiting for readiness so crashes/Continue adopt it without duplicating tabs.
    package typealias RoleProvisioner = @Sendable (
        _ run: AgentWorkflowRun,
        _ roleID: UUID,
        _ spec: AgentWorkflowAgentLaunchSpec,
        _ record: AgentWorkflowProvisionedRole,
        _ verifyBeforeLaunch: @escaping @Sendable () async throws -> Void,
        _ onPaneCreated: @escaping @Sendable (String, String, String?) async throws -> Void
    ) async throws -> AgentWorkflowProvisionedResult

    private struct DeferredDeliveryRetry {
        package let runID: UUID
        package let controlRevision: Int
        package let deadline: AnyClock<Duration>.Instant
        package let timeoutTask: Task<Void, Never>
        package var pausedByTimeout = false
    }

    private let store: AgentWorkflowStore
    private let transport: AgentWorkflowTransport
    private let provisionRole: RoleProvisioner
    private let verifyRemoteCandidate: (@Sendable (_ hostID: UUID, _ roomID: UUID, _ directory: String, _ manifestText: String) async throws -> Void)?
    private let refreshBeforeWrite: (@Sendable (AgentWorkflowRun) async throws -> AgentWorkflowService.DirectoryRefreshContext)?
    private let now: @Sendable () -> Date
    private let acceptanceTimeout: Duration
    private let deferredRetryTimeout: Duration
    private let clock: AnyClock<Duration>
    private let onFailure: @Sendable (String) -> Void
    private var pumps: [UUID: Task<Void, Never>] = [:]
    private var deliveries: [UUID: Task<Void, Never>] = [:]
    private var busyWaits: [UUID: Set<UUID>] = [:]
    private var provisioning: [String: Task<Void, Never>] = [:]
    private var acknowledgements: [UUID: Task<Void, Never>] = [:]
    private var deferredRetries: [UUID: DeferredDeliveryRetry] = [:]
    private struct PendingForkGuard {
        let runID: UUID
        let roleID: UUID
        let forkGuard: AgentWorkflowStore.ProvisionedForkGuard
        let reason: String
    }

    private var requestedPumps: Set<UUID> = []
    private var pendingForkGuards: [UUID: PendingForkGuard] = [:]
    private var halted = false

    package init(
        store: AgentWorkflowStore,
        transport: AgentWorkflowTransport,
        provisionRole: @escaping RoleProvisioner = { _, _, _, _, _, _ in
            throw AgentWorkflowError("Runtime Agent auto-creation is unavailable on this Host.")
        },
        verifyRemoteCandidate: (@Sendable (_ hostID: UUID, _ roomID: UUID, _ directory: String, _ manifestText: String) async throws -> Void)? = nil,
        refreshBeforeWrite: (@Sendable (AgentWorkflowRun) async throws -> AgentWorkflowService.DirectoryRefreshContext)? = nil,
        // Native context compaction can precede the submission receipt.
        acceptanceTimeout: Duration = .seconds(5 * 60),
        deferredRetryTimeout: Duration = .seconds(60),
        clock: AnyClock<Duration> = AnyClock(ContinuousClock()),
        now: @escaping @Sendable () -> Date = { Date() },
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.transport = transport
        self.provisionRole = provisionRole
        self.verifyRemoteCandidate = verifyRemoteCandidate
        self.refreshBeforeWrite = refreshBeforeWrite
        self.acceptanceTimeout = acceptanceTimeout
        self.deferredRetryTimeout = deferredRetryTimeout
        self.clock = clock
        self.now = now
        self.onFailure = onFailure
    }

    /// Safe to repeat, including when two completed branches request a join.
    package func schedule(runID: UUID) {
        guard !halted else { return }
        requestedPumps.insert(runID)
        guard pumps[runID] == nil else { return }
        pumps[runID] = Task { await self.pump(runID: runID) }
    }

    package func accepted(runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String, transcriptPath: String? = nil, bindFirstConversation: Bool = false) async throws {
        try await store.accept(runID: runID, invocationID: invocationID, instance: instance, nativeTurnID: nativeTurnID, transcriptPath: transcriptPath, bindFirstConversation: bindFirstConversation)
        acknowledgements.removeValue(forKey: invocationID)?.cancel()
    }

    package func succeeded(
        runID: UUID, result: AgentWorkflowResult, instance: AgentWorkflowInstance,
        nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd? = nil
    ) async throws {
        var verifiedResult = result
        if
            !AgentAuthenticationFailure.matches(pluginID: instance.pluginID, text: result.text),
            let run = try await store.snapshot().runs.first(where: { $0.id == runID }),
            let call = run.invocations.first(where: { $0.id == result.invocationID }) {
            do {
                if try await run.verifyCandidateResult(result.text, fromNode: call.nodeID, invocationID: call.id, verifyRemote: verifyRemoteCandidate) {
                    verifiedResult.candidateVerified = true
                }
            } catch {
                if run.hasRemoteCandidatePublisher(fedBy: call.nodeID),
                   AgentWorkflowResultRecovery.isTransientRemoteVerificationError(error) {
                    throw AgentWorkflowInspectionUnavailable()
                }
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

    package func failed(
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

    package func interrupted(runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String, reason: String, nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd?) async throws {
        try await store.update(runID: runID) {
            try nativeEnd?.validate()
            try $0.interrupt(invocationID: invocationID, instance: instance, nativeTurnID: nativeTurnID, reason: reason)
        }
        acknowledgements.removeValue(forKey: invocationID)?.cancel()
    }

    package var busyWaitRunIDs: Set<UUID> {
        Set(busyWaits.keys)
    }

    package func clearBusyWaits(for runID: UUID) {
        busyWaits.removeValue(forKey: runID)
        clearDeferredRetries(for: runID)
    }

    package func clearDeferredRetries(for invocationIDs: [UUID]) {
        for id in invocationIDs {
            clearDeferredRetry(invocationID: id)
        }
    }

    private func clearDeferredRetry(invocationID: UUID) {
        deferredRetries.removeValue(forKey: invocationID)?.timeoutTask.cancel()
    }

    private func clearDeferredRetries(for runID: UUID) {
        let matching = deferredRetries.compactMap { $0.value.runID == runID ? $0.key : nil }
        for id in matching {
            clearDeferredRetry(invocationID: id)
        }
    }

    private func pruneBusyWaits(using runs: [AgentWorkflowRun]) {
        if !busyWaits.isEmpty {
            let runningIDs = Set(runs.lazy.filter { $0.status == .running }.map(\.id))
            busyWaits = busyWaits.filter { runningIDs.contains($0.key) }
        }
        guard !deferredRetries.isEmpty else { return }
        let runsByID = Dictionary(uniqueKeysWithValues: runs.map { ($0.id, $0) })
        let staleIDs = deferredRetries.compactMap { invocationID, entry -> UUID? in
            if deliveries[invocationID] != nil, entry.pausedByTimeout {
                return nil
            }
            guard
                let run = runsByID[entry.runID],
                run.status == .running,
                (run.controlRevision ?? 0) == entry.controlRevision,
                let invocation = run.invocations.first(where: { $0.id == invocationID }),
                [.pending, .writing].contains(invocation.status) else {
                return invocationID
            }
            if
                invocation.status == .pending,
                let bound = run.instance(for: invocation),
                run.instances.first(where: { $0.agentID == bound.agentID })?.readiness == .busy {
                return invocationID
            }
            return nil
        }
        for id in staleIDs {
            clearDeferredRetry(invocationID: id)
        }
    }

    /// Only queued work is cancelled. Already-written inputs remain recorded
    /// and are reconciled, never automatically replayed, after Host restart.
    package func shutdown() async {
        let tasks = Array(pumps.values)
            + Array(deliveries.values)
            + Array(provisioning.values)
            + Array(acknowledgements.values)
            + Array(deferredRetries.values.map(\.timeoutTask))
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
        for entry in deferredRetries.values {
            entry.timeoutTask.cancel()
        }
        deferredRetries.removeAll()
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
            if let pending = pendingForkGuards[creationID] {
                try await store.pauseWithForkGuard(
                    runID: runID,
                    roleID: roleID,
                    expectedCreationID: creationID,
                    expectedControlRevision: expectedControlRevision,
                    guard: pending.forkGuard,
                    pauseReason: pending.reason
                )
                pendingForkGuards.removeValue(forKey: creationID)
                return
            }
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
            } catch let forkError as AgentForkService.WorkflowForkCreatedSessionError {
                let guardValue = AgentWorkflowStore.ProvisionedForkGuard.recoverySession(forkError.createdSession)
                pendingForkGuards[creationID] = PendingForkGuard(
                    runID: runID,
                    roleID: roleID,
                    forkGuard: guardValue,
                    reason: forkError.localizedDescription
                )
                try await store.pauseWithForkGuard(
                    runID: runID,
                    roleID: roleID,
                    expectedCreationID: creationID,
                    expectedControlRevision: expectedControlRevision,
                    guard: guardValue,
                    pauseReason: forkError.localizedDescription
                )
                pendingForkGuards.removeValue(forKey: creationID)
                return
            } catch let forkUnknown as AgentForkService.WorkflowForkOutcomeUnknownError {
                let guardValue = AgentWorkflowStore.ProvisionedForkGuard.copyBlocked(forkUnknown.reason)
                pendingForkGuards[creationID] = PendingForkGuard(
                    runID: runID,
                    roleID: roleID,
                    forkGuard: guardValue,
                    reason: forkUnknown.reason
                )
                try await store.pauseWithForkGuard(
                    runID: runID,
                    roleID: roleID,
                    expectedCreationID: creationID,
                    expectedControlRevision: expectedControlRevision,
                    guard: guardValue,
                    pauseReason: forkUnknown.reason
                )
                pendingForkGuards.removeValue(forKey: creationID)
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
            if deferredRetries[invocationID]?.pausedByTimeout == true {
                clearDeferredRetry(invocationID: invocationID)
            }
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
            let controlRevision = run.controlRevision ?? 0
            if isDeferredRetryExpired(for: invocationID, controlRevision: controlRevision) {
                try await pauseAfterDeferredTimeout(
                    runID: runID,
                    invocationID: invocationID,
                    controlRevision: controlRevision
                )
                return
            }
            let live: AgentWorkflowInstance
            do {
                live = try await transport.inspect(binding)
                guard binding.matchesBinding(live) else {
                    throw AgentWorkflowError("\(binding.displayName): the Agent identity changed. Nothing was sent.")
                }
            } catch let error as AgentWorkflowInspectionUnavailable {
                if !halted {
                    try await handleDeferredDeliveryRetry(
                        runID: runID,
                        invocationID: invocationID,
                        binding: binding,
                        controlRevision: controlRevision,
                        reason: error.localizedDescription,
                        revertWriting: false
                    )
                }
                return
            } catch {
                if activeDeferredRetry(for: invocationID, controlRevision: controlRevision) != nil {
                    try await handleDeferredDeliveryRetry(
                        runID: runID,
                        invocationID: invocationID,
                        binding: binding,
                        controlRevision: controlRevision,
                        reason: error.localizedDescription,
                        revertWriting: false
                    )
                } else {
                    try await store.update(runID: runID) { $0.waitForAgent(binding, reason: error.localizedDescription) }
                }
                return
            }
            if isDeferredRetryExpired(for: invocationID, controlRevision: controlRevision) {
                try await pauseAfterDeferredTimeout(
                    runID: runID,
                    invocationID: invocationID,
                    controlRevision: controlRevision
                )
                return
            }
            if live.readiness == .unavailable {
                let reason = live.capabilityIssue ?? live.inputIssue ?? "Its input is not available yet."
                if activeDeferredRetry(for: invocationID, controlRevision: controlRevision) != nil {
                    try await handleDeferredDeliveryRetry(
                        runID: runID,
                        invocationID: invocationID,
                        binding: binding,
                        controlRevision: controlRevision,
                        reason: reason,
                        revertWriting: false
                    )
                } else {
                    try await store.update(runID: runID) { $0.waitForAgent(binding, reason: reason) }
                }
                return
            }
            if live.readiness == .busy {
                clearDeferredRetry(invocationID: invocationID)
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
                if isDeferredRetryExpired(for: invocationID, controlRevision: controlRevision) {
                    try await pauseAfterDeferredTimeout(
                        runID: runID,
                        invocationID: invocationID,
                        controlRevision: controlRevision
                    )
                    return
                }
                if let request = run.approvalRequest(for: invocation.nodeID) {
                    do {
                        try run.validateApprovedAction(invocation, instance: live, now: now())
                        try await run.verifyCandidate(for: request, verifyRemote: verifyRemoteCandidate)
                    } catch {
                        clearDeferredRetry(invocationID: invocationID)
                        guard !halted, !Task.isCancelled else { return }
                        let reason = error.localizedDescription
                        try await store.update(runID: runID) {
                            try $0.invalidateProtectedAction(invocationID: invocationID, reason: reason)
                        }
                        return
                    }
                }
                if isDeferredRetryExpired(for: invocationID, controlRevision: controlRevision) {
                    try await pauseAfterDeferredTimeout(
                        runID: runID,
                        invocationID: invocationID,
                        controlRevision: controlRevision
                    )
                    return
                }
                try Task.checkCancellation()
            } catch let error as AgentWorkflowAutomaticRetrySuppressedError {
                clearDeferredRetry(invocationID: invocationID)
                if !halted {
                    try await store.update(runID: runID) { $0.suppressAutomaticRetry(reason: error.reason) }
                }
                return
            } catch let error as AgentWorkflowRetryDeferredError {
                if !halted {
                    if error.readiness == .busy {
                        clearDeferredRetry(invocationID: invocationID)
                        busyWaits[runID, default: []].insert(invocationID)
                        try await store.update(runID: runID) {
                            $0.waitForAgent(binding, reason: error.reason, readiness: .busy)
                        }
                    } else {
                        try await handleDeferredDeliveryRetry(
                            runID: runID,
                            invocationID: invocationID,
                            binding: binding,
                            controlRevision: controlRevision,
                            reason: error.reason,
                            revertWriting: false
                        )
                    }
                }
                return
            } catch {
                clearDeferredRetry(invocationID: invocationID)
                if !halted {
                    try await pause(runID: runID, reason: error.localizedDescription)
                }
                return
            }
            guard !halted else { return }
            let refreshedContext: AgentWorkflowService.DirectoryRefreshContext?
            if
                let refreshBeforeWrite,
                run.instances.count > 1
                    || run.definition.normalizedWorkingDirectoryInput != nil
                    || run.definition.agentLaunchSpecs?.isEmpty == false {
                do {
                    refreshedContext = try await refreshBeforeWrite(run)
                } catch {
                    clearDeferredRetry(invocationID: invocationID)
                    if !halted, !Task.isCancelled {
                        try await pauseIfActive(runID: runID, expectedControlRevision: controlRevision, reason: error.localizedDescription)
                    }
                    return
                }
                guard !halted, !Task.isCancelled else { return }
            } else {
                refreshedContext = nil
            }
            let timestamp = now()
            let cachedHomes = await store.cachedHomeDirectories()
            let effectiveLocalHome = refreshedContext?.hostHomeDirectory
                ?? cachedHomes.local
                ?? FileManager.default.homeDirectoryForCurrentUser.path
            let effectiveRemoteHomes = cachedHomes.remote.merging(refreshedContext?.homeDirectoriesByHostID ?? [:]) { _, fresh in fresh }
            do {
                try await store.update(runID: runID) {
                    try $0.beginWriting(
                        invocationID: invocationID,
                        instance: live,
                        now: timestamp,
                        hostHomeDirectory: effectiveLocalHome,
                        homeDirectoriesByHostID: effectiveRemoteHomes
                    )
                }
            } catch let error as AgentWorkflowError {
                clearDeferredRetry(invocationID: invocationID)
                try await pauseIfActive(runID: runID, expectedControlRevision: controlRevision, reason: error.localizedDescription)
                return
            }
            let deadlineGuard: AgentWorkflowTransport.DeadlineCheck? = activeDeferredRetry(
                for: invocationID,
                controlRevision: controlRevision
            ).map { deferred in
                let deadline = deferred.deadline
                let clock = self.clock
                return {
                    if clock.now >= deadline {
                        throw AgentWorkflowInputNotWritten(reason: Self.deferredInspectionTimeoutReason)
                    }
                }
            }
            // From this durable point onwards, cancellation/errors can no longer
            // prove that the terminal did not receive part of the input.
            do {
                if Task.isCancelled {
                    throw AgentWorkflowInputNotWritten(reason: "Submission was cancelled before writing terminal input.")
                }
                try deadlineGuard?()
                try await transport.deliver(invocation, instance: live, beforeSubmit: deadlineGuard)
            } catch let error as AgentWorkflowAutomaticRetrySuppressedError {
                clearDeferredRetry(invocationID: invocationID)
                try await store.update(runID: runID) {
                    try $0.didNotWrite(invocationID: invocationID, reason: error.reason, suppressAutomaticRetry: true)
                }
                return
            } catch let error as AgentWorkflowRetryDeferredError {
                if error.readiness == .busy {
                    clearDeferredRetry(invocationID: invocationID)
                    busyWaits[runID, default: []].insert(invocationID)
                    try await store.update(runID: runID) {
                        try $0.didNotWrite(
                            invocationID: invocationID,
                            reason: error.reason,
                            pauseRun: false,
                            waitingReadiness: .busy
                        )
                    }
                } else {
                    try await handleDeferredDeliveryRetry(
                        runID: runID,
                        invocationID: invocationID,
                        binding: binding,
                        controlRevision: controlRevision,
                        reason: error.reason,
                        revertWriting: true
                    )
                }
                return
            } catch let error as AgentWorkflowInputNotWritten {
                clearDeferredRetry(invocationID: invocationID)
                try await store.update(runID: runID) { try $0.didNotWrite(invocationID: invocationID, reason: error.reason) }
                return
            } catch {
                clearDeferredRetry(invocationID: invocationID)
                let reason = "Terminal submission could not be confirmed: \(error.localizedDescription)"
                try await store.update(runID: runID) { try $0.writeUncertain(invocationID: invocationID, reason: reason) }
                return
            }
            clearDeferredRetry(invocationID: invocationID)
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

    private static let deferredInspectionTimeoutReason =
        "Agent process inspection did not recover in time. Nothing was sent."

    private func activeDeferredRetry(for invocationID: UUID, controlRevision: Int) -> DeferredDeliveryRetry? {
        guard let deferred = deferredRetries[invocationID] else { return nil }
        if deferred.controlRevision != controlRevision {
            clearDeferredRetry(invocationID: invocationID)
            return nil
        }
        return deferred
    }

    private func isDeferredRetryExpired(for invocationID: UUID, controlRevision: Int) -> Bool {
        guard let deferred = activeDeferredRetry(for: invocationID, controlRevision: controlRevision) else {
            return false
        }
        return clock.now >= deferred.deadline
    }

    private func pauseAfterDeferredTimeout(
        runID: UUID,
        invocationID: UUID,
        controlRevision: Int
    ) async throws {
        clearDeferredRetry(invocationID: invocationID)
        _ = try await store.pauseIfRunning(
            runID: runID,
            expectedControlRevision: controlRevision,
            requiringPendingInvocationID: invocationID,
            reason: Self.deferredInspectionTimeoutReason
        )
    }

    private func handleDeferredDeliveryRetry(
        runID: UUID,
        invocationID: UUID,
        binding: AgentWorkflowInstance,
        controlRevision: Int,
        reason: String,
        revertWriting: Bool
    ) async throws {
        if isDeferredRetryExpired(for: invocationID, controlRevision: controlRevision) {
            if revertWriting {
                clearDeferredRetry(invocationID: invocationID)
                try await store.update(runID: runID) {
                    try $0.didNotWrite(invocationID: invocationID, reason: Self.deferredInspectionTimeoutReason, pauseRun: true)
                }
            } else {
                try await pauseAfterDeferredTimeout(
                    runID: runID,
                    invocationID: invocationID,
                    controlRevision: controlRevision
                )
            }
            return
        }
        if revertWriting {
            try await store.update(runID: runID) {
                try $0.didNotWrite(invocationID: invocationID, reason: reason, pauseRun: false)
            }
        } else {
            try await store.update(runID: runID) {
                $0.waitForAgent(binding, reason: reason)
            }
        }
        guard deferredRetries[invocationID]?.controlRevision != controlRevision else { return }
        clearDeferredRetry(invocationID: invocationID)
        let deadline = clock.now.advanced(by: deferredRetryTimeout)
        let timeoutTask = Task {
            do {
                try await clock.sleep(for: deferredRetryTimeout)
                guard !halted, !Task.isCancelled else { return }
                guard deferredRetries[invocationID]?.controlRevision == controlRevision else { return }
                // Atomically pause only while still pending and not already busy so an
                // in-flight write keeps its expired deadline entry and settles cleanly.
                let paused = try await store.pauseIfRunning(
                    runID: runID,
                    expectedControlRevision: controlRevision,
                    requiringPendingInvocationID: invocationID,
                    reason: Self.deferredInspectionTimeoutReason
                )
                if paused {
                    // Retain the expired marker while a delivery task is in flight so its
                    // async continuation exits fail-closed instead of starting a new attempt.
                    if deliveries[invocationID] == nil {
                        clearDeferredRetry(invocationID: invocationID)
                    } else {
                        deferredRetries[invocationID]?.pausedByTimeout = true
                    }
                    return
                }
                let latest = try await store.snapshot().runs.first(where: { $0.id == runID })
                let stillWriting = latest.map { run in
                    run.status == .running
                        && (run.controlRevision ?? 0) == controlRevision
                        && run.invocations.first(where: { $0.id == invocationID })?.status == .writing
                } ?? false
                if !stillWriting {
                    clearDeferredRetry(invocationID: invocationID)
                }
            } catch is CancellationError {
                // Cleared on successful delivery, operator action, or shutdown.
            } catch {
                haltAfterStorageFailure(error)
            }
        }
        deferredRetries[invocationID] = DeferredDeliveryRetry(
            runID: runID,
            controlRevision: controlRevision,
            deadline: deadline,
            timeoutTask: timeoutTask
        )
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
