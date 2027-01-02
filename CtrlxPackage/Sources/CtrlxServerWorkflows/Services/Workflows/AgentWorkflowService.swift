import CtrlxServerCore
import CtrlxNetworking
import Foundation
import Synchronization

/// Human management uses the same durable ledger as native Agent events. The
/// runner remains Host-owned; Viewer lifetime never owns execution tasks.
package actor AgentWorkflowService {
    package nonisolated let store: AgentWorkflowStore
    private let scan: @Sendable ([AgentWorkflowInstance]) async throws -> [AgentWorkflowObservation]
    private let checkInputOwner: @Sendable (AgentID) async throws -> Void
    private let schedule: @Sendable (UUID) async -> Void
    private let onRunEnded: @Sendable (UUID) async -> Void
    private let onBusyPending: @Sendable ([UUID]) async -> Void
    private let synchronizeEvents: @Sendable (UUID) async throws -> Void
    private let resumeStep: @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance) async throws -> Void
    private let performCheckIn: @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance, AgentWorkflowTerminalTransport.CheckInRequest) async throws -> AgentWorkflowTerminalTransport.CheckInOutcome
    private let sampleActivity: @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance, String) async -> AgentWorkflowActivitySample
    private let resumeMonitoring: @Sendable (AgentWorkflowRun) async throws -> Void
    private let recoverResults: @Sendable (AgentWorkflowRun) async throws -> AgentWorkflowRun
    package nonisolated let backgroundRecovery: AgentWorkflowResultRecovery?
    private let now: @Sendable () -> Date
    package nonisolated let retryConfiguration: @Sendable () async -> AgentWorkflowRetryConfiguration
    package nonisolated let stallConfiguration: @Sendable () async -> AgentWorkflowStallConfiguration
    private let skipRetryFeedback: AgentWorkflowRetryFeedback.Skip
    private let flushNotifications: @Sendable () async throws -> Void
    private let onFailure: @Sendable (String) -> Void
    private let isIngressReady: @Sendable () async -> Bool
    private let automaticResume: AgentWorkflowAutoResume?
    package nonisolated let models: @Sendable (AgentWorkflowInstance, Bool) async throws -> AgentModelSnapshot
    package nonisolated let launchCatalog: @Sendable (String?, String?, Bool, String?) async throws -> AgentWorkflowLaunchCatalog
    private let validateAutoCreateRoles: @Sendable (AgentWorkflowDefinition, [AgentWorkflowInstance]) async throws -> [UUID: AgentWorkflowCapabilities]
    private let livePaneSnapshot: @Sendable () async throws -> AgentWorkflowLivePaneSnapshot
    private let hostHomeDirectory: @Sendable () -> String?
    private let performAutoRecycle: @Sendable (AgentWorkflowPendingRecycle) async -> RemoteWorkflowRecycleOutcome
    package nonisolated let delegatedStore: AgentWorkflowDelegatedStore?
    package nonisolated let delegatedRuntime: AgentWorkflowDelegatedRuntime?
    package nonisolated let remotePeerClient: RemoteWorkflowPeerClient?
    package nonisolated let verifyRoomMembership: (@Sendable (_ roomID: UUID, _ members: [WorkspaceRoomMember]) async throws -> Void)?
    /// Local single-Host Room membership verifier (D1/D6): allows offline cached Room snapshots
    /// for existing confirmed members while still rejecting ungrouped Agents, returning the Room's
    /// display name for `AgentWorkflowRun.roomName`.
    package nonisolated let verifyLocalRoomMembership: (@Sendable (_ roomID: UUID, _ members: [WorkspaceRoomMember]) async throws -> String?)?
    package nonisolated let roomDisplayName: (@Sendable (_ roomID: UUID) async -> String?)?
    package nonisolated let roomCatalogProvider: (@Sendable (_ roomID: UUID) async throws -> AgentWorkflowRoomCatalog)?
    package nonisolated let hostDisplayNames: @Sendable () async -> [UUID: String]
    private var releasedReservationRunIDs: Set<UUID> = []
    /// Tracks remote Participant Hosts whose reservation release RPC has been confirmed
    /// for each `runID` so remote auto-recycle never outruns release registration or execution (#3).
    private var releasedHostsByRunID: [UUID: Set<UUID>] = [:]
    /// In-memory mirror of remote reservations awaiting confirmed release (`runID -> Set<hostID>`),
    /// backed durably by `AgentWorkflowArchive.pendingRemoteReleases` across restarts (#8b).
    private var pendingRemoteReleases: [UUID: Set<UUID>] = [:]
    /// Coalesces concurrent `start` requests sharing the same `requestID` so a timed-out
    /// duplicate never rolls back a sibling retry's committed Run (#8a).
    private var inFlightStarts: [UUID: Task<AgentWorkflowRun, Error>] = [:]
    /// Tracks on-wire remote release RPCs per `runID` so a same-`requestID` retry serializes
    /// behind an already-dispatched `releaseReservation` instead of overtaking it (#8a/#8b).
    private var inFlightRemoteReleases: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    private var inFlightRecycles: Set<UUID> = []
    private var refreshing: (generation: UInt64, task: Task<[AgentRuntimeCatalog.SnapshotEntry], Error>)?
    private var nextRefreshGeneration: UInt64 = 0
    private var onWaitingForStaleRefresh: (@Sendable () -> Void)?
    private var monitoring: Task<Void, Never>?
    private struct IdleObservation: Equatable {
        package let turnID: String?
        package let receipt: AgentWorkflowPendingReceipt?
        package let since: Date
    }

    private struct ActivityProgressState: Equatable {
        var sample: AgentWorkflowActivitySample
        var lastProgressAt: Date
        var trackedCheckInCount: Int
        var trackedLastCheckInAt: Date?
        var backgroundCheckInSettled: Bool
        var settledAt: Date?
        var settledTurnID: String?
        var settledTranscriptPath: String?
        var settledTranscriptFileID: AgentWorkflowActivitySample.TranscriptFileID?
        var settledTranscriptModifiedAt: Date?
        var settledCompletionHookStartedAt: Date?
        var settledCompletion: PluginWorkflowEvent?
        var settledTranscriptByteCount: UInt64?
        var settledBackgroundStopCount: Int
        var foregroundTranscriptPath: String?
        var foregroundTranscriptFileID: AgentWorkflowActivitySample.TranscriptFileID?
        var foregroundLastByteCount: UInt64?
        var foregroundWindowStartAt: Date?
        var foregroundLastGrowthAt: Date?
        var foregroundLastCountedGrowthAt: Date?
        var foregroundGrowthCount: Int
    }

    private struct BackgroundStopKey: Equatable {
        let event: PluginWorkflowEvent
        let startedAt: Date?
    }

    private static let postStopTrailingFlushGrace: TimeInterval = 15

    private var idleSince: [UUID: IdleObservation] = [:]
    private var activityTrackers: [UUID: ActivityProgressState] = [:]
    private var incompleteTranscriptSnapshots: [UUID: (sample: AgentWorkflowActivitySample, resultTurnID: String?, since: Date)] = [:]
    private var checkInFailures: [UUID: (count: Int, nextAttemptAt: Date, resultTurnID: String?)] = [:]
    private var checkingIn: Set<UUID> = []
    private var retryWaits: [UUID: (candidate: AgentWorkflowRetryPolicy.Candidate, after: Date)] = [:]
    private var retrying: Set<UUID> = []
    private var hostStartupReady: Bool
    private let startupGraceWindow: TimeInterval
    private var restartRecoveryGraceDeadlines: [UUID: Date] = [:]
    private var pendingFailedRestartRecovery: [UUID: (reason: String, suppressRetry: Bool)] = [:]
    private var recoveringRestartRuns: Set<UUID> = []
    private let attachmentReader = AgentWorkflowAttachmentReader()

    package enum RemoteRunReconciliationStatus: Equatable, Sendable {
        case ready
        case waitingForReconnect(String)
        case unrecoverable(String)
    }

    package init(
        store: AgentWorkflowStore,
        scan: @escaping @Sendable ([AgentWorkflowInstance]) async throws -> [AgentWorkflowObservation],
        schedule: @escaping @Sendable (UUID) async -> Void,
        onRunEnded: @escaping @Sendable (UUID) async -> Void = { _ in },
        onBusyPending: @escaping @Sendable ([UUID]) async -> Void = { _ in },
        checkInputOwner: @escaping @Sendable (AgentID) async throws -> Void = { _ in },
        synchronizeEvents: @escaping @Sendable (UUID) async throws -> Void = { _ in },
        resumeStep: @escaping @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance) async throws -> Void = { _, _ in throw AgentWorkflowError("Workflow continuation input is unavailable.") },
        performCheckIn: @escaping @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance, AgentWorkflowTerminalTransport.CheckInRequest) async throws -> AgentWorkflowTerminalTransport.CheckInOutcome = { _, _, _ in
            throw AgentWorkflowError("Workflow progress check-in is unavailable.")
        },
        sampleActivity: @escaping @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance, String) async -> AgentWorkflowActivitySample = { invocation, _, fingerprint in
            let stats = AgentWorkflowActivitySample.transcriptStats(atPath: invocation.resultTranscriptPath)
            return AgentWorkflowActivitySample(
                transcriptByteCount: stats.byteCount,
                transcriptModifiedAt: stats.modifiedAt,
                transcriptFileID: stats.fileID,
                stateFingerprint: fingerprint
            )
        },
        resumeMonitoring: @escaping @Sendable (AgentWorkflowRun) async throws -> Void = { _ in },
        recoverResults: @escaping @Sendable (AgentWorkflowRun) async throws -> AgentWorkflowRun = { $0 },
        backgroundRecovery: AgentWorkflowResultRecovery? = nil,
        models: @escaping @Sendable (AgentWorkflowInstance, Bool) async throws -> AgentModelSnapshot = { _, _ in throw AgentWorkflowError("This Agent does not support model selection.") },
        launchCatalog: @escaping @Sendable (String?, String?, Bool, String?) async throws -> AgentWorkflowLaunchCatalog = { _, _, _, _ in
            AgentWorkflowLaunchCatalog(engines: [], sessions: [])
        },
        validateAutoCreateRoles: @escaping @Sendable (AgentWorkflowDefinition, [AgentWorkflowInstance]) async throws -> [UUID: AgentWorkflowCapabilities] = { _, _ in [:] },
        livePaneSnapshot: @escaping @Sendable () async throws -> AgentWorkflowLivePaneSnapshot = { .init() },
        hostHomeDirectory: @escaping @Sendable () -> String? = { FileManager.default.homeDirectoryForCurrentUser.path },
        performAutoRecycle: @escaping @Sendable (AgentWorkflowPendingRecycle) async -> RemoteWorkflowRecycleOutcome = { _ in
            .skipped(reason: "Auto-recycle is unavailable on this Host.")
        },
        delegatedStore: AgentWorkflowDelegatedStore? = nil,
        delegatedRuntime: AgentWorkflowDelegatedRuntime? = nil,
        remotePeerClient: RemoteWorkflowPeerClient? = nil,
        verifyRoomMembership: (@Sendable (_ roomID: UUID, _ members: [WorkspaceRoomMember]) async throws -> Void)? = nil,
        verifyLocalRoomMembership: (@Sendable (_ roomID: UUID, _ members: [WorkspaceRoomMember]) async throws -> String?)? = nil,
        roomDisplayName: (@Sendable (_ roomID: UUID) async -> String?)? = nil,
        roomCatalogProvider: (@Sendable (_ roomID: UUID) async throws -> AgentWorkflowRoomCatalog)? = nil,
        hostDisplayNames: @escaping @Sendable () async -> [UUID: String] = { [:] },
        now: @escaping @Sendable () -> Date = { Date() },
        automaticResume: AgentWorkflowAutoResume? = nil,
        retryConfiguration: @escaping @Sendable () async -> AgentWorkflowRetryConfiguration = { .init() },
        stallConfiguration: @escaping @Sendable () async -> AgentWorkflowStallConfiguration = { .init() },
        skipRetryFeedback: @escaping AgentWorkflowRetryFeedback.Skip = { _, _, _ in false },
        flushNotifications: @escaping @Sendable () async throws -> Void = { },
        onFailure: @escaping @Sendable (String) -> Void = { _ in },
        deferRestartRecoveryUntilReady: Bool = false,
        startupGraceWindow: TimeInterval = 60,
        isIngressReady: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.store = store
        self.scan = scan
        self.schedule = schedule
        self.onRunEnded = onRunEnded
        self.onBusyPending = onBusyPending
        self.synchronizeEvents = synchronizeEvents
        self.checkInputOwner = checkInputOwner
        self.resumeStep = resumeStep
        self.performCheckIn = performCheckIn
        self.sampleActivity = sampleActivity
        self.resumeMonitoring = resumeMonitoring
        self.recoverResults = recoverResults
        self.backgroundRecovery = backgroundRecovery
        self.models = models
        self.launchCatalog = launchCatalog
        self.validateAutoCreateRoles = validateAutoCreateRoles
        self.livePaneSnapshot = livePaneSnapshot
        self.hostHomeDirectory = hostHomeDirectory
        self.performAutoRecycle = performAutoRecycle
        self.delegatedStore = delegatedStore
        self.delegatedRuntime = delegatedRuntime
        self.remotePeerClient = remotePeerClient
        self.verifyRoomMembership = verifyRoomMembership
        self.verifyLocalRoomMembership = verifyLocalRoomMembership
        self.roomDisplayName = roomDisplayName
        self.roomCatalogProvider = roomCatalogProvider
        self.hostDisplayNames = hostDisplayNames
        self.now = now
        self.automaticResume = automaticResume
        self.retryConfiguration = retryConfiguration
        self.stallConfiguration = stallConfiguration
        self.skipRetryFeedback = skipRetryFeedback
        self.onFailure = onFailure
        self.flushNotifications = flushNotifications
        self.hostStartupReady = !deferRestartRecoveryUntilReady
        self.startupGraceWindow = startupGraceWindow
        self.isIngressReady = isIngressReady
    }

    package var isHostStartupReady: Bool {
        hostStartupReady
    }

    package func markHostStartupReady() async {
        guard !hostStartupReady else { return }
        hostStartupReady = true
        do {
            try await checkActiveRuns()
        } catch {
            if !Task.isCancelled {
                reportMonitorFailure(error.localizedDescription)
            }
        }
    }

    package func notifyStartupConnectivityReady() async {
        guard hostStartupReady else { return }
        guard let runs = try? await store.snapshot().runs,
              runs.contains(where: { $0.status == .paused && $0.restartRecoveryPending == true && $0.effectiveRoomID != nil && $0.isCrossHost }) else {
            return
        }
        do {
            try await checkActiveRuns()
        } catch {
            if !Task.isCancelled {
                reportMonitorFailure(error.localizedDescription)
            }
        }
    }

    /// Host-owned even with no Viewer connected. Paused runs may be waiting for retry.
    package func startMonitoring(interval: Duration = .seconds(10)) {
        guard monitoring == nil else { return }
        monitoring = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                if await self?.isHostStartupReady == true {
                    do {
                        try await self?.checkActiveRuns()
                    } catch {
                        if !Task.isCancelled {
                            await self?.reportMonitorFailure(error.localizedDescription)
                        }
                    }
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    package func checkActiveRuns(completionGrace: TimeInterval = 60) async throws {
        try await flushNotifications()
        try? await store.flushPendingHumanEdits()
        let timestamp = now()
        // #8: Always drain pending remote reservation releases and auto-recycles BEFORE
        // returning early when no non-terminal runs remain.
        await drainPendingRemoteReleases(at: timestamp)
        await drainPendingAutoRecycles()
        guard hostStartupReady else { return }
        // Paused runs still need current instance state so operators can open
        // a recovered terminal and answer Questions without resuming handoffs.
        let monitored = try await store.snapshot().runs.filter { !$0.status.isTerminal }
        guard !monitored.isEmpty else {
            idleSince.removeAll()
            activityTrackers.removeAll()
            checkInFailures.removeAll()
            retryWaits.removeAll()
            restartRecoveryGraceDeadlines.removeAll()
            pendingFailedRestartRecovery.removeAll()
            return
        }
        for run in monitored where run.status != .paused && run.authorizationExpiresAt <= timestamp {
            try await store.update(runID: run.id) { $0.pause(reason: "Workflow authorization expired. No further tasks will be sent.") }
        }
        let instances: [AgentWorkflowInstance]
        do {
            instances = monitored.contains(where: { !$0.instances.isEmpty || $0.provisionedRoles?.isEmpty == false }) ? try await refreshInstancesCatalog() : []
        } catch {
            idleSince.removeAll()
            try await expireRestartRecoveryGraceIfNeeded(
                in: monitored,
                at: timestamp,
                reason: "Host restarted, but Agent discovery failed during startup recovery: \(error.localizedDescription)"
            )
            throw error
        }
        try Task.checkCancellation()
        try await recoverRestartedRuns(at: timestamp, instances: instances)
        try Task.checkCancellation()
        try await reconcileRemoteRuns()
        if await isIngressReady() {
            try await automaticResume?.check()
            try await retryFailedRuns(at: now())
        }
        let archive = try await store.snapshot()
        let runs = archive.runs.filter { $0.status == .running || $0.status == .finishing }
        var observedIdle: Set<UUID> = []
        for run in runs {
            if run.status == .running {
                let busyPendingIDs = Self.busyPendingInvocationIDs(in: [run])
                if !busyPendingIDs.isEmpty {
                    await onBusyPending(busyPendingIDs)
                }
                if
                    run.invocations.contains(where: { invocation in
                        guard invocation.status == .pending, let bound = run.instance(for: invocation) else { return false }
                        return run.instances.contains { $0.agentID == bound.agentID && $0.readiness != .unavailable && $0.readiness != .busy }
                    }) {
                    await schedule(run.id)
                }
            }
            for invocation in run.invocations where invocation.status == .running {
                if
                    run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit,
                    invocation.stepTurn?.completionRequested != true {
                    continue
                }
                guard
                    let bound = run.instance(for: invocation),
                    bound.hostID == store.hostID,
                    invocation.hasAskedQuestion != true, !run.hasAskedQuestion(for: bound),
                    instances.contains(where: {
                        $0.readiness == .ready && (bound.matchesBinding($0)
                            || (invocation.nativeTurnID != nil && bound.matchesConversation($0)))
                    }) else { continue }
                let expectedReceipt = archive.pendingReceipts?[invocation.id]
                let expectedBackgroundTurn = archive.unresolvedBackgroundTurn(for: invocation)
                let hasBackgroundReply = expectedBackgroundTurn != nil
                if
                    hasBackgroundReply,
                    let backgroundRecovery,
                    await backgroundRecovery.isLiveBackgroundWorkActive(for: invocation, in: run, archive: archive) {
                    continue
                }
                observedIdle.insert(invocation.id)
                let previous = idleSince[invocation.id]
                let since: Date = if let previous, previous.turnID == invocation.resultTurnID, previous.receipt == expectedReceipt {
                    previous.since
                } else {
                    timestamp
                }
                idleSince[invocation.id] = IdleObservation(
                    turnID: invocation.resultTurnID,
                    receipt: expectedReceipt,
                    since: since
                )
                guard timestamp.timeIntervalSince(since) >= completionGrace else { continue }
                // Verified idle also bounds an earlier pending-work hint when
                // the final Stop is missing. It never proves success or failure.
                let reason = hasBackgroundReply
                    ? "\(bound.displayName) already sent a reply while background work remained active, then returned to its input without a verified final Stop. Review the saved background reply or check its terminal; this task will not be resent automatically."
                    : "\(bound.displayName) returned to its input without a verified final result. Check its terminal; this task will not be resent automatically."
                let paused = try await store.waitForResultIfReceiptUnchanged(
                    runID: run.id,
                    expectedStatus: run.status,
                    expectedControlRevision: run.controlRevision,
                    invocationID: invocation.id,
                    turnID: invocation.resultTurnID,
                    bound: bound,
                    expectedReceipt: expectedReceipt,
                    expectedBackgroundTurn: expectedBackgroundTurn,
                    reason: reason
                )
                if !paused {
                    observedIdle.remove(invocation.id)
                }
            }
        }
        idleSince = idleSince.filter { observedIdle.contains($0.key) }
        try await checkStalledSteps(at: timestamp, instances: instances)
    }

    private func stateFingerprint(
        for invocation: AgentWorkflowInvocation,
        receipt: AgentWorkflowPendingReceipt?,
        stepAutomaticCheckInCount: Int,
        consecutiveOverride: Int? = nil
    ) -> String {
        let backgroundTurn = receipt?.backgroundTurn?.nativeTurnID ?? ""
        let stopAt = receipt?.completionHookStartedAt?.timeIntervalSince1970 ?? 0
        let resumeAt = receipt?.resumedHookStartedAt?.timeIntervalSince1970 ?? 0
        let consecutive = consecutiveOverride ?? invocation.effectiveConsecutiveAutomaticCheckInCount
        return [
            invocation.resultTurnID ?? "",
            invocation.stepTurn?.stopped == true ? "1" : "0",
            invocation.stepTurn?.completionRequested == true ? "1" : "0",
            backgroundTurn,
            String(stopAt),
            String(resumeAt),
            String(invocation.checkInCount ?? 0),
            String(consecutive),
            String(stepAutomaticCheckInCount),
            invocation.checkInPending == true ? "1" : "0",
        ].joined(separator: "|")
    }

    private static func isSameTranscriptFile(
        expected: AgentWorkflowActivitySample.TranscriptFileID?,
        observed: AgentWorkflowActivitySample.TranscriptFileID?
    ) -> Bool {
        switch (expected, observed) {
        case (.none, .none):
            return true
        case let (.some(lhs), .some(rhs)):
            return lhs == rhs
        default:
            return false
        }
    }

    private func backgroundStopCount(for invocation: AgentWorkflowInvocation, receipt: AgentWorkflowPendingReceipt?) -> Int {
        guard let receipt, let turnID = invocation.resultTurnID, !turnID.isEmpty else { return 0 }
        let floorCheckInAt = invocation.lastCheckInAt.map { Date(timeIntervalSince1970: floor($0.timeIntervalSince1970)) }
        let completions = receipt.continuationCompletions ?? []
        var uniqueKeys: [BackgroundStopKey] = []
        for entry in completions {
            guard entry.event.hasPendingWork, entry.event.nativeTurnID == turnID else { continue }
            if let floorCheckInAt {
                guard let startedAt = entry.startedAt, startedAt >= floorCheckInAt else { continue }
            }
            let key = BackgroundStopKey(event: entry.event, startedAt: entry.startedAt)
            if !uniqueKeys.contains(key) {
                uniqueKeys.append(key)
            }
        }
        if !uniqueKeys.isEmpty {
            return uniqueKeys.count
        }
        guard receipt.backgroundTurn?.nativeTurnID == turnID else { return 0 }
        if let floorCheckInAt, let stopAt = receipt.completionHookStartedAt {
            return stopAt >= floorCheckInAt ? 1 : 0
        }
        return floorCheckInAt == nil ? 1 : 0
    }

    private func makeActivityTracker(
        for invocation: AgentWorkflowInvocation,
        receipt: AgentWorkflowPendingReceipt?,
        sample: AgentWorkflowActivitySample,
        timestamp: Date
    ) -> ActivityProgressState {
        let isBackgroundWait = receipt?.backgroundTurn != nil
        let settled = invocation.effectiveConsecutiveAutomaticCheckInCount > 0
            && invocation.checkInPending != true
            && isBackgroundWait
        return ActivityProgressState(
            sample: sample,
            lastProgressAt: timestamp,
            trackedCheckInCount: invocation.checkInCount ?? 0,
            trackedLastCheckInAt: invocation.lastCheckInAt,
            backgroundCheckInSettled: settled,
            settledAt: settled ? timestamp : nil,
            settledTurnID: settled ? invocation.resultTurnID : nil,
            settledTranscriptPath: settled ? invocation.resultTranscriptPath : nil,
            settledTranscriptFileID: settled ? sample.transcriptFileID : nil,
            settledTranscriptModifiedAt: settled ? sample.transcriptModifiedAt : nil,
            settledCompletionHookStartedAt: settled ? receipt?.completionHookStartedAt : nil,
            settledCompletion: settled ? receipt?.completion : nil,
            settledTranscriptByteCount: settled ? sample.transcriptByteCount : nil,
            settledBackgroundStopCount: settled ? backgroundStopCount(for: invocation, receipt: receipt) : 0,
            foregroundTranscriptPath: invocation.resultTranscriptPath,
            foregroundTranscriptFileID: sample.transcriptFileID,
            foregroundLastByteCount: sample.transcriptByteCount,
            foregroundWindowStartAt: nil,
            foregroundLastGrowthAt: nil,
            foregroundLastCountedGrowthAt: nil,
            foregroundGrowthCount: 0
        )
    }

    private func applyActivitySampleChange(
        tracker: inout ActivityProgressState,
        run: AgentWorkflowRun,
        invocation: AgentWorkflowInvocation,
        receipt: AgentWorkflowPendingReceipt?,
        sample: AgentWorkflowActivitySample,
        stepAutoCheckIns: Int,
        configuration: AgentWorkflowStallConfiguration,
        timestamp: Date
    ) async throws {
        tracker.sample = sample
        tracker.lastProgressAt = timestamp
        incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
        checkInFailures.removeValue(forKey: invocation.id)

        let isBackgroundWait = receipt?.backgroundTurn != nil
        let consecutiveAutoCheckIns = invocation.effectiveConsecutiveAutomaticCheckInCount
        var verifiedIndependentProgress = false

        if consecutiveAutoCheckIns > 0, invocation.checkInPending != true {
            if isBackgroundWait {
                let currentStopCount = backgroundStopCount(for: invocation, receipt: receipt)
                if !tracker.backgroundCheckInSettled {
                    if currentStopCount >= 2 {
                        verifiedIndependentProgress = true
                    } else {
                        tracker.backgroundCheckInSettled = true
                        tracker.settledAt = timestamp
                        tracker.settledTurnID = invocation.resultTurnID
                        tracker.settledTranscriptPath = invocation.resultTranscriptPath
                        tracker.settledTranscriptFileID = sample.transcriptFileID
                        tracker.settledTranscriptModifiedAt = sample.transcriptModifiedAt
                        tracker.settledCompletionHookStartedAt = receipt?.completionHookStartedAt
                        tracker.settledCompletion = receipt?.completion
                        tracker.settledTranscriptByteCount = sample.transcriptByteCount
                        tracker.settledBackgroundStopCount = currentStopCount
                        tracker.foregroundWindowStartAt = nil
                        tracker.foregroundLastGrowthAt = nil
                        tracker.foregroundLastCountedGrowthAt = nil
                        tracker.foregroundGrowthCount = 0
                        tracker.foregroundTranscriptPath = invocation.resultTranscriptPath
                        tracker.foregroundTranscriptFileID = sample.transcriptFileID
                        tracker.foregroundLastByteCount = sample.transcriptByteCount
                    }
                } else {
                    let turnAdvanced = invocation.resultTurnID != tracker.settledTurnID
                    let hookAdvanced: Bool = {
                        if
                            let newHook = receipt?.completionHookStartedAt,
                            let oldHook = tracker.settledCompletionHookStartedAt,
                            newHook > oldHook {
                            return true
                        }
                        if currentStopCount > tracker.settledBackgroundStopCount {
                            return true
                        }
                        if
                            let newCompletion = receipt?.completion,
                            let oldCompletion = tracker.settledCompletion,
                            newCompletion != oldCompletion {
                            return true
                        }
                        return false
                    }()
                    if turnAdvanced || hookAdvanced {
                        verifiedIndependentProgress = true
                    } else if
                        let settledPath = tracker.settledTranscriptPath, !settledPath.isEmpty,
                        invocation.resultTranscriptPath == settledPath {
                        if tracker.settledTranscriptByteCount == nil {
                            // Backfill baseline once an initially unreadable transcript becomes readable.
                            if let newBytes = sample.transcriptByteCount {
                                tracker.settledTranscriptByteCount = newBytes
                                tracker.settledTranscriptFileID = sample.transcriptFileID
                                tracker.settledTranscriptModifiedAt = sample.transcriptModifiedAt
                                tracker.settledAt = timestamp
                            }
                        } else if let oldBytes = tracker.settledTranscriptByteCount, let newBytes = sample.transcriptByteCount {
                            if !Self.isSameTranscriptFile(expected: tracker.settledTranscriptFileID, observed: sample.transcriptFileID) {
                                // Atomic replacement at the same path (even larger) resets baseline without counting as growth.
                                tracker.settledTranscriptByteCount = newBytes
                                tracker.settledTranscriptFileID = sample.transcriptFileID
                                tracker.settledTranscriptModifiedAt = sample.transcriptModifiedAt
                                tracker.settledAt = timestamp
                            } else if newBytes > oldBytes {
                                let pollElapsed = tracker.settledAt.map { timestamp.timeIntervalSince($0) } ?? 0
                                let settledAnchor: Date? = {
                                    let hookOrSettle = tracker.settledCompletionHookStartedAt ?? tracker.settledAt
                                    switch (hookOrSettle, tracker.settledTranscriptModifiedAt) {
                                    case let (a?, b?): return max(a, b)
                                    case let (a?, nil): return a
                                    case let (nil, b?): return b
                                    case (nil, nil): return nil
                                    }
                                }()
                                let writeElapsed: TimeInterval? = if
                                    let newModifiedAt = sample.transcriptModifiedAt,
                                    let settledAnchor {
                                    newModifiedAt.timeIntervalSince(settledAnchor)
                                } else {
                                    nil
                                }
                                if
                                    pollElapsed >= Self.postStopTrailingFlushGrace,
                                    let writeElapsed, writeElapsed >= Self.postStopTrailingFlushGrace {
                                    verifiedIndependentProgress = true
                                } else {
                                    // Absorb late trailing JSONL flush from the check-in's own Stop
                                    // without advancing the settle time anchor (so continuous 10s
                                    // progress appends still cross the 15s grace window cleanly).
                                    tracker.settledTranscriptByteCount = newBytes
                                }
                            } else if newBytes < oldBytes {
                                // Truncation resets baseline and trailing-flush grace.
                                tracker.settledTranscriptByteCount = newBytes
                                tracker.settledTranscriptModifiedAt = sample.transcriptModifiedAt
                                tracker.settledAt = timestamp
                            }
                        }
                    } else if invocation.resultTranscriptPath != tracker.settledTranscriptPath {
                        tracker.settledTranscriptPath = invocation.resultTranscriptPath
                        tracker.settledTranscriptFileID = sample.transcriptFileID
                        tracker.settledTranscriptByteCount = sample.transcriptByteCount
                        tracker.settledTranscriptModifiedAt = sample.transcriptModifiedAt
                        tracker.settledAt = timestamp
                    }
                }
            } else {
                if tracker.backgroundCheckInSettled, invocation.resultTurnID != tracker.settledTurnID {
                    verifiedIndependentProgress = true
                } else {
                    let baseWindow = configuration.silenceThreshold(isBackgroundWait: false)
                    let minGrowthSpacing = min(TimeInterval(60), baseWindow / 4)
                    if
                        let path = invocation.resultTranscriptPath, !path.isEmpty,
                        let newBytes = sample.transcriptByteCount {
                        if tracker.foregroundTranscriptPath == path, tracker.foregroundLastByteCount == nil {
                            // Backfill baseline once an initially unreadable transcript becomes readable.
                            tracker.foregroundLastByteCount = newBytes
                            tracker.foregroundTranscriptFileID = sample.transcriptFileID
                        } else if
                            tracker.foregroundTranscriptPath != path
                            || !Self.isSameTranscriptFile(expected: tracker.foregroundTranscriptFileID, observed: sample.transcriptFileID) {
                            // Path change or atomic replacement at the same path resets the foreground chain.
                            tracker.foregroundTranscriptPath = path
                            tracker.foregroundTranscriptFileID = sample.transcriptFileID
                            tracker.foregroundLastByteCount = newBytes
                            tracker.foregroundWindowStartAt = nil
                            tracker.foregroundLastGrowthAt = nil
                            tracker.foregroundLastCountedGrowthAt = nil
                            tracker.foregroundGrowthCount = 0
                        } else if let prevBytes = tracker.foregroundLastByteCount {
                            if newBytes > prevBytes {
                                if
                                    let lastGrowth = tracker.foregroundLastGrowthAt,
                                    timestamp.timeIntervalSince(lastGrowth) >= baseWindow {
                                    // A silence gap >= baseWindow broke continuous foreground growth.
                                    tracker.foregroundWindowStartAt = timestamp
                                    tracker.foregroundLastGrowthAt = timestamp
                                    tracker.foregroundLastCountedGrowthAt = timestamp
                                    tracker.foregroundGrowthCount = 1
                                    tracker.foregroundLastByteCount = newBytes
                                } else {
                                    if tracker.foregroundWindowStartAt == nil {
                                        tracker.foregroundWindowStartAt = timestamp
                                    }
                                    tracker.foregroundLastGrowthAt = timestamp
                                    tracker.foregroundLastByteCount = newBytes
                                    let spacingMet = tracker.foregroundLastCountedGrowthAt.map {
                                        timestamp.timeIntervalSince($0) >= minGrowthSpacing
                                    } ?? true
                                    if spacingMet {
                                        tracker.foregroundLastCountedGrowthAt = timestamp
                                        tracker.foregroundGrowthCount += 1
                                    }
                                    if
                                        tracker.foregroundGrowthCount >= 3,
                                        let start = tracker.foregroundWindowStartAt,
                                        timestamp.timeIntervalSince(start) >= baseWindow {
                                        verifiedIndependentProgress = true
                                    }
                                }
                            } else if newBytes < prevBytes {
                                // Truncation resets the foreground chain.
                                tracker.foregroundLastByteCount = newBytes
                                tracker.foregroundWindowStartAt = nil
                                tracker.foregroundLastGrowthAt = nil
                                tracker.foregroundLastCountedGrowthAt = nil
                                tracker.foregroundGrowthCount = 0
                            }
                        }
                    } else {
                        tracker.foregroundTranscriptPath = invocation.resultTranscriptPath
                        tracker.foregroundTranscriptFileID = sample.transcriptFileID
                        tracker.foregroundLastByteCount = sample.transcriptByteCount
                        tracker.foregroundWindowStartAt = nil
                        tracker.foregroundLastGrowthAt = nil
                        tracker.foregroundLastCountedGrowthAt = nil
                        tracker.foregroundGrowthCount = 0
                    }
                }
            }
        } else {
            tracker.foregroundTranscriptPath = invocation.resultTranscriptPath
            tracker.foregroundTranscriptFileID = sample.transcriptFileID
            tracker.foregroundLastByteCount = sample.transcriptByteCount
            tracker.foregroundWindowStartAt = nil
            tracker.foregroundLastGrowthAt = nil
            tracker.foregroundLastCountedGrowthAt = nil
            tracker.foregroundGrowthCount = 0
        }

        if verifiedIndependentProgress {
            let didReset = try await store.resetConsecutiveAutomaticCheckIns(
                runID: run.id,
                invocationID: invocation.id,
                expectedCheckInCount: invocation.checkInCount,
                expectedLastCheckInAt: invocation.lastCheckInAt,
                expectedTurnID: invocation.resultTurnID
            )
            if didReset {
                let refreshedFingerprint = stateFingerprint(
                    for: invocation,
                    receipt: receipt,
                    stepAutomaticCheckInCount: stepAutoCheckIns,
                    consecutiveOverride: 0
                )
                let refreshedSample = AgentWorkflowActivitySample(
                    transcriptByteCount: sample.transcriptByteCount,
                    transcriptModifiedAt: sample.transcriptModifiedAt,
                    transcriptFileID: sample.transcriptFileID,
                    lastAgentActivityAt: sample.lastAgentActivityAt,
                    paneInputGeneration: sample.paneInputGeneration,
                    stateFingerprint: refreshedFingerprint
                )
                tracker.sample = refreshedSample
                tracker.backgroundCheckInSettled = false
                tracker.settledAt = nil
                tracker.settledTurnID = nil
                tracker.settledTranscriptPath = nil
                tracker.settledTranscriptFileID = nil
                tracker.settledTranscriptModifiedAt = nil
                tracker.settledCompletionHookStartedAt = nil
                tracker.settledCompletion = nil
                tracker.settledTranscriptByteCount = nil
                tracker.settledBackgroundStopCount = 0
                tracker.foregroundWindowStartAt = nil
                tracker.foregroundLastGrowthAt = nil
                tracker.foregroundLastCountedGrowthAt = nil
                tracker.foregroundGrowthCount = 0
            } else if invocation.stalledSince != nil {
                _ = try await store.clearStalled(runID: run.id, invocationID: invocation.id)
            }
        } else if invocation.stalledSince != nil {
            _ = try await store.clearStalled(runID: run.id, invocationID: invocation.id)
        }
    }

    private func reconcileActivityAfterConcurrentChange(
        runID: UUID,
        invocationID: UUID,
        bound: AgentWorkflowInstance,
        live: AgentWorkflowInstance,
        configuration: AgentWorkflowStallConfiguration,
        timestamp: Date
    ) async throws {
        let freshArchive = try await store.snapshot()
        guard
            let freshRun = freshArchive.runs.first(where: { $0.id == runID }),
            [.running, .finishing].contains(freshRun.status),
            freshRun.authorizationExpiresAt > timestamp,
            let freshCall = freshRun.invocations.first(where: { $0.id == invocationID }),
            freshCall.round == freshRun.round,
            freshCall.status == .running,
            freshCall.nativeTurnID != nil,
            freshCall.stepTurn?.stopped != true,
            freshCall.hasAskedQuestion != true,
            !freshArchive.hasPendingFinalCompletion(for: freshCall) else {
            activityTrackers.removeValue(forKey: invocationID)
            return
        }
        let freshLive = freshArchive.instances.first(where: { bound.matchesBinding($0) }) ?? live
        let freshReceipt = freshArchive.pendingReceipts?[invocationID]
        let freshStepAuto = freshRun.automaticCheckInCount(forNodeID: freshCall.nodeID, round: freshCall.round)
        let freshFingerprint = stateFingerprint(
            for: freshCall,
            receipt: freshReceipt,
            stepAutomaticCheckInCount: freshStepAuto
        )
        let freshSample = await sampleActivity(freshCall, freshLive, freshFingerprint)
        guard var existing = activityTrackers[invocationID] else {
            activityTrackers[invocationID] = makeActivityTracker(
                for: freshCall,
                receipt: freshReceipt,
                sample: freshSample,
                timestamp: timestamp
            )
            return
        }
        if
            existing.trackedCheckInCount != (freshCall.checkInCount ?? 0)
            || existing.trackedLastCheckInAt != freshCall.lastCheckInAt {
            activityTrackers[invocationID] = makeActivityTracker(
                for: freshCall,
                receipt: freshReceipt,
                sample: freshSample,
                timestamp: timestamp
            )
            if freshCall.stalledSince != nil {
                _ = try await store.clearStalled(runID: freshRun.id, invocationID: freshCall.id)
            }
            return
        }
        if existing.sample != freshSample {
            try await applyActivitySampleChange(
                tracker: &existing,
                run: freshRun,
                invocation: freshCall,
                receipt: freshReceipt,
                sample: freshSample,
                stepAutoCheckIns: freshStepAuto,
                configuration: configuration,
                timestamp: timestamp
            )
            activityTrackers[invocationID] = existing
        } else {
            existing.lastProgressAt = timestamp
            activityTrackers[invocationID] = existing
        }
    }

    private func checkStalledSteps(at timestamp: Date, instances: [AgentWorkflowInstance]) async throws {
        let archive = try await store.snapshot()
        let configuration = await stallConfiguration()
        var trackedIDs: Set<UUID> = []

        for run in archive.runs where [.running, .finishing].contains(run.status) && run.authorizationExpiresAt > timestamp {
            for invocation in run.invocations where invocation.round == run.round && invocation.status == .running {
                guard
                    invocation.nativeTurnID != nil,
                    invocation.stepTurn?.stopped != true,
                    invocation.hasAskedQuestion != true,
                    !archive.hasPendingFinalCompletion(for: invocation),
                    let bound = run.instance(for: invocation),
                    !run.hasAskedQuestion(for: bound),
                    !archive.hasActiveApproval(for: invocation.id, agentID: bound.agentID, in: run),
                    let live = instances.first(where: { bound.matchesBinding($0) }),
                    live.capabilityIssue == nil,
                    live.readiness != .awaitingHuman else { continue }

                trackedIDs.insert(invocation.id)
                let receipt = archive.pendingReceipts?[invocation.id]
                let isBackgroundWait = receipt?.backgroundTurn != nil
                let consecutiveAutoCheckIns = invocation.effectiveConsecutiveAutomaticCheckInCount
                let stepAutoCheckIns = run.automaticCheckInCount(forNodeID: invocation.nodeID, round: invocation.round)
                let fingerprint = stateFingerprint(
                    for: invocation,
                    receipt: receipt,
                    stepAutomaticCheckInCount: stepAutoCheckIns
                )
                let sample = await sampleActivity(invocation, live, fingerprint)

                guard var tracker = activityTrackers[invocation.id] else {
                    activityTrackers[invocation.id] = makeActivityTracker(
                        for: invocation,
                        receipt: receipt,
                        sample: sample,
                        timestamp: timestamp
                    )
                    continue
                }
                if
                    tracker.trackedCheckInCount != (invocation.checkInCount ?? 0)
                    || tracker.trackedLastCheckInAt != invocation.lastCheckInAt {
                    activityTrackers[invocation.id] = makeActivityTracker(
                        for: invocation,
                        receipt: receipt,
                        sample: sample,
                        timestamp: timestamp
                    )
                    incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
                    checkInFailures.removeValue(forKey: invocation.id)
                    if invocation.stalledSince != nil {
                        _ = try await store.clearStalled(runID: run.id, invocationID: invocation.id)
                    }
                    continue
                }
                if tracker.sample != sample {
                    try await applyActivitySampleChange(
                        tracker: &tracker,
                        run: run,
                        invocation: invocation,
                        receipt: receipt,
                        sample: sample,
                        stepAutoCheckIns: stepAutoCheckIns,
                        configuration: configuration,
                        timestamp: timestamp
                    )
                    activityTrackers[invocation.id] = tracker
                    continue
                }
                guard configuration.isEnabled else { continue }
                let isAlertOnlyPath =
                    run.definition.requiresApproval(invocation.nodeID)
                    || run.status == .finishing
                    || invocation.stepTurn?.completionRequested == true
                    || invocation.acceptanceDecision != nil
                    || run.finishRequest?.invocationID == invocation.id
                    || run.loopExitRequest?.invocationID == invocation.id
                let maxCheckIns = configuration.effectiveMaxCheckIns
                let hardMaxCheckIns = configuration.effectiveHardMaxCheckIns
                let canSendAutomaticCheckIn =
                    !isAlertOnlyPath
                    && maxCheckIns > 0
                    && invocation.checkInPending != true
                    && consecutiveAutoCheckIns < maxCheckIns
                    && stepAutoCheckIns < hardMaxCheckIns
                let silentFor = timestamp.timeIntervalSince(tracker.lastProgressAt)
                let threshold = configuration.silenceThreshold(
                    isBackgroundWait: isBackgroundWait,
                    consecutiveAutomaticCheckIns: consecutiveAutoCheckIns,
                    canSendAutomaticCheckIn: canSendAutomaticCheckIn
                )
                guard silentFor >= threshold, invocation.stalledSince == nil else { continue }
                if let failure = checkInFailures[invocation.id], failure.resultTurnID == invocation.resultTurnID, timestamp < failure.nextAttemptAt {
                    continue
                }
                guard checkingIn.insert(invocation.id).inserted else { continue }
                defer { checkingIn.remove(invocation.id) }

                let minutes = max(1, Int((silentFor / 60).rounded(.down)))
                let expectedTurn = AgentWorkflowTerminalTransport.ExpectedTurn(
                    resultTurnID: invocation.resultTurnID,
                    transcriptPath: invocation.resultTranscriptPath,
                    completionHookStartedAt: receipt?.completionHookStartedAt,
                    resumedHookStartedAt: receipt?.resumedHookStartedAt,
                    completion: receipt?.completion,
                    backgroundTurn: receipt?.backgroundTurn,
                    checkInCount: invocation.checkInCount ?? 0,
                    consecutiveAutomaticCheckInCount: consecutiveAutoCheckIns,
                    stepAutomaticCheckInCount: stepAutoCheckIns,
                    hasCheckInCounts: true,
                    transcriptByteCount: sample.transcriptByteCount,
                    transcriptModifiedAt: sample.transcriptModifiedAt,
                    transcriptFileID: sample.transcriptFileID,
                    hasTranscriptStats: true,
                    paneInputGeneration: sample.paneInputGeneration,
                    lastAgentActivityAt: sample.lastAgentActivityAt,
                    hasAgentActivityExpectation: true
                )
                if isAlertOnlyPath {
                    let reason: String = if run.definition.requiresApproval(invocation.nodeID) {
                        isBackgroundWait
                            ? "No progress for \(minutes)m on this approved action while waiting on background work. Open the Agent tab to inspect its status."
                            : "No progress for \(minutes)m on this approved action. Open the Agent tab to inspect its status."
                    } else if isBackgroundWait {
                        "No progress for \(minutes)m while waiting on background work after a completion request. Pause the workflow to review the saved reply or inspect the Agent tab."
                    } else {
                        "No progress for \(minutes)m after a completion request. Pause the workflow to inspect or review the Agent's reply."
                    }
                    _ = try await recordStall(
                        runID: run.id,
                        invocation: invocation,
                        bound: bound,
                        live: live,
                        reason: reason,
                        since: timestamp,
                        expectedTurn: expectedTurn,
                        expectedSample: sample,
                        configuration: configuration
                    )
                    continue
                }

                if canSendAutomaticCheckIn {
                    let verifyPaneActivity: @Sendable () async -> Bool = { [sampleActivity] in
                        let current = await sampleActivity(invocation, live, sample.stateFingerprint)
                        return current.paneInputGeneration == sample.paneInputGeneration
                            && current.lastAgentActivityAt == sample.lastAgentActivityAt
                    }
                    do {
                        var checkInLive = live
                        if run.instances.count > 1 || run.definition.normalizedWorkingDirectoryInput != nil {
                            _ = try await refreshParticipatingDirectoryContext(for: run)
                            let refreshedArchive = try await store.snapshot()
                            guard
                                let refreshedRun = refreshedArchive.runs.first(where: { $0.id == run.id }),
                                refreshedRun.status == .running,
                                refreshedRun.controlRevision == run.controlRevision else {
                                continue
                            }
                            if let updatedLive = refreshedArchive.instances.first(where: { bound.matchesBinding($0) }) {
                                checkInLive = updatedLive
                            }
                        }
                        let outcome = try await performCheckIn(
                            invocation,
                            checkInLive,
                            .init(
                                silenceMinutes: minutes,
                                isBackgroundWait: isBackgroundWait,
                                isAutomatic: true,
                                maxAutomaticCheckIns: maxCheckIns,
                                hardMaxAutomaticCheckIns: hardMaxCheckIns,
                                expectedTurn: expectedTurn,
                                now: timestamp,
                                verifyPaneActivity: verifyPaneActivity
                            )
                        )
                        switch outcome {
                        case .sent:
                            checkInFailures.removeValue(forKey: invocation.id)
                            incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
                            let updatedArchive = try await store.snapshot()
                            if
                                let updatedRun = updatedArchive.runs.first(where: { $0.id == run.id }),
                                let updatedCall = updatedRun.invocations.first(where: { $0.id == invocation.id }) {
                                let updatedReceipt = updatedArchive.pendingReceipts?[updatedCall.id]
                                let updatedStepAuto = updatedRun.automaticCheckInCount(forNodeID: updatedCall.nodeID, round: updatedCall.round)
                                let updatedFingerprint = stateFingerprint(
                                    for: updatedCall,
                                    receipt: updatedReceipt,
                                    stepAutomaticCheckInCount: updatedStepAuto
                                )
                                let updatedSample = await sampleActivity(updatedCall, live, updatedFingerprint)
                                activityTrackers[invocation.id] = makeActivityTracker(
                                    for: updatedCall,
                                    receipt: updatedReceipt,
                                    sample: updatedSample,
                                    timestamp: timestamp
                                )
                            } else {
                                activityTrackers.removeValue(forKey: invocation.id)
                            }
                        case .stale:
                            checkInFailures.removeValue(forKey: invocation.id)
                            incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
                            try await reconcileActivityAfterConcurrentChange(
                                runID: run.id,
                                invocationID: invocation.id,
                                bound: bound,
                                live: live,
                                configuration: configuration,
                                timestamp: timestamp
                            )
                        case .incompleteTranscript:
                            checkInFailures.removeValue(forKey: invocation.id)
                            if
                                let prior = incompleteTranscriptSnapshots[invocation.id],
                                prior.sample == sample,
                                prior.resultTurnID == invocation.resultTurnID {
                                incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
                                let totalMinutes = max(minutes, Int((timestamp.timeIntervalSince(prior.since) / 60).rounded(.down)))
                                let reason = isBackgroundWait
                                    ? "No progress for \(totalMinutes)m while waiting on background work; the Agent's native transcript is incomplete, so automatic check-in was skipped. Check background tasks or terminal."
                                    : "No progress for \(totalMinutes)m; the Agent's native transcript is incomplete, so automatic check-in was skipped. Check the Agent tab."
                                _ = try await recordStall(
                                    runID: run.id,
                                    invocation: invocation,
                                    bound: bound,
                                    live: live,
                                    reason: reason,
                                    since: timestamp,
                                    expectedTurn: expectedTurn,
                                    expectedSample: sample,
                                    configuration: configuration
                                )
                            } else {
                                incompleteTranscriptSnapshots[invocation.id] = (
                                    sample: sample,
                                    resultTurnID: invocation.resultTurnID,
                                    since: tracker.lastProgressAt
                                )
                                tracker.sample = sample
                                tracker.lastProgressAt = timestamp
                                activityTrackers[invocation.id] = tracker
                            }
                        case .superseded:
                            checkInFailures.removeValue(forKey: invocation.id)
                            incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
                            let reason = "Another task is active in this Agent's conversation; automatic check-in was skipped. Check the Agent tab."
                            let marked = try await recordStall(
                                runID: run.id,
                                invocation: invocation,
                                bound: bound,
                                live: live,
                                reason: reason,
                                since: timestamp,
                                expectedTurn: expectedTurn.withoutActivitySignals,
                                expectedSample: nil,
                                configuration: configuration
                            )
                            if marked {
                                let updatedArchive = try await store.snapshot()
                                if
                                    let updatedRun = updatedArchive.runs.first(where: { $0.id == run.id }),
                                    let updatedCall = updatedRun.invocations.first(where: { $0.id == invocation.id }) {
                                    let updatedReceipt = updatedArchive.pendingReceipts?[updatedCall.id]
                                    let updatedStepAuto = updatedRun.automaticCheckInCount(forNodeID: updatedCall.nodeID, round: updatedCall.round)
                                    let updatedFingerprint = stateFingerprint(
                                        for: updatedCall,
                                        receipt: updatedReceipt,
                                        stepAutomaticCheckInCount: updatedStepAuto
                                    )
                                    let updatedSample = await sampleActivity(updatedCall, live, updatedFingerprint)
                                    tracker.sample = updatedSample
                                    tracker.lastProgressAt = timestamp
                                    activityTrackers[invocation.id] = tracker
                                }
                            }
                        case let .notReady(readiness, _):
                            checkInFailures.removeValue(forKey: invocation.id)
                            incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
                            guard readiness != .awaitingHuman else { continue }
                            let reason = if readiness == .draft {
                                "No progress for \(minutes)m; an unsent draft prevented automatic check-in. Check the Agent tab."
                            } else {
                                "No progress for \(minutes)m; Agent prompt is not ready for automatic check-in. Check its terminal."
                            }
                            _ = try await recordStall(
                                runID: run.id,
                                invocation: invocation,
                                bound: bound,
                                live: live,
                                reason: reason,
                                since: timestamp,
                                expectedTurn: expectedTurn,
                                expectedSample: sample,
                                configuration: configuration
                            )
                        }
                    } catch {
                        try Task.checkCancellation()
                        incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
                        let latestArchive = try await store.snapshot()
                        let latestReceipt = latestArchive.pendingReceipts?[invocation.id]
                        guard
                            let freshRun = latestArchive.runs.first(where: { $0.id == run.id }),
                            freshRun.status == .running, freshRun.authorizationExpiresAt > timestamp,
                            !latestArchive.hasActiveApproval(for: invocation.id, agentID: live.agentID, in: freshRun),
                            latestArchive.instances.first(where: { bound.matchesBinding($0) })?.readiness != .awaitingHuman,
                            let freshCall = freshRun.invocations.first(where: { $0.id == invocation.id }),
                            freshCall.round == freshRun.round, freshCall.status == .running,
                            !latestArchive.hasPendingFinalCompletion(for: freshCall),
                            freshCall.checkInPending == true || expectedTurn.matches(invocation: freshCall, receipt: latestReceipt, run: freshRun),
                            freshCall.resultTurnID == invocation.resultTurnID,
                            freshCall.resultTranscriptPath == invocation.resultTranscriptPath,
                            latestReceipt?.completion == receipt?.completion,
                            latestReceipt?.backgroundTurn == receipt?.backgroundTurn,
                            freshCall.stepTurn?.stopped != true, freshCall.stepTurn?.completionRequested != true,
                            freshCall.hasAskedQuestion != true, freshCall.stalledSince == nil else {
                            checkInFailures.removeValue(forKey: invocation.id)
                            try await reconcileActivityAfterConcurrentChange(
                                runID: run.id,
                                invocationID: invocation.id,
                                bound: bound,
                                live: live,
                                configuration: configuration,
                                timestamp: timestamp
                            )
                            continue
                        }
                        if freshCall.checkInPending != true {
                            let latestSample = await sampleActivity(freshCall, live, sample.stateFingerprint)
                            if latestSample != sample {
                                checkInFailures.removeValue(forKey: invocation.id)
                                try await reconcileActivityAfterConcurrentChange(
                                    runID: run.id,
                                    invocationID: invocation.id,
                                    bound: bound,
                                    live: live,
                                    configuration: configuration,
                                    timestamp: timestamp
                                )
                                continue
                            }
                        }
                        onFailure("Automatic workflow progress check-in failed for \(live.displayName): \(error.localizedDescription)")
                        if freshCall.checkInPending == true {
                            // Launch succeeded or outcome was uncertain; never auto-retry.
                            checkInFailures.removeValue(forKey: invocation.id)
                            let freshStepAuto = freshRun.automaticCheckInCount(forNodeID: freshCall.nodeID, round: freshCall.round)
                            let freshFingerprint = stateFingerprint(
                                for: freshCall,
                                receipt: latestReceipt,
                                stepAutomaticCheckInCount: freshStepAuto
                            )
                            let freshSample = await sampleActivity(freshCall, live, freshFingerprint)
                            activityTrackers[invocation.id] = makeActivityTracker(
                                for: freshCall,
                                receipt: latestReceipt,
                                sample: freshSample,
                                timestamp: timestamp
                            )
                            continue
                        }
                        let isTransientWriteRejection = error is AgentWorkflowInputNotWritten
                        let priorFailures = checkInFailures[invocation.id]?.resultTurnID == invocation.resultTurnID
                            ? (checkInFailures[invocation.id]?.count ?? 0)
                            : 0
                        let nextFailures = priorFailures + 1
                        if isTransientWriteRejection, nextFailures < 2 {
                            checkInFailures[invocation.id] = (
                                count: nextFailures,
                                nextAttemptAt: timestamp.addingTimeInterval(60),
                                resultTurnID: invocation.resultTurnID
                            )
                        } else {
                            checkInFailures.removeValue(forKey: invocation.id)
                            let reason = isTransientWriteRejection
                                ? "No progress for \(minutes)m; automatic check-in could not be written to the terminal. Check the Agent tab."
                                : "No progress for \(minutes)m; automatic check-in could not be sent (\(error.localizedDescription)). Check the Agent tab."
                            _ = try await recordStall(
                                runID: run.id,
                                invocation: freshCall,
                                bound: bound,
                                live: live,
                                reason: reason,
                                since: timestamp,
                                expectedTurn: expectedTurn,
                                expectedSample: sample,
                                configuration: configuration
                            )
                        }
                    }
                } else {
                    incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
                    let reason: String = if invocation.checkInPending == true {
                        "No response for \(minutes)m after sending a progress check-in. Check background tasks or terminal."
                    } else if maxCheckIns == 0 {
                        isBackgroundWait
                            ? "No progress for \(minutes)m while waiting on background work. Check background tasks or terminal."
                            : "No progress for \(minutes)m. Check the Agent tab."
                    } else if stepAutoCheckIns >= hardMaxCheckIns {
                        {
                            let totalLabel = stepAutoCheckIns == 1 ? "1 automatic progress check-in" : "\(stepAutoCheckIns) automatic progress check-ins"
                            return isBackgroundWait
                                ? "No progress for \(minutes)m after reaching the step limit of \(totalLabel) while waiting on background work. Check background tasks or terminal."
                                : "No progress for \(minutes)m after reaching the step limit of \(totalLabel). Check the Agent tab."
                        }()
                    } else {
                        {
                            let countLabel = consecutiveAutoCheckIns == 1 ? "1 automatic progress check-in" : "\(consecutiveAutoCheckIns) automatic progress check-ins"
                            return isBackgroundWait
                                ? "No progress for \(minutes)m after \(countLabel) while waiting on background work. Check background tasks or terminal."
                                : "No progress for \(minutes)m after \(countLabel). Check the Agent tab."
                        }()
                    }
                    _ = try await recordStall(
                        runID: run.id,
                        invocation: invocation,
                        bound: bound,
                        live: live,
                        reason: reason,
                        since: timestamp,
                        expectedTurn: expectedTurn,
                        expectedSample: sample,
                        configuration: configuration
                    )
                }
            }
        }
        activityTrackers = activityTrackers.filter { trackedIDs.contains($0.key) }
        incompleteTranscriptSnapshots = incompleteTranscriptSnapshots.filter { trackedIDs.contains($0.key) }
        checkInFailures = checkInFailures.filter { trackedIDs.contains($0.key) }
    }

    @discardableResult
    private func recordStall(
        runID: UUID,
        invocation: AgentWorkflowInvocation,
        bound: AgentWorkflowInstance,
        live: AgentWorkflowInstance,
        reason: String,
        since: Date,
        expectedTurn: AgentWorkflowTerminalTransport.ExpectedTurn,
        expectedSample: AgentWorkflowActivitySample?,
        configuration: AgentWorkflowStallConfiguration
    ) async throws -> Bool {
        if let expectedSample {
            let latestSample = await sampleActivity(invocation, live, expectedSample.stateFingerprint)
            if latestSample != expectedSample {
                checkInFailures.removeValue(forKey: invocation.id)
                incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
                try await reconcileActivityAfterConcurrentChange(
                    runID: runID,
                    invocationID: invocation.id,
                    bound: bound,
                    live: live,
                    configuration: configuration,
                    timestamp: since
                )
                return false
            }
        }
        let marked = try await store.markStalled(
            runID: runID,
            invocationID: invocation.id,
            reason: reason,
            since: since,
            expectedTurn: expectedTurn
        )
        if !marked {
            incompleteTranscriptSnapshots.removeValue(forKey: invocation.id)
            try await reconcileActivityAfterConcurrentChange(
                runID: runID,
                invocationID: invocation.id,
                bound: bound,
                live: live,
                configuration: configuration,
                timestamp: since
            )
        }
        return marked
    }

    private enum PendingRetryReconstructionOutcome {
        case ready([UUID: AgentWorkflowStore.ReconstructedPendingRetry])
        case deferred(String)
        case manualContinuation(String)
        case blocked(String)
    }

    private func reconstructPendingRetrySources(
        in run: AgentWorkflowRun,
        archive: AgentWorkflowArchive,
        excludingNodeIDs: Set<UUID> = []
    ) async -> PendingRetryReconstructionOutcome {
        guard let pendingRetrySources = run.pendingAutomaticRetrySources, !pendingRetrySources.isEmpty else {
            return .ready([:])
        }
        let latestByNode: [UUID: AgentWorkflowInvocation] = run.invocations.reduce(into: [:]) { acc, call in
            guard call.round == run.round else { return }
            acc[call.nodeID] = call
        }
        let hasGate = await store.hasInputGate
        var reconstructed: [UUID: AgentWorkflowStore.ReconstructedPendingRetry] = [:]
        for (nodeID, failedID) in pendingRetrySources where !excludingNodeIDs.contains(nodeID) {
            guard latestByNode[nodeID]?.status == .pending else { continue }
            if await store.hasResumedInput(runID: run.id, round: run.round, nodeID: nodeID) {
                if !(await store.isResumedInputClaimValid(runID: run.id, round: run.round, nodeID: nodeID)) {
                    return .manualContinuation("Automatic retry stopped because the terminal received manual input. Continue manually after checking the Agent.")
                }
                continue
            }
            guard hasGate else {
                return .blocked("Automatic retry authority is unavailable after Host restart. Continue manually.")
            }
            if run.automaticRetrySuppressed == true {
                return .manualContinuation("Automatic retry stopped because the terminal received manual input. Continue manually after checking the Agent.")
            }
            guard
                let failedCall = run.invocations.first(where: { $0.id == failedID }),
                failedCall.round == run.round,
                failedCall.nodeID == nodeID,
                failedCall.status == .failed,
                failedCall.automaticResumeAttempted != true,
                let bound = run.instance(for: failedCall) else {
                return .blocked("The original failed attempt for automatic retry could not be verified after Host restart. Continue manually.")
            }
            if bound.hostID == store.hostID, !(await store.isBootInputClaimValid(for: bound.paneID)) {
                return .manualContinuation("Automatic retry stopped because the terminal received manual input after Host restart. Continue manually after checking the Agent.")
            }
            if bound.hostID == store.hostID, let backgroundRecovery {
                switch await backgroundRecovery.verifyFailedTurnForRetryClaim(
                    for: failedCall,
                    in: run,
                    archive: archive,
                    allowUnavailableForFeedbackSkip: false
                ) {
                case let .verified(live, snapshot, verifyAtCommit):
                    reconstructed[nodeID] = .init(
                        nodeID: nodeID,
                        failedInvocationID: failedID,
                        bound: bound,
                        live: live,
                        transcriptSnapshot: snapshot,
                        verifyAtCommit: verifyAtCommit
                    )
                case let .transient(reason):
                    return .deferred(reason)
                case .manualContinuation:
                    return .manualContinuation("Automatic retry stopped because a newer turn started in \(bound.displayName)'s conversation. Continue manually after checking the Agent.")
                case let .blocked(reason):
                    return .blocked(reason)
                }
            } else if let live = archive.instances.first(where: { $0.matchesBinding(bound) }) {
                if let issue = live.capabilityIssue {
                    return .blocked(issue)
                } else if live.readiness == .draft || live.readiness == .awaitingHuman || run.hasAskedQuestion(for: bound) {
                    return .blocked("\(live.displayName) requires your input before continuing automatic retry.")
                } else {
                    switch await checkSubsequentManualInputForCall(failedCall, in: run) {
                    case let .clear(snapshot):
                        reconstructed[nodeID] = .init(
                            nodeID: nodeID,
                            failedInvocationID: failedID,
                            bound: bound,
                            live: live,
                            transcriptSnapshot: snapshot
                        )
                    case .unstable:
                        return .deferred("Waiting for \(live.displayName)'s transcript to stabilize.")
                    case .manualContinuation:
                        return .manualContinuation("Automatic retry stopped because a newer turn started in \(bound.displayName)'s conversation. Continue manually after checking the Agent.")
                    }
                }
            } else if archive.instances.contains(where: { $0.agentID == bound.agentID }) {
                return .blocked("\(bound.displayName)'s process or conversation changed during Host restart. Continue manually.")
            } else {
                return .deferred("Waiting for \(bound.displayName) to appear after Host restart.")
            }
        }
        return .ready(reconstructed)
    }

    private func retryFailedRuns(at timestamp: Date) async throws {
        var archive = try await store.snapshot()
        // R8 sibling: settle any persisted `.failed` receipt left over from a crash
        // on an already-paused non-suppressed run before evaluating retry candidates.
        for run in archive.runs where run.status == .paused
            && run.restartRecoveryPending != true
            && run.automaticRetrySuppressed != true
            && run.pendingApproval == nil
            && run.authorizationExpiresAt > timestamp
            && archive.pendingFailure(in: run) != nil {
            do {
                _ = try await recoverResults(run)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        archive = try await store.snapshot()
        let configuration = await retryConfiguration()
        let candidates = archive.runs.compactMap { run -> (AgentWorkflowRun, AgentWorkflowRetryPolicy.Candidate)? in
            guard
                run.authorizationExpiresAt > timestamp, archive.pendingFailure(in: run) == nil,
                let candidate = AgentWorkflowRetryPolicy.candidate(in: run, configuration: configuration) else { return nil }
            return (run, candidate)
        }
        let eligible = Set(candidates.map { $0.0.id })
        retryWaits = retryWaits.filter { eligible.contains($0.key) }
        for (run, candidate) in candidates {
            guard !retrying.contains(run.id) else { continue }
            // R2 / R8: Persist human-edit suppression immediately on any poll during backoff,
            // without waiting for the retry delay to expire.
            if await store.hasInputGate {
                var humanEditedDuringBackoff = false
                for call in run.invocations where candidate.invocationIDs.contains(call.id) {
                    if await store.hasAutomaticResumeClaim(for: call.id) {
                        if !(await store.isAutomaticResumeClaimValid(for: call.id)) {
                            humanEditedDuringBackoff = true
                            break
                        }
                    } else if let bound = run.instance(for: call), bound.hostID == store.hostID,
                              !(await store.isBootInputClaimValid(for: bound.paneID)) {
                        humanEditedDuringBackoff = true
                        break
                    }
                }
                if !humanEditedDuringBackoff, let sources = run.pendingAutomaticRetrySources {
                    for (nodeID, failedID) in sources {
                        guard
                            run.invocations.last(where: { $0.nodeID == nodeID && $0.round == run.round })?.status == .pending,
                            let failedCall = run.invocations.first(where: { $0.id == failedID }),
                            let bound = run.instance(for: failedCall),
                            bound.hostID == store.hostID else { continue }
                        if await store.hasResumedInput(runID: run.id, round: run.round, nodeID: nodeID) {
                            if !(await store.isResumedInputClaimValid(runID: run.id, round: run.round, nodeID: nodeID)) {
                                humanEditedDuringBackoff = true
                                break
                            }
                            continue
                        }
                        if !(await store.isBootInputClaimValid(for: bound.paneID)) {
                            humanEditedDuringBackoff = true
                            break
                        }
                    }
                }
                if humanEditedDuringBackoff {
                    retryWaits.removeValue(forKey: run.id)
                    let latestConfig = await retryConfiguration()
                    try await store.update(runID: run.id) {
                        guard AgentWorkflowRetryPolicy.candidate(in: $0.run, configuration: latestConfig) == candidate else { return }
                        $0.suppressAutomaticRetry()
                    }
                    continue
                }
            }
            if retryWaits[run.id]?.candidate != candidate {
                retryWaits[run.id] = (candidate, timestamp.addingTimeInterval(candidate.delay))
            }
            guard let wait = retryWaits[run.id], timestamp >= wait.after else { continue }
            retrying.insert(run.id)
            defer { retrying.remove(run.id) }
            do {
                var instances = archive.instances
                var reconstructedPendingRetries: [UUID: AgentWorkflowStore.ReconstructedPendingRetry] = [:]
                if await store.hasInputGate {
                    var reconstructionDeferred = false
                    var reconstructionManual = false
                    for call in run.invocations where candidate.invocationIDs.contains(call.id) {
                        if await store.hasAutomaticResumeClaim(for: call.id) {
                            if !(await store.isAutomaticResumeClaimValid(for: call.id)) {
                                reconstructionManual = true
                                break
                            }
                            continue
                        }
                        guard let bound = run.instance(for: call) else {
                            reconstructionDeferred = true
                            break
                        }
                        if bound.hostID == store.hostID, !(await store.isBootInputClaimValid(for: bound.paneID)) {
                            reconstructionManual = true
                            break
                        }
                        if bound.hostID == store.hostID, let backgroundRecovery {
                            switch await backgroundRecovery.verifyFailedTurnForRetryClaim(
                                for: call,
                                in: run,
                                archive: archive,
                                allowUnavailableForFeedbackSkip: true
                            ) {
                            case let .verified(live, snapshot, verifyAtCommit):
                                switch try await store.installReconstructedRetryClaim(
                                    runID: run.id,
                                    invocationID: call.id,
                                    expectedRevision: run.revision,
                                    expectedControlRevision: run.controlRevision,
                                    bound: bound,
                                    live: live,
                                    transcriptSnapshot: snapshot,
                                    verifyAtCommit: verifyAtCommit
                                ) {
                                case .installed:
                                    break
                                case .humanEdited:
                                    reconstructionManual = true
                                case .rejected:
                                    reconstructionDeferred = true
                                }
                            case .transient:
                                reconstructionDeferred = true
                            case .manualContinuation:
                                reconstructionManual = true
                            case .blocked:
                                reconstructionDeferred = true
                            }
                        } else if let live = instances.first(where: bound.matchesBinding),
                                  live.capabilityIssue == nil,
                                  live.readiness != .draft,
                                  live.readiness != .awaitingHuman,
                                  !run.hasAskedQuestion(for: bound) {
                            switch await checkSubsequentManualInputForCall(call, in: run) {
                            case let .clear(snapshot):
                                switch try await store.installReconstructedRetryClaim(
                                    runID: run.id,
                                    invocationID: call.id,
                                    expectedRevision: run.revision,
                                    expectedControlRevision: run.controlRevision,
                                    bound: bound,
                                    live: live,
                                    transcriptSnapshot: snapshot
                                ) {
                                case .installed:
                                    break
                                case .humanEdited:
                                    reconstructionManual = true
                                case .rejected:
                                    reconstructionDeferred = true
                                }
                            case .unstable:
                                reconstructionDeferred = true
                            case .manualContinuation:
                                reconstructionManual = true
                            }
                        } else {
                            reconstructionDeferred = true
                        }
                        if reconstructionDeferred || reconstructionManual {
                            break
                        }
                    }
                    // R3: Reconstruct and verify any sibling `.pending` retry branches whose
                    // in-memory `resumedInputs` claim was lost across Host restart.
                    if !reconstructionDeferred, !reconstructionManual {
                        let candidateNodeIDs = Set(
                            run.invocations
                                .filter { candidate.invocationIDs.contains($0.id) }
                                .map(\.nodeID)
                        )
                        switch await reconstructPendingRetrySources(in: run, archive: archive, excludingNodeIDs: candidateNodeIDs) {
                        case let .ready(rebuilt):
                            reconstructedPendingRetries = rebuilt
                        case .manualContinuation:
                            reconstructionManual = true
                        case .deferred, .blocked:
                            reconstructionDeferred = true
                        }
                    }
                    if reconstructionManual {
                        retryWaits.removeValue(forKey: run.id)
                        let latestConfig = await retryConfiguration()
                        try await store.update(runID: run.id) {
                            guard AgentWorkflowRetryPolicy.candidate(in: $0.run, configuration: latestConfig) == candidate else { return }
                            $0.suppressAutomaticRetry()
                        }
                        continue
                    }
                    if reconstructionDeferred {
                        continue
                    }
                }
                for call in run.invocations where candidate.invocationIDs.contains(call.id) {
                    guard
                        let bound = run.instance(for: call), let live = instances.first(where: bound.matchesBinding),
                        live.readiness == .unavailable, live.capabilityIssue == nil,
                        let claim = await store.feedbackClaim(for: call.id) else { continue }
                    let skipped = try await skipRetryFeedback(live, claim) { [store, retryConfiguration, now] in
                        try await store.authorizeFeedbackSkip(
                            runID: run.id, invocationID: call.id, candidate: candidate,
                            configuration: retryConfiguration(), now: now()
                        )
                    }
                    if skipped {
                        // Only a new catalog scan can establish that the prompt is empty.
                        instances = try await refreshInstancesCatalog()
                    }
                }
                guard retryBlocker(in: run, candidate: candidate, instances: instances) == nil else { continue }
                switch await checkSubsequentManualInput(in: run, candidate: candidate) {
                case .clear:
                    break
                case .unstable:
                    continue
                case .manualContinuation:
                    retryWaits.removeValue(forKey: run.id)
                    let latestConfig = await retryConfiguration()
                    try await store.update(runID: run.id) {
                        guard AgentWorkflowRetryPolicy.candidate(in: $0.run, configuration: latestConfig) == candidate else { return }
                        $0.suppressAutomaticRetry()
                    }
                    continue
                }
                retryWaits.removeValue(forKey: run.id)
                _ = try await resume(
                    runID: run.id,
                    expectedRevision: run.revision,
                    automaticRetry: candidate,
                    reconstructedPendingRetries: reconstructedPendingRetries
                )
            } catch {
                try Task.checkCancellation()
                let configuration = await retryConfiguration()
                // A newer operator action or different failure owns the pause now.
                try await store.update(runID: run.id) {
                    guard AgentWorkflowRetryPolicy.candidate(in: $0.run, configuration: configuration) == candidate else { return }
                    $0.suppressAutomaticRetry(reason: "Automatic retry stopped. Continue manually after checking the Agent: \(error.localizedDescription)")
                }
            }
        }
    }

    private enum SubsequentManualInputCheck {
        case clear
        case unstable
        case manualContinuation
    }

    private enum CallManualInputCheck {
        case clear(AgentWorkflowTranscriptFile.VerifiedTranscriptSnapshot?)
        case unstable
        case manualContinuation
    }

    private func checkSubsequentManualInputForCall(
        _ call: AgentWorkflowInvocation,
        in run: AgentWorkflowRun
    ) async -> CallManualInputCheck {
        guard let bound = run.instance(for: call) else { return .clear(nil) }
        let latestStoreTurn = await store.latestConversationTurn(for: bound)
        let storeHasDifferentTurn = latestStoreTurn.map {
            $0.nativeTurnID != call.resultTurnID || $0.transcriptPath != call.resultTranscriptPath
        } ?? false
        guard
            let turnID = call.resultTurnID, !turnID.isEmpty,
            let path = call.resultTranscriptPath, !path.isEmpty else {
            return storeHasDifferentTurn ? .manualContinuation : .clear(nil)
        }
        let provider = await backgroundRecovery?.provider(bound.pluginID)
        let turn = PluginWorkflowTurn(nativeTurnID: turnID, transcriptPath: path)
        let prompt = call.stepTurn?.prompt ?? call.submissionText(pluginID: bound.pluginID)
        switch await AgentWorkflowTranscriptFile.checkRetryContinuation(
            failedTurn: turn,
            failedPrompt: prompt,
            instance: bound,
            latestStoreTurn: latestStoreTurn,
            pendingCheckInPrompt: call.pendingCheckInPrompt,
            lastCheckInAt: call.lastCheckInAt,
            provider: provider
        ) {
        case let .clear(snapshot):
            return .clear(snapshot)
        case .unstable:
            return .unstable
        case .manualContinuation:
            return .manualContinuation
        }
    }

    private func checkSubsequentManualInput(
        in run: AgentWorkflowRun,
        candidate: AgentWorkflowRetryPolicy.Candidate
    ) async -> SubsequentManualInputCheck {
        for call in run.invocations where candidate.invocationIDs.contains(call.id) {
            switch await checkSubsequentManualInputForCall(call, in: run) {
            case .clear:
                continue
            case .unstable:
                return .unstable
            case .manualContinuation:
                return .manualContinuation
            }
        }
        return .clear
    }

    private func retryBlocker(in run: AgentWorkflowRun, candidate: AgentWorkflowRetryPolicy.Candidate, instances: [AgentWorkflowInstance]) -> String? {
        for call in run.invocations where candidate.invocationIDs.contains(call.id) {
            guard let bound = run.instance(for: call), let live = instances.first(where: bound.matchesBinding) else {
                return "The original Agent process or conversation is unavailable."
            }
            if let issue = live.capabilityIssue {
                return issue
            }
            switch live.readiness {
            case .ready: continue
            case .busy: return "Waiting for \(live.displayName) to finish working."
            case .draft: return "\(live.displayName) has an unsent draft."
            case .awaitingHuman: return "\(live.displayName) needs your input."
            case .unavailable: return live.inputIssue ?? "Waiting for \(live.displayName) to accept input."
            }
        }
        return nil
    }

    package func retryStatus(for run: AgentWorkflowRun, in archive: AgentWorkflowArchive, configuration: AgentWorkflowRetryConfiguration) -> AgentWorkflowRetryStatus? {
        guard run.status == .paused, AgentWorkflowAutoResume.candidate(in: run) == nil else { return nil }
        switch AgentWorkflowRetryPolicy.decision(in: run, configuration: configuration) {
        case .inactive: return nil
        case let .blocked(reason): return .init(reason)
        case let .eligible(candidate):
            guard run.authorizationExpiresAt > now() else { return .init("Renew authorization to continue this workflow.") }
            guard archive.pendingFailure(in: run) == nil else { return .init("Waiting for the Host to verify a failed step.") }
            let label = candidate.label
            if retrying.contains(run.id) {
                return .init("\(label) · Checking the Agent…")
            }
            if let wait = retryWaits[run.id], wait.candidate == candidate, wait.after > now() {
                return .init(label, notBefore: wait.after)
            }
            if let reason = retryBlocker(in: run, candidate: candidate, instances: archive.instances) {
                return .init("\(label) · \(reason)")
            }
            return .init("\(label) · Waiting for the Host…")
        }
    }

    private func reportMonitorFailure(_ reason: String) {
        onFailure("Could not check workflow Agent state: \(reason)")
    }

    package func snapshot(refreshInstances: Bool = false) async throws -> AgentWorkflowArchive {
        if refreshInstances {
            _ = try await refreshInstancesCatalog()
        }
        return try await store.snapshot()
    }

    package func changes() async -> AsyncStream<Void> {
        await store.changes()
    }

    /// Coalesce complete scans so a late scan cannot overwrite newer process
    /// evidence. A failed scan preserves the existing catalog and run bindings.
    @discardableResult
    package func refreshInstancesCatalog(forceFresh: Bool = false) async throws -> [AgentWorkflowInstance] {
        do {
            return try await refreshInstancesCatalogEntries(forceFresh: forceFresh).map(\.instance)
        } catch let changed as AgentWorkflowCatalogChanged where !changed.observedByPane.isEmpty {
            return try await refreshInstancesCatalogEntries(forceFresh: forceFresh).map(\.instance)
        }
    }

    private static func busyPendingInvocationIDs(in runs: [AgentWorkflowRun]) -> [UUID] {
        var ids: [UUID] = []
        for run in runs where run.status == .running {
            for invocation in run.invocations where invocation.status == .pending {
                guard let bound = run.instance(for: invocation) else { continue }
                if run.instances.contains(where: { $0.agentID == bound.agentID && $0.readiness == .busy }) {
                    ids.append(invocation.id)
                }
            }
        }
        return ids
    }

    package func setOnWaitingForStaleRefresh(_ hook: (@Sendable () -> Void)?) {
        onWaitingForStaleRefresh = hook
    }

    /// Returns reconciled instances paired atomically with the startup splash
    /// skeleton flag captured by the same scan, avoiding cache-interleaving races.
    package func refreshInstancesCatalogEntries(forceFresh: Bool = false) async throws -> [AgentRuntimeCatalog.SnapshotEntry] {
        let minGeneration: UInt64 = forceFresh ? nextRefreshGeneration &+ 1 : 0
        while true {
            try Task.checkCancellation()
            if let active = refreshing {
                if !forceFresh || active.generation >= minGeneration {
                    return try await active.task.value
                }
                onWaitingForStaleRefresh?()
                _ = try? await active.task.value
                continue
            }
            nextRefreshGeneration &+= 1
            let generation = nextRefreshGeneration
            let task = Task { [weak self, store, scan, onBusyPending] in
                func scanAndReconcile() async throws -> [AgentRuntimeCatalog.SnapshotEntry] {
                    try Task.checkCancellation()
                    let previous = try await store.snapshot().instances
                    let observations = try await scan(previous)
                    try Task.checkCancellation()
                    let reconciled = try await store.reconcile(observations)
                    let busyPendingIDs = Self.busyPendingInvocationIDs(in: try await store.snapshot().runs)
                    if !busyPendingIDs.isEmpty {
                        await onBusyPending(busyPendingIDs)
                    }
                    return reconciled.map { instance in
                        let isSplash = instance.readiness == .ready && observations.contains {
                            $0.matchesProcess(instance) && $0.readiness == .ready && $0.isStartupSplashSkeleton
                        }
                        return AgentRuntimeCatalog.SnapshotEntry(instance: instance, isStartupSplashSkeleton: isSplash)
                    }
                }
                do {
                    let result: [AgentRuntimeCatalog.SnapshotEntry]
                    do {
                        result = try await scanAndReconcile()
                    } catch let changed as AgentWorkflowCatalogChanged where changed.observedByPane.isEmpty {
                        // A first receipt can bind the conversation while scanning.
                        // Retry once from the confirmed identity; never patch readiness.
                        result = try await scanAndReconcile()
                    }
                    await self?.clearRefreshing(generation: generation)
                    return result
                } catch {
                    await self?.clearRefreshing(generation: generation)
                    throw error
                }
            }
            refreshing = (generation, task)
            return try await task.value
        }
    }

    private func clearRefreshing(generation: UInt64) {
        if refreshing?.generation == generation {
            refreshing = nil
        }
    }

    package func save(
        _ definition: AgentWorkflowDefinition,
        expectedRevision: Int?,
        clearWorkingDirectory: Bool? = nil
    ) async throws -> AgentWorkflowDefinition {
        try await store.saveDefinition(
            definition,
            expectedRevision: expectedRevision,
            clearWorkingDirectory: clearWorkingDirectory
        )
    }

    package func deleteDefinition(id: UUID, expectedRevision: Int) async throws {
        try await store.deleteDefinition(id: id, expectedRevision: expectedRevision)
    }

    package func start(
        definitionID: UUID, expectedRevision: Int, requestID: UUID, authorizationExpiresAt: Date,
        initialInput: AgentWorkflowInput? = nil, roleBindings: [UUID: AgentWorkflowTarget]? = nil,
        roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]? = nil,
        expectedInstances: [UUID: AgentWorkflowInstance]? = nil, retain: Bool = false,
        notifyOnAgentCompletion: Bool? = nil, additionalAttachmentIDs: [UUID]? = nil,
        allowDirectoryMismatch: Bool? = nil, confirmedDirectoryFingerprint: String? = nil,
        forbiddenAutoCreateDirectory: String? = nil,
        presetOptions: AgentWorkflowPresetOptions? = nil,
        startRoomID: UUID? = nil
    ) async throws -> AgentWorkflowRun {
        // #8a: Coalesce concurrent retries sharing `requestID` so an earlier timed-out attempt
        // cannot roll back the remote reservation of a concurrently succeeding retry.
        if let inFlight = inFlightStarts[requestID] {
            _ = try await inFlight.value
            if
                let existing = try await store.snapshot().existingStart(
                    requestID, definitionID: definitionID, revision: expectedRevision,
                    initialInput: initialInput, roleBindings: roleBindings, roleLaunchSpecs: roleLaunchSpecs,
                    expectedInstances: expectedInstances,
                    notifyOnAgentCompletion: notifyOnAgentCompletion,
                    additionalAttachmentIDs: additionalAttachmentIDs,
                    allowDirectoryMismatch: allowDirectoryMismatch,
                    confirmedDirectoryFingerprint: confirmedDirectoryFingerprint,
                    presetOptions: presetOptions,
                    startRoomID: startRoomID
                ) {
                return existing
            }
        }
        let task = Task<AgentWorkflowRun, Error> {
            try await self.performStart(
                definitionID: definitionID,
                expectedRevision: expectedRevision,
                requestID: requestID,
                authorizationExpiresAt: authorizationExpiresAt,
                initialInput: initialInput,
                roleBindings: roleBindings,
                roleLaunchSpecs: roleLaunchSpecs,
                expectedInstances: expectedInstances,
                retain: retain,
                notifyOnAgentCompletion: notifyOnAgentCompletion,
                additionalAttachmentIDs: additionalAttachmentIDs,
                allowDirectoryMismatch: allowDirectoryMismatch,
                confirmedDirectoryFingerprint: confirmedDirectoryFingerprint,
                forbiddenAutoCreateDirectory: forbiddenAutoCreateDirectory,
                presetOptions: presetOptions,
                startRoomID: startRoomID
            )
        }
        inFlightStarts[requestID] = task
        defer {
            inFlightStarts.removeValue(forKey: requestID)
        }
        return try await task.value
    }

    private func performStart(
        definitionID: UUID, expectedRevision: Int, requestID: UUID, authorizationExpiresAt: Date,
        initialInput: AgentWorkflowInput? = nil, roleBindings: [UUID: AgentWorkflowTarget]? = nil,
        roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]? = nil,
        expectedInstances: [UUID: AgentWorkflowInstance]? = nil, retain: Bool = false,
        notifyOnAgentCompletion: Bool? = nil, additionalAttachmentIDs: [UUID]? = nil,
        allowDirectoryMismatch: Bool? = nil, confirmedDirectoryFingerprint: String? = nil,
        forbiddenAutoCreateDirectory: String? = nil,
        presetOptions: AgentWorkflowPresetOptions? = nil,
        startRoomID: UUID? = nil
    ) async throws -> AgentWorkflowRun {
        // #8a/#8b: Wait for any already-dispatched remote release RPC for the same `requestID`
        // to finish before attempting a retry `reserve`, preventing on-wire release overtaking.
        while let releasing = inFlightRemoteReleases[requestID] {
            await releasing.task.value
        }
        // A retry after a lost reply must return the original run even when the
        // Agent is now busy, the template changed, or a new scan is unavailable.
        if
            let existing = try await store.snapshot().existingStart(
                requestID, definitionID: definitionID, revision: expectedRevision,
                initialInput: initialInput, roleBindings: roleBindings, roleLaunchSpecs: roleLaunchSpecs,
                expectedInstances: expectedInstances,
                notifyOnAgentCompletion: notifyOnAgentCompletion,
                additionalAttachmentIDs: additionalAttachmentIDs,
                allowDirectoryMismatch: allowDirectoryMismatch,
                confirmedDirectoryFingerprint: confirmedDirectoryFingerprint,
                presetOptions: presetOptions,
                startRoomID: startRoomID
            ) {
            return existing
        }
        guard startRoomID != nil else {
            throw AgentWorkflowStartRejection("Choose a Room before starting this workflow.")
        }
        // Run attachment and known-owner preflight BEFORE the final authoritative
        // directory snapshot so directory changes during slow preflight cannot bypass
        // confirmation or pin stale directories (R1).
        let attachments = try await store.definitionAttachments(
            id: definitionID,
            revision: expectedRevision,
            initialInput: initialInput,
            additionalAttachmentIDs: additionalAttachmentIDs,
            presetOptions: presetOptions,
            startRoomID: startRoomID
        )
        try await attachmentReader.validate(attachments)
        let preSnapshot = try await store.snapshot()
        var checkedOwnerIDs: Set<AgentID> = []
        var autoCreateCapabilities: [UUID: AgentWorkflowCapabilities] = [:]
        var hasRoles = false
        var roomIDForStart: UUID?
        var homeDirectoriesByHostID: [UUID: String] = [:]
        if let localHome = hostHomeDirectory() {
            homeDirectoriesByHostID[store.hostID] = localHome
        }
        let resolvedPre = try preSnapshot.resolvedStartDefinition(
            id: definitionID,
            expectedRevision: expectedRevision,
            presetOptions: presetOptions,
            startRoomID: startRoomID
        )
        roomIDForStart = resolvedPre.normalizedStartRoomID
        let preDefinition = try resolvedPre.definition.applyingRoleOverrides(
            bindings: roleBindings,
            launchSpecs: roleLaunchSpecs,
            allowsCrossHost: true
        )
        hasRoles = !preDefinition.agentInstanceIDs.isEmpty
        for participant in preDefinition.agents where preDefinition.agentInstanceIDs.contains(participant.id) {
            guard preDefinition.agentLaunchSpecs?[participant.id] == nil else { continue }
            if let target = preDefinition.agentTargets?[participant.id], target.hostID == store.hostID {
                try await checkInputOwner(target.agentID)
                checkedOwnerIDs.insert(target.agentID)
            }
        }
        if preDefinition.agentLaunchSpecs?.isEmpty == false {
            if hasRoles {
                _ = try await refreshInstancesCatalog(forceFresh: true)
            }
            let autoCreateSnapshot = try await store.snapshot()
            autoCreateCapabilities = try await validateAutoCreateRoles(preDefinition, autoCreateSnapshot.instances)
        }
        var needsRoomDirs = false
        var remoteAgentIDsByHost: [UUID: [AgentID]] = [:]
        var participatingRemoteHosts: Set<UUID> = []
        var roomMembersToVerify: [WorkspaceRoomMember] = []
        var remoteSessionDirectories: [AgentWorkflowSessionReference: String] = [:]
        if hasRoles {
            _ = try await refreshInstancesCatalog(forceFresh: true)
            // Refresh participating remote Hosts for cross-Host Room workflows BEFORE membership & reservation.
            if let roomID = roomIDForStart {
                let midSnapshot = try await store.snapshot()
                if let resolved = try? midSnapshot.resolvedStartDefinition(
                    id: definitionID,
                    expectedRevision: expectedRevision,
                    presetOptions: presetOptions,
                    startRoomID: startRoomID
                ) {
                    let definition = try resolved.definition.applyingRoleOverrides(
                        bindings: roleBindings,
                        launchSpecs: roleLaunchSpecs,
                        allowsCrossHost: true
                    )
                    let remoteHostIDs = Self.participatingRemoteHostIDs(in: definition, localHostID: store.hostID)
                    participatingRemoteHosts.formUnion(remoteHostIDs)
                    if !remoteHostIDs.isEmpty {
                        guard let remotePeerClient else {
                            throw AgentWorkflowStartRejection("Cross-Host Room workflow execution is unavailable on this Coordinator Host.")
                        }
                        if let reentryNodeID = definition.loopReentrySourceNodeID,
                           let qaRoleID = definition.nodes.first(where: { $0.id == reentryNodeID })?.agentInstanceID {
                            let qaHostID: UUID? = if let spec = definition.agentLaunchSpecs?[qaRoleID] {
                                spec.hostID ?? store.hostID
                            } else if let target = definition.agentTargets?[qaRoleID] {
                                target.hostID
                            } else {
                                nil
                            }
                            if let qaHostID, qaHostID != store.hostID {
                                do {
                                    try await remotePeerClient.validateAcceptanceSupport(qaHostID)
                                } catch is CancellationError {
                                    throw CancellationError()
                                } catch let rejection as AgentWorkflowStartRejection {
                                    throw rejection
                                } catch {
                                    throw AgentWorkflowStartRejection(error.localizedDescription)
                                }
                            }
                        }
                        for remoteHostID in remoteHostIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                            let response: RemoteWorkflowResponse
                            do {
                                response = try await remotePeerClient.catalog(remoteHostID, roomID, nil)
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch let rejection as AgentWorkflowStartRejection {
                                throw rejection
                            } catch {
                                throw AgentWorkflowStartRejection(error.localizedDescription)
                            }
                            _ = try await store.reconcileRemote(
                                hostID: remoteHostID,
                                roomID: roomID,
                                instances: response.instances ?? [],
                                homeDirectory: response.homeDirectory
                            )
                            if let home = response.homeDirectory, !home.isEmpty {
                                homeDirectoriesByHostID[remoteHostID] = home
                            }
                            // #6a: Merge remote Room default directories so cross-Host `.existingRoom`
                            // auto-create with empty directory override resolves its target directory.
                            for session in response.launchCatalog?.sessions ?? [] {
                                let ref = AgentWorkflowSessionReference(session.identity)
                                if remoteSessionDirectories[ref] == nil {
                                    remoteSessionDirectories[ref] = session.directory
                                }
                            }
                        }
                    }
                }
            }
            let postSnapshot = try await store.snapshot()
            var checkedLegacyOwner = false
            if let resolved = try? postSnapshot.resolvedStartDefinition(
                id: definitionID,
                expectedRevision: expectedRevision,
                presetOptions: presetOptions,
                startRoomID: startRoomID
            ) {
                let definition = try resolved.definition.applyingRoleOverrides(
                    bindings: roleBindings,
                    launchSpecs: roleLaunchSpecs,
                    allowsCrossHost: true
                )
                needsRoomDirs = Self.needsRoomSessionDirectories(definition)
                participatingRemoteHosts.formUnion(Self.participatingRemoteHostIDs(in: definition, localHostID: store.hostID))
                let catalogPool = !participatingRemoteHosts.isEmpty ? postSnapshot.allInstances : postSnapshot.instances
                var localAgentIDs: Set<AgentID> = []
                for participant in definition.agents where definition.agentInstanceIDs.contains(participant.id) {
                    if let spec = definition.agentLaunchSpecs?[participant.id] {
                        if spec.effectiveMode == .fork,
                           case let .agent(forkTarget) = spec.forkSource {
                            roomMembersToVerify.append(
                                WorkspaceRoomMember(hostID: forkTarget.hostID, paneID: forkTarget.agentID.paneID)
                            )
                        }
                        continue
                    }
                    if let instance = definition.instance(for: participant.id, in: catalogPool) {
                        if instance.hostID == store.hostID {
                            localAgentIDs.insert(instance.agentID)
                            if checkedOwnerIDs.insert(instance.agentID).inserted {
                                try await checkInputOwner(instance.agentID)
                                checkedLegacyOwner = true
                            }
                        } else {
                            remoteAgentIDsByHost[instance.hostID, default: []].append(instance.agentID)
                        }
                        roomMembersToVerify.append(
                            WorkspaceRoomMember(hostID: instance.hostID, paneID: instance.workspacePane.paneID)
                        )
                    } else if let target = definition.agentTargets?[participant.id] {
                        roomMembersToVerify.append(
                            WorkspaceRoomMember(hostID: target.hostID, paneID: target.agentID.paneID)
                        )
                    }
                }
                // Local workflows must never double-book an Agent currently reserved by a delegated cross-Host run.
                if let delegatedStore, !localAgentIDs.isEmpty {
                    if try await delegatedStore.conflictingReservation(for: localAgentIDs, excludingRunID: requestID, at: now()) != nil {
                        throw AgentWorkflowStartRejection("One or more local Agents are currently reserved by an active cross-Host Room workflow.")
                    }
                }
            }
            if checkedLegacyOwner {
                _ = try await refreshInstancesCatalog(forceFresh: true)
            }
        }
        // D1/D6 Room membership verification:
        // - Cross-Host runs require fresh authoritative Relay/Primary verification (rejects offline cache).
        // - Single-Host local runs verify against the local/cached Room snapshot (offline read-only cache
        //   permits existing confirmed members while still rejecting ungrouped Agents).
        var resolvedRoomName: String?
        if let roomID = roomIDForStart {
            let isCrossHostStart = !participatingRemoteHosts.isEmpty || !remoteAgentIDsByHost.isEmpty
            if isCrossHostStart {
                if let verifyRoomMembership {
                    do {
                        try await verifyRoomMembership(roomID, roomMembersToVerify)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let rejection as AgentWorkflowStartRejection {
                        throw rejection
                    } catch {
                        throw AgentWorkflowStartRejection(error.localizedDescription)
                    }
                    resolvedRoomName = await roomDisplayName?(roomID)
                } else {
                    throw AgentWorkflowStartRejection("Authoritative Room membership verification is unavailable on this Coordinator Host.")
                }
            } else if let verifyLocalRoomMembership {
                do {
                    resolvedRoomName = try await verifyLocalRoomMembership(roomID, roomMembersToVerify)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let rejection as AgentWorkflowStartRejection {
                    throw rejection
                } catch {
                    throw AgentWorkflowStartRejection(error.localizedDescription)
                }
            } else if let verifyRoomMembership {
                do {
                    try await verifyRoomMembership(roomID, roomMembersToVerify)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let rejection as AgentWorkflowStartRejection {
                    throw rejection
                } catch {
                    throw AgentWorkflowStartRejection(error.localizedDescription)
                }
                resolvedRoomName = await roomDisplayName?(roomID)
            } else {
                resolvedRoomName = await roomDisplayName?(roomID)
            }
        }
        let currentPaneSnapshot: AgentWorkflowLivePaneSnapshot = if needsRoomDirs {
            try await livePaneSnapshot()
        } else {
            .init()
        }
        var mergedSessionDirectories = currentPaneSnapshot.sessionDirectories
        for (ref, dir) in remoteSessionDirectories where mergedSessionDirectories[ref] == nil {
            mergedSessionDirectories[ref] = dir
        }
        // Atomically reserve ALL participating remote Hosts BEFORE creating the Coordinator Run.
        // Roll back every attempted reservation (including lost-reply / disconnect failures #8a)
        // if any remote reservation or local `store.start` fails.
        var attemptedRemoteHosts: [UUID] = []
        if let roomID = roomIDForStart, !remoteAgentIDsByHost.isEmpty {
            guard let remotePeerClient else {
                throw AgentWorkflowStartRejection("Cross-Host Room workflow execution is unavailable on this Coordinator Host.")
            }
            do {
                for remoteHostID in remoteAgentIDsByHost.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                    let agentIDs = remoteAgentIDsByHost[remoteHostID] ?? []
                    guard !agentIDs.isEmpty else { continue }
                    attemptedRemoteHosts.append(remoteHostID)
                    try await remotePeerClient.reserve(
                        remoteHostID,
                        roomID,
                        requestID,
                        agentIDs,
                        authorizationExpiresAt
                    )
                }
            } catch is CancellationError {
                await rollbackUncommittedStartReservations(runID: requestID, hosts: attemptedRemoteHosts)
                throw CancellationError()
            } catch let rejection as AgentWorkflowStartRejection {
                await rollbackUncommittedStartReservations(runID: requestID, hosts: attemptedRemoteHosts)
                throw rejection
            } catch {
                await rollbackUncommittedStartReservations(runID: requestID, hosts: attemptedRemoteHosts)
                throw AgentWorkflowStartRejection(error.localizedDescription)
            }
        }
        let run: AgentWorkflowRun
        do {
            run = try await store.start(
                definitionID: definitionID, expectedRevision: expectedRevision,
                requestID: requestID, now: now(), authorizationExpiresAt: authorizationExpiresAt, initialInput: initialInput,
                roleBindings: roleBindings, roleLaunchSpecs: roleLaunchSpecs,
                expectedInstances: expectedInstances, autoCreateCapabilities: autoCreateCapabilities,
                retain: retain,
                notifyOnAgentCompletion: notifyOnAgentCompletion,
                additionalAttachmentIDs: additionalAttachmentIDs,
                sessionDirectories: mergedSessionDirectories,
                livePaneDirectories: currentPaneSnapshot.paneDirectories,
                hostHomeDirectory: hostHomeDirectory(),
                homeDirectoriesByHostID: homeDirectoriesByHostID,
                allowDirectoryMismatch: allowDirectoryMismatch,
                confirmedDirectoryFingerprint: confirmedDirectoryFingerprint,
                forbiddenAutoCreateDirectory: forbiddenAutoCreateDirectory,
                presetOptions: presetOptions,
                startRoomID: startRoomID,
                startRoomName: resolvedRoomName
            )
        } catch {
            if remotePeerClient != nil {
                await rollbackUncommittedStartReservations(runID: requestID, hosts: attemptedRemoteHosts)
            }
            throw error
        }
        let clearedHosts = (pendingRemoteReleases.removeValue(forKey: run.id) ?? []).union(attemptedRemoteHosts)
        for hostID in clearedHosts {
            try? await store.clearPendingRemoteRelease(runID: run.id, hostID: hostID)
        }
        await schedule(run.id)
        return run
    }

    private static func participatingRemoteHostIDs(
        in definition: AgentWorkflowDefinition,
        localHostID: UUID
    ) -> Set<UUID> {
        var hosts: Set<UUID> = []
        for roleID in definition.agentInstanceIDs {
            if let target = definition.agentTargets?[roleID], target.hostID != localHostID {
                hosts.insert(target.hostID)
            }
            if let spec = definition.agentLaunchSpecs?[roleID] {
                if let specHostID = spec.hostID, specHostID != localHostID {
                    hosts.insert(specHostID)
                }
                if spec.effectiveMode == .fork,
                   case let .agent(forkTarget) = spec.forkSource,
                   forkTarget.hostID != localHostID {
                    hosts.insert(forkTarget.hostID)
                }
            }
        }
        return hosts
    }

    @discardableResult
    private func commitFailRestartRecovery(
        run: AgentWorkflowRun,
        reason: String,
        suppressAutomaticRetry: Bool,
        latchDecision: Bool = true
    ) async -> Bool {
        let persisted = try? await store.failRestartRecovery(
            runID: run.id,
            expectedRevision: run.revision,
            expectedControlRevision: run.controlRevision,
            reason: reason,
            suppressAutomaticRetry: suppressAutomaticRetry
        )
        if persisted != nil {
            restartRecoveryGraceDeadlines.removeValue(forKey: run.id)
            pendingFailedRestartRecovery.removeValue(forKey: run.id)
            return true
        }
        if let latest = try? await store.snapshot().runs.first(where: { $0.id == run.id }),
           !(latest.status == .paused && latest.restartRecoveryPending == true) {
            restartRecoveryGraceDeadlines.removeValue(forKey: run.id)
            pendingFailedRestartRecovery.removeValue(forKey: run.id)
            return true
        }
        if latchDecision {
            pendingFailedRestartRecovery[run.id] = (reason, suppressAutomaticRetry)
        }
        return false
    }

    private func expireRestartRecoveryGraceIfNeeded(
        in runs: [AgentWorkflowRun],
        at timestamp: Date,
        reason: String
    ) async throws {
        let pendingRuns = runs.filter { $0.status == .paused && $0.restartRecoveryPending == true }
        let pendingIDs = Set(pendingRuns.map(\.id))
        restartRecoveryGraceDeadlines = restartRecoveryGraceDeadlines.filter { pendingIDs.contains($0.key) }
        pendingFailedRestartRecovery = pendingFailedRestartRecovery.filter { pendingIDs.contains($0.key) }
        for run in pendingRuns {
            let deadline = restartRecoveryGraceDeadlines[run.id] ?? timestamp.addingTimeInterval(startupGraceWindow)
            restartRecoveryGraceDeadlines[run.id] = deadline
            guard timestamp >= deadline else { continue }
            _ = await commitFailRestartRecovery(
                run: run,
                reason: reason,
                suppressAutomaticRetry: false
            )
        }
    }

    private func recoverRestartedRuns(
        at timestamp: Date,
        instances: [AgentWorkflowInstance]
    ) async throws {
        let initialArchive = try await store.snapshot()
        let pendingRuns = initialArchive.runs.filter { $0.status == .paused && $0.restartRecoveryPending == true }
        let pendingIDs = Set(pendingRuns.map(\.id))
        restartRecoveryGraceDeadlines = restartRecoveryGraceDeadlines.filter { pendingIDs.contains($0.key) }
        pendingFailedRestartRecovery = pendingFailedRestartRecovery.filter { pendingIDs.contains($0.key) }
        for candidate in pendingRuns {
            guard recoveringRestartRuns.insert(candidate.id).inserted else { continue }
            defer { recoveringRestartRuns.remove(candidate.id) }
            try Task.checkCancellation()

            let deadline = restartRecoveryGraceDeadlines[candidate.id] ?? timestamp.addingTimeInterval(startupGraceWindow)
            restartRecoveryGraceDeadlines[candidate.id] = deadline
            let graceExpired = timestamp >= deadline

            var archive = try await store.snapshot()
            guard
                var run = archive.runs.first(where: { $0.id == candidate.id }),
                run.status == .paused,
                run.restartRecoveryPending == true else {
                restartRecoveryGraceDeadlines.removeValue(forKey: candidate.id)
                pendingFailedRestartRecovery.removeValue(forKey: candidate.id)
                continue
            }

            // R7: If a prior fail-closed / grace-expiry commit failed to persist (disk error or
            // revision conflict), preserve that decision and retry persisting pause before any recovery.
            if let latched = pendingFailedRestartRecovery[run.id] {
                _ = await commitFailRestartRecovery(
                    run: run,
                    reason: latched.reason,
                    suppressAutomaticRetry: latched.suppressRetry
                )
                continue
            }

            // Immediate fail-closed checks that never benefit from waiting out startup grace.
            if run.authorizationExpiresAt <= timestamp {
                _ = await commitFailRestartRecovery(
                    run: run,
                    reason: "Workflow authorization expired. No further tasks will be sent.",
                    suppressAutomaticRetry: false
                )
                continue
            }
            if run.pendingApproval != nil {
                _ = await commitFailRestartRecovery(
                    run: run,
                    reason: "Waiting for human approval.",
                    suppressAutomaticRetry: true
                )
                continue
            }
            if let blockedReason = run.provisionedRoles?.values.compactMap(\.forkCopyBlockedReason).first {
                _ = await commitFailRestartRecovery(
                    run: run,
                    reason: blockedReason,
                    suppressAutomaticRetry: true
                )
                continue
            }

            // R10: Require the plugin ingress socket to be listening before opening recovery/dispatch.
            if !(await isIngressReady()) {
                if graceExpired {
                    _ = await commitFailRestartRecovery(
                        run: run,
                        reason: "Host restarted, but the plugin ingress socket did not start during startup recovery. Restart CtrlX or continue manually; nothing was sent.",
                        suppressAutomaticRetry: false
                    )
                }
                continue
            }

            // Step A (D4): Explicit remote Participant reconciliation before opening scheduling.
            if run.effectiveRoomID != nil, run.isCrossHost {
                let remoteStatus: RemoteRunReconciliationStatus
                do {
                    remoteStatus = try await reconcileRemoteRun(run, at: timestamp, scheduleOnActive: false)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if graceExpired {
                        _ = await commitFailRestartRecovery(
                            run: run,
                            reason: "Remote reconciliation failed during Host startup recovery: \(error.localizedDescription)",
                            suppressAutomaticRetry: false
                        )
                    }
                    continue
                }
                archive = try await store.snapshot()
                guard
                    let refreshedRun = archive.runs.first(where: { $0.id == run.id }),
                    refreshedRun.status == .paused,
                    refreshedRun.restartRecoveryPending == true else {
                    restartRecoveryGraceDeadlines.removeValue(forKey: run.id)
                    pendingFailedRestartRecovery.removeValue(forKey: run.id)
                    continue
                }
                run = refreshedRun
                switch remoteStatus {
                case .ready:
                    break
                case let .unrecoverable(reason):
                    _ = await commitFailRestartRecovery(
                        run: run,
                        reason: reason,
                        suppressAutomaticRetry: true
                    )
                    continue
                case let .waitingForReconnect(reason):
                    if graceExpired {
                        _ = await commitFailRestartRecovery(
                            run: run,
                            reason: "\(reason) Verify remote Agents before continuing; nothing was resent.",
                            suppressAutomaticRetry: false
                        )
                    }
                    continue
                }
            }

            // Step B (D2 + R8): Settle any completed / failed / interrupted local turns via native transcript recovery
            // BEFORE checking residual pendingFailure so persisted `.failed` receipts enter the normal retry policy.
            let hadLocalActiveWork = archive.pendingFailure(in: run) != nil || run.invocations.contains { call in
                call.round == run.round
                    && [.writing, .awaitingAcceptance, .uncertain, .running].contains(call.status)
                    && run.instance(for: call)?.hostID == store.hostID
            }
            if hadLocalActiveWork {
                do {
                    _ = try await recoverResults(run)
                } catch is CancellationError {
                    throw CancellationError()
                } catch is AgentWorkflowInspectionUnavailable {
                    if graceExpired {
                        _ = await commitFailRestartRecovery(
                            run: run,
                            reason: "Host restarted, and Agent inspection remained unavailable during startup recovery. Check the Agent before continuing; nothing was resent.",
                            suppressAutomaticRetry: false
                        )
                    }
                    continue
                } catch {
                    let latestArchive = try await store.snapshot()
                    let latestRun = latestArchive.runs.first(where: { $0.id == run.id }) ?? run
                    let waitingForLocalDiscovery = !graceExpired && latestRun.invocations.contains { call in
                        guard
                            call.round == latestRun.round,
                            [.uncertain, .awaitingAcceptance, .running].contains(call.status),
                            let bound = latestRun.instance(for: call),
                            bound.hostID == store.hostID else { return false }
                        let alive = !(backgroundRecovery?.originalProcessHasExited(bound) ?? true)
                        return alive && !latestArchive.instances.contains(where: { $0.agentID == bound.agentID })
                    }
                    if waitingForLocalDiscovery {
                        continue
                    }
                    _ = await commitFailRestartRecovery(
                        run: latestRun,
                        reason: error.localizedDescription,
                        suppressAutomaticRetry: true
                    )
                    continue
                }
                archive = try await store.snapshot()
                guard
                    let postRecoverRun = archive.runs.first(where: { $0.id == run.id }),
                    postRecoverRun.status == .paused,
                    postRecoverRun.restartRecoveryPending == true else {
                    restartRecoveryGraceDeadlines.removeValue(forKey: run.id)
                    pendingFailedRestartRecovery.removeValue(forKey: run.id)
                    continue
                }
                run = postRecoverRun
                // R7: Isolate per-run synchronizeEvents errors so one run's pending receipt
                // verification never aborts recovery of sibling runs or downstream monitoring.
                var syncFailed = false
                for call in run.invocations where call.round == run.round
                    && [.running, .uncertain, .awaitingAcceptance].contains(call.status)
                    && run.instance(for: call)?.hostID == store.hostID {
                    do {
                        try await synchronizeEvents(call.id)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if graceExpired {
                            _ = await commitFailRestartRecovery(
                                run: run,
                                reason: error.localizedDescription,
                                suppressAutomaticRetry: true
                            )
                        }
                        syncFailed = true
                        break
                    }
                }
                if syncFailed {
                    continue
                }
                archive = try await store.snapshot()
                guard
                    let syncedRun = archive.runs.first(where: { $0.id == run.id }),
                    syncedRun.status == .paused,
                    syncedRun.restartRecoveryPending == true else {
                    restartRecoveryGraceDeadlines.removeValue(forKey: run.id)
                    pendingFailedRestartRecovery.removeValue(forKey: run.id)
                    continue
                }
                run = syncedRun
            }

            if let failure = archive.pendingFailure(in: run) {
                _ = await commitFailRestartRecovery(
                    run: run,
                    reason: failure.text,
                    suppressAutomaticRetry: false
                )
                continue
            }

            // Step C (D2 + D3 + Supplemental Ruling #1): All-or-nothing verification of every
            // active call, approved pre-write action, and pending automatic retry.
            var resumedBackground: [UUID: AgentWorkflowStore.ResumedBackgroundMonitoring] = [:]
            var resumedLiveTurns: [UUID: AgentWorkflowStore.ResumedLiveTurnMonitoring] = [:]
            var reconstructedPendingRetries: [UUID: AgentWorkflowStore.ReconstructedPendingRetry] = [:]
            var transientWaitReason: String?
            var fatalPause: (reason: String, suppressRetry: Bool)?

            let latestByNode: [UUID: AgentWorkflowInvocation] = run.invocations.reduce(into: [:]) { acc, call in
                guard call.round == run.round else { return }
                acc[call.nodeID] = call
            }
            if let failedCall = latestByNode.values.first(where: { $0.status == .failed }) {
                fatalPause = (failedCall.issue ?? "A step failed during Host restart recovery.", false)
            }

            if fatalPause == nil {
                let unfinished = run.invocations.filter {
                    $0.round == run.round && [.writing, .awaitingAcceptance, .uncertain, .running].contains($0.status)
                }
                for call in unfinished {
                    guard let bound = run.instance(for: call) else {
                        fatalPause = ("Missing Agent binding after Host restart. Verify the workflow before continuing.", true)
                        break
                    }
                    if bound.hostID != store.hostID {
                        guard call.status == .running else {
                            fatalPause = (call.issue ?? "\(bound.displayName): Remote step could not be verified after Host restart. Nothing was resent.", true)
                            break
                        }
                        let remoteCatalog = archive.remoteInstancesByHost?[bound.hostID] ?? []
                        if let liveRemote = remoteCatalog.first(where: { $0.agentID == bound.agentID }) {
                            guard liveRemote.matchesBinding(bound), liveRemote.capabilityIssue == nil else {
                                fatalPause = ("\(bound.displayName): Remote Agent process or conversation changed during Host restart. Inspect its terminal before continuing; nothing was resent.", true)
                                break
                            }
                        } else {
                            transientWaitReason = transientWaitReason ?? "Waiting for remote Agent \(bound.displayName) to appear on Participant Host after restart."
                        }
                        continue
                    }
                    if call.interruptedTurnID != nil, call.interruptionContinued != true {
                        fatalPause = (call.issue ?? "\(bound.displayName) was interrupted and requires human review before continuing.", true)
                        break
                    }
                    if let backgroundRecovery {
                        switch await backgroundRecovery.verifyRestartRecoveryCall(for: call, in: run, archive: archive) {
                        case let .background(proof):
                            resumedBackground[call.id] = proof
                        case let .liveTurn(proof):
                            resumedLiveTurns[call.id] = proof
                        case let .transientUnavailable(reason):
                            transientWaitReason = transientWaitReason ?? reason
                        case let .mustPause(reason):
                            fatalPause = (reason, true)
                        }
                    } else {
                        let isMultiTurnRunning = call.status == .running
                            && run.isMultiTurnStep(for: call)
                            && call.stepTurn?.completionRequested != true
                        if isMultiTurnRunning, instances.contains(where: { $0.matchesBinding(bound) && $0.capabilityIssue == nil }) {
                            continue
                        }
                        fatalPause = (call.issue ?? "Host restarted. Verify the native turn before continuing; do not resend.", true)
                    }
                    if fatalPause != nil {
                        break
                    }
                }
            }

            // Supplemental Ruling #1: Approved action with zero writes started before restart.
            if fatalPause == nil {
                let pool = run.isCrossHost ? archive.allInstances : archive.instances
                for nodeID in run.activeNodeIDs where run.definition.requiresApproval(nodeID) {
                    let latest = latestByNode[nodeID]
                    guard latest == nil || latest?.status == .pending else { continue }
                    guard let request = run.approvalRequest(for: nodeID), let approval = request.approval, approval.approved == true else {
                        continue
                    }
                    guard timestamp < approval.expiresAt, timestamp < run.authorizationExpiresAt else {
                        fatalPause = ("The approved action expired during Host restart. Review a fresh proposal in a new run.", true)
                        break
                    }
                    guard let candidateLive = pool.first(where: { approval.matches($0) }) else {
                        let isLocal = approval.target.hostID == store.hostID
                        let hasOtherOnAgent = pool.contains { $0.agentID == approval.target.agentID }
                        let exited = isLocal && (backgroundRecovery?.originalProcessHasExited(approval.target) ?? false)
                        if !graceExpired, !hasOtherOnAgent, !exited {
                            transientWaitReason = transientWaitReason ?? "Waiting for approved target \(approval.target.displayName) after Host restart."
                            continue
                        }
                        fatalPause = ("The approved target Agent, directory, or conversation changed during Host restart. Nothing was sent.", true)
                        break
                    }
                    var verifiedLive = candidateLive
                    if verifiedLive.hostID == store.hostID, let backgroundRecovery {
                        do {
                            verifiedLive = try await backgroundRecovery.liveActiveSession(candidateLive)
                        } catch is AgentWorkflowInspectionUnavailable {
                            transientWaitReason = transientWaitReason ?? "Waiting for approved target \(approval.target.displayName) inspection after Host restart."
                            continue
                        } catch {
                            fatalPause = (error.localizedDescription, true)
                            break
                        }
                    }
                    guard approval.matches(verifiedLive), verifiedLive.capabilityIssue == nil else {
                        fatalPause = ("The approved target Agent, directory, or conversation changed during Host restart. Nothing was sent.", true)
                        break
                    }
                    if let pendingCall = latest {
                        do {
                            try run.validateApprovedAction(pendingCall, instance: verifiedLive, now: timestamp)
                        } catch {
                            fatalPause = (error.localizedDescription, true)
                            break
                        }
                    }
                    do {
                        let verifyRemote: (@Sendable (UUID, UUID, String, String) async throws -> Void)? = if let remotePeerClient {
                            { hostID, roomID, directory, manifest in
                                try await remotePeerClient.verifyCandidate(hostID, roomID, directory, manifest)
                            }
                        } else {
                            nil
                        }
                        try await run.verifyCandidate(for: request, verifyRemote: verifyRemote)
                    } catch {
                        if approval.target.hostID != store.hostID,
                           AgentWorkflowResultRecovery.isTransientRemoteVerificationError(error) {
                            transientWaitReason = transientWaitReason ?? error.localizedDescription
                            continue
                        }
                        fatalPause = (error.localizedDescription, true)
                        break
                    }
                }
            }

            // D3: Reconstruct verified input authority for `.pending` automatic retries across restart.
            if fatalPause == nil, let pendingRetrySources = run.pendingAutomaticRetrySources, !pendingRetrySources.isEmpty {
                switch await reconstructPendingRetrySources(in: run, archive: archive) {
                case let .ready(rebuilt):
                    reconstructedPendingRetries = rebuilt
                case let .deferred(reason):
                    transientWaitReason = transientWaitReason ?? reason
                case let .manualContinuation(reason):
                    fatalPause = (reason, true)
                case let .blocked(reason):
                    fatalPause = (reason, true)
                }
            }

            if let fatal = fatalPause {
                _ = await commitFailRestartRecovery(
                    run: run,
                    reason: fatal.reason,
                    suppressAutomaticRetry: fatal.suppressRetry
                )
                continue
            }
            if let waitReason = transientWaitReason {
                if graceExpired {
                    _ = await commitFailRestartRecovery(
                        run: run,
                        reason: "\(waitReason) Verify the Agent before continuing; nothing was resent.",
                        suppressAutomaticRetry: false
                    )
                }
                continue
            }

            // Step D: Atomic commit-boundary recovery, passive monitoring re-attach (zero resumeStep), and schedule.
            let finalResumedBackground = resumedBackground
            let finalResumedLiveTurns = resumedLiveTurns
            let finalReconstructedPendingRetries = reconstructedPendingRetries
            let processHasExited: @Sendable (AgentWorkflowInstance) -> Bool = if let backgroundRecovery {
                backgroundRecovery.originalProcessHasExited
            } else {
                { _ in false }
            }
            let cachedHomes = await store.cachedHomeDirectories()
            let recoveryLocalHome = hostHomeDirectory() ?? cachedHomes.local
            var recoverySessionDirectories: [AgentWorkflowSessionReference: String] = [:]
            if Self.needsRoomSessionDirectories(run.definition), let snap = try? await livePaneSnapshot() {
                recoverySessionDirectories = snap.sessionDirectories
            }
            let recoveredRun: AgentWorkflowRun
            do {
                recoveredRun = try await store.completeRestartRecovery(
                    runID: run.id,
                    expectedRevision: run.revision,
                    expectedControlRevision: run.controlRevision,
                    now: now(),
                    resumedBackgroundMonitoring: finalResumedBackground,
                    resumedLiveTurnMonitoring: finalResumedLiveTurns,
                    reconstructedPendingRetries: finalReconstructedPendingRetries,
                    originalProcessHasExited: processHasExited,
                    hostHomeDirectory: recoveryLocalHome,
                    homeDirectoriesByHostID: cachedHomes.remote,
                    sessionDirectories: recoverySessionDirectories
                )
            } catch {
                let latestArchive = try? await store.snapshot()
                let latestRun = latestArchive?.runs.first(where: { $0.id == run.id })
                guard let latestRun, latestRun.status == .paused, latestRun.restartRecoveryPending == true else {
                    restartRecoveryGraceDeadlines.removeValue(forKey: run.id)
                    pendingFailedRestartRecovery.removeValue(forKey: run.id)
                    continue
                }
                let remoteIdentityChanged = latestRun.invocations.contains { call in
                    guard
                        call.round == latestRun.round,
                        call.status == .running,
                        let bound = latestRun.instance(for: call),
                        bound.hostID != store.hostID,
                        let liveRemote = latestArchive?.remoteInstancesByHost?[bound.hostID]?.first(where: { $0.agentID == bound.agentID }) else {
                        return false
                    }
                    return !liveRemote.matchesBinding(bound) || liveRemote.capabilityIssue != nil
                }
                if remoteIdentityChanged || graceExpired {
                    _ = await commitFailRestartRecovery(
                        run: latestRun,
                        reason: error.localizedDescription,
                        suppressAutomaticRetry: remoteIdentityChanged
                    )
                }
                continue
            }
            restartRecoveryGraceDeadlines.removeValue(forKey: run.id)
            pendingFailedRestartRecovery.removeValue(forKey: run.id)
            if recoveredRun.status.isTerminal {
                await handleRunCompleted(recoveredRun.id)
                continue
            }
            guard [.running, .finishing].contains(recoveredRun.status) else { continue }
            do {
                try await resumeMonitoring(recoveredRun)
            } catch {
                _ = try? await store.update(runID: recoveredRun.id) {
                    guard [.running, .finishing].contains($0.run.status), $0.run.controlRevision == recoveredRun.controlRevision else { return }
                    $0.pause(reason: "Could not resume Agent monitoring after Host restart: \(error.localizedDescription)")
                }
                continue
            }
            let currentAfterMonitor = try await store.snapshot().runs.first(where: { $0.id == recoveredRun.id }) ?? recoveredRun
            guard currentAfterMonitor.controlRevision == recoveredRun.controlRevision else { continue }
            await schedule(recoveredRun.id)
        }
    }

    private func involvedRemoteHostIDs(for run: AgentWorkflowRun) -> Set<UUID> {
        var hosts = Self.participatingRemoteHostIDs(in: run.definition, localHostID: store.hostID)
        for instance in run.instances where instance.hostID != store.hostID {
            hosts.insert(instance.hostID)
        }
        if let roles = run.provisionedRoles {
            for record in roles.values {
                let targetHost = record.hostID ?? run.definition.hostID
                if targetHost != store.hostID {
                    hosts.insert(targetHost)
                }
            }
        }
        return hosts
    }

    /// Reconciles remote Participant Host invocation snapshots back into the Coordinator
    /// ledger, polls remote catalogs for `.pending` remote steps waiting on readiness (#9),
    /// and retries pending remote reservation releases until confirmed (#8).
    package func reconcileRemoteRuns() async throws {
        guard remotePeerClient != nil else { return }
        let timestamp = now()
        await drainPendingRemoteReleases(at: timestamp)

        let archive = try await store.snapshot()
        for run in archive.runs where run.effectiveRoomID != nil && run.isCrossHost && !run.status.isTerminal && run.restartRecoveryPending != true {
            _ = try await reconcileRemoteRun(run, at: timestamp, scheduleOnActive: true)
        }
    }

    package func reconcileRemoteRun(
        _ initialRun: AgentWorkflowRun,
        at timestamp: Date,
        scheduleOnActive: Bool
    ) async throws -> RemoteRunReconciliationStatus {
        guard let roomID = initialRun.effectiveRoomID else { return .ready }
        let involvedRemoteHosts = involvedRemoteHostIDs(for: initialRun)
        guard !involvedRemoteHosts.isEmpty else { return .ready }
        guard let remotePeerClient else {
            return .unrecoverable("Cross-Host Room workflow peer client is unavailable on this Host.")
        }
        if let blocked = initialRun.provisionedRoles?.values.first(where: {
            ($0.hostID ?? initialRun.definition.hostID) != store.hostID && $0.forkCopyBlockedReason != nil
        })?.forkCopyBlockedReason {
            return .unrecoverable(blocked)
        }

        var waitingReason: String?
        let isRecovering = initialRun.restartRecoveryPending == true
        var refreshedRemoteHosts: Set<UUID> = []

        // #1/#9 + D4: Refresh remote catalogs for active `.pending` remote steps AND, during
        // restart recovery, for all involved remote Participant Hosts (including unbound auto-create roles).
        if initialRun.status == .running || initialRun.status == .finishing || isRecovering {
            var hostsToRefresh: Set<UUID> = []
            if isRecovering {
                hostsToRefresh = involvedRemoteHosts
            } else {
                for invocation in initialRun.invocations where invocation.round == initialRun.round && invocation.status == .pending {
                    guard
                        let bound = initialRun.instance(for: invocation),
                        bound.hostID != store.hostID else { continue }
                    let liveReadiness = initialRun.instances.first(where: { $0.agentID == bound.agentID })?.readiness ?? bound.readiness
                    guard liveReadiness == .unavailable || liveReadiness == .busy else { continue }
                    hostsToRefresh.insert(bound.hostID)
                }
            }
            var refreshedAny = false
            for remoteHostID in hostsToRefresh {
                do {
                    let catalogResp = try await remotePeerClient.catalog(remoteHostID, roomID, initialRun.id)
                    let scopedIDs = Set(initialRun.instances.filter { $0.hostID == remoteHostID }.map(\.agentID))
                    _ = try await store.reconcileRemote(
                        hostID: remoteHostID,
                        roomID: roomID,
                        instances: catalogResp.instances ?? [],
                        scopedAgentIDs: scopedIDs,
                        homeDirectory: catalogResp.homeDirectory
                    )
                    refreshedAny = true
                    refreshedRemoteHosts.insert(remoteHostID)
                } catch {
                    if isRecovering {
                        waitingReason = waitingReason ?? "Waiting for remote Participant Host to reconnect."
                    }
                }
            }
            if refreshedAny, scheduleOnActive {
                await schedule(initialRun.id)
            }
        }

        let postRefreshArchive = try await store.snapshot()
        guard let run = postRefreshArchive.runs.first(where: { $0.id == initialRun.id }), !run.status.isTerminal else {
            return .ready
        }
        let remoteCalls = run.invocations.filter { invocation in
            guard invocation.round == run.round else { return false }
            guard [.awaitingAcceptance, .running, .uncertain].contains(invocation.status) else { return false }
            guard let bound = run.instance(for: invocation) else { return false }
            return bound.hostID != store.hostID
        }
        for invocation in remoteCalls {
            guard let bound = run.instance(for: invocation) else { continue }
            let remoteSnapshot: RemoteWorkflowInvocationSnapshot
            do {
                remoteSnapshot = try await remotePeerClient.invocationStatus(bound.hostID, run.id, invocation.id)
            } catch {
                // Transient disconnect/offline: preserve current state; never blind resend.
                waitingReason = waitingReason ?? "Waiting for remote Participant Host (\(bound.displayName)) to reconnect."
                continue
            }
            // R4: For remote `.running` snapshots during restart recovery, verify live process &
            // conversation identity against both `remoteSnapshot.instance` and the refreshed remote catalog.
            // Already-settled `.succeeded` results remain recoverable even if the remote Agent exited afterward.
            if isRecovering, remoteSnapshot.status == .running {
                let snapshotMatchesProcess = remoteSnapshot.instance.matchesProcess(bound)
                let snapshotMatchesConversation = bound.conversationID.isEmpty
                    || remoteSnapshot.instance.conversationID == bound.conversationID
                guard snapshotMatchesProcess, snapshotMatchesConversation, remoteSnapshot.instance.capabilityIssue == nil else {
                    return .unrecoverable("\(bound.displayName): Remote Agent process or conversation changed during Host restart. Inspect its terminal before continuing; nothing was resent.")
                }
                guard refreshedRemoteHosts.contains(bound.hostID) else {
                    waitingReason = waitingReason ?? "Waiting for remote Participant Host (\(bound.displayName)) catalog refresh."
                    continue
                }
                let liveCatalog = postRefreshArchive.remoteInstancesByHost?[bound.hostID] ?? []
                guard let liveRemote = liveCatalog.first(where: { $0.agentID == bound.agentID }) else {
                    waitingReason = waitingReason ?? "Waiting for remote Agent \(bound.displayName) to appear on Participant Host after restart."
                    continue
                }
                let expectedConversation = bound.conversationID.isEmpty ? remoteSnapshot.instance.conversationID : bound.conversationID
                guard
                    liveRemote.matchesProcess(bound),
                    expectedConversation.isEmpty || liveRemote.conversationID == expectedConversation,
                    liveRemote.capabilityIssue == nil else {
                    return .unrecoverable("\(bound.displayName): Remote Agent exited, restarted, or switched conversations during Host restart. Inspect its terminal before continuing; nothing was resent.")
                }
            }
            var fetchedResultText: String?
            if remoteSnapshot.status == .succeeded {
                do {
                    fetchedResultText = try await remotePeerClient.fetchFullResultText(
                        hostID: bound.hostID,
                        runID: run.id,
                        invocationID: invocation.id
                    )
                } catch {
                    waitingReason = waitingReason ?? "Could not fetch the full remote result from \(bound.displayName) yet."
                    continue
                }
            }
            var candidateVerified = false
            if let resultText = fetchedResultText, remoteSnapshot.status == .succeeded {
                do {
                    let verifyRemote: (@Sendable (UUID, UUID, String, String) async throws -> Void) = { hostID, roomID, directory, manifest in
                        try await remotePeerClient.verifyCandidate(hostID, roomID, directory, manifest)
                    }
                    candidateVerified = try await run.verifyCandidateResult(
                        resultText,
                        fromNode: invocation.nodeID,
                        invocationID: invocation.id,
                        verifyRemote: verifyRemote
                    )
                } catch {
                    if AgentWorkflowResultRecovery.isTransientRemoteVerificationError(error) {
                        waitingReason = waitingReason ?? "Waiting to verify remote release candidate (\(error.localizedDescription))."
                        continue
                    }
                    if let turnID = remoteSnapshot.stepTurn?.id ?? remoteSnapshot.nativeTurnID {
                        _ = try? await store.update(runID: run.id) { execution in
                            let instance = execution.run.instance(for: invocation) ?? bound
                            try execution.fail(
                                invocationID: invocation.id,
                                instance: instance,
                                nativeTurnID: turnID,
                                reason: error.localizedDescription
                            )
                        }
                    }
                    return .unrecoverable(error.localizedDescription)
                }
            }
            let finalResultText = fetchedResultText
            let finalCandidateVerified = candidateVerified
            let updatedRun: AgentWorkflowRun = try await store.update(runID: run.id) { execution in
                guard let currentCall = execution.run.invocations.first(where: { $0.id == invocation.id }) else { return }
                guard !currentCall.status.isTerminal else { return }
                var instance = execution.run.instance(for: currentCall) ?? bound
                let bindFirst = instance.conversationID.isEmpty && !remoteSnapshot.instance.conversationID.isEmpty
                if bindFirst {
                    instance.conversationID = remoteSnapshot.instance.conversationID
                }
                let shouldReconcileAccept = !(
                    currentCall.status == .uncertain
                        && remoteSnapshot.status == .uncertain
                        && currentCall.nativeTurnID == remoteSnapshot.nativeTurnID
                ) && !(
                    run.status == .paused
                        && !isRecovering
                        && currentCall.status == .uncertain
                        && remoteSnapshot.status == .running
                )
                if shouldReconcileAccept,
                   let nativeTurnID = remoteSnapshot.nativeTurnID, !nativeTurnID.isEmpty,
                   currentCall.nativeTurnID == nil || currentCall.status == .awaitingAcceptance || currentCall.status == .uncertain {
                    do {
                        try execution.accept(
                            invocationID: invocation.id,
                            instance: instance,
                            nativeTurnID: nativeTurnID,
                            transcriptPath: remoteSnapshot.transcriptPath,
                            bindFirstConversation: bindFirst
                        )
                    } catch {
                        onFailure("Remote accept reconciliation failed for run \(run.id.uuidString): \(error.localizedDescription)")
                    }
                }
                var refreshedInstance = execution.run.instance(for: currentCall) ?? instance
                // #5: Mirror subsequent multi-turn `stepTurn` transitions (e.g. T1 -> T2),
                // `stepTurn.stopped`, and `hasAskedQuestion` BEFORE requesting completion or success.
                if let remoteStepTurn = remoteSnapshot.stepTurn {
                    let currentStep = execution.run.invocations.first(where: { $0.id == invocation.id })?.stepTurn
                    if currentStep?.id != remoteStepTurn.id || currentStep?.transcriptPath != remoteStepTurn.transcriptPath {
                        // R3: If Participant interrupted T1 and advanced to a distinct new turn T2
                        // (even if the intermediate `.uncertain` poll was coalesced), clear the
                        // superseded turn's completion/decision flags before observing T2.
                        if
                            let currentStep,
                            !remoteStepTurn.id.isEmpty,
                            currentStep.id != remoteStepTurn.id,
                            currentStep.completionRequested
                                || execution.run.invocations.first(where: { $0.id == invocation.id })?.acceptanceDecision != nil
                                || execution.run.finishRequest?.invocationID == invocation.id
                                || execution.run.loopExitRequest?.invocationID == invocation.id {
                            execution.revokeRemoteStepCompletion(invocationID: invocation.id)
                        }
                        var turnToObserve = remoteStepTurn
                        turnToObserve.completionRequested = false
                        turnToObserve.stopped = false
                        do {
                            _ = try execution.observeStepTurn(
                                invocationID: invocation.id,
                                instance: refreshedInstance,
                                turn: turnToObserve,
                                confirmsContinuation: true
                            )
                        } catch {
                            onFailure("Remote step turn sync failed for run \(run.id.uuidString): \(error.localizedDescription)")
                        }
                        refreshedInstance = execution.run.invocations.first(where: { $0.id == invocation.id })
                            .flatMap { execution.run.instance(for: $0) } ?? refreshedInstance
                    }
                }
                if
                    remoteSnapshot.hasAskedQuestion,
                    execution.run.invocations.first(where: { $0.id == invocation.id })?.hasAskedQuestion != true {
                    execution.recordQuestion(instance: refreshedInstance)
                }
                let isAcceptanceVerificationStep = execution.run.definition.isLoopReentrySource(currentCall.nodeID)
                var acceptanceSyncFailure: String?
                if isAcceptanceVerificationStep {
                    if let remoteDecision = remoteSnapshot.acceptanceDecision {
                        let existingDecision = execution.run.invocations.first(where: { $0.id == invocation.id })?.acceptanceDecision
                        if existingDecision != remoteDecision {
                            let turnID = remoteSnapshot.stepTurn?.id ?? remoteSnapshot.nativeTurnID
                            do {
                                switch remoteDecision.outcome {
                                case .passed:
                                    try execution.requestStepCompletion(
                                        invocationID: invocation.id,
                                        instance: refreshedInstance,
                                        turnID: turnID,
                                        now: remoteDecision.decidedAt
                                    )
                                case .returnToLoop:
                                    try execution.requestLoopReentry(
                                        invocationID: invocation.id,
                                        instance: refreshedInstance,
                                        turnID: turnID,
                                        reason: remoteDecision.reason ?? "",
                                        now: remoteDecision.decidedAt
                                    )
                                }
                            } catch {
                                acceptanceSyncFailure = error.localizedDescription
                                onFailure("Remote acceptance decision sync failed for run \(run.id.uuidString): \(error.localizedDescription)")
                            }
                        }
                    } else if remoteSnapshot.status == .succeeded {
                        acceptanceSyncFailure = "Remote Participant Host reported acceptance verification finished without a verified pass or return-to-loop decision. Update CtrlX on that Host or inspect the QA tab before continuing; nothing was delivered."
                    }
                } else if
                    remoteSnapshot.stepTurn?.completionRequested == true,
                    execution.run.invocations.first(where: { $0.id == invocation.id })?.stepTurn?.completionRequested != true {
                    do {
                        try execution.requestStepCompletion(
                            invocationID: invocation.id,
                            instance: refreshedInstance,
                            turnID: remoteSnapshot.stepTurn?.id ?? remoteSnapshot.nativeTurnID,
                            now: now()
                        )
                    } catch {
                        onFailure("Remote step completion sync failed for run \(run.id.uuidString): \(error.localizedDescription)")
                    }
                }
                if let loopExit = remoteSnapshot.loopExitRequest, execution.run.loopExitRequest == nil {
                    do {
                        try execution.requestFinish(
                            invocationID: invocation.id,
                            instance: refreshedInstance,
                            reason: loopExit.reason,
                            now: loopExit.requestedAt,
                            exitsLoop: true
                        )
                    } catch {
                        onFailure("Remote loop-exit sync failed for run \(run.id.uuidString): \(error.localizedDescription)")
                    }
                }
                if let finish = remoteSnapshot.finishRequest, execution.run.finishRequest == nil {
                    do {
                        try execution.requestFinish(
                            invocationID: invocation.id,
                            instance: refreshedInstance,
                            reason: finish.reason,
                            now: finish.requestedAt,
                            exitsLoop: false
                        )
                    } catch {
                        onFailure("Remote finish sync failed for run \(run.id.uuidString): \(error.localizedDescription)")
                    }
                }
                if
                    let remoteStepTurn = remoteSnapshot.stepTurn, remoteStepTurn.stopped,
                    execution.run.invocations.first(where: { $0.id == invocation.id })?.stepTurn?.stopped != true {
                    do {
                        try execution.stopStepTurn(invocationID: invocation.id, turnID: remoteStepTurn.id)
                    } catch {
                        onFailure("Remote step stop sync failed for run \(run.id.uuidString): \(error.localizedDescription)")
                    }
                }
                if let acceptanceSyncFailure {
                    let latestCall = execution.run.invocations.first(where: { $0.id == invocation.id })
                    if latestCall?.status == .running {
                        let turnID = remoteSnapshot.stepTurn?.id ?? remoteSnapshot.nativeTurnID ?? latestCall?.resultTurnID
                        execution.waitForResult(invocationID: invocation.id, turnID: turnID, reason: acceptanceSyncFailure)
                        if execution.run.invocations.first(where: { $0.id == invocation.id })?.status != .uncertain {
                            execution.pause(reason: acceptanceSyncFailure)
                        }
                    } else {
                        execution.pause(reason: acceptanceSyncFailure)
                    }
                } else if remoteSnapshot.status == .succeeded, let text = finalResultText {
                    let turnID = remoteSnapshot.stepTurn?.id ?? remoteSnapshot.nativeTurnID ?? "remote-turn"
                    let result = AgentWorkflowResult(
                        invocationID: invocation.id,
                        nativeTurnID: turnID,
                        text: text,
                        completedAt: remoteSnapshot.resultCompletedAt ?? now(),
                        candidateVerified: finalCandidateVerified ? true : nil
                    )
                    do {
                        _ = try execution.succeed(result, instance: refreshedInstance, now: now())
                    } catch {
                        onFailure("Remote success sync failed for run \(run.id.uuidString): \(error.localizedDescription)")
                        if isAcceptanceVerificationStep {
                            execution.pause(reason: error.localizedDescription)
                        }
                    }
                } else if remoteSnapshot.status == .failed {
                    let reason = remoteSnapshot.issue ?? "Remote Participant Host Agent failed."
                    if let turnID = remoteSnapshot.stepTurn?.id ?? remoteSnapshot.nativeTurnID, !turnID.isEmpty {
                        do {
                            try execution.fail(
                                invocationID: invocation.id,
                                instance: refreshedInstance,
                                nativeTurnID: turnID,
                                reason: reason
                            )
                        } catch {
                            execution.pause(reason: reason)
                        }
                    } else {
                        execution.pause(reason: reason)
                    }
                } else if remoteSnapshot.status == .uncertain {
                    if
                        remoteSnapshot.stepTurn?.completionRequested != true,
                        remoteSnapshot.acceptanceDecision == nil,
                        remoteSnapshot.finishRequest == nil,
                        remoteSnapshot.loopExitRequest == nil {
                        execution.revokeRemoteStepCompletion(invocationID: invocation.id)
                    }
                    let latestCall = execution.run.invocations.first(where: { $0.id == invocation.id })
                    if latestCall?.status != .uncertain {
                        let reason = remoteSnapshot.issue ?? "Remote Participant Host step became uncertain. Inspect the Agent terminal before continuing."
                        // #4: `.running -> .uncertain` (e.g. unverified Stop transcript or
                        // interrupted remote turn) uses `waitForResult` so Coordinator pauses
                        // and exposes uncertain recovery instead of ignoring `.running`.
                        if latestCall?.status == .running {
                            let turnID = remoteSnapshot.stepTurn?.id ?? remoteSnapshot.nativeTurnID ?? latestCall?.resultTurnID
                            execution.waitForResult(invocationID: invocation.id, turnID: turnID, reason: reason)
                            if execution.run.invocations.first(where: { $0.id == invocation.id })?.status != .uncertain {
                                execution.pause(reason: reason)
                            }
                        } else {
                            do {
                                try execution.writeUncertain(invocationID: invocation.id, reason: reason)
                            } catch {
                                onFailure("Remote uncertain sync failed for run \(run.id.uuidString): \(error.localizedDescription)")
                            }
                        }
                    }
                }
            }
            if updatedRun.status.isTerminal {
                await enqueuePendingRemoteReleases(for: updatedRun)
                await drainPendingRemoteReleases(at: timestamp)
                await drainPendingAutoRecycles()
            } else if scheduleOnActive, updatedRun.status == .running || updatedRun.status == .finishing {
                await schedule(updatedRun.id)
            }
            switch remoteSnapshot.status {
            case .uncertain:
                return .unrecoverable(remoteSnapshot.issue ?? "\(bound.displayName): Remote Participant Host reported an uncertain step. Inspect its terminal before continuing; nothing was resent.")
            case .failed:
                return .unrecoverable(remoteSnapshot.issue ?? "Remote Participant Host Agent failed.")
            case .awaitingAcceptance, .writing:
                waitingReason = waitingReason ?? "Waiting for remote Participant Host to confirm delivery to \(bound.displayName)."
            case .running, .succeeded:
                let latestStatus = updatedRun.invocations.first(where: { $0.id == invocation.id })?.status
                if latestStatus == .uncertain {
                    return .unrecoverable(updatedRun.issue ?? "\(bound.displayName): Could not reconcile remote step state after Host restart. Inspect its terminal before continuing.")
                }
                if remoteSnapshot.status == .succeeded, updatedRun.status == .paused, latestStatus != .succeeded {
                    return .unrecoverable(updatedRun.issue ?? "\(bound.displayName): Could not verify remote step completion. Inspect its terminal before continuing.")
                }
            case .pending, .cancelled:
                break
            }
        }
        if let waitingReason {
            return .waitingForReconnect(waitingReason)
        }
        return .ready
    }

    private func rollbackUncommittedStartReservations(runID: UUID, hosts: [UUID]) async {
        guard !hosts.isEmpty else { return }
        // #8a: Never release remote reservations if a concurrent/previous attempt already
        // committed `runID` as an active Run in the Coordinator ledger.
        if let active = try? await store.snapshot().runs.first(where: { $0.id == runID && !$0.status.isTerminal }), active.id == runID {
            return
        }
        await enqueuePendingRemoteReleases(runID: runID, hostIDs: Set(hosts))
        await drainPendingRemoteReleases(at: now(), allowingInFlightRollbackFor: runID)
    }

    private func enqueuePendingRemoteReleases(runID: UUID, hostIDs: Set<UUID>) async {
        let filtered = hostIDs.filter { $0 != store.hostID }
        guard !filtered.isEmpty else { return }
        pendingRemoteReleases[runID, default: []].formUnion(filtered)
        releasedReservationRunIDs.remove(runID)
        releasedHostsByRunID[runID]?.subtract(filtered)
        try? await store.enqueuePendingRemoteReleases(runID: runID, hostIDs: filtered)
    }

    private func remoteHostIDs(in run: AgentWorkflowRun) -> Set<UUID> {
        var hosts = Set(run.instances.map(\.hostID).filter { $0 != store.hostID })
        if let provisionedRoles = run.provisionedRoles {
            for provisioned in provisionedRoles.values {
                if let remoteHostID = provisioned.hostID, remoteHostID != store.hostID {
                    hosts.insert(remoteHostID)
                }
            }
        }
        if let launchSpecs = run.definition.agentLaunchSpecs {
            for spec in launchSpecs.values {
                if let remoteHostID = spec.hostID, remoteHostID != store.hostID {
                    hosts.insert(remoteHostID)
                }
            }
        }
        return hosts
    }

    private func enqueuePendingRemoteReleases(for run: AgentWorkflowRun) async {
        await enqueuePendingRemoteReleases(runID: run.id, hostIDs: remoteHostIDs(in: run))
    }

    /// Drains all pending remote reservation releases for terminal/ended/deleted/rolled-back runs,
    /// backed durably by `AgentWorkflowArchive.pendingRemoteReleases` so releases survive `deleteRun`
    /// and Coordinator restarts (#8a/#8b). Authorization expiry never drops a pending release.
    private func drainPendingRemoteReleases(at _: Date, allowingInFlightRollbackFor rollbackRunID: UUID? = nil) async {
        guard remotePeerClient != nil else { return }
        if let persisted = try? await store.pendingRemoteReleases() {
            for (runID, hosts) in persisted where !hosts.isEmpty {
                pendingRemoteReleases[runID, default: []].formUnion(hosts)
                releasedReservationRunIDs.remove(runID)
            }
        }
        if let archive = try? await store.snapshot() {
            for run in archive.runs where
                run.isCrossHost
                    && run.status.isTerminal
                    && !releasedReservationRunIDs.contains(run.id) {
                let hosts = remoteHostIDs(in: run)
                if hosts.isEmpty {
                    releasedReservationRunIDs.insert(run.id)
                } else {
                    await enqueuePendingRemoteReleases(runID: run.id, hostIDs: hosts)
                }
            }
        }
        let candidateRunIDs = Array(pendingRemoteReleases.keys)
        for runID in candidateRunIDs {
            guard inFlightRemoteReleases[runID] == nil else { continue }
            guard runID == rollbackRunID || inFlightStarts[runID] == nil else { continue }
            guard let initialHosts = pendingRemoteReleases[runID], !initialHosts.isEmpty else { continue }
            let token = UUID()
            let releaseTask = Task { [self] in
                await self.drainSingleRunRemoteReleases(
                    runID: runID,
                    initialHosts: initialHosts,
                    rollbackRunID: rollbackRunID,
                    token: token
                )
            }
            inFlightRemoteReleases[runID] = (token: token, task: releaseTask)
            await releaseTask.value
        }
    }

    private func drainSingleRunRemoteReleases(
        runID: UUID,
        initialHosts: Set<UUID>,
        rollbackRunID: UUID?,
        token: UUID
    ) async {
        defer {
            if inFlightRemoteReleases[runID]?.token == token {
                inFlightRemoteReleases.removeValue(forKey: runID)
            }
        }
        guard let remotePeerClient else { return }
        for hostID in initialHosts {
            // #8a/#8b: Re-verify live queue, in-flight starts, and persisted non-terminal Runs
            // before EVERY remote release RPC so a concurrent same-requestID retry that commits
            // while an earlier release RPC is suspended can never have its live reservation released.
            guard pendingRemoteReleases[runID]?.contains(hostID) == true else { continue }
            guard runID == rollbackRunID || inFlightStarts[runID] == nil else { break }
            let isActiveRun = (try? await store.snapshot().runs.contains(where: { $0.id == runID && !$0.status.isTerminal })) == true
            if isActiveRun {
                let staleHosts = pendingRemoteReleases.removeValue(forKey: runID) ?? []
                for staleHostID in staleHosts {
                    try? await store.clearPendingRemoteRelease(runID: runID, hostID: staleHostID)
                }
                break
            }
            guard pendingRemoteReleases[runID]?.contains(hostID) == true else { continue }
            guard runID == rollbackRunID || inFlightStarts[runID] == nil else { break }
            do {
                try await remotePeerClient.releaseReservation(hostID, runID)
                releasedHostsByRunID[runID, default: []].insert(hostID)
                if var liveHosts = pendingRemoteReleases[runID] {
                    liveHosts.remove(hostID)
                    if liveHosts.isEmpty {
                        pendingRemoteReleases.removeValue(forKey: runID)
                        releasedReservationRunIDs.insert(runID)
                    } else {
                        pendingRemoteReleases[runID] = liveHosts
                    }
                }
                try? await store.clearPendingRemoteRelease(runID: runID, hostID: hostID)
            } catch {
                // Keep pending (both in memory and on disk) so reconnect/restart retries (#8b).
            }
        }
    }

    private static func needsRoomSessionDirectories(_ definition: AgentWorkflowDefinition) -> Bool {
        let hasWorkflowDirectory = definition.normalizedWorkingDirectoryInput != nil
        return definition.agentInstanceIDs.contains { roleID in
            guard let spec = definition.launchSpec(for: roleID) else { return false }
            guard spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else { return false }
            guard spec.destination == .existingRoom else { return false }
            // R11: Fork in `.existingRoom` resolves from the target Room's directory even when
            // the workflow defines its own working directory.
            return !hasWorkflowDirectory || spec.effectiveMode == .fork
        }
    }

    package struct DirectoryRefreshContext: Sendable {
        package let hostHomeDirectory: String?
        package let homeDirectoriesByHostID: [UUID: String]
        package let sessionDirectories: [AgentWorkflowSessionReference: String]

        package init(
            hostHomeDirectory: String?,
            homeDirectoriesByHostID: [UUID: String],
            sessionDirectories: [AgentWorkflowSessionReference: String]
        ) {
            self.hostHomeDirectory = hostHomeDirectory
            self.homeDirectoriesByHostID = homeDirectoriesByHostID
            self.sessionDirectories = sessionDirectories
        }
    }

    package func refreshParticipatingDirectoryContext(for run: AgentWorkflowRun) async throws -> DirectoryRefreshContext {
        let localHome = hostHomeDirectory()
        var homeDirectoriesByHostID: [UUID: String] = [:]
        if let localHome {
            homeDirectoriesByHostID[store.hostID] = localHome
        }
        var sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
        if !run.instances.isEmpty || run.provisionedRoles?.isEmpty == false || run.definition.agentLaunchSpecs?.isEmpty == false {
            try await refreshInstancesCatalog(forceFresh: true)
            var remoteHostIDs = Self.participatingRemoteHostIDs(in: run.definition, localHostID: store.hostID)
            remoteHostIDs.formUnion(run.instances.map(\.hostID).filter { $0 != store.hostID })
            if let provisioned = run.provisionedRoles {
                remoteHostIDs.formUnion(provisioned.values.compactMap(\.hostID).filter { $0 != store.hostID })
            }
            if !remoteHostIDs.isEmpty {
                guard let roomID = run.effectiveRoomID, let remotePeerClient else {
                    throw AgentWorkflowError("Cross-Host Room workflow execution is unavailable on this Coordinator Host.")
                }
                for remoteHostID in remoteHostIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                    let remoteCatalog = try await remotePeerClient.catalog(remoteHostID, roomID, run.id)
                    let scopedIDs = Set(run.instances.filter { $0.hostID == remoteHostID }.map(\.agentID))
                    if !scopedIDs.isEmpty {
                        _ = try await store.reconcileRemote(
                            hostID: remoteHostID,
                            roomID: roomID,
                            instances: remoteCatalog.instances ?? [],
                            scopedAgentIDs: scopedIDs,
                            homeDirectory: remoteCatalog.homeDirectory
                        )
                    } else if let home = remoteCatalog.homeDirectory, !home.isEmpty {
                        await store.recordRemoteHomeDirectory(home, for: remoteHostID)
                    }
                    if let home = remoteCatalog.homeDirectory, !home.isEmpty {
                        homeDirectoriesByHostID[remoteHostID] = home
                    }
                    for session in remoteCatalog.launchCatalog?.sessions ?? [] {
                        let ref = AgentWorkflowSessionReference(session.identity)
                        if sessionDirectories[ref] == nil {
                            sessionDirectories[ref] = session.directory
                        }
                    }
                }
            }
            if Self.needsRoomSessionDirectories(run.definition) {
                let snap = try await livePaneSnapshot()
                for (ref, dir) in snap.sessionDirectories where sessionDirectories[ref] == nil {
                    sessionDirectories[ref] = dir
                }
            }
        }
        return DirectoryRefreshContext(
            hostHomeDirectory: localHome,
            homeDirectoriesByHostID: homeDirectoriesByHostID,
            sessionDirectories: sessionDirectories
        )
    }

    package func decideApproval(runID: UUID, invocationID: UUID, expectedRevision: Int, approve: Bool, operatorName: String = "Host") async throws -> AgentWorkflowRun {
        guard
            let original = try await store.snapshot().runs.first(where: { $0.id == runID }),
            original.revision == expectedRevision, let request = original.pendingApproval,
            request.id == invocationID, let approval = request.approval else {
            throw AgentWorkflowError("The approval changed. Reload the workflow.")
        }
        let instance: AgentWorkflowInstance?
        let liveInstancesForApproval: [AgentWorkflowInstance]?
        let directoryContext: DirectoryRefreshContext?
        if approve {
            guard approval.expiresAt > now() else { throw AgentWorkflowError("This approval expired. Review a new proposal.") }
            let verifyRemote: (@Sendable (UUID, UUID, String, String) async throws -> Void)?
            if let client = remotePeerClient {
                verifyRemote = { hostID, roomID, directory, manifest in
                    try await client.verifyCandidate(hostID, roomID, directory, manifest)
                }
            } else {
                verifyRemote = nil
            }
            try await original.verifyCandidate(for: request, verifyRemote: verifyRemote)
            let refreshedContext = try await refreshParticipatingDirectoryContext(for: original)
            directoryContext = refreshedContext
            if approval.target.hostID == store.hostID {
                try await checkInputOwner(approval.target.agentID)
            }
            let latestArchive = try await store.snapshot()
            let allLive = original.isCrossHost ? latestArchive.allInstances : latestArchive.instances
            liveInstancesForApproval = allLive
            instance = allLive.first(where: approval.matches)
        } else {
            instance = nil
            liveInstancesForApproval = nil
            directoryContext = nil
        }
        let scannedReadiness: (busy: Set<UUID>, ready: Set<UUID>) = if approve {
            ([], [])
        } else {
            await scanLiveAutoRecycleReadiness(for: original)
        }
        let run = try await store.update(
            runID: runID,
            expectedRevision: expectedRevision,
            busyAutoRecycleRoleIDs: scannedReadiness.busy,
            readyAutoRecycleRoleIDs: scannedReadiness.ready
        ) {
            try $0.decideApproval(
                id: invocationID,
                approve: approve,
                live: instance,
                now: now(),
                operatorName: operatorName,
                instances: liveInstancesForApproval,
                hostHomeDirectory: directoryContext?.hostHomeDirectory ?? hostHomeDirectory(),
                homeDirectoriesByHostID: directoryContext?.homeDirectoriesByHostID ?? [:],
                sessionDirectories: directoryContext?.sessionDirectories ?? [:]
            )
        }
        if approve {
            await schedule(run.id)
        } else if run.status.isTerminal {
            await enqueuePendingRemoteReleases(for: run)
            await onRunEnded(runID)
            await drainPendingRemoteReleases(at: now())
            await drainPendingAutoRecycles()
            return (try? await store.snapshot().runs.first(where: { $0.id == runID })) ?? run
        }
        return run
    }

    package func pause(runID: UUID, expectedRevision: Int) async throws -> AgentWorkflowRun {
        try await store.update(runID: runID, expectedRevision: expectedRevision) {
            $0.pause(reason: "Paused by a workflow operator. New tasks will not be sent.", operatorInitiated: true)
        }
    }

    package func remindStep(runID: UUID, invocationID: UUID, expectedRevision: Int) async throws -> AgentWorkflowRun {
        guard
            let original = try await store.snapshot().runs.first(where: { $0.id == runID }),
            original.revision == expectedRevision, original.status == .running else {
            throw AgentWorkflowError("The workflow changed. Reload before reminding this step.")
        }
        guard original.authorizationExpiresAt > now() else {
            throw AgentWorkflowError("This workflow authorization has expired. Pause and renew authorization first.")
        }
        guard
            let call = original.awaitingStepCompletionCalls.first(where: { $0.id == invocationID }),
            let turn = call.stepTurn,
            let node = original.definition.nodes.first(where: { $0.id == call.nodeID }) else {
            throw AgentWorkflowError("This step is no longer waiting for completion.")
        }
        guard call.continuationTurnID != turn.id else {
            throw AgentWorkflowError("A completion reminder was already sent for this turn. Check the Agent tab.")
        }
        let directoryContext = try await refreshParticipatingDirectoryContext(for: original)
        let latest = try await store.snapshot()
        let pool = original.isCrossHost ? latest.allInstances : latest.instances
        if
            let current = latest.runs.first(where: { $0.id == runID }),
            current.status == .paused,
            let issue = current.issue, !issue.isEmpty {
            throw AgentWorkflowError(issue)
        }
        guard
            let current = latest.runs.first(where: { $0.id == runID }), current.status == .running,
            current.controlRevision == original.controlRevision,
            let active = current.awaitingStepCompletionCalls.first(where: { $0.id == invocationID }),
            active.stepTurn?.id == turn.id, active.continuationTurnID != turn.id,
            let agent = current.definition.instance(for: node.agentInstanceID, in: pool) else {
            throw AgentWorkflowError("This step changed. Reload before reminding it.")
        }
        guard agent.readiness == .ready else {
            throw AgentWorkflowError("\(agent.displayName) is not ready to receive input yet.")
        }
        if agent.hostID != store.hostID {
            try await sendRemoteRemindStep(run: current, invocation: active, agent: agent, directoryContext: directoryContext)
        } else {
            try await resumeStep(active, agent)
        }
        return try await store.snapshot().runs.first(where: { $0.id == runID }) ?? current
    }

    private func sendRemoteRemindStep(
        run: AgentWorkflowRun,
        invocation: AgentWorkflowInvocation,
        agent: AgentWorkflowInstance,
        directoryContext: DirectoryRefreshContext? = nil
    ) async throws {
        guard let roomID = run.effectiveRoomID, let remotePeerClient else {
            throw AgentWorkflowError("Remote workflow control is unavailable on this Coordinator Host.")
        }
        let prompt = AgentWorkflowPrompt.continuation(definition: run.definition, nodeID: invocation.nodeID, invocationID: invocation.id)
        let cachedHomes = await store.cachedHomeDirectories()
        let localHome = directoryContext?.hostHomeDirectory ?? cachedHomes.local ?? hostHomeDirectory()
        let remoteHomes = cachedHomes.remote.merging(directoryContext?.homeDirectoriesByHostID ?? [:]) { _, fresh in fresh }
        try await store.update(runID: run.id) { execution in
            try execution.beginContinuation(
                invocation,
                instance: agent,
                now: now(),
                hostHomeDirectory: localHome,
                homeDirectoriesByHostID: remoteHomes
            )
        }
        do {
            _ = try await remotePeerClient.controlInvocation(
                agent.hostID,
                roomID,
                run.id,
                invocation.id,
                .remindStep(prompt: prompt, expectedWorkingDirectory: agent.workingDirectory)
            )
        } catch let error as AgentWorkflowInputNotWritten {
            _ = try? await store.update(runID: run.id) { try $0.continuationNotWritten(invocation) }
            throw error
        } catch {
            throw error
        }
    }

    package func checkInStep(runID: UUID, invocationID: UUID, expectedRevision: Int) async throws -> AgentWorkflowRun {
        let archive = try await store.snapshot()
        guard
            let original = archive.runs.first(where: { $0.id == runID }),
            original.revision == expectedRevision, original.status == .running else {
            throw AgentWorkflowError("The workflow changed. Reload before checking progress.")
        }
        guard original.authorizationExpiresAt > now() else {
            throw AgentWorkflowError("This workflow authorization has expired. Pause and renew authorization first.")
        }
        guard
            let call = original.invocations.first(where: { $0.id == invocationID && $0.round == original.round && $0.status == .running }),
            call.nativeTurnID != nil,
            call.stepTurn?.stopped != true, call.stepTurn?.completionRequested != true,
            let node = original.definition.nodes.first(where: { $0.id == call.nodeID }) else {
            throw AgentWorkflowError("This step is no longer running.")
        }
        guard !original.definition.requiresApproval(call.nodeID) else {
            throw AgentWorkflowError("Protected approval actions cannot receive progress check-ins. Check the Agent tab directly.")
        }
        guard
            original.finishRequest?.invocationID != call.id,
            original.loopExitRequest?.invocationID != call.id,
            call.acceptanceDecision == nil else {
            throw AgentWorkflowError("This step already requested workflow completion, loop exit, or loop return. Pause the workflow to review its saved reply instead.")
        }
        guard call.hasAskedQuestion != true else {
            throw AgentWorkflowError("Answer the Agent's open question in its tab instead.")
        }
        guard !archive.hasPendingFinalCompletion(for: call) else {
            throw AgentWorkflowError("This step already finished and is awaiting verification.")
        }
        let initialReceipt = archive.pendingReceipts?[call.id]
        let initialLatestConversationTurn: PluginWorkflowTurn? = if let bound = original.instance(for: call) {
            await store.latestConversationTurn(for: bound)
        } else {
            nil
        }
        let expectedTurn = AgentWorkflowTerminalTransport.ExpectedTurn(
            resultTurnID: call.resultTurnID,
            transcriptPath: call.resultTranscriptPath,
            completionHookStartedAt: initialReceipt?.completionHookStartedAt,
            resumedHookStartedAt: initialReceipt?.resumedHookStartedAt,
            completion: initialReceipt?.completion,
            backgroundTurn: initialReceipt?.backgroundTurn,
            checkInCount: call.checkInCount ?? 0,
            consecutiveAutomaticCheckInCount: call.effectiveConsecutiveAutomaticCheckInCount,
            stepAutomaticCheckInCount: original.automaticCheckInCount(forNodeID: call.nodeID, round: call.round),
            hasCheckInCounts: true
        )
        let directoryContext = try await refreshParticipatingDirectoryContext(for: original)
        let latest = try await store.snapshot()
        let pool = original.isCrossHost ? latest.allInstances : latest.instances
        if
            let current = latest.runs.first(where: { $0.id == runID }),
            current.status == .paused,
            let issue = current.issue, !issue.isEmpty {
            throw AgentWorkflowError(issue)
        }
        guard
            let current = latest.runs.first(where: { $0.id == runID }), current.status == .running,
            current.controlRevision == original.controlRevision,
            let active = current.invocations.first(where: { $0.id == invocationID && $0.round == current.round && $0.status == .running }),
            active.nativeTurnID != nil, active.stepTurn?.stopped != true, active.stepTurn?.completionRequested != true,
            let agent = current.definition.instance(for: node.agentInstanceID, in: pool) else {
            throw AgentWorkflowError("This step changed. Reload before checking progress.")
        }
        let activeReceipt = latest.pendingReceipts?[active.id]
        guard
            !latest.hasPendingFinalCompletion(for: active),
            current.finishRequest?.invocationID != active.id,
            current.loopExitRequest?.invocationID != active.id,
            active.acceptanceDecision == nil,
            active.resultTurnID == expectedTurn.resultTurnID,
            active.resultTranscriptPath == expectedTurn.transcriptPath,
            activeReceipt?.completionHookStartedAt == expectedTurn.completionHookStartedAt,
            activeReceipt?.resumedHookStartedAt == expectedTurn.resumedHookStartedAt,
            activeReceipt?.completion == expectedTurn.completion,
            activeReceipt?.backgroundTurn == expectedTurn.backgroundTurn else {
            if activityTrackers[active.id] != nil {
                let bound = current.instance(for: active) ?? agent
                do {
                    try await reconcileActivityAfterConcurrentChange(
                        runID: runID,
                        invocationID: active.id,
                        bound: bound,
                        live: agent,
                        configuration: await stallConfiguration(),
                        timestamp: now()
                    )
                } catch {
                    onFailure("Could not reconcile workflow activity after stale manual check-in: \(error.localizedDescription)")
                }
            }
            throw AgentWorkflowError("This step already progressed to a newer turn. Reload before checking progress.")
        }
        guard agent.readiness != .unavailable, agent.readiness != .awaitingHuman, agent.readiness != .draft else {
            throw AgentWorkflowError("\(agent.displayName) is not ready to receive a progress check-in (\(agent.inputIssue ?? "check its terminal")).")
        }
        guard checkingIn.insert(active.id).inserted else {
            throw AgentWorkflowError("A progress check-in is already in progress for this step.")
        }
        defer { checkingIn.remove(active.id) }
        let isBackgroundWait = activeReceipt?.backgroundTurn != nil
        let silenceMinutes: Int? = activityTrackers[active.id].map {
            max(1, Int((now().timeIntervalSince($0.lastProgressAt) / 60).rounded(.down)))
        }
        if agent.hostID != store.hostID {
            guard let roomID = current.effectiveRoomID, let remotePeerClient else {
                throw AgentWorkflowError("Remote workflow control is unavailable on this Coordinator Host.")
            }
            let prompt = AgentWorkflowPrompt.progressCheckIn(
                definition: current.definition,
                nodeID: active.nodeID,
                invocationID: active.id,
                silenceMinutes: silenceMinutes,
                isBackgroundWait: isBackgroundWait
            )
            let cachedHomes = await store.cachedHomeDirectories()
            let localHome = directoryContext.hostHomeDirectory ?? cachedHomes.local ?? hostHomeDirectory()
            let remoteHomes = cachedHomes.remote.merging(directoryContext.homeDirectoriesByHostID) { _, fresh in fresh }
            let rollback = try await store.beginRemoteCheckIn(
                runID: runID,
                invocationID: active.id,
                instance: agent,
                prompt: prompt,
                expectedTurn: expectedTurn,
                now: now(),
                hostHomeDirectory: localHome,
                homeDirectoriesByHostID: remoteHomes
            )
            do {
                _ = try await remotePeerClient.controlInvocation(
                    agent.hostID,
                    roomID,
                    runID,
                    active.id,
                    .checkIn(prompt: prompt, expectedWorkingDirectory: agent.workingDirectory)
                )
                do {
                    _ = try await store.update(runID: runID) {
                        try $0.confirmManualCheckInWritten(invocationID: active.id, rollback: rollback)
                    }
                } catch {
                    onFailure("Could not save the confirmed manual check-in outcome: \(error.localizedDescription)")
                    throw error
                }
                checkInFailures.removeValue(forKey: active.id)
                incompleteTranscriptSnapshots.removeValue(forKey: active.id)
                activityTrackers.removeValue(forKey: active.id)
            } catch let error as AgentWorkflowInputNotWritten {
                do {
                    _ = try await store.update(runID: runID) {
                        try $0.checkInNotWritten(invocationID: active.id, rollback: rollback)
                    }
                } catch let rollbackError {
                    onFailure("Could not save the rolled-back workflow check-in state: \(rollbackError.localizedDescription)")
                    throw AgentWorkflowError(
                        "The remote progress check-in was rejected (\(error.localizedDescription)), and saving the rollback failed: \(rollbackError.localizedDescription)"
                    )
                }
                throw error
            }
            return try await store.snapshot().runs.first(where: { $0.id == runID }) ?? current
        }
        let request = AgentWorkflowTerminalTransport.CheckInRequest(
            silenceMinutes: silenceMinutes,
            isBackgroundWait: isBackgroundWait,
            isAutomatic: false,
            maxAutomaticCheckIns: nil,
            expectedTurn: expectedTurn,
            initialLatestConversationTurn: initialLatestConversationTurn,
            now: now()
        )
        let outcome = try await performCheckIn(active, agent, request)
        switch outcome {
        case .sent:
            checkInFailures.removeValue(forKey: active.id)
            incompleteTranscriptSnapshots.removeValue(forKey: active.id)
            activityTrackers.removeValue(forKey: active.id)
        case .stale:
            checkInFailures.removeValue(forKey: active.id)
            incompleteTranscriptSnapshots.removeValue(forKey: active.id)
            let bound = current.instance(for: active) ?? agent
            do {
                try await reconcileActivityAfterConcurrentChange(
                    runID: runID,
                    invocationID: active.id,
                    bound: bound,
                    live: agent,
                    configuration: await stallConfiguration(),
                    timestamp: now()
                )
            } catch {
                onFailure("Could not reconcile workflow activity after stale manual check-in: \(error.localizedDescription)")
            }
            throw AgentWorkflowError("This step already progressed to a newer turn. Reload before checking progress.")
        case .incompleteTranscript:
            throw AgentWorkflowError("The Agent's native transcript is incomplete. Check its terminal directly before checking progress.")
        case .superseded:
            checkInFailures.removeValue(forKey: active.id)
            throw AgentWorkflowError("Another task is active in this Agent's conversation. Check its terminal before checking progress.")
        case let .notReady(readiness, issue):
            throw AgentWorkflowError(issue ?? "\(agent.displayName) is not ready to receive input (\(readiness.rawValue)). Check its terminal.")
        }
        return try await store.snapshot().runs.first(where: { $0.id == runID }) ?? current
    }

    package func retryUncertainStep(runID: UUID, invocationID: UUID, expectedRevision: Int) async throws -> AgentWorkflowRun {
        let initialArchive = try await store.snapshot()
        guard
            let initialRun = initialArchive.runs.first(where: { $0.id == runID }),
            initialRun.revision == expectedRevision, initialRun.status == .paused,
            let initialCall = initialRun.invocations.first(where: { $0.id == invocationID }),
            initialCall.round == initialRun.round,
            let node = initialRun.definition.nodes.first(where: { $0.id == initialCall.nodeID }),
            node.kind == .agent else {
            throw AgentWorkflowError("This step is no longer eligible to be marked for retry. Reload the workflow.")
        }
        guard !initialRun.definition.requiresApproval(node.id) else {
            throw AgentWorkflowError("Protected approval actions cannot be marked for retry. Verify the original turn directly or start a new run.")
        }
        guard initialRun.pendingApproval == nil else {
            throw AgentWorkflowError("Resolve the pending approval before marking a step for retry.")
        }
        guard initialCall.status == .uncertain || (initialCall.status == .running && initialCall.interruptedTurnID != nil) else {
            throw AgentWorkflowError("This step is no longer awaiting verification or interruption recovery.")
        }
        if !initialRun.instances.isEmpty || initialRun.provisionedRoles?.isEmpty == false {
            _ = try await refreshInstancesCatalog()
        }
        if let backgroundRecovery {
            try await backgroundRecovery.synchronizeIngress()
        }
        let archive = try await store.snapshot()
        guard
            let current = archive.runs.first(where: { $0.id == runID }),
            current.revision == expectedRevision, current.status == .paused,
            current.pendingApproval == nil,
            let call = current.invocations.first(where: { $0.id == invocationID }),
            call.round == current.round,
            current.invocations.last(where: { $0.nodeID == call.nodeID && $0.round == current.round })?.id == call.id,
            call.status == .uncertain || (call.status == .running && call.interruptedTurnID != nil),
            let original = current.instance(for: call) else {
            throw AgentWorkflowError("The workflow changed. Reload before marking this step for retry.")
        }
        guard !archive.hasActiveApproval(for: call.id, agentID: original.agentID, in: current) else {
            throw AgentWorkflowError("Resolve the pending approval before marking this step for retry.")
        }
        let receipt = archive.pendingReceipts?[call.id]
        let earlyCompletions = archive.earlyCompletions?[call.id]
        guard
            !archive.hasPendingFinalCompletion(for: call),
            !(call.nativeTurnID == nil && archive.hasUnresolvedBackgroundCompletion(for: call)),
            receipt?.continuationFailure == nil,
            receipt?.continuations?.contains(where: { $0.isRetired != true }) != true else {
            throw AgentWorkflowError("This step already has a completion event awaiting verification. Reload before acting.")
        }
        var allowSupersededBackgroundTurn = false
        if let receipt, let bgTurn = archive.unresolvedBackgroundTurn(for: call) {
            if let backgroundRecovery {
                let status = await backgroundRecovery.backgroundReplyStatus(for: call, in: current, receipt: receipt, turn: bgTurn, bound: original, archive: archive)
                switch status {
                case .provenSuperseded,
                     .unadoptableRequiresRetry:
                    allowSupersededBackgroundTurn = true
                case .liveBackgroundWorkActive:
                    throw AgentWorkflowError("This step still has active background work in progress. Wait for it to finish or stop the background task before marking it for retry.")
                case .verifiable,
                     .temporarilyUnreviewable,
                     .inspectionUnavailable,
                     .unavailableOrIncomplete:
                    throw AgentWorkflowError("Review the saved background reply or wait for the original Agent process to become idle or exit before marking this step for retry.")
                }
            } else {
                throw AgentWorkflowError("Review the saved background reply before marking this step for retry.")
            }
        }
        if original.hostID != store.hostID {
            if let roomID = current.effectiveRoomID, let remotePeerClient {
                if let remoteCatalog = try? await remotePeerClient.catalog(original.hostID, roomID, current.id) {
                    let scopedIDs = Set(current.instances.filter { $0.hostID == original.hostID }.map(\.agentID))
                    let freshRemoteInstances = remoteCatalog.instances ?? []
                    let remoteInstances = (try? await store.reconcileRemote(
                        hostID: original.hostID,
                        roomID: roomID,
                        instances: freshRemoteInstances,
                        scopedAgentIDs: scopedIDs
                    )) ?? freshRemoteInstances
                    if
                        let live = remoteInstances.first(where: { $0.matchesBinding(original) || $0.matchesConversation(original) || ($0.agentID == original.agentID && $0.pluginID == original.pluginID) }),
                        live.capabilityIssue != nil || !AgentWorkflowResultRecovery.isIdleForOperatorAction(live.readiness) {
                        throw AgentWorkflowError("\(live.displayName) is currently working, awaiting approval, or unavailable. Wait for it to finish before marking this step for retry.")
                    }
                }
            }
        } else if let backgroundRecovery {
            let live = try await backgroundRecovery.verifyIdleForRetry(original: original, in: archive)
            try await backgroundRecovery.synchronizeIngress()
            if let live {
                let rechecked = try await backgroundRecovery.liveReadiness(live)
                guard
                    rechecked.matchesBinding(live),
                    rechecked.capabilityIssue == nil,
                    AgentWorkflowResultRecovery.isIdleForOperatorAction(rechecked.readiness) else {
                    throw AgentWorkflowError("\(live.displayName) is currently working, awaiting approval, or unavailable. Wait for it to finish before marking this step for retry.")
                }
            }
        } else if
            let live = archive.instances.first(where: { $0.matchesBinding(original) || $0.matchesConversation(original) || ($0.agentID == original.agentID && $0.pluginID == original.pluginID) }),
            live.capabilityIssue != nil || !AgentWorkflowResultRecovery.isIdleForOperatorAction(live.readiness) {
            throw AgentWorkflowError("\(live.displayName) is currently working, awaiting approval, or unavailable. Wait for it to finish before marking this step for retry.")
        }
        return try await store.retryUncertainStep(
            runID: runID,
            invocationID: invocationID,
            expectedRevision: expectedRevision,
            expectedReceipt: receipt,
            expectedEarlyCompletions: earlyCompletions,
            allowSupersededBackgroundTurn: allowSupersededBackgroundTurn,
            reason: "Marked for retry by operator. Choose Continue to rerun this step."
        )
    }

    package func resume(
        runID: UUID,
        expectedRevision: Int,
        roundLimit: Int? = nil,
        authorizationExpiresAt: Date? = nil,
        automaticRetry: AgentWorkflowRetryPolicy.Candidate? = nil,
        reconstructedPendingRetries: [UUID: AgentWorkflowStore.ReconstructedPendingRetry] = [:]
    ) async throws -> AgentWorkflowRun {
        let configuration = await retryConfiguration()
        guard
            var original = try await store.snapshot().runs.first(where: { $0.id == runID }),
            automaticRetry.map({ AgentWorkflowRetryPolicy.candidate(in: original, configuration: configuration) == $0 }) ?? (original.revision == expectedRevision) else {
            throw AgentWorkflowError("The workflow changed. Reload before continuing.")
        }
        try original.checkApprovalBeforeResume()
        if let authorizationExpiresAt {
            // #5/#5b: Renew remote Participant Host reservations BEFORE committing Coordinator renewal
            // so an offline, revoked, or conflicted remote Host keeps the Run paused safely, and
            // compensate by releasing any already-renewed Hosts if the Run became terminal concurrently.
            var attemptedRenewedHosts: [UUID] = []
            if let roomID = original.effectiveRoomID {
                let remoteAgentsByHost = Dictionary(
                    grouping: original.instances.filter { $0.hostID != store.hostID },
                    by: \.hostID
                ).mapValues { Array(Set($0.map(\.agentID))) }
                if !remoteAgentsByHost.isEmpty {
                    guard let remotePeerClient else {
                        throw AgentWorkflowError("Cross-Host Room workflow execution is unavailable on this Coordinator Host.")
                    }
                    do {
                        for remoteHostID in remoteAgentsByHost.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                            let agentIDs = remoteAgentsByHost[remoteHostID] ?? []
                            guard !agentIDs.isEmpty else { continue }
                            attemptedRenewedHosts.append(remoteHostID)
                            try await remotePeerClient.reserve(
                                remoteHostID,
                                roomID,
                                runID,
                                agentIDs,
                                authorizationExpiresAt
                            )
                        }
                    } catch {
                        let latest = try? await store.snapshot().runs.first(where: { $0.id == runID })
                        if latest == nil || latest?.status.isTerminal == true {
                            await enqueuePendingRemoteReleases(runID: runID, hostIDs: Set(attemptedRenewedHosts))
                            await drainPendingRemoteReleases(at: now())
                        }
                        throw error
                    }
                }
            }
            do {
                original = try await store.update(runID: runID, expectedRevision: expectedRevision) {
                    try $0.renewAuthorization(until: authorizationExpiresAt, now: now())
                }
            } catch {
                if !attemptedRenewedHosts.isEmpty {
                    let latest = try? await store.snapshot().runs.first(where: { $0.id == runID })
                    if latest == nil || latest?.status.isTerminal == true {
                        await enqueuePendingRemoteReleases(runID: runID, hostIDs: Set(attemptedRenewedHosts))
                        await drainPendingRemoteReleases(at: now())
                    }
                }
                throw error
            }
        }
        guard original.status == .paused else {
            throw AgentWorkflowError("Only a paused workflow can continue.")
        }
        guard original.authorizationExpiresAt > now() else {
            throw AgentWorkflowError("This workflow authorization has expired. Open the run and renew authorization before continuing.")
        }
        let directoryContext = try await refreshParticipatingDirectoryContext(for: original)
        let resumeHomeDirectoriesByHostID = directoryContext.homeDirectoriesByHostID
        let resumeSessionDirectories = directoryContext.sessionDirectories
        let initialArchive = try await store.snapshot()
        let hadBackgroundTurns = Set(
            original.invocations.compactMap { call in
                initialArchive.unresolvedBackgroundTurn(for: call) != nil ? call.id : nil
            }
        )
        let recovered = try await recoverResults(original)
        if recovered.hasNewFailure(since: original) || recovered.hasNewInterruption(since: original) {
            return recovered
        }
        let postRecoveryArchive = try await store.snapshot()
        let clearedBackgroundTurn = recovered.invocations.contains { call in
            call.round == recovered.round && [.uncertain, .running].contains(call.status)
                && hadBackgroundTurns.contains(call.id)
                && postRecoveryArchive.unresolvedBackgroundTurn(for: call) == nil
        }
        if clearedBackgroundTurn {
            return recovered
        }
        for invocation in recovered.invocations where invocation.round == recovered.round
            && [.running, .uncertain, .awaitingAcceptance].contains(invocation.status) {
            try await synchronizeEvents(invocation.id)
        }
        let preflight = try await store.snapshot()
        guard let verified = preflight.runs.first(where: { $0.id == runID }) else {
            throw AgentWorkflowError("The workflow changed. Reload before continuing.")
        }
        if verified.hasNewFailure(since: original) || verified.hasNewInterruption(since: original) {
            return verified
        }
        var comparable = verified
        comparable.revision = recovered.revision
        comparable.instances = recovered.instances
        comparable.invocations = recovered.invocations
        guard comparable == recovered, verified.invocations.map(\.id) == recovered.invocations.map(\.id) else {
            throw AgentWorkflowError("The workflow changed. Reload before continuing.")
        }
        let instances = verified.isCrossHost ? preflight.allInstances : preflight.instances
        var reboundInterrupted: [UUID: AgentWorkflowInstance] = [:]
        for call in verified.invocations where call.round == verified.round && call.status == .running && call.interruptedTurnID != nil {
            guard call.interruptionContinued != true || call.stepTurn?.stopped == true else { continue }
            guard let bound = verified.instance(for: call) else {
                throw AgentWorkflowError("Restore the interrupted Agent and clear any draft, question or approval before continuing. Nothing was sent.")
            }
            if let live = instances.first(where: { $0.matchesBinding(bound) }) {
                guard live.readiness == .ready else {
                    throw AgentWorkflowError("Restore the interrupted Agent and clear any draft, question or approval before continuing. Nothing was sent.")
                }
                continue
            }
            guard
                bound.hostID == store.hostID,
                let backgroundRecovery,
                !verified.definition.requiresApproval(call.nodeID),
                backgroundRecovery.originalProcessHasExited(bound),
                let replacement = instances.first(where: { $0.matchesConversation(bound) }),
                replacement.capabilityIssue == nil else {
                throw AgentWorkflowError("Restore the interrupted Agent and clear any draft, question or approval before continuing. Nothing was sent.")
            }
            let inspected = try await backgroundRecovery.liveReadiness(replacement)
            guard
                inspected.matchesBinding(replacement),
                inspected.matchesConversation(bound),
                inspected.capabilityIssue == nil,
                inspected.readiness == .ready else {
                throw AgentWorkflowError("Restore the interrupted Agent and clear any draft, question or approval before continuing. Nothing was sent.")
            }
            reboundInterrupted[call.id] = inspected
        }
        if let automaticRetry {
            let configuration = await retryConfiguration()
            guard
                AgentWorkflowRetryPolicy.candidate(in: verified, configuration: configuration) == automaticRetry,
                preflight.pendingFailure(in: verified) == nil,
                retryBlocker(in: verified, candidate: automaticRetry, instances: instances) == nil else { return verified }
            switch await checkSubsequentManualInput(in: verified, candidate: automaticRetry) {
            case .clear:
                break
            case .unstable:
                return verified
            case .manualContinuation:
                return try await store.update(runID: runID) {
                    guard AgentWorkflowRetryPolicy.candidate(in: $0.run, configuration: configuration) == automaticRetry else { return }
                    $0.suppressAutomaticRetry()
                }
            }
        }
        try Task.checkCancellation()
        var resumedBackgroundMonitoring: [UUID: AgentWorkflowStore.ResumedBackgroundMonitoring] = [:]
        let unresolvedBackgroundCalls = verified.invocations.filter {
            $0.round == verified.round && $0.status == .uncertain && preflight.hasUnresolvedBackgroundCompletion(for: $0)
        }
        for call in unresolvedBackgroundCalls {
            let name = verified.instance(for: call)?.displayName ?? "The Agent"
            guard
                automaticRetry == nil,
                let backgroundRecovery,
                call.nativeTurnID != nil,
                let receipt = preflight.pendingReceipts?[call.id],
                let turn = preflight.unresolvedBackgroundTurn(for: call),
                turn.nativeTurnID == call.resultTurnID,
                turn.transcriptPath == call.resultTranscriptPath,
                let bound = verified.instance(for: call),
                bound.hostID == store.hostID,
                receipt.continuationFailure == nil,
                receipt.continuations?.contains(where: { $0.isRetired != true }) != true,
                !preflight.hasPendingFinalCompletion(for: call),
                !preflight.hasActiveApproval(for: call, in: verified) else {
                throw AgentWorkflowError("\(name): The original background task has no verified completion and its saved reply could not be verified. Check its terminal before continuing; nothing was resent.")
            }
            let status = await backgroundRecovery.backgroundReplyStatus(
                for: call, in: verified, receipt: receipt, turn: turn, bound: bound, archive: preflight
            )
            switch status {
            case .liveBackgroundWorkActive:
                resumedBackgroundMonitoring[call.id] = try await backgroundRecovery.verifyActiveBackgroundMonitoringBeforeCommit(
                    for: call, in: verified, receipt: receipt, turn: turn, bound: bound
                )
            case .verifiable:
                throw AgentWorkflowError("\(name): The original background task has no verified completion. Open this run's details to review its saved reply. Nothing was resent.")
            case .unadoptableRequiresRetry:
                throw AgentWorkflowError("\(name): This acceptance verification step stopped without a verified pass or return-to-loop decision, so its saved reply cannot be adopted. Mark this step for retry to rerun verification, or inspect its terminal; nothing was resent.")
            case .temporarilyUnreviewable:
                let owner = receipt.resolvedCompletionEvidence(for: turn)?.writer ?? bound
                let processesExited = backgroundRecovery.originalProcessHasExited(bound) && backgroundRecovery.originalProcessHasExited(owner)
                if verified.definition.requiresApproval(call.nodeID), !processesExited {
                    throw AgentWorkflowError("\(name): The original background task has no verified completion. Protected approval actions require the original Agent process to finish or exit before reviewing its saved reply. Nothing was resent.")
                }
                if processesExited {
                    throw AgentWorkflowError("\(name): The original background task has no verified completion. Restore the original conversation in its Agent tab before reviewing its saved reply. Nothing was resent.")
                }
                throw AgentWorkflowError("\(name): The original background task has no verified completion and its saved reply is not ready to review yet. Wait for the Agent to become idle or check its terminal. Nothing was resent.")
            case .inspectionUnavailable,
                 .unavailableOrIncomplete,
                 .provenSuperseded:
                throw AgentWorkflowError("\(name): The original background task has no verified completion and its saved reply could not be verified against the native transcript. Check its terminal before continuing; nothing was resent.")
            }
        }
        let run = try await store.resume(
            runID: runID,
            expectedRevision: verified.revision,
            roundLimit: roundLimit,
            now: now(),
            retry: automaticRetry,
            reboundInterrupted: reboundInterrupted,
            resumedBackgroundMonitoring: resumedBackgroundMonitoring,
            reconstructedPendingRetries: reconstructedPendingRetries,
            originalProcessHasExited: backgroundRecovery?.originalProcessHasExited ?? { _ in false },
            hostHomeDirectory: hostHomeDirectory(),
            homeDirectoriesByHostID: resumeHomeDirectoriesByHostID,
            sessionDirectories: resumeSessionDirectories
        )
        guard run.status != .paused else { return run }
        do {
            try await resumeMonitoring(run)
        } catch {
            try await store.update(runID: runID) {
                guard [.running, .finishing].contains($0.run.status), $0.run.controlRevision == run.controlRevision else { return }
                $0.pause(reason: "Could not resume Agent monitoring: \(error.localizedDescription)")
            }
            throw error
        }
        for invocation in run.invocations where automaticRetry == nil && invocation.status == .running && invocation.round == run.round {
            guard
                run.status == .running,
                let turn = invocation.stepTurn, !turn.completionRequested,
                let node = run.definition.nodes.first(where: { $0.id == invocation.nodeID }),
                !run.definition.requiresApproval(node.id),
                node.completion == .explicit || invocation.interruptedTurnID != nil,
                let instance = run.definition.instance(for: node.agentInstanceID, in: instances) else { continue }
            if invocation.interruptionContinued == true, !turn.stopped {
                continue // A verified manual continuation is already running, even if catalog readiness lags.
            }
            var attemptedTurn = turn
            var agentName = instance.displayName
            do {
                let continuationDirContext = try await refreshParticipatingDirectoryContext(for: run)
                let latest = try await store.snapshot()
                let latestPool = run.isCrossHost ? latest.allInstances : latest.instances
                guard
                    let current = latest.runs.first(where: { $0.id == runID }), current.status == .running,
                    current.controlRevision == run.controlRevision,
                    let call = current.invocations.first(where: { $0.id == invocation.id }),
                    call.status == .running, call.round == current.round,
                    latest.unresolvedBackgroundTurn(for: call) == nil,
                    let turn = call.stepTurn, !turn.completionRequested, call.continuationTurnID != turn.id,
                    call.interruptionContinued != true || turn.stopped,
                    let agent = current.definition.instance(for: node.agentInstanceID, in: latestPool), agent.readiness == .ready else { continue }
                attemptedTurn = turn
                agentName = agent.displayName
                if agent.hostID != store.hostID {
                    try await sendRemoteRemindStep(run: current, invocation: call, agent: agent, directoryContext: continuationDirContext)
                } else {
                    try await resumeStep(call, agent)
                }
            } catch {
                try await store.update(runID: runID) { [attemptedTurn, agentName] in
                    guard
                        $0.run.status == .running, $0.run.controlRevision == run.controlRevision,
                        let current = $0.run.invocations.first(where: { $0.id == invocation.id }),
                        current.status == .running, current.stepTurn?.id == attemptedTurn.id,
                        current.stepTurn?.transcriptPath == attemptedTurn.transcriptPath,
                        current.interruptionContinued != true || current.stepTurn?.stopped == true,
                        current.stepTurn?.completionRequested == false else { return }
                    $0.pause(reason: "Could not confirm the continuation for \(agentName). Check its terminal: \(error.localizedDescription)")
                }
                break
            }
        }
        let current = try await store.snapshot().runs.first(where: { $0.id == runID }) ?? run
        guard current.controlRevision == run.controlRevision else { return current }
        await schedule(run.id)
        return try await store.snapshot().runs.first(where: { $0.id == runID }) ?? run
    }

    private func scanLiveAutoRecycleReadiness(for run: AgentWorkflowRun) async -> (busy: Set<UUID>, ready: Set<UUID>) {
        guard let roles = run.provisionedRoles else { return ([], []) }
        let pending = roles.filter { $0.value.autoRecycle == true && $0.value.recycleStatus == nil }
        guard !pending.isEmpty else { return ([], []) }
        var liveInstances: [AgentWorkflowInstance] = []
        if pending.values.contains(where: { ($0.hostID ?? store.hostID) == store.hostID }) {
            let previous = (try? await store.snapshot().instances) ?? []
            if let observations = try? await scan(previous) {
                liveInstances.append(contentsOf: observations.map { $0.instance(hostID: store.hostID, id: UUID()) })
            }
        }
        if let roomID = run.effectiveRoomID, let remotePeerClient {
            let remoteHostIDs = Set(pending.values.compactMap { role -> UUID? in
                let targetHostID = role.hostID ?? store.hostID
                return targetHostID == store.hostID ? nil : targetHostID
            })
            for remoteHostID in remoteHostIDs {
                if let remoteCatalog = try? await remotePeerClient.catalog(remoteHostID, roomID, run.id) {
                    liveInstances.append(contentsOf: remoteCatalog.instances ?? [])
                }
            }
        }
        var busyRoleIDs: Set<UUID> = []
        var readyRoleIDs: Set<UUID> = []
        for (roleID, record) in pending {
            let targetHostID = record.hostID ?? store.hostID
            let bound = record.boundAgentID.flatMap { id in run.instances.first(where: { $0.agentID == id }) }
            let effectiveAgentID = record.boundAgentID ?? bound?.agentID
            let effectivePaneID = record.paneID ?? bound?.paneID
            let effectiveServerID = record.serverID ?? bound?.workspacePane.serverID
            let match = liveInstances.first { candidate in
                if let effectiveAgentID, candidate.agentID == effectiveAgentID {
                    return true
                }
                if
                    let effectivePaneID,
                    let effectiveServerID,
                    candidate.hostID == targetHostID,
                    candidate.paneID == effectivePaneID,
                    candidate.workspacePane.serverID == effectiveServerID {
                    return true
                }
                return false
            }
            if let match {
                if [.busy, .awaitingHuman, .draft].contains(match.readiness) {
                    busyRoleIDs.insert(roleID)
                } else if match.readiness == .ready, match.capabilityIssue == nil {
                    readyRoleIDs.insert(roleID)
                }
            }
        }
        return (busyRoleIDs, readyRoleIDs)
    }

    package func handleRunCompleted(_ runID: UUID) async {
        if let run = try? await store.snapshot().runs.first(where: { $0.id == runID }) {
            await enqueuePendingRemoteReleases(for: run)
            await drainPendingRemoteReleases(at: now())
        }
        await drainPendingAutoRecycles()
    }

    package func end(runID: UUID, expectedRevision: Int) async throws -> AgentWorkflowRun {
        let scannedReadiness: (busy: Set<UUID>, ready: Set<UUID>) = if
            let original = try? await store.snapshot().runs.first(where: { $0.id == runID }),
            original.revision == expectedRevision {
            await scanLiveAutoRecycleReadiness(for: original)
        } else {
            ([], [])
        }
        let ended = try await store.update(
            runID: runID,
            expectedRevision: expectedRevision,
            busyAutoRecycleRoleIDs: scannedReadiness.busy,
            readyAutoRecycleRoleIDs: scannedReadiness.ready
        ) { $0.end() }
        await enqueuePendingRemoteReleases(for: ended)
        await onRunEnded(runID)
        await drainPendingRemoteReleases(at: now())
        await drainPendingAutoRecycles()
        return (try? await store.snapshot().runs.first(where: { $0.id == runID })) ?? ended
    }

    package func drainPendingAutoRecycles() async {
        guard let queue = try? await store.pendingAutoRecycles(), !queue.isEmpty else { return }
        for item in queue {
            if item.hostID != store.hostID, remotePeerClient != nil {
                if let inFlightRelease = inFlightRemoteReleases[item.runID] {
                    await inFlightRelease.task.value
                }
                if pendingRemoteReleases[item.runID]?.contains(item.hostID) == true {
                    continue
                }
                if releasedHostsByRunID[item.runID]?.contains(item.hostID) != true {
                    if (try? await store.pendingRemoteReleases()[item.runID]?.contains(item.hostID)) == true {
                        continue
                    }
                    await enqueuePendingRemoteReleases(runID: item.runID, hostIDs: [item.hostID])
                    await drainPendingRemoteReleases(at: now())
                    if let inFlightRelease = inFlightRemoteReleases[item.runID] {
                        await inFlightRelease.task.value
                    }
                    guard
                        releasedHostsByRunID[item.runID]?.contains(item.hostID) == true,
                        pendingRemoteReleases[item.runID]?.contains(item.hostID) != true else {
                        continue
                    }
                }
            }
            guard inFlightRecycles.insert(item.creationID).inserted else { continue }
            defer { inFlightRecycles.remove(item.creationID) }
            guard let currentItem = try? await store.pendingAutoRecycles().first(where: { $0.creationID == item.creationID }) else {
                continue
            }
            let outcome: RemoteWorkflowRecycleOutcome
            if currentItem.hostID == store.hostID {
                outcome = await performAutoRecycle(currentItem)
            } else if let remotePeerClient, let roomID = currentItem.roomID {
                do {
                    outcome = try await remotePeerClient.recycleProvisionedRole(
                        currentItem.hostID,
                        RemoteWorkflowRecycleRequest(
                            roomID: roomID,
                            runID: currentItem.runID,
                            roleID: currentItem.roleID,
                            creationID: currentItem.creationID,
                            paneID: currentItem.paneID,
                            serverID: currentItem.serverID,
                            expectedAgentID: currentItem.boundAgentID,
                            expectedProcessRuntimeID: currentItem.boundProcessRuntimeID,
                            expectedConversationID: currentItem.boundConversationID,
                            humanTakenOver: currentItem.humanTakenOver,
                            startedAt: currentItem.startedAt
                        )
                    )
                } catch {
                    outcome = .retryLater(reason: error.localizedDescription)
                }
            } else {
                outcome = .skipped(reason: "Remote Participant Host auto-recycle is unavailable on this Coordinator.")
            }
            switch outcome {
            case let .recycled(detail):
                try? await store.resolvePendingAutoRecycle(
                    runID: currentItem.runID,
                    roleID: currentItem.roleID,
                    creationID: currentItem.creationID,
                    status: .recycled,
                    detail: detail,
                    removeFromQueue: true
                )
            case let .skipped(reason):
                try? await store.resolvePendingAutoRecycle(
                    runID: currentItem.runID,
                    roleID: currentItem.roleID,
                    creationID: currentItem.creationID,
                    status: .skipped,
                    detail: reason,
                    removeFromQueue: true
                )
            case let .retryLater(reason):
                try? await store.resolvePendingAutoRecycle(
                    runID: currentItem.runID,
                    roleID: currentItem.roleID,
                    creationID: currentItem.creationID,
                    status: .pending,
                    detail: reason,
                    removeFromQueue: false
                )
            }
        }
    }

    package func deleteRun(id: UUID, expectedRevision: Int) async throws {
        let existing = try await store.snapshot().runs.first(where: { $0.id == id })
        try await store.deleteRun(id: id, expectedRevision: expectedRevision)
        await onRunEnded(id)
        if let existing {
            await enqueuePendingRemoteReleases(for: existing)
            await drainPendingRemoteReleases(at: now())
        }
    }

    package func acknowledgeNotification(runID: UUID, eventID: UUID) async throws {
        try await store.acknowledgeNotification(runID: runID, eventID: eventID, now: now())
    }

    @discardableResult
    package func acknowledgeCompletedNotifications(
        upToSequence: UInt64,
        includeRoomWorkflows: Bool = true
    ) async throws -> Int {
        try await store.acknowledgeCompletedNotifications(
            upToSequence: upToSequence,
            includeRoomWorkflows: includeRoomWorkflows,
            now: now()
        )
    }

    package func attachments(_ ids: [UUID]) async throws -> [AgentWorkflowAttachment] {
        try await store.attachmentMetadata(ids)
    }

    package func attachmentChunk(id: UUID, offset: Int) async throws -> AgentWorkflowAttachmentChunk {
        try await store.attachmentChunk(id: id, offset: offset)
    }

    package func uploadAttachment(_ operation: AgentWorkflowAttachmentUpload) async throws -> (offset: Int, attachment: AgentWorkflowAttachment?) {
        try await store.uploadAttachment(operation)
    }

    package func discardAttachments(_ ids: [UUID]) async throws {
        try await store.discardAttachments(ids)
    }

    package func linkConversion(sourceID: UUID, outputs: [AgentWorkflowConversionOutput]) async throws -> [AgentWorkflowAttachment] {
        try await store.linkConversion(sourceID: sourceID, outputs: outputs)
    }

    package func shutdown() async {
        monitoring?.cancel()
        refreshing?.task.cancel()
        retryWaits.removeAll()
        await monitoring?.value
        monitoring = nil
        _ = try? await refreshing?.task.value
        do {
            try await store.flushPendingHumanEdits()
        } catch {
            reportMonitorFailure("Could not save workflow human-edit protection before shutdown: \(error.localizedDescription)")
        }
        await store.shutdownAttachmentUploads()
    }
}
