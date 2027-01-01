import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

extension AppCoordinator {
    package func setupArchivedAgents() {
        archivedAgents.onChange = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.connectedViewerManager?.pushSessionStateToAll()
            }
        }

        windowManager.onAgentSessionObserved = { [weak self] pane in
            self?.observePaneForArchive(pane)
        }

        windowManager.onAgentSessionWillClear = { [weak self] pane in
            guard let self else { return }
            let cached = pane.workspaceIdentity.flatMap { self.recoveryAgentDescriptors[$0.paneID]?.descriptor }
            self.archivedAgentTracker.noteAgentSessionWillClear(
                pane,
                descriptor: cached,
                autoFollowTitle: self.autoFollowTitleState(for: pane)
            )
        }

        windowManager.onPanesWillPrune = { [weak self] prunedPanes in
            self?.handleNaturallyPrunedPanesForArchive(prunedPanes)
        }

        tmuxService.archiveCloseHandler = { [weak self] request, closeOperation in
            guard let self else {
                try await closeOperation { }
                return
            }
            try await self.handleArchiveGuardedClose(request, closeOperation: closeOperation)
        }
    }

    package func reconcilePendingArchivesAfterStartup() {
        let isAuthoritative = tmuxService.hasAuthoritativePaneSnapshot
        let panes = tmuxService.panes
        let livePaneIDs = Set(panes.compactMap { $0.workspaceIdentity?.paneID })
        let liveServerID = panes.first(where: { $0.workspaceIdentity != nil })?.workspaceIdentity?.serverID
        _ = archivedAgents.reconcilePendingTransactions(
            livePaneIDs: livePaneIDs,
            liveServerID: liveServerID,
            isAuthoritativeSnapshot: isAuthoritative
        )
        needsAuthoritativeArchiveReconciliation = !isAuthoritative && archivedAgents.hasPendingRecoveryTransactions
        reconcileDeferredNaturalExits(livePanes: panes, isAuthoritative: isAuthoritative)
        for state in windowManager.paneStates.values {
            observePaneForArchive(state)
        }
    }

    package func makeArchivedAgentLauncher() -> ArchivedAgentLaunchService {
        ArchivedAgentLaunchService(
            store: archivedAgents,
            resumingCore: { [weak self] pluginID in
                self?.pluginRegistry?.core(pluginID) as? any AgentSessionResuming
            },
            forkingCore: { [weak self] pluginID in
                self?.pluginRegistry?.core(pluginID) as? any AgentSessionForking
            },
            directoryExists: { path in
                @Dependency(WorkspaceRecoverySystem.self) var system
                return system.directoryExists(path)
            },
            findActiveConversation: { [weak self] pluginID, sessionID in
                guard let self else { return nil }
                return await self.findActiveArchivedConversation(pluginID: pluginID, sessionID: sessionID)
            },
            findPendingResumedPane: { [weak self] launched, elapsed, pluginID, sessionID in
                guard let self else { return nil }
                return await self.resolvePendingResumedPane(launched, elapsed: elapsed, pluginID: pluginID, sessionID: sessionID)
            },
            launchInRoom: { [weak self] record, windowTitle, launch, isFork in
                guard let self else {
                    throw ArchivedAgentLaunchError("Host is shutting down.")
                }
                return try await self.launchArchivedAgentInRoom(
                    record: record,
                    windowTitle: windowTitle,
                    launch: launch,
                    isFork: isFork
                )
            }
        )
    }

    // MARK: - Live Tracking & Background Capture

    package func autoFollowTitleState(for pane: PaneState) -> Bool? {
        guard let info = tmuxService.panes.first(where: { $0.paneId == pane.paneId }) else { return nil }
        return AgentTabAutoTitle.archivedAutoFollowTitle(
            for: info,
            extraPluginNames: autoTitlePluginPlaceholderNames()
        )
    }

    package func observePaneForArchive(_ pane: PaneState) {
        let cached = pane.workspaceIdentity.flatMap { recoveryAgentDescriptors[$0.paneID]?.descriptor }
        archivedAgentTracker.observeLivePane(pane, descriptor: cached, autoFollowTitle: autoFollowTitleState(for: pane))

        guard
            let identity = pane.workspaceIdentity,
            let tracked = archivedAgentTracker.trackedSession(forPane: identity.paneID),
            tracked.descriptor == nil,
            let source = AgentForkSource(pane: pane),
            pluginRegistry?.core(source.pluginID) is any AgentSessionResuming else {
            return
        }

        let captureKey = "\(identity.paneID.uuidString):\(source.pluginID):\(source.sessionID)"
        guard archivedAgentCaptureKeys.insert(captureKey).inserted else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.archivedAgentCaptureKeys.remove(captureKey) }
            guard let currentPane = self.windowManager.paneStates[pane.paneId] else { return }
            _ = await self.captureArchiveDescriptor(for: currentPane)
        }
    }

    package func captureArchiveDescriptor(for pane: PaneState) async -> AgentResumeDescriptor? {
        guard
            let workspaceIdentity = pane.workspaceIdentity,
            let source = AgentForkSource(pane: pane),
            let core = pluginRegistry?.core(source.pluginID) as? any AgentSessionResuming else {
            return nil
        }
        let paneUUID = workspaceIdentity.paneID
        if let cached = recoveryAgentDescriptors[paneUUID], cached.source == source {
            archivedAgentTracker.updateDescriptor(
                cached.descriptor,
                forPane: paneUUID,
                serverID: workspaceIdentity.serverID,
                processRuntimeID: cached.runtimeID
            )
            return cached.descriptor
        }

        @Dependency(AgentSessionIdentityClient.self) var identities
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        let processNames = pluginRegistry?.processNamesByPlugin ?? [:]
        guard
            let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: processNames),
            let candidate = detected[pane.paneId],
            let proof = await identities.currentIdentity(in: pane, detected: candidate) else {
            return nil
        }

        do {
            let invocation = try await processes.invocation(proof.processID, proof.runtimeID)
            let descriptor = try await core.recoveryDescriptor(
                sessionID: source.sessionID,
                projectPath: source.workingDirectory,
                invocation: invocation
            )
            guard
                let latest = windowManager.paneStates[pane.paneId],
                AgentForkSource(pane: latest) == source,
                identities.runtimeID(proof.processID) == proof.runtimeID else {
                return nil
            }
            recoveryAgentDescriptors[paneUUID] = (source, proof.runtimeID, descriptor)
            recoveryDescriptorRetryBackoff.clear(paneID: paneUUID)
            archivedAgentTracker.updateDescriptor(
                descriptor,
                forPane: paneUUID,
                serverID: workspaceIdentity.serverID,
                processRuntimeID: proof.runtimeID
            )
            return descriptor
        } catch {
            return nil
        }
    }

    // MARK: - Two-Phase Close Transaction

    package struct CloseArchiveMemberFingerprint: Equatable, Sendable {
        package let paneID: UUID?
        package let runtimeID: String
        package let effectivePluginID: String?
        package let effectiveConversationID: String?
        package let effectiveProcessRuntimeID: String?

        package init(pane: PaneState, tracked: ArchivedAgentCaptureTracker.TrackedSession?) {
            self.paneID = pane.workspaceIdentity?.paneID
            self.runtimeID = pane.paneId
            self.effectivePluginID = pane.agentSession?.pluginID ?? tracked?.pluginID
            self.effectiveConversationID = pane.effectiveControlConversationID ?? pane.claudeSessionID ?? tracked?.sessionID
            self.effectiveProcessRuntimeID = pane.agentSession?.processRuntimeID ?? tracked?.processRuntimeID
        }
    }

    package static func closeArchiveFingerprints(
        for panes: [PaneState],
        tracker: ArchivedAgentCaptureTracker
    ) -> [CloseArchiveMemberFingerprint] {
        panes
            .map { pane in
                let tracked = pane.workspaceIdentity.flatMap { tracker.trackedSession(forPane: $0.paneID) }
                return CloseArchiveMemberFingerprint(pane: pane, tracked: tracked)
            }
            .sorted { lhs, rhs in
                if lhs.runtimeID != rhs.runtimeID {
                    return lhs.runtimeID < rhs.runtimeID
                }
                return (lhs.paneID?.uuidString ?? "") < (rhs.paneID?.uuidString ?? "")
            }
    }

    package static let archiveClosePreparationBudget: Duration = .seconds(8)

    package static func hasCurrentArchiveEvidence(
        for pane: PaneState,
        tracker: ArchivedAgentCaptureTracker
    ) -> Bool {
        if let paneUUID = pane.workspaceIdentity?.paneID, tracker.trackedSession(forPane: paneUUID)?.hasConversationEvidence == true {
            return true
        }
        return ArchivedAgentCaptureTracker.hasImmediateEvidence(in: pane)
    }

    package static func closeArchiveEvidenceSnapshot(
        for panes: [PaneState],
        tracker: ArchivedAgentCaptureTracker
    ) -> [String: Bool] {
        var result: [String: Bool] = [:]
        result.reserveCapacity(panes.count)
        for pane in panes {
            result[pane.paneId] = hasCurrentArchiveEvidence(for: pane, tracker: tracker)
        }
        return result
    }

    private func effectiveArchiveDescriptor(for pane: PaneState) -> AgentResumeDescriptor? {
        guard let paneUUID = pane.workspaceIdentity?.paneID else { return nil }
        if let trackedDescriptor = archivedAgentTracker.trackedSession(forPane: paneUUID)?.descriptor {
            return trackedDescriptor
        }
        guard
            let cached = recoveryAgentDescriptors[paneUUID],
            let source = AgentForkSource(pane: pane),
            cached.source == source else {
            return nil
        }
        return cached.descriptor
    }

    private func closeArchiveDescriptorSnapshot(for panes: [PaneState]) -> [String: Bool] {
        var result: [String: Bool] = [:]
        result.reserveCapacity(panes.count)
        for pane in panes {
            let hasValidDescriptor = effectiveArchiveDescriptor(for: pane).map { !$0.projectPath.isEmpty } ?? false
            result[pane.paneId] = hasValidDescriptor
        }
        return result
    }

    private func hasNewlyEmergedUnarchivedEligibility(
        in panes: [PaneState],
        beforeEvidenceByPane: [String: Bool],
        beforeDescriptorByPane: [String: Bool],
        preparedSessionKeys: Set<String>
    ) -> Bool {
        for pane in panes {
            let tracked = pane.workspaceIdentity.flatMap { archivedAgentTracker.trackedSession(forPane: $0.paneID) }
            guard
                let roomID = pane.workspaceIdentity?.sessionID ?? tracked?.roomID,
                let pluginID = pane.agentSession?.pluginID ?? tracked?.pluginID,
                let sessionID = pane.effectiveControlConversationID ?? pane.claudeSessionID ?? tracked?.sessionID,
                !sessionID.isEmpty,
                AgentForkSource.isValidSessionID(sessionID, pluginID: pluginID) else {
                continue
            }
            let key = "\(roomID.uuidString):\(pluginID):\(sessionID)"
            guard !preparedSessionKeys.contains(key) else { continue }

            let hasValidDescriptor = effectiveArchiveDescriptor(for: pane).map { !$0.projectPath.isEmpty } ?? false
            if hasValidDescriptor, beforeDescriptorByPane[pane.paneId] == false {
                // Recovery descriptor transitioned from unavailable to valid (e.g., checkpoint completed
                // during close lock wait): re-prepare so resumed `.idle` sessions can read disk history
                // and already-evidenced sessions can be archived.
                return true
            }

            guard Self.hasCurrentArchiveEvidence(for: pane, tracker: archivedAgentTracker) else { continue }
            if hasValidDescriptor {
                return true
            }
            if beforeEvidenceByPane[pane.paneId] == false {
                let pluginEligible = pluginRegistry == nil || canResumePlugin(pluginID)
                if pluginEligible {
                    return true
                }
            }
        }
        return false
    }

    private struct CloseTargetDriftedError: Error { }
    private struct CloseTimedOutError: Error { }

    private func runCloseOperationWithinDeadline(
        _ deadline: ContinuousClock.Instant,
        closeOperation: @escaping TmuxService.TmuxArchiveCloseOperation,
        beforePhysicalClose: @escaping @MainActor () throws -> Void
    ) async throws {
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else {
            throw ArchivedAgentLaunchError("Archiving timed out before closing. Try closing again.")
        }

        let enteredPhysicalClose = LockIsolated(false)
        let timedOutOrCancelled = LockIsolated(false)
        let tasks = LockIsolated<(work: Task<Void, Never>?, timer: Task<Void, Never>?)>((nil, nil))
        let cancelTimerOnly: @Sendable () -> Void = {
            let timer = tasks.withValue { pair -> Task<Void, Never>? in
                let current = pair.timer
                pair.timer = nil
                return current
            }
            timer?.cancel()
        }
        let cancelBeforePhysicalClose: @Sendable () -> Void = {
            guard !enteredPhysicalClose.value else { return }
            timedOutOrCancelled.setValue(true)
            let snapshot = tasks.withValue { pair -> (Task<Void, Never>?, Task<Void, Never>?) in
                let current = pair
                pair = (nil, nil)
                return current
            }
            snapshot.0?.cancel()
            snapshot.1?.cancel()
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var resumed = false
                let finish: @MainActor (Result<Void, Error>) -> Void = { result in
                    guard !resumed else { return }
                    resumed = true
                    cancelTimerOnly()
                    continuation.resume(with: result)
                }

                let work = Task { @MainActor in
                    do {
                        try await closeOperation {
                            try Task.checkCancellation()
                            guard !timedOutOrCancelled.value, ContinuousClock.now < deadline else {
                                throw CloseTimedOutError()
                            }
                            try beforePhysicalClose()
                            // Past this point, Phase-1 staging succeeded (if any) and `tmux kill-*`
                            // executes next with zero intervening awaits. Disarm the pre-kill timer
                            // synchronously so a slow post-kill checkpoint can never cancel or roll
                            // back an already-committed physical close.
                            enteredPhysicalClose.setValue(true)
                            cancelTimerOnly()
                        }
                        finish(.success(()))
                    } catch is CloseTimedOutError {
                        finish(.failure(ArchivedAgentLaunchError("Archiving timed out before closing. Try closing again.")))
                    } catch is CancellationError {
                        if !enteredPhysicalClose.value, ContinuousClock.now >= deadline {
                            finish(.failure(ArchivedAgentLaunchError("Archiving timed out before closing. Try closing again.")))
                        } else {
                            finish(.failure(CancellationError()))
                        }
                    } catch {
                        finish(.failure(error))
                    }
                }

                let timer = Task { @MainActor in
                    do {
                        try await Task.sleep(for: remaining)
                        guard !enteredPhysicalClose.value else { return }
                        timedOutOrCancelled.setValue(true)
                        work.cancel()
                        finish(.failure(ArchivedAgentLaunchError("Archiving timed out before closing. Try closing again.")))
                    } catch {
                        // Cancelled when work enters physical close, finishes, or outer task cancels.
                    }
                }

                tasks.setValue((work, timer))
                if Task.isCancelled {
                    cancelBeforePhysicalClose()
                    finish(.failure(CancellationError()))
                }
            }
        } onCancel: {
            cancelBeforePhysicalClose()
        }
    }

    private func withPreparationBudget<T: Sendable>(
        _ budget: Duration,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let tasks = LockIsolated<(work: Task<Void, Never>?, timer: Task<Void, Never>?)>((nil, nil))
        let cancelAll: @Sendable () -> Void = {
            let snapshot = tasks.withValue { pair -> (Task<Void, Never>?, Task<Void, Never>?) in
                let current = pair
                pair = (nil, nil)
                return current
            }
            snapshot.0?.cancel()
            snapshot.1?.cancel()
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                var resumed = false
                let finish: @MainActor (Result<T, Error>) -> Void = { result in
                    guard !resumed else { return }
                    resumed = true
                    cancelAll()
                    continuation.resume(with: result)
                }

                let work = Task { @MainActor in
                    do {
                        let value = try await operation()
                        finish(.success(value))
                    } catch {
                        finish(.failure(error))
                    }
                }

                let timer = Task { @MainActor in
                    do {
                        try await Task.sleep(for: budget)
                        finish(.failure(ArchivedAgentLaunchError("Archiving timed out before closing. Try closing again.")))
                    } catch {
                        finish(.failure(CancellationError()))
                    }
                }

                tasks.setValue((work, timer))
                if Task.isCancelled {
                    finish(.failure(CancellationError()))
                }
            }
        } onCancel: {
            cancelAll()
        }
    }

    private func workspaceRoomIDForCloseCheck(for pane: PaneState) -> UUID? {
        guard
            let localHostID = workspaceRecovery?.hostID,
            let paneUUID = pane.workspaceIdentity?.paneID else {
            return nil
        }
        return workspaceRoomStore.room(containing: AgentID(hostID: localHostID, paneID: paneUUID))?.id
    }

    private func closeArchiveRoomMembershipSnapshot(for panes: [PaneState]) -> [UUID: UUID?] {
        var snapshot: [UUID: UUID?] = [:]
        snapshot.reserveCapacity(panes.count)
        for pane in panes {
            guard let paneUUID = pane.workspaceIdentity?.paneID else { continue }
            snapshot[paneUUID] = workspaceRoomIDForCloseCheck(for: pane)
        }
        return snapshot
    }

    private func verifyCloseArchiveRoomMembershipUnchanged(
        in panes: [PaneState],
        initialByPane: [UUID: UUID?],
        beforePhysicalCloseCheck: (@MainActor @Sendable () throws -> Void)?
    ) throws {
        try beforePhysicalCloseCheck?()
        let currentByPane = closeArchiveRoomMembershipSnapshot(for: panes)
        for (paneUUID, currentRoomID) in currentByPane {
            if let initialRoomID = initialByPane[paneUUID] {
                if initialRoomID != currentRoomID {
                    throw WorkspaceRecoveryError(
                        "This Agent's Room membership changed while closing. Reopen the close menu and try again."
                    )
                }
            } else if currentRoomID != nil {
                throw WorkspaceRecoveryError(
                    "This terminal now contains an Agent belonging to a Room and cannot be closed as a whole."
                )
            }
        }
    }

    package func handleArchiveGuardedClose(
        _ request: TmuxCloseArchiveRequest,
        preparationBudget: Duration = AppCoordinator.archiveClosePreparationBudget,
        prepareRecordsOverride: (@MainActor ([PaneState], String?) async throws -> [ArchivedAgentRecord])? = nil,
        closeOperation: @escaping TmuxService.TmuxArchiveCloseOperation
    ) async throws {
        let closeDeadline = ContinuousClock.now + preparationBudget
        try await request.refreshBeforePhysicalCloseCheck?()
        try request.beforePhysicalCloseCheck?()
        let baselinePanes = resolvePanesForArchiveClose(request)
        let baselineRoomByPane = closeArchiveRoomMembershipSnapshot(for: baselinePanes)

        if request.skipArchive {
            var markedPaneUUIDs = Set(baselinePanes.compactMap { $0.workspaceIdentity?.paneID })
            if request.kind == .pane, let explicitPaneUUID = request.identity {
                markedPaneUUIDs.insert(explicitPaneUUID)
            }
            if !markedPaneUUIDs.isEmpty {
                archivedAgentTracker.markExplicitCloseInFlight(paneIDs: Array(markedPaneUUIDs), skipArchive: true)
            }
            do {
                try await request.refreshBeforePhysicalCloseCheck?()
                try await runCloseOperationWithinDeadline(closeDeadline, closeOperation: closeOperation) {
                    let finalPanes = self.resolvePanesForArchiveClose(request)
                    try self.verifyCloseArchiveRoomMembershipUnchanged(
                        in: finalPanes,
                        initialByPane: baselineRoomByPane,
                        beforePhysicalCloseCheck: request.beforePhysicalCloseCheck
                    )
                    var finalUUIDSet = Set(finalPanes.compactMap { $0.workspaceIdentity?.paneID })
                    if request.kind == .pane, let explicitPaneUUID = request.identity {
                        finalUUIDSet.insert(explicitPaneUUID)
                    }
                    let removed = markedPaneUUIDs.subtracting(finalUUIDSet)
                    if !removed.isEmpty {
                        self.archivedAgentTracker.finishExplicitClose(paneIDs: Array(removed), succeeded: false)
                    }
                    let newlyAdded = finalUUIDSet.subtracting(markedPaneUUIDs)
                    if !newlyAdded.isEmpty {
                        self.archivedAgentTracker.markExplicitCloseInFlight(paneIDs: Array(newlyAdded), skipArchive: true)
                    }
                    markedPaneUUIDs = finalUUIDSet
                }
                let allMarked = Array(markedPaneUUIDs)
                for paneUUID in allMarked {
                    archivedAgentTracker.removeTrackedSession(forPane: paneUUID)
                    deferredNaturalExitPaneIDs.remove(paneUUID)
                }
                archivedAgentTracker.finishExplicitClose(paneIDs: allMarked, succeeded: true)
            } catch {
                archivedAgentTracker.finishExplicitClose(paneIDs: Array(markedPaneUUIDs), succeeded: false)
                throw error
            }
            return
        }

        // Re-validate closing panes, active session identities, live Room membership, and full
        // archive eligibility BOTH after async archive preparation AND synchronously inside
        // `beforePhysicalClose` (after `captureRolesBeforeClose` and `recovery.performClose` lock
        // acquisition, immediately before `tmux kill-*` with zero intervening awaits). Room
        // membership drift ALWAYS aborts immediately rather than retrying with the new owner (#2/#3).
        var inFlightPaneUUIDs: [UUID] = []
        var stagedTransactionID: UUID?
        var closedSuccessfully = false

        for _ in 0..<2 {
            let matchingPanes = resolvePanesForArchiveClose(request)
            do {
                try verifyCloseArchiveRoomMembershipUnchanged(
                    in: matchingPanes,
                    initialByPane: baselineRoomByPane,
                    beforePhysicalCloseCheck: request.beforePhysicalCloseCheck
                )
            } catch {
                archivedAgentTracker.finishExplicitClose(paneIDs: inFlightPaneUUIDs, succeeded: false)
                throw error
            }
            let paneUUIDs = matchingPanes.compactMap { $0.workspaceIdentity?.paneID }
            let serverID = request.serverID ?? matchingPanes.first(where: { $0.workspaceIdentity != nil })?.workspaceIdentity?.serverID

            let staleInFlight = inFlightPaneUUIDs.filter { !paneUUIDs.contains($0) }
            if !staleInFlight.isEmpty {
                archivedAgentTracker.finishExplicitClose(paneIDs: staleInFlight, succeeded: false)
            }
            inFlightPaneUUIDs = paneUUIDs
            archivedAgentTracker.markExplicitCloseInFlight(paneIDs: paneUUIDs, skipArchive: false)

            let snapshotNow = Date()
            for pane in matchingPanes {
                if let paneUUID = pane.workspaceIdentity?.paneID {
                    let cached = recoveryAgentDescriptors[paneUUID]?.descriptor
                    archivedAgentTracker.observeLivePane(
                        pane,
                        descriptor: cached,
                        autoFollowTitle: autoFollowTitleState(for: pane),
                        now: snapshotNow
                    )
                }
            }
            let beforeFingerprint = Self.closeArchiveFingerprints(for: matchingPanes, tracker: archivedAgentTracker)
            let beforeEvidenceByPane = Self.closeArchiveEvidenceSnapshot(for: matchingPanes, tracker: archivedAgentTracker)
            let beforeDescriptorByPane = closeArchiveDescriptorSnapshot(for: matchingPanes)

            let remainingBudget = closeDeadline - ContinuousClock.now
            guard remainingBudget > .zero else {
                archivedAgentTracker.finishExplicitClose(paneIDs: inFlightPaneUUIDs, succeeded: false)
                throw ArchivedAgentLaunchError("Archiving timed out before closing. Try closing again.")
            }

            let records: [ArchivedAgentRecord]
            do {
                records = try await withPreparationBudget(remainingBudget) {
                    if let prepareRecordsOverride {
                        return try await prepareRecordsOverride(matchingPanes, request.archiveNote)
                    }
                    return try await self.prepareArchiveRecords(for: matchingPanes, archiveNote: request.archiveNote)
                }
            } catch {
                archivedAgentTracker.finishExplicitClose(paneIDs: inFlightPaneUUIDs, succeeded: false)
                throw error
            }

            let preparedSessionKeys = Set(records.map {
                "\($0.summary.roomID.uuidString):\($0.summary.pluginID):\($0.summary.sessionID)"
            })

            let afterPreparePanes = resolvePanesForArchiveClose(request)
            do {
                try await request.refreshBeforePhysicalCloseCheck?()
                try verifyCloseArchiveRoomMembershipUnchanged(
                    in: afterPreparePanes,
                    initialByPane: baselineRoomByPane,
                    beforePhysicalCloseCheck: request.beforePhysicalCloseCheck
                )
            } catch {
                archivedAgentTracker.finishExplicitClose(paneIDs: inFlightPaneUUIDs, succeeded: false)
                throw error
            }
            let afterPrepareFingerprint = Self.closeArchiveFingerprints(for: afterPreparePanes, tracker: archivedAgentTracker)
            if
                afterPrepareFingerprint != beforeFingerprint
                || hasNewlyEmergedUnarchivedEligibility(
                    in: afterPreparePanes,
                    beforeEvidenceByPane: beforeEvidenceByPane,
                    beforeDescriptorByPane: beforeDescriptorByPane,
                    preparedSessionKeys: preparedSessionKeys
                ) {
                continue
            }

            stagedTransactionID = nil
            do {
                try await runCloseOperationWithinDeadline(closeDeadline, closeOperation: closeOperation) {
                    let finalPanes = self.resolvePanesForArchiveClose(request)
                    try self.verifyCloseArchiveRoomMembershipUnchanged(
                        in: finalPanes,
                        initialByPane: baselineRoomByPane,
                        beforePhysicalCloseCheck: request.beforePhysicalCloseCheck
                    )
                    let finalFingerprint = Self.closeArchiveFingerprints(for: finalPanes, tracker: self.archivedAgentTracker)
                    guard
                        finalFingerprint == beforeFingerprint,
                        !self.hasNewlyEmergedUnarchivedEligibility(
                            in: finalPanes,
                            beforeEvidenceByPane: beforeEvidenceByPane,
                            beforeDescriptorByPane: beforeDescriptorByPane,
                            preparedSessionKeys: preparedSessionKeys
                        ) else {
                        throw CloseTargetDriftedError()
                    }
                    if !records.isEmpty {
                        stagedTransactionID = try self.archivedAgents.stagePendingArchive(
                            targetKind: String(describing: request.kind),
                            targetPaneIDs: paneUUIDs,
                            serverID: serverID,
                            records: records
                        )
                    }
                }
                closedSuccessfully = true
                break
            } catch is CloseTargetDriftedError {
                // Drifted during recovery lock wait before physical kill — nothing was staged or closed.
                continue
            } catch {
                if let txID = stagedTransactionID {
                    archivedAgents.rollbackPendingArchive(transactionID: txID)
                }
                archivedAgentTracker.finishExplicitClose(paneIDs: inFlightPaneUUIDs, succeeded: false)
                throw error
            }
        }

        guard closedSuccessfully else {
            archivedAgentTracker.finishExplicitClose(paneIDs: inFlightPaneUUIDs, succeeded: false)
            throw ArchivedAgentLaunchError("The closing tab changed while archiving. Try closing again.")
        }

        // Phase 2: commit after tmux confirmed closure.
        // If disk persistence fails after tmux already closed, `commitPendingArchive`
        // keeps `commitPending = true` for deterministic recovery on the next write or restart.
        if let txID = stagedTransactionID {
            do {
                try archivedAgents.commitPendingArchive(transactionID: txID)
            } catch {
                Logger(label: "com.jicezeng.ctrlx.archived-agents")
                    .warning("Archived Agent tab commit deferred for recovery after close: \(error.localizedDescription)")
            }
        }

        for paneUUID in inFlightPaneUUIDs {
            archivedAgentTracker.removeTrackedSession(forPane: paneUUID)
            deferredNaturalExitPaneIDs.remove(paneUUID)
        }
        archivedAgentTracker.finishExplicitClose(paneIDs: inFlightPaneUUIDs, succeeded: true)
    }

    package func handleNaturallyPrunedPanesForArchive(_ prunedPanes: [PaneState]) {
        // Non-authoritative empty snapshots (e.g., transient tmux binary unavailability)
        // must never misclassify live panes as naturally exited or wipe tracker state.
        // Record tracked panes as deferred candidates so the next authoritative snapshot
        // can cleanly archive any that genuinely exited during the outage.
        guard tmuxService.hasAuthoritativePaneSnapshot else {
            for pane in prunedPanes {
                guard let paneUUID = pane.workspaceIdentity?.paneID else { continue }
                if pane.agentSession != nil {
                    let cached = recoveryAgentDescriptors[paneUUID]?.descriptor
                    archivedAgentTracker.observeLivePane(pane, descriptor: cached, autoFollowTitle: autoFollowTitleState(for: pane))
                }
                if archivedAgentTracker.trackedSession(forPane: paneUUID) != nil {
                    deferredNaturalExitPaneIDs.insert(paneUUID)
                }
            }
            return
        }
        var candidates: [(paneUUID: UUID, tracked: ArchivedAgentCaptureTracker.TrackedSession)] = []
        for pane in prunedPanes {
            guard let paneUUID = pane.workspaceIdentity?.paneID else { continue }
            deferredNaturalExitPaneIDs.remove(paneUUID)
            guard archivedAgentTracker.consumeNaturalExitEligibility(for: paneUUID) else { continue }
            if pane.agentSession != nil {
                let cached = recoveryAgentDescriptors[paneUUID]?.descriptor
                archivedAgentTracker.observeLivePane(pane, descriptor: cached, autoFollowTitle: autoFollowTitleState(for: pane))
            }
            if let tracked = archivedAgentTracker.trackedSession(forPane: paneUUID) {
                candidates.append((paneUUID, tracked))
            }
            archivedAgentTracker.removeTrackedSession(forPane: paneUUID)
        }
        archiveConfirmedNaturalExits(candidates)
    }

    package func reconcileDeferredNaturalExits(livePanes: [PaneInfo], isAuthoritative: Bool? = nil) {
        guard isAuthoritative ?? tmuxService.hasAuthoritativePaneSnapshot else { return }
        guard !deferredNaturalExitPaneIDs.isEmpty else { return }
        let livePaneIDs = Set(livePanes.compactMap { $0.workspaceIdentity?.paneID })
        var candidates: [(paneUUID: UUID, tracked: ArchivedAgentCaptureTracker.TrackedSession)] = []
        let pending = Array(deferredNaturalExitPaneIDs)
        for paneUUID in pending {
            if livePaneIDs.contains(paneUUID) {
                deferredNaturalExitPaneIDs.remove(paneUUID)
                continue
            }
            if archivedAgentTracker.isExplicitCloseInFlight(for: paneUUID) {
                continue
            }
            deferredNaturalExitPaneIDs.remove(paneUUID)
            guard archivedAgentTracker.consumeNaturalExitEligibility(for: paneUUID) else { continue }
            if let tracked = archivedAgentTracker.trackedSession(forPane: paneUUID) {
                candidates.append((paneUUID, tracked))
            }
            archivedAgentTracker.removeTrackedSession(forPane: paneUUID)
        }
        archiveConfirmedNaturalExits(candidates)
    }

    private func archiveConfirmedNaturalExits(
        _ candidates: [(paneUUID: UUID, tracked: ArchivedAgentCaptureTracker.TrackedSession)]
    ) {
        guard !candidates.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            var records: [ArchivedAgentRecord] = []
            let now = Date()
            for candidate in candidates {
                let enriched = (try? await self.enrichTrackedSessionWithTranscriptPreview(candidate.tracked, failOnUnconfirmedError: false))
                    ?? candidate.tracked
                if
                    let record = self.archivedAgentTracker.makeRecord(
                        from: enriched,
                        archiveNote: nil,
                        archivedAt: now,
                        canResume: self.canResumePlugin(enriched.pluginID),
                        canFork: self.canForkPlugin(enriched.pluginID)
                    ) {
                    records.append(record)
                }
            }
            if !records.isEmpty {
                _ = self.archivedAgents.archiveNaturalExit(records)
            }
        }
    }

    private func resolvePanesForArchiveClose(_ request: TmuxCloseArchiveRequest) -> [PaneState] {
        let allStates = Array(windowManager.paneStates.values)
        return allStates.filter { pane in
            switch request.kind {
            case .session:
                if pane.sessionName == request.target {
                    return true
                }
                if let id = request.identity, pane.workspaceIdentity?.sessionID == id {
                    return true
                }
                return false
            case .window:
                if pane.stableWindowId == request.target {
                    return true
                }
                if let id = request.identity, pane.workspaceIdentity?.windowID == id {
                    return true
                }
                return false
            case .pane:
                if pane.paneId == request.target || pane.paneId == request.runtimeID {
                    return true
                }
                if let id = request.identity, pane.workspaceIdentity?.paneID == id {
                    return true
                }
                return false
            }
        }
    }

    package func prepareArchiveRecords(
        for panes: [PaneState],
        archiveNote: String?,
        enrichOverride: (@MainActor (ArchivedAgentCaptureTracker.TrackedSession) async throws -> ArchivedAgentCaptureTracker.TrackedSession)? = nil
    ) async throws -> [ArchivedAgentRecord] {
        let now = Date()
        for pane in panes {
            guard let paneUUID = pane.workspaceIdentity?.paneID else { continue }
            let cached = recoveryAgentDescriptors[paneUUID]?.descriptor
            archivedAgentTracker.observeLivePane(
                pane,
                descriptor: cached,
                autoFollowTitle: autoFollowTitleState(for: pane),
                now: now
            )
        }

        // Fan out per-pane descriptor capture and transcript preview extraction concurrently
        // so multi-split tabs stay within the explicit-close budget instead of summing serial waits.
        let childTasks = LockIsolated<[Task<ArchivedAgentCaptureTracker.TrackedSession?, Error>]>([])
        let cancelChildren: @Sendable () -> Void = {
            let current = childTasks.withValue { list -> [Task<ArchivedAgentCaptureTracker.TrackedSession?, Error>] in
                let copy = list
                list = []
                return copy
            }
            for task in current {
                task.cancel()
            }
        }

        let enrichedSessions: [ArchivedAgentCaptureTracker.TrackedSession?] = try await withTaskCancellationHandler {
            defer { cancelChildren() }
            var firstError: Error?
            let spawned: [Task<ArchivedAgentCaptureTracker.TrackedSession?, Error>] = panes.map { pane in
                Task { @MainActor in
                    do {
                        try Task.checkCancellation()
                        guard let paneUUID = pane.workspaceIdentity?.paneID else { return nil }
                        guard var tracked = self.archivedAgentTracker.trackedSession(forPane: paneUUID) else { return nil }
                        if tracked.descriptor == nil, !tracked.agentExited {
                            _ = await self.captureArchiveDescriptor(for: pane)
                            try Task.checkCancellation()
                            if let updated = self.archivedAgentTracker.trackedSession(forPane: paneUUID) {
                                tracked = updated
                            }
                        }
                        let enriched = if let enrichOverride {
                            try await enrichOverride(tracked)
                        } else {
                            try await self.enrichTrackedSessionWithTranscriptPreview(tracked, failOnUnconfirmedError: true)
                        }
                        try Task.checkCancellation()
                        return enriched
                    } catch {
                        if firstError == nil, !(error is CancellationError) {
                            firstError = error
                        }
                        cancelChildren()
                        throw error
                    }
                }
            }
            childTasks.setValue(spawned)
            if Task.isCancelled {
                cancelChildren()
                throw CancellationError()
            }
            var results: [ArchivedAgentCaptureTracker.TrackedSession?] = []
            results.reserveCapacity(spawned.count)
            do {
                for task in spawned {
                    try results.append(await task.value)
                }
            } catch {
                throw firstError ?? error
            }
            return results
        } onCancel: {
            cancelChildren()
        }

        var records: [ArchivedAgentRecord] = []
        var seenKeys: Set<String> = []
        for enriched in enrichedSessions {
            guard let enriched else { continue }
            let dedupKey = "\(enriched.roomID.uuidString):\(enriched.pluginID):\(enriched.sessionID)"
            guard seenKeys.insert(dedupKey).inserted else { continue }
            if
                let record = archivedAgentTracker.makeRecord(
                    from: enriched,
                    archiveNote: archiveNote,
                    archivedAt: now,
                    canResume: canResumePlugin(enriched.pluginID),
                    canFork: canForkPlugin(enriched.pluginID)
                ) {
                records.append(record)
            }
        }
        return records
    }

    package func enrichTrackedSessionWithTranscriptPreview(
        _ tracked: ArchivedAgentCaptureTracker.TrackedSession,
        failOnUnconfirmedError: Bool = false,
        chatHistoryProviderOverride: (any AgentChatHistoryProviding)? = nil,
        previewProviderOverride: (any AgentArchivePreviewProviding)? = nil
    ) async throws -> ArchivedAgentCaptureTracker.TrackedSession {
        var result = tracked
        try Task.checkCancellation()
        guard let descriptor = tracked.descriptor else {
            return result
        }
        let invocation = ArchivedAgentLaunchService.locatingInvocation(from: descriptor)
        let extracted: ArchivedAgentCaptureTracker.ExtractedPreview
        if
            previewProviderOverride == nil,
            let provider = chatHistoryProviderOverride ?? (pluginRegistry?.core(tracked.pluginID) as? any AgentChatHistoryProviding) {
            let source: AgentChatSource
            do {
                source = try await provider.chatSource(sessionID: tracked.sessionID, invocation: invocation)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as AgentHandoffExportError where error.reason == .historyMissing {
                // Confirmed absent: brand-new session before its first transcript file write.
                return result
            } catch {
                if failOnUnconfirmedError, !tracked.hasConversationEvidence {
                    throw ArchivedAgentLaunchError(
                        "Could not verify conversation history before closing: \(error.localizedDescription) Try closing again or choose Close without Archiving."
                    )
                }
                return result
            }
            let detached = Task.detached(priority: .utility) {
                try ArchivedAgentCaptureTracker.extractTranscriptPreview(from: source)
            }
            do {
                extracted = try await withTaskCancellationHandler {
                    try await detached.value
                } onCancel: {
                    detached.cancel()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if failOnUnconfirmedError, !tracked.hasConversationEvidence {
                    throw ArchivedAgentLaunchError(
                        "Could not verify conversation history before closing: \(error.localizedDescription) Try closing again or choose Close without Archiving."
                    )
                }
                return result
            }
        } else if let previewProvider = previewProviderOverride ?? (pluginRegistry?.core(tracked.pluginID) as? any AgentArchivePreviewProviding) {
            let preview: AgentArchivePreview?
            do {
                preview = try await previewProvider.archivePreview(sessionID: tracked.sessionID, invocation: invocation)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if failOnUnconfirmedError, !tracked.hasConversationEvidence {
                    throw ArchivedAgentLaunchError(
                        "Could not verify conversation history before closing: \(error.localizedDescription) Try closing again or choose Close without Archiving."
                    )
                }
                return result
            }
            guard let preview else {
                return result
            }
            extracted = ArchivedAgentCaptureTracker.ExtractedPreview(
                firstPrompt: preview.firstPrompt.map { ArchivedAgentsWire.bounded($0, limit: ArchivedAgentsWire.maxFirstPromptChars) },
                lastReply: preview.lastReply.map { ArchivedAgentsWire.bounded($0, limit: ArchivedAgentsWire.maxLastReplyChars) },
                hasUserMessage: preview.hasUserMessage
            )
        } else {
            return result
        }
        try Task.checkCancellation()
        if result.firstPromptPreview == nil, let firstPrompt = extracted.firstPrompt {
            result.firstPromptPreview = firstPrompt
        }
        if let lastReply = extracted.lastReply {
            result.lastReplyPreview = lastReply
        }
        if extracted.hasUserMessage {
            result.hasConversationEvidence = true
        }
        archivedAgentTracker.updatePreviews(
            firstPrompt: result.firstPromptPreview,
            lastReply: result.lastReplyPreview,
            hasConversationEvidence: result.hasConversationEvidence,
            forPane: tracked.paneID,
            pluginID: tracked.pluginID,
            sessionID: tracked.sessionID
        )
        return result
    }

    // MARK: - Remote Command Handler & Local/Viewer Access

    package func handleArchivedAgents(_ request: ManageArchivedAgents, senderID _: String) async throws -> ArchivedAgentsReply {
        try ArchivedAgentsWire.validate(request)
        switch request.operation {
        case let .list(roomID, offset, limit):
            let page = archivedAgents.list(
                roomID: roomID,
                offset: offset,
                limit: limit,
                canResume: { [weak self] in self?.canResumePlugin($0) ?? false },
                canFork: { [weak self] in self?.canForkPlugin($0) ?? false }
            )
            return .page(page)

        case let .search(query, limit):
            let results = archivedAgents.search(
                query: query,
                limit: limit,
                canResume: { [weak self] in self?.canResumePlugin($0) ?? false },
                canFork: { [weak self] in self?.canForkPlugin($0) ?? false }
            )
            return .searchResults(revision: archivedAgents.revision, entries: results)

        case let .setPinned(roomID, id, pinned):
            let updated = try archivedAgents.setPinned(roomID: roomID, id: id, pinned: pinned)
            return .updated(revision: archivedAgents.revision, entry: updated)

        case let .setNote(roomID, id, note):
            let updated = try archivedAgents.setNote(roomID: roomID, id: id, note: note)
            return .updated(revision: archivedAgents.revision, entry: updated)

        case let .delete(roomID, id):
            try archivedAgents.delete(roomID: roomID, id: id)
            return .updated(revision: archivedAgents.revision, entry: nil)

        case let .resume(roomID, id, requestID):
            let result = try await archivedAgentLauncher.resume(roomID: roomID, id: id, requestID: requestID)
            return .launched(result)

        case let .fork(roomID, id, requestID):
            let result = try await archivedAgentLauncher.fork(roomID: roomID, id: id, requestID: requestID)
            return .launched(result)
        }
    }

    package func archivedAgentsAccess(for scope: RoomNoteScope) -> ArchivedAgentsAccess {
        guard let hostID = scope.hostID else {
            return ArchivedAgentsAccess(
                isAvailable: { true },
                supportsArchivedAgents: { true },
                revision: { [weak self] in self?.archivedAgents.revision },
                cachedPage: { [weak self] in
                    guard let self else { return nil }
                    return self.archivedAgents.list(
                        roomID: scope.roomID,
                        offset: 0,
                        limit: ArchivedAgentsWire.defaultPageLimit,
                        canResume: { self.canResumePlugin($0) },
                        canFork: { self.canForkPlugin($0) }
                    )
                },
                invalidate: { },
                list: { [weak self] offset, limit in
                    guard let self else {
                        throw ArchivedAgentLaunchError("Host is unavailable.")
                    }
                    return self.archivedAgents.list(
                        roomID: scope.roomID,
                        offset: offset,
                        limit: limit,
                        canResume: { self.canResumePlugin($0) },
                        canFork: { self.canForkPlugin($0) }
                    )
                },
                setPinned: { [weak self] id, pinned in
                    guard let self else { throw ArchivedAgentLaunchError("Host is unavailable.") }
                    return try self.archivedAgents.setPinned(roomID: scope.roomID, id: id, pinned: pinned)
                },
                setNote: { [weak self] id, note in
                    guard let self else { throw ArchivedAgentLaunchError("Host is unavailable.") }
                    return try self.archivedAgents.setNote(roomID: scope.roomID, id: id, note: note)
                },
                delete: { [weak self] id in
                    guard let self else { throw ArchivedAgentLaunchError("Host is unavailable.") }
                    try self.archivedAgents.delete(roomID: scope.roomID, id: id)
                },
                resume: { [weak self] id, requestID in
                    guard let self else { throw ArchivedAgentLaunchError("Host is unavailable.") }
                    return try await self.archivedAgentLauncher.resume(roomID: scope.roomID, id: id, requestID: requestID)
                },
                fork: { [weak self] id, requestID in
                    guard let self else { throw ArchivedAgentLaunchError("Host is unavailable.") }
                    return try await self.archivedAgentLauncher.fork(roomID: scope.roomID, id: id, requestID: requestID)
                }
            )
        }

        let remote: () throws -> ArchivedAgentsAccess = { [weak self] in
            guard let client = self?.viewerConnectionManager?.connection(for: hostID)?.relayClient else {
                throw ViewerRelayClientError.notConnected
            }
            return client.archivedAgentsAccess(roomID: scope.roomID)
        }

        return ArchivedAgentsAccess(
            isAvailable: { [weak self] in
                guard let client = self?.viewerConnectionManager?.connection(for: hostID)?.relayClient else { return false }
                return client.isHostConnected && client.hostSupportsArchivedAgents
            },
            supportsArchivedAgents: { [weak self] in
                self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.hostSupportsArchivedAgents == true
            },
            revision: { [weak self] in
                self?.viewerConnectionManager?.connection(for: hostID)?.relayClient.archivedAgentsRevision
            },
            cachedPage: { [weak self] in
                self?.viewerConnectionManager?.connection(for: hostID)?.relayClient
                    .archivedAgentsAccess(roomID: scope.roomID)
                    .cachedPage()
            },
            invalidate: { [weak self] in
                self?.viewerConnectionManager?.connection(for: hostID)?.relayClient
                    .archivedAgentsAccess(roomID: scope.roomID)
                    .invalidate()
            },
            list: { offset, limit in
                try await remote().list(offset, limit)
            },
            setPinned: { id, pinned in
                try await remote().setPinned(id, pinned)
            },
            setNote: { id, note in
                try await remote().setNote(id, note)
            },
            delete: { id in
                try await remote().delete(id)
            },
            resume: { id, requestID in
                try await remote().resume(id, requestID)
            },
            fork: { id, requestID in
                try await remote().fork(id, requestID)
            }
        )
    }

    /// Searches local Host archived tabs immediately (in-memory, non-blocking).
    package func searchLocalArchivedAgents(query: String, limit: Int = ArchivedAgentsWire.maxSearchLimit) -> [ArchivedAgentTabSummary] {
        archivedAgents.search(
            query: query,
            limit: limit,
            canResume: { [weak self] in self?.canResumePlugin($0) ?? false },
            canFork: { [weak self] in self?.canForkPlugin($0) ?? false }
        )
    }

    // MARK: - Launch Helpers

    private func canResumePlugin(_ pluginID: String) -> Bool {
        pluginRegistry?.core(pluginID) is any AgentSessionResuming
    }

    private func canForkPlugin(_ pluginID: String) -> Bool {
        pluginRegistry?.core(pluginID) is any AgentSessionForking
    }

    private func findActiveArchivedConversation(pluginID: String, sessionID: String) async -> ActiveArchivedAgentMatch? {
        for pane in windowManager.paneStates.values {
            guard
                let session = pane.agentSession,
                session.pluginID == pluginID,
                let currentID = pane.effectiveControlConversationID ?? pane.claudeSessionID,
                currentID == sessionID,
                let identity = pane.workspaceIdentity else {
                continue
            }
            return ActiveArchivedAgentMatch(
                roomID: identity.sessionID,
                roomName: pane.sessionName,
                windowID: pane.stableWindowId,
                paneID: pane.paneId
            )
        }
        return nil
    }

    package static let resumeStartupGrace: Duration = .seconds(2)

    private func resolvePendingResumedPane(
        _ pending: ArchivedAgentLaunchResult,
        elapsed: Duration,
        pluginID: String,
        sessionID: String
    ) async -> ActiveArchivedAgentMatch? {
        let livePanes = await tmuxService.refreshPanes()
        windowManager.updatePaneStates(from: livePanes)
        guard let liveInfo = livePanes.first(where: { $0.paneId == pending.paneID }) else {
            guard tmuxService.hasAuthoritativePaneSnapshot else {
                return ActiveArchivedAgentMatch(
                    roomID: pending.roomID,
                    roomName: pending.roomName,
                    windowID: pending.windowID,
                    paneID: pending.paneID
                )
            }
            return nil
        }
        let processNames = pluginRegistry?.processNamesByPlugin ?? [:]
        let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: processNames)
        let state = windowManager.paneStates[pending.paneID]
        let tracked = state?.workspaceIdentity.flatMap { archivedAgentTracker.trackedSession(forPane: $0.paneID) }
        return Self.evaluatePendingResumedPane(
            pending: pending,
            liveInfo: liveInfo,
            state: state,
            tracked: tracked,
            detectedPluginID: detected?[pending.paneID]?.pluginID,
            detectionAvailable: detected != nil,
            expectedPluginID: pluginID,
            expectedSessionID: sessionID,
            elapsed: elapsed
        )
    }

    package static func evaluatePendingResumedPane(
        pending: ArchivedAgentLaunchResult,
        liveInfo: PaneInfo,
        state: PaneState?,
        tracked: ArchivedAgentCaptureTracker.TrackedSession?,
        detectedPluginID: String?,
        detectionAvailable: Bool,
        expectedPluginID: String,
        expectedSessionID: String,
        elapsed: Duration
    ) -> ActiveArchivedAgentMatch? {
        if let state {
            if let session = state.agentSession {
                if session.pluginID != expectedPluginID {
                    return nil
                }
                if
                    let activeID = state.effectiveControlConversationID ?? state.claudeSessionID,
                    !activeID.isEmpty,
                    AgentForkSource.isValidSessionID(activeID, pluginID: session.pluginID),
                    activeID != expectedSessionID {
                    return nil
                }
            }
            if state.agentSession == nil, tracked?.agentExited == true {
                return nil
            }
        }

        if detectionAvailable {
            if let detectedPluginID {
                guard detectedPluginID == expectedPluginID else { return nil }
            } else {
                // No agent process is running in the pane. Preserve dedup briefly during login-shell
                // launch handoff, then release so a failed CLI startup back to shell never wedges Resume.
                guard elapsed < Self.resumeStartupGrace else { return nil }
            }
        }
        // When process detection is unavailable (`!detectionAvailable`), fail closed: the pane is
        // still alive in tmux, has not switched to another verified conversation or plugin, and has
        // not reported agent exit, so keep the reservation rather than launching a duplicate process.

        return ActiveArchivedAgentMatch(
            roomID: liveInfo.workspaceIdentity?.sessionID ?? pending.roomID,
            roomName: liveInfo.sessionName,
            windowID: liveInfo.stableWindowId,
            paneID: liveInfo.paneId
        )
    }

    package static func archivedPromptLaunch(
        record: ArchivedAgentRecord,
        preparation: RoomLaunchPreparation,
        launch: AgentForkLaunch,
        agentLaunchPresent: Bool,
        isFork: Bool
    ) -> TmuxService.AgentPromptLaunchContext? {
        guard
            agentLaunchPresent,
            let directory = preparation.workingDirectory,
            let baseMode = preparation.folderTrustLaunchMode(isFork: isFork) else { return nil }
        let mode: AgentFolderTrustLaunchMode = if case let .fork(conversationID) = baseMode, launch.createdSession != nil {
            .resume(conversationID: conversationID)
        } else {
            baseMode
        }
        return .init(pluginID: record.descriptor.pluginID, mode: mode, directory: directory)
    }

    private func launchArchivedAgentInRoom(
        record: ArchivedAgentRecord,
        windowTitle: String,
        launch: AgentForkLaunch,
        isFork: Bool
    ) async throws -> ArchivedAgentLaunchResult {
        let preparation = RoomLaunchPreparation(workingDirectory: record.descriptor.projectPath, fork: launch)
        let vaultLaunch = try await tmuxService.prepareVaultLaunch(preparation)
        let agentLaunch = vaultLaunch.agentLaunch
        let promptLaunch = Self.archivedPromptLaunch(
            record: record,
            preparation: preparation,
            launch: launch,
            agentLaunchPresent: agentLaunch != nil,
            isFork: isFork
        )

        let targetRoomID = record.summary.roomID
        let createdPaneID: String
        let resolvedSessionName: String
        let restoredHiddenRoom: Bool

        let existingRoomTarget: (sessionName: String, identity: WorkspacePaneIdentity?)? =
            tmuxService.panes.first(where: { $0.workspaceIdentity?.sessionID == targetRoomID })
                .map { ($0.sessionName, $0.workspaceIdentity) }
                ?? windowManager.paneStates.values.first(where: { $0.workspaceIdentity?.sessionID == targetRoomID })
                .map { ($0.sessionName, $0.workspaceIdentity) }

        let titleOrigin = AgentTabAutoTitle.restoreTitleOrigin(
            windowTitle: windowTitle,
            sourceTitle: record.summary.title,
            autoFollowTitle: record.autoFollowTitle,
            isFork: isFork,
            extraPluginNames: autoTitlePluginPlaceholderNames()
        )

        do {
            if let existing = existingRoomTarget {
                createdPaneID = try await tmuxService.newWindow(
                    sessionName: existing.sessionName,
                    workingDirectory: preparation.workingDirectory,
                    windowName: windowTitle,
                    titleOrigin: titleOrigin,
                    runCommand: agentLaunch?.command,
                    launchPayload: agentLaunch?.payload,
                    forceLoginShell: true,
                    expectedWorkspacePane: existing.identity,
                    promptLaunch: promptLaunch
                )
                try await vaultLaunch.awaitReady()
                resolvedSessionName = existing.sessionName
                restoredHiddenRoom = false
            } else if let resource = resourceRooms.availableSessions.first(where: { $0.id == targetRoomID }) {
                let created = try await tmuxService.createSession(
                    baseName: resource.name,
                    width: 120,
                    height: 40,
                    workingDirectory: preparation.workingDirectory,
                    runCommand: agentLaunch?.command,
                    launchPayload: agentLaunch?.payload,
                    firstWindowName: windowTitle,
                    firstWindowTitleOrigin: titleOrigin,
                    resourceSessionID: resource.id,
                    promptLaunch: promptLaunch
                )
                try await vaultLaunch.awaitReady()
                createdPaneID = created.paneId
                resolvedSessionName = created.sessionName
                restoredHiddenRoom = false
            } else {
                // Hidden Room restoration: stamp original Room UUID onto tmux without merging
                // into any active Room that happens to reuse the old name.
                let baseName = record.summary.roomName.isEmpty ? "room" : record.summary.roomName
                let created = try await tmuxService.createSession(
                    baseName: baseName,
                    width: 120,
                    height: 40,
                    workingDirectory: preparation.workingDirectory,
                    runCommand: agentLaunch?.command,
                    launchPayload: agentLaunch?.payload,
                    firstWindowName: windowTitle,
                    firstWindowTitleOrigin: titleOrigin,
                    restoredRoomID: targetRoomID,
                    promptLaunch: promptLaunch
                )
                try await vaultLaunch.awaitReady()
                resourceRooms.reopen(targetRoomID)
                createdPaneID = created.paneId
                resolvedSessionName = created.sessionName
                restoredHiddenRoom = true
                if created.sessionName != record.summary.roomName {
                    archivedAgents.updateRoomName(created.sessionName, for: targetRoomID)
                }
            }
        } catch {
            vaultLaunch.cleanup()
            throw error
        }

        for attempt in 0..<PaneSurfaceRetry.attempts {
            let panes = await tmuxService.refreshPanes()
            updateResourceRooms(panes)
            windowManager.updatePaneStates(from: panes)
            if panes.contains(where: { $0.paneId == createdPaneID }) {
                break
            }
            if attempt < PaneSurfaceRetry.attempts - 1 {
                try await Task.sleep(for: PaneSurfaceRetry.delay)
            }
        }

        let captured = try? await tmuxService.captureWorkspacePane(target: createdPaneID)
        let surfacedPane = tmuxService.panes.first(where: { $0.paneId == createdPaneID })
        let resolvedWindowID = captured?.info.stableWindowId ?? surfacedPane?.stableWindowId ?? createdPaneID
        let resolvedRoomID = captured?.identity.sessionID ?? surfacedPane?.workspaceIdentity?.sessionID ?? targetRoomID
        let finalRoomName = captured?.info.sessionName ?? surfacedPane?.sessionName ?? resolvedSessionName

        if isFork {
            archivedAgentTracker.recordForkLineage(
                paneID: captured?.identity.paneID,
                runtimePaneID: createdPaneID,
                sourceTitle: record.summary.title,
                sourceSessionID: record.summary.sessionID
            )
        }

        recordRoomUserInteraction(sessionName: finalRoomName, sessionID: resolvedRoomID)
        await connectedViewerManager?.pushSessionStateToAll()

        return ArchivedAgentLaunchResult(
            roomID: resolvedRoomID,
            roomName: finalRoomName,
            windowID: resolvedWindowID,
            paneID: createdPaneID,
            alreadyRunning: false,
            restoredHiddenRoom: restoredHiddenRoom
        )
    }
}
