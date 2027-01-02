import CtrlxNetworking
import CtrlxServerCore
import Foundation
import os.lock

package struct AgentScheduleNotificationEvent: Equatable, Sendable {
    package let eventID: String
    package let scheduleID: UUID
    package let scheduleName: String
    package let fireID: UUID
    package let outcome: AgentScheduleRunOutcome
    package let eventType: String
    package let title: String
    package let subtitle: String?
    package let body: String
    package let agentID: AgentID?
    package let paneID: String?
    package let target: AgentScheduleNotificationTarget

    package init(
        eventID: String,
        scheduleID: UUID,
        scheduleName: String,
        fireID: UUID,
        outcome: AgentScheduleRunOutcome,
        title: String,
        subtitle: String? = nil,
        body: String,
        agentID: AgentID? = nil,
        paneID: String? = nil,
        target: AgentScheduleNotificationTarget
    ) {
        self.eventID = eventID
        self.scheduleID = scheduleID
        self.scheduleName = scheduleName
        self.fireID = fireID
        self.outcome = outcome
        self.eventType = "schedule.\(outcome.rawValue)"
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.agentID = agentID
        self.paneID = paneID
        self.target = target
    }
}

package struct AgentScheduleWorkflowStartRequest: Sendable {
    package let definitionID: UUID
    package let expectedRevision: Int
    package let requestID: UUID
    package let authorizationExpiresAt: Date
    package let initialInput: AgentWorkflowInput
    package let roleBindings: [UUID: AgentWorkflowTarget]
    package let roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]
    package let expectedInstances: [UUID: AgentWorkflowInstance]
    package let notifyOnAgentCompletion: Bool?
    package let allowDirectoryMismatch: Bool?
    package let confirmedDirectoryFingerprint: String?
    package let forbiddenAutoCreateDirectory: String?
    package let presetOptions: AgentWorkflowPresetOptions?
    package let startRoomID: UUID
}

/// Error thrown strictly BEFORE any terminal input bytes are written or Workflow Run is created
/// when a local chat draft / occupancy conflict appears after preflight (R7).
package struct AgentSchedulePreWriteBusyError: Error, LocalizedError, Equatable, Sendable {
    package let message: String

    package init(_ message: String) {
        self.message = message
    }

    package var errorDescription: String? {
        message
    }
}

/// Single Host-owned scheduler for tracked Agent messages and Workflow starts.
/// Handles all 5 trigger kinds, startup readiness gating, wake hooks, crash/restart
/// reconciliation, busy skip/defer policies, target/revision drift pauses, and
/// deduplicated notifications. Never runs on Relay or iOS, and never merges with OrbiterBot.
package actor AgentScheduleService {
    /// Active defer deadline for the current scheduled dispatch task, allowing final pre-write
    /// hooks (`beforeLaunch`) to abort expired deferred retries before bytes reach the terminal (R11-b).
    @TaskLocal package static var activeDeferDeadline: Date?

    package nonisolated let store: AgentScheduleStore
    private let nowProvider: @Sendable () -> Date
    private let timeZoneProvider: @Sendable () -> TimeZone
    private let pollInterval: Duration
    private let acceptanceTimeoutSeconds: TimeInterval
    private let refreshInstances: @Sendable () async throws -> [AgentWorkflowInstance]
    private let inspectInstance: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    private let checkMessageAvailability: @Sendable (AgentID, AgentWorkflowInstance) async throws -> String?
    private let hasLocalChatDraft: @Sendable (AgentWorkflowInstance) async -> Bool
    private let sendTrackedMessage: @Sendable (UUID, AgentWorkflowInstance, String) async throws -> Void
    private let lookupMessage: @Sendable (UUID) async throws -> AgentMessage?
    private let lookupWorkflowArchive: @Sendable () async throws -> AgentWorkflowArchive
    private let resolveAvailableRooms: (@Sendable () async throws -> [WorkspaceRoom])?
    private let resolveRoomCatalog: @Sendable (UUID) async throws -> [AgentWorkflowInstance]
    private let verifyRoomMembership: (@Sendable (UUID, [AgentID], Bool) async throws -> Void)?
    private let resolveRoomName: @Sendable (UUID) async -> String?
    private let startWorkflow: @Sendable (AgentScheduleWorkflowStartRequest) async throws -> AgentWorkflowRun
    private let orbieDirectoryPath: @Sendable () async -> String?
    private let deliverNotification: @Sendable (AgentScheduleNotificationEvent) async -> Void
    private let onFailure: @Sendable (String) -> Void

    private var hostReady: Bool
    private var didReconcileStartup = false
    private var startupReconciliationInProgress = false
    private var startupReconciliationWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopped = false
    private nonisolated let stoppedFlag = OSAllocatedUnfairLock(initialState: false)
    private var pollTask: Task<Void, Never>?
    /// Atomic in-actor claim lock preventing concurrent double-fire across poll, wake, and `runNow`.
    private var activeScheduleIDs: Set<UUID> = []

    /// Lock-free readable shutdown flag for synchronous pre-write hooks (`beforeLaunch`) (R2).
    package nonisolated var isShuttingDown: Bool {
        stoppedFlag.withLock { $0 }
    }

    package init(
        store: AgentScheduleStore,
        now: @escaping @Sendable () -> Date = { Date() },
        timeZone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent },
        pollInterval: Duration = .seconds(15),
        acceptanceTimeoutSeconds: TimeInterval = 35,
        deferUntilHostReady: Bool = false,
        refreshInstances: @escaping @Sendable () async throws -> [AgentWorkflowInstance],
        inspectInstance: @escaping @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance,
        checkMessageAvailability: @escaping @Sendable (AgentID, AgentWorkflowInstance) async throws -> String?,
        hasLocalChatDraft: @escaping @Sendable (AgentWorkflowInstance) async -> Bool = { _ in false },
        sendTrackedMessage: @escaping @Sendable (UUID, AgentWorkflowInstance, String) async throws -> Void,
        lookupMessage: @escaping @Sendable (UUID) async throws -> AgentMessage?,
        lookupWorkflowArchive: @escaping @Sendable () async throws -> AgentWorkflowArchive,
        resolveAvailableRooms: (@Sendable () async throws -> [WorkspaceRoom])? = nil,
        resolveRoomCatalog: @escaping @Sendable (UUID) async throws -> [AgentWorkflowInstance] = { _ in [] },
        verifyRoomMembership: (@Sendable (UUID, [AgentID], Bool) async throws -> Void)? = nil,
        resolveRoomName: @escaping @Sendable (UUID) async -> String? = { _ in nil },
        startWorkflow: @escaping @Sendable (AgentScheduleWorkflowStartRequest) async throws -> AgentWorkflowRun,
        orbieDirectoryPath: @escaping @Sendable () async -> String? = { nil },
        deliverNotification: @escaping @Sendable (AgentScheduleNotificationEvent) async -> Void = { _ in },
        onFailure: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.store = store
        self.nowProvider = now
        self.timeZoneProvider = timeZone
        self.pollInterval = pollInterval
        self.acceptanceTimeoutSeconds = acceptanceTimeoutSeconds
        self.hostReady = !deferUntilHostReady
        self.refreshInstances = refreshInstances
        self.inspectInstance = inspectInstance
        self.checkMessageAvailability = checkMessageAvailability
        self.hasLocalChatDraft = hasLocalChatDraft
        self.sendTrackedMessage = sendTrackedMessage
        self.lookupMessage = lookupMessage
        self.lookupWorkflowArchive = lookupWorkflowArchive
        self.resolveAvailableRooms = resolveAvailableRooms
        self.resolveRoomCatalog = resolveRoomCatalog
        self.verifyRoomMembership = verifyRoomMembership
        self.resolveRoomName = resolveRoomName
        self.startWorkflow = startWorkflow
        self.orbieDirectoryPath = orbieDirectoryPath
        self.deliverNotification = deliverNotification
        self.onFailure = onFailure
    }

    // MARK: - Lifecycle

    package func startMonitoring() {
        guard !stopped, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.evaluateDueSchedules()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: pollInterval)
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                await self.evaluateDueSchedules()
            }
        }
    }

    package func markHostStartupReady() async {
        guard !stopped else { return }
        let becameReady = !hostReady
        hostReady = true
        if becameReady || !didReconcileStartup {
            await evaluateDueSchedules()
        }
    }

    package func shutdown() {
        stopped = true
        stoppedFlag.withLock { $0 = true }
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - Wire / Operator / CLI Request Handler

    package func handle(
        _ request: ManageAgentSchedules,
        ownerScope: AgentScheduleOwnerScope = .operatorManaged
    ) async throws -> AgentScheduleResponse {
        guard request.version == AgentScheduleWire.version else {
            throw AgentScheduleError("Unsupported schedule protocol version \(request.version).", code: "unsupported_version")
        }
        if let expectedHostID = request.expectedHostID, expectedHostID != store.hostID {
            throw AgentScheduleError("The target Host changed. Reload schedules before retrying.", code: "host_mismatch")
        }
        let tz = timeZoneProvider()
        switch request.operation {
        case .list:
            let all = try await listSchedules()
            return AgentScheduleResponse(
                hostID: store.hostID,
                hostTimeZoneID: tz.identifier,
                schedules: all.map(AgentScheduleSummary.init)
            )
        case .rooms:
            let availableRooms = try await resolveAvailableRooms?() ?? []
            return AgentScheduleResponse(
                hostID: store.hostID,
                hostTimeZoneID: tz.identifier,
                rooms: availableRooms
            )
        case let .show(id):
            guard let item = try await showSchedule(id: id) else {
                throw AgentScheduleError("Schedule was not found.", code: "not_found")
            }
            return AgentScheduleResponse(
                hostID: store.hostID,
                hostTimeZoneID: tz.identifier,
                schedule: item
            )
        case let .history(id):
            let records = try await history(id: id)
            return AgentScheduleResponse(
                hostID: store.hostID,
                hostTimeZoneID: tz.identifier,
                history: records
            )
        case let .create(draft):
            let created = try await createSchedule(draft, ownerScope: ownerScope)
            return AgentScheduleResponse(
                hostID: store.hostID,
                hostTimeZoneID: tz.identifier,
                schedule: created
            )
        case let .update(id, expectedRevision, draft):
            let updated = try await updateSchedule(id: id, expectedRevision: expectedRevision, draft: draft, callerScope: ownerScope)
            return AgentScheduleResponse(
                hostID: store.hostID,
                hostTimeZoneID: tz.identifier,
                schedule: updated
            )
        case let .setEnabled(id, expectedRevision, enabled, reconfirm):
            let updated = try await setEnabled(id: id, expectedRevision: expectedRevision, enabled: enabled, reconfirm: reconfirm, callerScope: ownerScope)
            return AgentScheduleResponse(
                hostID: store.hostID,
                hostTimeZoneID: tz.identifier,
                schedule: updated
            )
        case let .delete(id, expectedRevision):
            let deleted = try await deleteSchedule(id: id, expectedRevision: expectedRevision, callerScope: ownerScope)
            return AgentScheduleResponse(
                hostID: store.hostID,
                hostTimeZoneID: tz.identifier,
                schedule: deleted
            )
        case let .runNow(id, expectedRevision):
            let (updated, record) = try await runNow(id: id, expectedRevision: expectedRevision, callerScope: ownerScope)
            return AgentScheduleResponse(
                hostID: store.hostID,
                hostTimeZoneID: tz.identifier,
                schedule: updated,
                runRecord: record
            )
        }
    }

    // MARK: - CRUD & Manual Execution

    package func listSchedules() async throws -> [AgentSchedule] {
        try await syncTimeZonesIfNeeded()
        await reconcileStaleActiveRunIDs()
        return try await store.schedules().sorted { lhs, rhs in
            if lhs.enabled != rhs.enabled { return lhs.enabled && !rhs.enabled }
            switch (lhs.nextRunAt, rhs.nextRunAt) {
            case let (l?, r?) where l != r: return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.createdAt > rhs.createdAt
            }
        }
    }

    package func showSchedule(id: UUID) async throws -> AgentSchedule? {
        try await syncTimeZonesIfNeeded()
        await reconcileStaleActiveRunIDs(targetID: id)
        return try await store.schedule(id: id)
    }

    package func history(id: UUID) async throws -> [AgentScheduleRunRecord] {
        guard let item = try await store.schedule(id: id) else {
            throw AgentScheduleError("Schedule was not found.", code: "not_found")
        }
        return item.recentRuns
    }

    package func createSchedule(
        _ draft: AgentScheduleDraft,
        ownerScope: AgentScheduleOwnerScope = .operatorManaged
    ) async throws -> AgentSchedule {
        let now = nowProvider()
        let tz = timeZoneProvider()
        let name = try AgentScheduleWire.validateName(draft.name)
        let trigger = draft.trigger.normalized()
        try trigger.validate(referenceDate: now, in: tz)
        try draft.busyPolicy.validate()

        if draft.enabled, case let .once(at) = trigger, at <= now {
            throw AgentScheduleError("One-shot schedule time must be in the future.", code: "expired_trigger")
        }

        let resolvedAction = try await resolveAndPinAction(draft.action, ownerScope: ownerScope)
        let nextRunAt = draft.enabled ? trigger.nextFireDate(after: now, in: tz) : nil
        if draft.enabled && nextRunAt == nil {
            throw AgentScheduleError("Schedule has no reachable future fire time.", code: "expired_trigger")
        }

        let schedule = AgentSchedule(
            id: UUID(),
            hostID: store.hostID,
            revision: 1,
            name: name,
            enabled: draft.enabled,
            needsReconfirmation: false,
            pausedReason: nil,
            ownerScope: ownerScope,
            trigger: trigger,
            timeZoneID: tz.identifier,
            action: resolvedAction,
            busyPolicy: draft.busyPolicy,
            notifyOnCompletion: draft.notifyOnCompletion,
            notifyOnFailure: draft.notifyOnFailure,
            nextRunAt: nextRunAt,
            activeRunID: nil,
            inFlightFire: nil,
            lastRun: nil,
            recentRuns: [],
            createdAt: now,
            updatedAt: now
        )
        return try await store.insert(schedule)
    }

    package func updateSchedule(
        id: UUID,
        expectedRevision: Int,
        draft: AgentScheduleDraft,
        callerScope: AgentScheduleOwnerScope = .operatorManaged
    ) async throws -> AgentSchedule {
        guard let existing = try await store.schedule(id: id) else {
            throw AgentScheduleError("Schedule was not found.", code: "not_found")
        }
        // R4: Bind pre-flight ownership check to exact requested revision before doing any async work.
        guard existing.revision == expectedRevision else {
            throw AgentScheduleError(
                "Schedule changed on the Host (expected revision \(expectedRevision), current \(existing.revision)). Reload and try again.",
                code: "revision_conflict"
            )
        }
        try Self.enforceCallerScope(callerScope, on: existing, updatedAction: draft.action)

        let now = nowProvider()
        let tz = timeZoneProvider()
        let name = try AgentScheduleWire.validateName(draft.name)
        let trigger = draft.trigger.normalized()
        try trigger.validate(referenceDate: now, in: tz)
        try draft.busyPolicy.validate()

        if draft.enabled, case let .once(at) = trigger, at <= now {
            throw AgentScheduleError("One-shot schedule time must be in the future.", code: "expired_trigger")
        }

        // R6: Distinguish target-changing updates from routine metadata/text/trigger edits.
        // Routine edits preserve pinned target snapshots & `needsReconfirmation` so drift cannot be silently accepted.
        let (resolvedAction, targetChanged) = try await resolveActionForUpdate(
            draft: draft.action,
            existing: existing,
            callerScope: callerScope
        )

        let nextNeedsReconfirmation: Bool
        let nextPausedReason: String?
        if targetChanged {
            nextNeedsReconfirmation = false
            nextPausedReason = nil
        } else {
            if existing.needsReconfirmation && draft.enabled {
                let reason = existing.pausedReason ?? "its target or workflow configuration changed"
                throw AgentScheduleError(
                    "This schedule was paused because \(reason). Review the current target and re-confirm before enabling.",
                    code: "needs_reconfirmation"
                )
            }
            nextNeedsReconfirmation = existing.needsReconfirmation
            nextPausedReason = existing.pausedReason
        }

        // R5: Always enforce OrbieDirectoryGuard when an Orbie caller updates or enables a Workflow schedule.
        if callerScope == .orbieManaged || existing.ownerScope == .orbieManaged {
            try await enforceOrbieDirectoryGuardIfNeeded(action: resolvedAction)
        }

        // R4: When Orbie or Operator updates an `.agentSelf` schedule away from the original Agent's
        // self-only envelope (or switches to a Workflow), transfer `ownerScope` so the original Agent
        // cannot later control or run the escalated schedule.
        let updatedOwnerScope: AgentScheduleOwnerScope
        if existing.ownerScope.isAgentSelf && !callerScope.isAgentSelf {
            let staysWithinSelfEnvelope: Bool
            if case let .agentSelf(ownerID, ownerPlugin, ownerConv) = existing.ownerScope,
               case let .sendAgentMessage(msg) = resolvedAction,
               msg.agentID == ownerID,
               msg.expectedPluginID == ownerPlugin,
               msg.expectedConversationID == ownerConv {
                staysWithinSelfEnvelope = true
            } else {
                staysWithinSelfEnvelope = false
            }
            updatedOwnerScope = staysWithinSelfEnvelope ? existing.ownerScope : callerScope
        } else if callerScope == .orbieManaged, case .startWorkflow = resolvedAction, existing.ownerScope != .orbieManaged {
            // Keep OrbieDirectoryGuard permanently attached if Orbie edits target or enables a Workflow schedule.
            updatedOwnerScope = (targetChanged || (!existing.enabled && draft.enabled)) ? .orbieManaged : existing.ownerScope
        } else {
            updatedOwnerScope = existing.ownerScope
        }

        let effectiveEnabled = draft.enabled && !nextNeedsReconfirmation
        // R3: Clear `.deferredWaiting` whenever scheduling/action/policy/enabled changes so an old defer
        // cannot prematurely dispatch a newly edited target or future trigger.
        let clearDeferredWait = !effectiveEnabled
            || trigger != existing.trigger
            || resolvedAction != existing.action
            || draft.busyPolicy != existing.busyPolicy

        // R1: If Host timezone changed while an execution remains in flight across this routine edit,
        // preserve BOTH old `nextRunAt` and old `timeZoneID` so post-settlement sync recomputes `nextRunAt`
        // in the new timezone instead of cementing the stale old-timezone timestamp under the new ID.
        let retainsInFlight = existing.inFlightFire != nil
            && !(clearDeferredWait && existing.inFlightFire?.phase == .deferredWaiting)
        let preserveOldTimeZone = retainsInFlight
            && existing.timeZoneID != tz.identifier
            && trigger == existing.trigger
            && trigger.usesHostCalendarTimeZone

        let effectiveTimeZoneID = preserveOldTimeZone ? existing.timeZoneID : tz.identifier
        let nextRunAt: Date?
        if effectiveEnabled {
            if trigger == existing.trigger,
               existing.enabled,
               let existingNext = existing.nextRunAt,
               (existingNext <= now && resolvedAction == existing.action)
                || (existingNext > now && (preserveOldTimeZone || existing.timeZoneID == tz.identifier || !trigger.usesHostCalendarTimeZone)) {
                nextRunAt = existingNext
            } else {
                nextRunAt = trigger.nextFireDate(after: now, in: tz)
            }
            if nextRunAt == nil {
                throw AgentScheduleError("Schedule has no reachable future fire time.", code: "expired_trigger")
            }
        } else {
            nextRunAt = nil
        }

        return try await store.update(id: id, expectedRevision: expectedRevision, now: now) { schedule in
            // R4: Re-verify caller ownership & action envelope inside the serialized store transaction on the exact committed revision.
            try Self.enforceCallerScope(callerScope, on: schedule, updatedAction: draft.action)
            schedule.name = name
            schedule.enabled = effectiveEnabled
            schedule.needsReconfirmation = nextNeedsReconfirmation
            schedule.pausedReason = nextPausedReason
            schedule.ownerScope = updatedOwnerScope
            schedule.trigger = trigger
            schedule.timeZoneID = effectiveTimeZoneID
            schedule.action = resolvedAction
            schedule.busyPolicy = draft.busyPolicy
            schedule.notifyOnCompletion = draft.notifyOnCompletion
            schedule.notifyOnFailure = draft.notifyOnFailure
            schedule.nextRunAt = nextRunAt
            if clearDeferredWait && schedule.inFlightFire?.phase == .deferredWaiting {
                schedule.inFlightFire = nil
            }
        }
    }

    package func setEnabled(
        id: UUID,
        expectedRevision: Int,
        enabled: Bool,
        reconfirm: Bool = false,
        callerScope: AgentScheduleOwnerScope = .operatorManaged
    ) async throws -> AgentSchedule {
        guard let existing = try await store.schedule(id: id) else {
            throw AgentScheduleError("Schedule was not found.", code: "not_found")
        }
        // R4: Bind pre-flight ownership check to exact requested revision.
        guard existing.revision == expectedRevision else {
            throw AgentScheduleError(
                "Schedule changed on the Host (expected revision \(expectedRevision), current \(existing.revision)). Reload and try again.",
                code: "revision_conflict"
            )
        }
        try Self.enforceCallerScope(callerScope, on: existing, updatedAction: nil)

        let now = nowProvider()
        let tz = timeZoneProvider()

        if !enabled {
            return try await store.update(id: id, expectedRevision: expectedRevision, now: now) { schedule in
                try Self.enforceCallerScope(callerScope, on: schedule, updatedAction: nil)
                schedule.enabled = false
                schedule.nextRunAt = nil
                if schedule.inFlightFire?.phase == .deferredWaiting {
                    schedule.inFlightFire = nil
                }
            }
        }

        var refreshedAction = existing.action
        var updatedOwnerScope = existing.ownerScope
        if existing.needsReconfirmation {
            guard reconfirm else {
                let reason = existing.pausedReason ?? "its target or workflow configuration changed"
                throw AgentScheduleError(
                    "This schedule was paused because \(reason). Review the current target and re-confirm before enabling.",
                    code: "needs_reconfirmation"
                )
            }
            let effectiveScope = callerScope.isAgentSelf ? existing.ownerScope : callerScope
            refreshedAction = try await reconfirmAction(existing.action, ownerScope: effectiveScope)
            if existing.ownerScope.isAgentSelf && !callerScope.isAgentSelf {
                let staysWithinSelfEnvelope: Bool
                if case let .agentSelf(ownerID, ownerPlugin, ownerConv) = existing.ownerScope,
                   case let .sendAgentMessage(msg) = refreshedAction,
                   msg.agentID == ownerID,
                   msg.expectedPluginID == ownerPlugin,
                   msg.expectedConversationID == ownerConv {
                    staysWithinSelfEnvelope = true
                } else {
                    staysWithinSelfEnvelope = false
                }
                if !staysWithinSelfEnvelope {
                    updatedOwnerScope = callerScope
                }
            }
        }

        // R5: Enforce OrbieDirectoryGuard whenever Orbie enables (or reconfirms) any Workflow schedule,
        // even when the schedule was originally created by an Operator.
        if callerScope == .orbieManaged || existing.ownerScope == .orbieManaged {
            try await enforceOrbieDirectoryGuardIfNeeded(action: refreshedAction)
        }

        let trigger = existing.trigger.normalized()
        try trigger.validate(referenceDate: now, in: tz)
        guard let nextRunAt = trigger.nextFireDate(after: now, in: tz) else {
            throw AgentScheduleError("One-shot schedule time is already in the past; update its trigger time before enabling.", code: "expired_trigger")
        }

        return try await store.update(id: id, expectedRevision: expectedRevision, now: now) { schedule in
            try Self.enforceCallerScope(callerScope, on: schedule, updatedAction: nil)
            schedule.enabled = true
            schedule.needsReconfirmation = false
            schedule.pausedReason = nil
            schedule.ownerScope = (callerScope == .orbieManaged && { if case .startWorkflow = refreshedAction { return true }; return false }())
                ? .orbieManaged
                : updatedOwnerScope
            schedule.action = refreshedAction
            schedule.timeZoneID = tz.identifier
            schedule.nextRunAt = nextRunAt
        }
    }

    package func deleteSchedule(
        id: UUID,
        expectedRevision: Int,
        callerScope: AgentScheduleOwnerScope = .operatorManaged
    ) async throws -> AgentSchedule {
        guard let existing = try await store.schedule(id: id) else {
            throw AgentScheduleError("Schedule was not found.", code: "not_found")
        }
        guard existing.revision == expectedRevision else {
            throw AgentScheduleError(
                "Schedule changed on the Host (expected revision \(expectedRevision), current \(existing.revision)). Reload and try again.",
                code: "revision_conflict"
            )
        }
        try Self.enforceCallerScope(callerScope, on: existing, updatedAction: nil)
        return try await store.delete(id: id, expectedRevision: expectedRevision) { current in
            try Self.enforceCallerScope(callerScope, on: current, updatedAction: nil)
        }
    }

    package func runNow(
        id: UUID,
        expectedRevision: Int,
        callerScope: AgentScheduleOwnerScope = .operatorManaged
    ) async throws -> (AgentSchedule, AgentScheduleRunRecord?) {
        guard !stopped else {
            throw AgentScheduleError("The schedule service is shutting down.", code: "shutting_down")
        }
        // R13: Never allow manual runs before Host startup discovery & full recovery reconciliation complete.
        guard hostReady else {
            throw AgentScheduleError("Host schedules are still starting up. Try again shortly.", code: "starting")
        }
        await ensureStartupReconciliation()
        guard !stopped else {
            throw AgentScheduleError("The schedule service is shutting down.", code: "shutting_down")
        }

        guard let existing = try await store.schedule(id: id) else {
            throw AgentScheduleError("Schedule was not found.", code: "not_found")
        }
        guard existing.revision == expectedRevision else {
            throw AgentScheduleError(
                "Schedule changed on the Host (expected revision \(expectedRevision), current \(existing.revision)). Reload and try again.",
                code: "revision_conflict"
            )
        }
        try Self.enforceCallerScope(callerScope, on: existing, updatedAction: nil)
        guard existing.enabled else {
            throw AgentScheduleError("Disabled schedules cannot be run manually. Enable the schedule first.", code: "disabled")
        }
        guard !existing.needsReconfirmation else {
            throw AgentScheduleError("This schedule needs re-confirmation before running.", code: "needs_reconfirmation")
        }
        guard !activeScheduleIDs.contains(id), existing.inFlightFire == nil else {
            throw AgentScheduleError("This schedule already has an execution in progress.", code: "in_flight")
        }

        let enforceOrbieGuard = (existing.ownerScope == .orbieManaged || callerScope == .orbieManaged)
        if enforceOrbieGuard {
            try await enforceOrbieDirectoryGuardIfNeeded(action: existing.action)
        }

        activeScheduleIDs.insert(id)
        defer { activeScheduleIDs.remove(id) }

        let now = nowProvider()
        let record = try await executeScheduleTrigger(
            existing,
            triggerKind: .manual,
            scheduledFor: now,
            now: now,
            enforceOrbieDirectoryGuard: enforceOrbieGuard
        )
        let latest = try await store.schedule(id: id) ?? existing
        return (latest, record)
    }

    /// Coalesced startup reconciliation barrier (R13):
    /// Concurrent callers (poll, wake, `runNow`, message observer) wait until ALL pre-restart
    /// in-flight fires finish reconciling, and each item is pinned to its startup `fireID`.
    private func ensureStartupReconciliation() async {
        if didReconcileStartup || stopped {
            return
        }
        if startupReconciliationInProgress {
            await withCheckedContinuation { continuation in
                startupReconciliationWaiters.append(continuation)
            }
            return
        }
        startupReconciliationInProgress = true
        defer {
            startupReconciliationInProgress = false
            let waiters = startupReconciliationWaiters
            startupReconciliationWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
        let startupTargets: [(scheduleID: UUID, fireID: UUID)]
        if let allSchedules = try? await store.schedules() {
            startupTargets = allSchedules.compactMap { sched in
                guard let fire = sched.inFlightFire else { return nil }
                return (sched.id, fire.fireID)
            }
        } else {
            startupTargets = []
        }
        for target in startupTargets {
            guard !stopped else { return }
            await reconcileInFlight(
                scheduleID: target.scheduleID,
                expectedFireID: target.fireID,
                isRestartRecovery: true
            )
        }
        guard !stopped else { return }
        await reconcileStaleActiveRunIDs()
        guard !stopped else { return }
        didReconcileStartup = true
    }

    // MARK: - Scheduler Evaluation & Wake / Reconciliation

    /// Evaluates due schedules, deferred retries, and in-flight settlements.
    /// Safe to invoke concurrently from polling, `NSWorkspace.didWakeNotification`, and message updates.
    package func evaluateDueSchedules() async {
        guard !stopped, hostReady else { return }

        // Step 1: On first evaluation after startup, coalesce & complete ALL pre-restart recovery BEFORE firing new work (R13).
        await ensureStartupReconciliation()
        guard !stopped else { return }

        // Step 2: Re-check Host timezone changes atomically under the store lock (R1).
        do {
            try await syncTimeZonesIfNeeded()
        } catch {
            onFailure(error.localizedDescription)
        }
        guard !stopped else { return }

        // Step 3: Self-heal any stale `activeRunID` whose Workflow Run is already terminal or deleted (F9).
        await reconcileStaleActiveRunIDs()
        guard !stopped else { return }

        let currentSchedules: [AgentSchedule]
        do {
            currentSchedules = try await store.schedules()
        } catch {
            onFailure(error.localizedDescription)
            return
        }

        let now = nowProvider()
        for schedule in currentSchedules {
            guard !stopped else { return }
            guard !activeScheduleIDs.contains(schedule.id) else { continue }

            // Handle already in-flight fires first.
            if let inFlight = schedule.inFlightFire {
                switch inFlight.phase {
                case .dispatched:
                    await reconcileInFlight(scheduleID: schedule.id, isRestartRecovery: false)
                case .deferredWaiting:
                    await evaluateDeferredFire(scheduleID: schedule.id, now: now)
                }
                continue
            }

            guard schedule.enabled, !schedule.needsReconfirmation else { continue }
            guard let dueAt = schedule.nextRunAt, dueAt <= now else { continue }

            activeScheduleIDs.insert(schedule.id)
            defer { activeScheduleIDs.remove(schedule.id) }

            guard let fresh = try? await store.schedule(id: schedule.id),
                  fresh.enabled,
                  !fresh.needsReconfirmation,
                  fresh.inFlightFire == nil,
                  let freshDueAt = fresh.nextRunAt,
                  freshDueAt <= now else {
                continue
            }

            // TC9: One-shot late by strictly > 24:00:00 (86,400s) is marked `.missed` and auto-disabled.
            if case .once = fresh.trigger, now.timeIntervalSince(freshDueAt) > AgentScheduleWire.oneShotCatchUpWindowSeconds {
                await recordMissedOneShot(fresh, scheduledFor: freshDueAt, now: now)
                continue
            }

            do {
                _ = try await executeScheduleTrigger(
                    fresh,
                    triggerKind: .scheduled,
                    scheduledFor: freshDueAt,
                    now: now,
                    enforceOrbieDirectoryGuard: fresh.ownerScope == .orbieManaged
                )
            } catch {
                onFailure("Schedule '\(fresh.name)' failed: \(error.localizedDescription)")
            }
        }
    }

    /// Hook invoked when `AgentMessageStore` updates a message so pending message fires settle promptly.
    package func handleMessageUpdated(messageID: UUID) async {
        guard !stopped, hostReady else { return }
        await ensureStartupReconciliation()
        guard !stopped else { return }
        guard let all = try? await store.schedules() else { return }
        for schedule in all where schedule.inFlightFire?.phase == .dispatched && schedule.inFlightFire?.fireID == messageID {
            guard !stopped else { return }
            await reconcileInFlight(scheduleID: schedule.id, expectedFireID: messageID, isRestartRecovery: false)
        }
    }

    /// Hook invoked when a Workflow Run reaches a terminal status to clear `activeRunID`.
    package func handleWorkflowRunEnded(runID: UUID) async {
        guard !stopped else { return }
        guard let all = try? await store.schedules() else { return }
        let now = nowProvider()
        for schedule in all where schedule.activeRunID == runID {
            try? await store.clearActiveRunIfMatching(id: schedule.id, runID: runID, now: now)
        }
    }

    /// Clears persisted `activeRunID` references whose Workflow Run is already terminal or deleted,
    /// self-healing missed hooks across restarts, manual End, approval rejection, and `deleteRun` (F9).
    private func reconcileStaleActiveRunIDs(targetID: UUID? = nil) async {
        guard !stopped else { return }
        let candidates: [AgentSchedule]
        if let targetID {
            guard let sched = try? await store.schedule(id: targetID),
                  sched.activeRunID != nil,
                  sched.inFlightFire?.phase != .dispatched else {
                return
            }
            candidates = [sched]
        } else {
            guard let all = try? await store.schedules() else { return }
            candidates = all.filter { $0.activeRunID != nil && $0.inFlightFire?.phase != .dispatched }
            guard !candidates.isEmpty else { return }
        }
        guard let archive = try? await lookupWorkflowArchive() else { return }
        let now = nowProvider()
        for schedule in candidates {
            guard !stopped, let runID = schedule.activeRunID else { continue }
            let stillActive = archive.runs.first(where: { $0.id == runID }).map { !$0.status.isTerminal } ?? false
            if !stillActive {
                try? await store.clearActiveRunIfMatching(id: schedule.id, runID: runID, now: now)
            }
        }
    }

    // MARK: - Core Execution Engine

    private enum PreflightResult {
        case readyMessage(AgentWorkflowInstance)
        case readyWorkflow(expectedInstances: [UUID: AgentWorkflowInstance], clearStaleActiveRunID: UUID?)
        case busy(String)
        case driftPause(String)
        case fatalFailure(String)
    }

    private static func isStaleCommitError(_ error: Error) -> Bool {
        guard let schedErr = error as? AgentScheduleError else { return false }
        return ["revision_conflict", "disabled", "needs_reconfirmation", "not_found", "in_flight", "conflict"].contains(schedErr.code)
    }

    @discardableResult
    private func executeScheduleTrigger(
        _ schedule: AgentSchedule,
        triggerKind: AgentScheduleTriggerKind,
        scheduledFor: Date,
        now: Date,
        enforceOrbieDirectoryGuard: Bool
    ) async throws -> AgentScheduleRunRecord? {
        let tz = timeZoneProvider()
        let nextScheduledRun: Date? = if triggerKind == .scheduled {
            schedule.trigger.isRepeating ? schedule.trigger.nextFireDate(after: now, in: tz) : nil
        } else {
            schedule.nextRunAt
        }
        let disableOneShotAfterScheduled = (triggerKind == .scheduled && !schedule.trigger.isRepeating)

        let preflight = await evaluatePreflight(
            for: schedule,
            now: now,
            enforceOrbieDirectoryGuard: enforceOrbieDirectoryGuard
        )
        // R2: Re-check shutdown right after async preflight so shutdown() prevents new claims & dispatches.
        guard !stopped else {
            if triggerKind == .manual {
                throw AgentScheduleError("The schedule service is shutting down.", code: "shutting_down")
            }
            return nil
        }

        do {
            switch preflight {
            case let .driftPause(reason):
                let fireID = UUID()
                let record = AgentScheduleRunRecord(
                    fireID: fireID,
                    triggerKind: triggerKind,
                    scheduledFor: scheduledFor,
                    startedAt: now,
                    finishedAt: now,
                    outcome: .failed,
                    detail: reason,
                    targetAgentID: targetAgentID(for: schedule)
                )
                let updated = try await store.recordNonDispatchedOutcome(
                    id: schedule.id,
                    expectedRevision: schedule.revision,
                    record: record,
                    nextRunAtUpdate: .some(nil),
                    disableSchedule: true,
                    needsReconfirmation: true,
                    pausedReason: .some(reason),
                    now: now
                )
                await emitNotificationIfNeeded(schedule: updated, record: record)
                return record

            case let .fatalFailure(reason):
                let fireID = UUID()
                let record = AgentScheduleRunRecord(
                    fireID: fireID,
                    triggerKind: triggerKind,
                    scheduledFor: scheduledFor,
                    startedAt: now,
                    finishedAt: now,
                    outcome: .failed,
                    detail: reason,
                    targetAgentID: targetAgentID(for: schedule)
                )
                let updated = try await store.recordNonDispatchedOutcome(
                    id: schedule.id,
                    expectedRevision: schedule.revision,
                    record: record,
                    nextRunAtUpdate: triggerKind == .scheduled ? .some(nextScheduledRun) : nil,
                    disableSchedule: disableOneShotAfterScheduled,
                    now: now
                )
                await emitNotificationIfNeeded(schedule: updated, record: record)
                return record

            case let .busy(reason):
                switch schedule.busyPolicy {
                case .skip:
                    let fireID = UUID()
                    let record = AgentScheduleRunRecord(
                        fireID: fireID,
                        triggerKind: triggerKind,
                        scheduledFor: scheduledFor,
                        startedAt: now,
                        finishedAt: now,
                        outcome: .skipped,
                        detail: reason,
                        targetAgentID: targetAgentID(for: schedule)
                    )
                    let updated = try await store.recordNonDispatchedOutcome(
                        id: schedule.id,
                        expectedRevision: schedule.revision,
                        record: record,
                        nextRunAtUpdate: triggerKind == .scheduled ? .some(nextScheduledRun) : nil,
                        disableSchedule: disableOneShotAfterScheduled,
                        now: now
                    )
                    await emitNotificationIfNeeded(schedule: updated, record: record)
                    return record

                case let .deferRetry(maxDelayMinutes):
                    let fireID = UUID()
                    let deadline = now.addingTimeInterval(TimeInterval(maxDelayMinutes * 60))
                    let inFlight = AgentScheduleInFlightFire(
                        fireID: fireID,
                        triggerKind: triggerKind,
                        scheduledFor: scheduledFor,
                        claimedAt: now,
                        dispatchedAt: nil,
                        phase: .deferredWaiting,
                        deferDeadline: deadline,
                        lastDeferReason: reason,
                        attemptCount: 1,
                        enforceOrbieDirectoryGuard: enforceOrbieDirectoryGuard ? true : nil
                    )
                    // For scheduled triggers, advance `nextRunAt` strictly > now (or nil for one-shot;
                    // keep one-shot enabled until defer settles so disable/delete remains meaningful).
                    _ = try await store.claimFire(
                        id: schedule.id,
                        expectedRevision: schedule.revision,
                        fire: inFlight,
                        advanceNextRunAt: triggerKind == .scheduled ? .some(nextScheduledRun) : nil,
                        disableAfterClaim: false,
                        now: now
                    )
                    return nil
                }

            case let .readyMessage(liveInstance):
                let dispatchNow = nowProvider()
                let fireID = UUID()
                let inFlight = AgentScheduleInFlightFire(
                    fireID: fireID,
                    triggerKind: triggerKind,
                    scheduledFor: scheduledFor,
                    claimedAt: now,
                    dispatchedAt: dispatchNow,
                    phase: .dispatched,
                    deferDeadline: nil,
                    attemptCount: 1,
                    targetSummary: liveInstance.displayName,
                    dispatchedAction: schedule.action
                )
                // Persist claim BEFORE dispatching (TC10 + R2: fails if disabled/edited during preflight!).
                let claimed = try await store.claimFire(
                    id: schedule.id,
                    expectedRevision: schedule.revision,
                    fire: inFlight,
                    advanceNextRunAt: triggerKind == .scheduled ? .some(nextScheduledRun) : nil,
                    disableAfterClaim: disableOneShotAfterScheduled,
                    now: dispatchNow
                )
                // R2: Re-check shutdown right after claimFire before dispatching any message.
                guard !stopped else {
                    if triggerKind == .manual {
                        throw AgentScheduleError("The Host is shutting down.", code: "shutting_down")
                    }
                    return nil
                }
                return await dispatchClaimedMessage(
                    claimedSchedule: claimed,
                    inFlight: inFlight,
                    liveInstance: liveInstance
                )

            case let .readyWorkflow(expectedInstances, clearStaleActiveRunID):
                let dispatchNow = nowProvider()
                let fireID = UUID()
                let inFlight = AgentScheduleInFlightFire(
                    fireID: fireID,
                    triggerKind: triggerKind,
                    scheduledFor: scheduledFor,
                    claimedAt: now,
                    dispatchedAt: dispatchNow,
                    phase: .dispatched,
                    deferDeadline: nil,
                    attemptCount: 1,
                    dispatchedAction: schedule.action,
                    enforceOrbieDirectoryGuard: enforceOrbieDirectoryGuard ? true : nil
                )
                // Persist claim (and stale activeRunID clear) atomically BEFORE dispatching (TC10 + R2).
                let claimed = try await store.claimFire(
                    id: schedule.id,
                    expectedRevision: schedule.revision,
                    fire: inFlight,
                    clearStaleActiveRunID: clearStaleActiveRunID,
                    advanceNextRunAt: triggerKind == .scheduled ? .some(nextScheduledRun) : nil,
                    disableAfterClaim: disableOneShotAfterScheduled,
                    now: dispatchNow
                )
                // R2: Re-check shutdown right after claimFire before starting any Workflow.
                guard !stopped else {
                    if triggerKind == .manual {
                        throw AgentScheduleError("The Host is shutting down.", code: "shutting_down")
                    }
                    return nil
                }
                return await dispatchClaimedWorkflow(
                    claimedSchedule: claimed,
                    inFlight: inFlight,
                    expectedInstances: expectedInstances,
                    enforceOrbieDirectoryGuard: enforceOrbieDirectoryGuard
                )
            }
        } catch {
            if triggerKind == .scheduled && Self.isStaleCommitError(error) {
                // R2: Schedule was disabled/edited/deleted during async preflight; abort cleanly with zero dispatch.
                return nil
            }
            throw error
        }
    }

    private func evaluateDeferredFire(scheduleID: UUID, now: Date) async {
        guard !activeScheduleIDs.contains(scheduleID) else { return }
        activeScheduleIDs.insert(scheduleID)
        defer { activeScheduleIDs.remove(scheduleID) }

        guard let schedule = try? await store.schedule(id: scheduleID),
              schedule.enabled,
              !schedule.needsReconfirmation,
              let inFlight = schedule.inFlightFire,
              inFlight.phase == .deferredWaiting else {
            return
        }

        let tz = timeZoneProvider()
        let isScheduledOneShot = (inFlight.triggerKind == .scheduled && !schedule.trigger.isRepeating)
        let enforceOrbieGuard = (schedule.ownerScope == .orbieManaged || inFlight.enforceOrbieDirectoryGuard == true)

        // R12: Only `.scheduled` deferred fires advance passed recurring `nextRunAt`; `.manual` Run Now
        // must never swallow or alter the schedule's normal recurring `nextRunAt`!
        var advancedNextRun: Date?
        if inFlight.triggerKind == .scheduled,
           schedule.trigger.isRepeating,
           let currentNext = schedule.nextRunAt,
           currentNext <= now {
            advancedNextRun = schedule.trigger.nextFireDate(after: now, in: tz)
        }

        // Check defer deadline: `now >= deadline` (e.g. 5:00 exact) expires -> `.skipped`!
        let deadline = inFlight.deferDeadline ?? inFlight.claimedAt
        if now >= deadline {
            await recordDeferredExpiration(
                schedule: schedule,
                inFlight: inFlight,
                advancedNextRun: advancedNextRun,
                disableSchedule: isScheduledOneShot,
                now: now
            )
            return
        }

        // Still within defer window (`now < deadline`) -> re-check target eligibility.
        let preflight = await evaluatePreflight(
            for: schedule,
            now: now,
            enforceOrbieDirectoryGuard: enforceOrbieGuard
        )
        // R2: Never claim or dispatch after shutdown() completed while preflight was suspended.
        guard !stopped else { return }

        // R11-b: Re-check defer deadline AFTER async preflight completes so expired windows never dispatch.
        let postPreflightNow = nowProvider()
        if postPreflightNow >= deadline {
            await recordDeferredExpiration(
                schedule: schedule,
                inFlight: inFlight,
                advancedNextRun: advancedNextRun,
                disableSchedule: isScheduledOneShot,
                now: postPreflightNow
            )
            return
        }
        switch preflight {
        case let .driftPause(reason):
            let record = AgentScheduleRunRecord(
                fireID: inFlight.fireID,
                triggerKind: inFlight.triggerKind,
                scheduledFor: inFlight.scheduledFor,
                startedAt: inFlight.claimedAt,
                finishedAt: now,
                outcome: .failed,
                detail: reason,
                targetAgentID: targetAgentID(for: schedule)
            )
            do {
                let updated = try await store.recordNonDispatchedOutcome(
                    id: schedule.id,
                    expectedRevision: schedule.revision,
                    record: record,
                    clearInFlightFireID: inFlight.fireID,
                    nextRunAtUpdate: .some(nil),
                    disableSchedule: true,
                    needsReconfirmation: true,
                    pausedReason: .some(reason),
                    now: now
                )
                await emitNotificationIfNeeded(schedule: updated, record: record)
                if !stopped { try? await syncTimeZonesIfNeeded() }
            } catch {
                if !Self.isStaleCommitError(error) {
                    onFailure(error.localizedDescription)
                }
            }

        case let .fatalFailure(reason):
            let record = AgentScheduleRunRecord(
                fireID: inFlight.fireID,
                triggerKind: inFlight.triggerKind,
                scheduledFor: inFlight.scheduledFor,
                startedAt: inFlight.claimedAt,
                finishedAt: now,
                outcome: .failed,
                detail: reason,
                targetAgentID: targetAgentID(for: schedule)
            )
            do {
                let updated = try await store.recordNonDispatchedOutcome(
                    id: schedule.id,
                    expectedRevision: schedule.revision,
                    record: record,
                    clearInFlightFireID: inFlight.fireID,
                    nextRunAtUpdate: advancedNextRun.map { .some($0) },
                    disableSchedule: isScheduledOneShot,
                    now: now
                )
                await emitNotificationIfNeeded(schedule: updated, record: record)
                if !stopped { try? await syncTimeZonesIfNeeded() }
            } catch {
                if !Self.isStaleCommitError(error) {
                    onFailure(error.localizedDescription)
                }
            }

        case let .busy(reason):
            do {
                _ = try await store.updateDeferredWait(
                    id: schedule.id,
                    expectedRevision: schedule.revision,
                    fireID: inFlight.fireID,
                    lastDeferReason: reason,
                    advanceNextRunAt: advancedNextRun,
                    now: now
                )
            } catch {
                if !Self.isStaleCommitError(error) {
                    onFailure(error.localizedDescription)
                }
            }

        case let .readyMessage(liveInstance):
            let dispatchNow = nowProvider()
            var dispatched = inFlight
            dispatched.phase = .dispatched
            dispatched.dispatchedAt = dispatchNow
            dispatched.deferDeadline = nil
            dispatched.attemptCount += 1
            dispatched.targetSummary = liveInstance.displayName
            dispatched.dispatchedAction = schedule.action
            let claimed: AgentSchedule
            do {
                claimed = try await store.claimFire(
                    id: schedule.id,
                    expectedRevision: schedule.revision,
                    fire: dispatched,
                    transitioningFromDeferredFireID: inFlight.fireID,
                    advanceNextRunAt: advancedNextRun.map { .some($0) },
                    disableAfterClaim: isScheduledOneShot,
                    maxAllowedDate: deadline,
                    currentDate: nowProvider,
                    now: dispatchNow
                )
            } catch let err as AgentScheduleError where err.code == "defer_expired" {
                await recordDeferredExpiration(
                    schedule: schedule,
                    inFlight: inFlight,
                    advancedNextRun: advancedNextRun,
                    disableSchedule: isScheduledOneShot,
                    now: nowProvider()
                )
                return
            } catch {
                if !Self.isStaleCommitError(error) {
                    onFailure(error.localizedDescription)
                }
                return
            }
            // R2: Never dispatch if shutdown() ran while claimFire waited on the store lock or disk write.
            guard !stopped else { return }
            // R11-b: Re-check defer deadline AFTER claimFire persistence completes; settle `.skipped` with zero dispatch if expired.
            let postClaimNow = nowProvider()
            if postClaimNow >= deadline {
                await settleExpiredDispatchedFire(
                    schedule: claimed,
                    inFlight: dispatched,
                    reason: inFlight.lastDeferReason,
                    now: postClaimNow
                )
                return
            }
            _ = await dispatchClaimedMessage(
                claimedSchedule: claimed,
                inFlight: dispatched,
                liveInstance: liveInstance,
                deferDeadline: deadline
            )

        case let .readyWorkflow(expectedInstances, clearStaleActiveRunID):
            let dispatchNow = nowProvider()
            var dispatched = inFlight
            dispatched.phase = .dispatched
            dispatched.dispatchedAt = dispatchNow
            dispatched.deferDeadline = nil
            dispatched.attemptCount += 1
            dispatched.dispatchedAction = schedule.action
            dispatched.enforceOrbieDirectoryGuard = enforceOrbieGuard ? true : nil
            let claimed: AgentSchedule
            do {
                claimed = try await store.claimFire(
                    id: schedule.id,
                    expectedRevision: schedule.revision,
                    fire: dispatched,
                    transitioningFromDeferredFireID: inFlight.fireID,
                    clearStaleActiveRunID: clearStaleActiveRunID,
                    advanceNextRunAt: advancedNextRun.map { .some($0) },
                    disableAfterClaim: isScheduledOneShot,
                    maxAllowedDate: deadline,
                    currentDate: nowProvider,
                    now: dispatchNow
                )
            } catch let err as AgentScheduleError where err.code == "defer_expired" {
                await recordDeferredExpiration(
                    schedule: schedule,
                    inFlight: inFlight,
                    advancedNextRun: advancedNextRun,
                    disableSchedule: isScheduledOneShot,
                    now: nowProvider()
                )
                return
            } catch {
                if !Self.isStaleCommitError(error) {
                    onFailure(error.localizedDescription)
                }
                return
            }
            // R2: Never dispatch if shutdown() ran while claimFire waited on the store lock or disk write.
            guard !stopped else { return }
            // R11-b: Re-check defer deadline AFTER claimFire persistence completes; settle `.skipped` with zero dispatch if expired.
            let postClaimNow = nowProvider()
            if postClaimNow >= deadline {
                await settleExpiredDispatchedFire(
                    schedule: claimed,
                    inFlight: dispatched,
                    reason: inFlight.lastDeferReason,
                    now: postClaimNow
                )
                return
            }
            _ = await dispatchClaimedWorkflow(
                claimedSchedule: claimed,
                inFlight: dispatched,
                expectedInstances: expectedInstances,
                enforceOrbieDirectoryGuard: enforceOrbieGuard,
                deferDeadline: deadline
            )
        }
    }

    @discardableResult
    private func settleExpiredDispatchedFire(
        schedule: AgentSchedule,
        inFlight: AgentScheduleInFlightFire,
        reason: String?,
        now: Date
    ) async -> AgentScheduleRunRecord? {
        let detailReason = reason ?? "Target remained busy until defer window expired."
        let record = AgentScheduleRunRecord(
            fireID: inFlight.fireID,
            triggerKind: inFlight.triggerKind,
            scheduledFor: inFlight.scheduledFor,
            startedAt: inFlight.claimedAt,
            finishedAt: now,
            outcome: .skipped,
            detail: "Deferred retry expired: \(detailReason)",
            targetAgentID: targetAgentID(for: schedule)
        )
        if let updated = try? await store.settleFire(
            id: schedule.id,
            fireID: inFlight.fireID,
            record: record,
            now: now
        ) {
            await emitNotificationIfNeeded(schedule: updated, record: record)
            if !stopped { try? await syncTimeZonesIfNeeded() }
            return record
        }
        return nil
    }

    private func recordDeferredExpiration(
        schedule: AgentSchedule,
        inFlight: AgentScheduleInFlightFire,
        advancedNextRun: Date?,
        disableSchedule: Bool,
        now: Date
    ) async {
        let reason = inFlight.lastDeferReason ?? "Target remained busy until defer window expired."
        let record = AgentScheduleRunRecord(
            fireID: inFlight.fireID,
            triggerKind: inFlight.triggerKind,
            scheduledFor: inFlight.scheduledFor,
            startedAt: inFlight.claimedAt,
            finishedAt: now,
            outcome: .skipped,
            detail: "Deferred retry expired: \(reason)",
            targetAgentID: targetAgentID(for: schedule)
        )
        do {
            let updated = try await store.recordNonDispatchedOutcome(
                id: schedule.id,
                expectedRevision: schedule.revision,
                record: record,
                clearInFlightFireID: inFlight.fireID,
                nextRunAtUpdate: advancedNextRun.map { .some($0) },
                disableSchedule: disableSchedule,
                now: now
            )
            await emitNotificationIfNeeded(schedule: updated, record: record)
            if !stopped { try? await syncTimeZonesIfNeeded() }
        } catch {
            if !Self.isStaleCommitError(error) {
                onFailure(error.localizedDescription)
            }
        }
    }

    private func dispatchClaimedMessage(
        claimedSchedule: AgentSchedule,
        inFlight: AgentScheduleInFlightFire,
        liveInstance: AgentWorkflowInstance,
        deferDeadline: Date? = nil
    ) async -> AgentScheduleRunRecord? {
        guard !stopped else { return nil }
        if let deferDeadline, nowProvider() >= deferDeadline {
            return await settleExpiredDispatchedFire(
                schedule: claimedSchedule,
                inFlight: inFlight,
                reason: inFlight.lastDeferReason,
                now: nowProvider()
            )
        }
        let activeAction = inFlight.dispatchedAction ?? claimedSchedule.action
        guard case let .sendAgentMessage(action) = activeAction else { return nil }
        do {
            try await Self.$activeDeferDeadline.withValue(deferDeadline) {
                try await sendTrackedMessage(inFlight.fireID, liveInstance, action.text)
            }
        } catch is CancellationError {
            // Leave `inFlightFire` intact for restart reconciliation; never re-send.
            return nil
        } catch let busyError as AgentSchedulePreWriteBusyError {
            guard !stopped else { return nil }
            // R7 & R11-a: Pre-write validation blocked dispatch before ANY bytes reached the terminal.
            // Confirm no native acceptance occurred and apply the schedule's configured busyPolicy!
            let existingMsg = try? await lookupMessage(inFlight.fireID)
            if existingMsg == nil || (existingMsg?.status == .failed && existingMsg?.nativeEvent == nil) {
                return await handlePreWriteBusyAbort(
                    claimedSchedule: claimedSchedule,
                    inFlight: inFlight,
                    reason: busyError.localizedDescription,
                    targetAgentID: action.agentID,
                    mintFreshDeferredFireID: existingMsg != nil,
                    deferDeadline: deferDeadline
                )
            }
            return await reconcileInFlight(scheduleID: claimedSchedule.id, expectedFireID: inFlight.fireID, isRestartRecovery: false, fallbackFailureReason: busyError.localizedDescription)
        } catch {
            // R2: If Host shut down while sendTrackedMessage was in flight, leave `.dispatched` for restart reconciliation.
            guard !stopped else { return nil }
            // Check whether a message record actually exists in the ledger before settling.
            if let settled = await reconcileInFlight(scheduleID: claimedSchedule.id, expectedFireID: inFlight.fireID, isRestartRecovery: false, fallbackFailureReason: error.localizedDescription) {
                return settled
            }
            let now = nowProvider()
            let record = AgentScheduleRunRecord(
                fireID: inFlight.fireID,
                triggerKind: inFlight.triggerKind,
                scheduledFor: inFlight.scheduledFor,
                startedAt: inFlight.claimedAt,
                finishedAt: now,
                outcome: .failed,
                detail: error.localizedDescription,
                messageID: inFlight.fireID,
                targetAgentID: action.agentID
            )
            if let updated = try? await store.settleFire(
                id: claimedSchedule.id,
                fireID: inFlight.fireID,
                record: record,
                now: now
            ) {
                await emitNotificationIfNeeded(schedule: updated, record: record)
                if !stopped { try? await syncTimeZonesIfNeeded() }
                return record
            }
            return nil
        }
        return await reconcileInFlight(scheduleID: claimedSchedule.id, expectedFireID: inFlight.fireID, isRestartRecovery: false)
    }

    /// Handles a proven zero-write pre-dispatch busy/draft abort by honoring `claimedSchedule.busyPolicy` (R7, R11-a).
    /// Binds deferred reversion to `claimedSchedule.revision` so concurrent user edits/disables are never overwritten (R7/R3).
    private func handlePreWriteBusyAbort(
        claimedSchedule: AgentSchedule,
        inFlight: AgentScheduleInFlightFire,
        reason: String,
        targetAgentID: AgentID?,
        mintFreshDeferredFireID: Bool = false,
        deferDeadline: Date? = nil
    ) async -> AgentScheduleRunRecord? {
        let now = nowProvider()
        if case let .deferRetry(maxDelayMinutes) = claimedSchedule.busyPolicy {
            let deadline = deferDeadline ?? inFlight.deferDeadline ?? inFlight.claimedAt.addingTimeInterval(TimeInterval(maxDelayMinutes * 60))
            if now < deadline {
                let reverted = AgentScheduleInFlightFire(
                    fireID: mintFreshDeferredFireID ? UUID() : inFlight.fireID,
                    triggerKind: inFlight.triggerKind,
                    scheduledFor: inFlight.scheduledFor,
                    claimedAt: inFlight.claimedAt,
                    dispatchedAt: nil,
                    phase: .deferredWaiting,
                    deferDeadline: deadline,
                    lastDeferReason: reason,
                    attemptCount: inFlight.attemptCount,
                    targetSummary: inFlight.targetSummary,
                    dispatchedAction: nil,
                    enforceOrbieDirectoryGuard: inFlight.enforceOrbieDirectoryGuard
                )
                let restoreOneShot = (inFlight.triggerKind == .scheduled && !claimedSchedule.trigger.isRepeating)
                if (try? await store.revertDispatchedFireToDeferred(
                    id: claimedSchedule.id,
                    expectedRevision: claimedSchedule.revision,
                    fireID: inFlight.fireID,
                    deferredFire: reverted,
                    restoreEnabled: restoreOneShot,
                    now: now
                )) != nil {
                    return nil
                }
            }
        }
        let record = AgentScheduleRunRecord(
            fireID: inFlight.fireID,
            triggerKind: inFlight.triggerKind,
            scheduledFor: inFlight.scheduledFor,
            startedAt: inFlight.claimedAt,
            finishedAt: now,
            outcome: .skipped,
            detail: reason,
            targetAgentID: targetAgentID
        )
        if let updated = try? await store.settleFire(
            id: claimedSchedule.id,
            fireID: inFlight.fireID,
            record: record,
            now: now
        ) {
            await emitNotificationIfNeeded(schedule: updated, record: record)
            if !stopped { try? await syncTimeZonesIfNeeded() }
            return record
        }
        return nil
    }

    private func dispatchClaimedWorkflow(
        claimedSchedule: AgentSchedule,
        inFlight: AgentScheduleInFlightFire,
        expectedInstances: [UUID: AgentWorkflowInstance],
        enforceOrbieDirectoryGuard: Bool,
        deferDeadline: Date? = nil
    ) async -> AgentScheduleRunRecord? {
        guard !stopped else { return nil }
        if let deferDeadline, nowProvider() >= deferDeadline {
            return await settleExpiredDispatchedFire(
                schedule: claimedSchedule,
                inFlight: inFlight,
                reason: inFlight.lastDeferReason,
                now: nowProvider()
            )
        }
        let activeAction = inFlight.dispatchedAction ?? claimedSchedule.action
        guard case let .startWorkflow(action) = activeAction else { return nil }
        // R7 sibling: Re-check local chat drafts on bound local workflow roles right before creating a Run.
        for instance in expectedInstances.values where instance.hostID == store.hostID {
            if await hasLocalChatDraft(instance) {
                return await handlePreWriteBusyAbort(
                    claimedSchedule: claimedSchedule,
                    inFlight: inFlight,
                    reason: "Bound workflow Agent '\(instance.displayName)' has an unsent local chat draft.",
                    targetAgentID: instance.agentID,
                    deferDeadline: deferDeadline
                )
            }
        }
        // R2 & R11-b: Re-check shutdown and defer deadline after async draft checks before querying directories or starting Workflow.
        guard !stopped else { return nil }
        if let deferDeadline, nowProvider() >= deferDeadline {
            return await settleExpiredDispatchedFire(
                schedule: claimedSchedule,
                inFlight: inFlight,
                reason: inFlight.lastDeferReason,
                now: nowProvider()
            )
        }
        let startTime = nowProvider()
        let forbiddenDir = enforceOrbieDirectoryGuard ? await orbieDirectoryPath() : nil
        guard !stopped else { return nil }
        if let deferDeadline, nowProvider() >= deferDeadline {
            return await settleExpiredDispatchedFire(
                schedule: claimedSchedule,
                inFlight: inFlight,
                reason: inFlight.lastDeferReason,
                now: nowProvider()
            )
        }
        let startRequest = AgentScheduleWorkflowStartRequest(
            definitionID: action.definitionID,
            expectedRevision: action.expectedRevision,
            requestID: inFlight.fireID,
            authorizationExpiresAt: startTime.addingTimeInterval(TimeInterval(action.authorizationDurationSeconds)),
            initialInput: AgentWorkflowInput(text: action.initialInputText, attachmentIDs: []),
            roleBindings: action.roleBindings,
            roleLaunchSpecs: action.roleLaunchSpecs,
            expectedInstances: expectedInstances,
            notifyOnAgentCompletion: action.notifyOnAgentCompletion,
            allowDirectoryMismatch: action.allowDirectoryMismatch,
            confirmedDirectoryFingerprint: action.confirmedDirectoryFingerprint,
            forbiddenAutoCreateDirectory: forbiddenDir,
            presetOptions: action.presetOptions,
            startRoomID: action.roomID
        )
        do {
            let run = try await startWorkflow(startRequest)
            let finishedAt = nowProvider()
            let record = AgentScheduleRunRecord(
                fireID: inFlight.fireID,
                triggerKind: inFlight.triggerKind,
                scheduledFor: inFlight.scheduledFor,
                startedAt: inFlight.claimedAt,
                finishedAt: finishedAt,
                outcome: .succeeded,
                detail: "Started workflow run \(run.definition.name).",
                workflowRunID: run.id
            )
            let initialActiveRunID: UUID? = run.status.isTerminal ? nil : run.id
            do {
                if let updated = try await store.settleFire(
                    id: claimedSchedule.id,
                    fireID: inFlight.fireID,
                    record: record,
                    activeRunIDUpdate: .some(initialActiveRunID),
                    now: finishedAt
                ) {
                    if let activeRunID = updated.activeRunID, activeRunID == run.id {
                        await reconcileStaleActiveRunIDs(targetID: updated.id)
                    }
                    await emitNotificationIfNeeded(schedule: updated, record: record)
                    if !stopped { try? await syncTimeZonesIfNeeded() }
                }
            } catch {
                // TC10: Settlement write failure preserves `inFlightFire` on disk for idempotent reconciliation.
                onFailure("Could not persist schedule settlement: \(error.localizedDescription)")
            }
            return record
        } catch is CancellationError {
            return nil
        } catch {
            // Re-check whether a Run was actually created for `requestID == fireID` (run.id == requestID) before marking failed.
            if let existingRun = try? await lookupWorkflowArchive().runs.first(where: { $0.id == inFlight.fireID }) {
                let finishedAt = nowProvider()
                let record = AgentScheduleRunRecord(
                    fireID: inFlight.fireID,
                    triggerKind: inFlight.triggerKind,
                    scheduledFor: inFlight.scheduledFor,
                    startedAt: inFlight.claimedAt,
                    finishedAt: finishedAt,
                    outcome: .succeeded,
                    detail: "Started workflow run \(existingRun.definition.name).",
                    workflowRunID: existingRun.id
                )
                let initialActiveRunID: UUID? = existingRun.status.isTerminal ? nil : existingRun.id
                if let updated = try? await store.settleFire(
                    id: claimedSchedule.id,
                    fireID: inFlight.fireID,
                    record: record,
                    activeRunIDUpdate: .some(initialActiveRunID),
                    now: finishedAt
                ) {
                    if let activeRunID = updated.activeRunID, activeRunID == existingRun.id {
                        await reconcileStaleActiveRunIDs(targetID: updated.id)
                    }
                    await emitNotificationIfNeeded(schedule: updated, record: record)
                    if !stopped { try? await syncTimeZonesIfNeeded() }
                }
                return record
            }
            let finishedAt = nowProvider()
            let record = AgentScheduleRunRecord(
                fireID: inFlight.fireID,
                triggerKind: inFlight.triggerKind,
                scheduledFor: inFlight.scheduledFor,
                startedAt: inFlight.claimedAt,
                finishedAt: finishedAt,
                outcome: .failed,
                detail: error.localizedDescription
            )
            do {
                if let updated = try await store.settleFire(
                    id: claimedSchedule.id,
                    fireID: inFlight.fireID,
                    record: record,
                    now: finishedAt
                ) {
                    await emitNotificationIfNeeded(schedule: updated, record: record)
                    if !stopped { try? await syncTimeZonesIfNeeded() }
                }
            } catch {
                onFailure("Could not persist schedule failure: \(error.localizedDescription)")
            }
            return record
        }
    }

    /// Reconciles an in-flight `.dispatched` fire against `AgentMessageStore` or `AgentWorkflowStore`.
    /// Uses immutable `dispatchedAction` snapshot (R3), measures timeout from `dispatchedAt` (R10),
    /// and settles atomically so stale concurrent calls never overwrite an already-settled success (R14).
    @discardableResult
    private func reconcileInFlight(
        scheduleID: UUID,
        expectedFireID: UUID? = nil,
        isRestartRecovery: Bool,
        fallbackFailureReason: String? = nil
    ) async -> AgentScheduleRunRecord? {
        guard let schedule = try? await store.schedule(id: scheduleID),
              let inFlight = schedule.inFlightFire else {
            return nil
        }
        // R13: Pin startup reconciliation strictly to the pre-restart fireID snapshot.
        if let expectedFireID, inFlight.fireID != expectedFireID {
            return nil
        }

        // Deferred wait on restart keeps its original `deferDeadline` (TC12, TC17).
        if inFlight.phase == .deferredWaiting {
            if isRestartRecovery {
                let now = nowProvider()
                let deadline = inFlight.deferDeadline ?? inFlight.claimedAt
                if now >= deadline {
                    await evaluateDeferredFire(scheduleID: scheduleID, now: now)
                }
            }
            return nil
        }

        let now = nowProvider()
        // R10: Timeout budget starts when the fire actually transitioned to `.dispatched`, NOT during defer wait.
        let dispatchBaseline = inFlight.dispatchedAt ?? inFlight.claimedAt
        // R3: Always reconcile against the immutable action snapshot captured at dispatch time.
        let activeAction = inFlight.dispatchedAction ?? schedule.action
        switch activeAction {
        case let .sendAgentMessage(action):
            let message = try? await lookupMessage(inFlight.fireID)
            if let message {
                if Self.isVerifiedMessageAccepted(message, expectedAction: action) {
                    let record = AgentScheduleRunRecord(
                        fireID: inFlight.fireID,
                        triggerKind: inFlight.triggerKind,
                        scheduledFor: inFlight.scheduledFor,
                        startedAt: inFlight.claimedAt,
                        finishedAt: now,
                        outcome: .succeeded,
                        detail: "Message accepted by \(action.displayName ?? action.agentID.rawValue).",
                        messageID: message.id,
                        targetAgentID: action.agentID
                    )
                    return await commitSettlement(schedule: schedule, inFlight: inFlight, record: record, activeRunIDUpdate: nil, now: now)
                }
                if message.status == .failed && message.nativeEvent == nil {
                    let record = AgentScheduleRunRecord(
                        fireID: inFlight.fireID,
                        triggerKind: inFlight.triggerKind,
                        scheduledFor: inFlight.scheduledFor,
                        startedAt: inFlight.claimedAt,
                        finishedAt: now,
                        outcome: .failed,
                        detail: message.issue ?? fallbackFailureReason ?? "Message was not written to the Agent.",
                        messageID: message.id,
                        targetAgentID: action.agentID
                    )
                    return await commitSettlement(schedule: schedule, inFlight: inFlight, record: record, activeRunIDUpdate: nil, now: now)
                }
                if message.status == .uncertain || message.status == .cancelled {
                    let record = AgentScheduleRunRecord(
                        fireID: inFlight.fireID,
                        triggerKind: inFlight.triggerKind,
                        scheduledFor: inFlight.scheduledFor,
                        startedAt: inFlight.claimedAt,
                        finishedAt: now,
                        outcome: .uncertain,
                        detail: message.issue ?? "Message delivery could not be verified; nothing was resent.",
                        messageID: message.id,
                        targetAgentID: action.agentID
                    )
                    return await commitSettlement(schedule: schedule, inFlight: inFlight, record: record, activeRunIDUpdate: nil, now: now)
                }
                // Still `.pending`, `.writing`, or `.awaitingAcceptance`:
                if isRestartRecovery || now.timeIntervalSince(dispatchBaseline) >= acceptanceTimeoutSeconds {
                    let detail = isRestartRecovery
                        ? "Host restarted before the Agent confirmed this message. Check the Agent terminal; nothing was resent."
                        : "Timed out waiting for native acceptance confirmation. Check the Agent terminal; nothing was resent."
                    let record = AgentScheduleRunRecord(
                        fireID: inFlight.fireID,
                        triggerKind: inFlight.triggerKind,
                        scheduledFor: inFlight.scheduledFor,
                        startedAt: inFlight.claimedAt,
                        finishedAt: now,
                        outcome: .uncertain,
                        detail: detail,
                        messageID: message.id,
                        targetAgentID: action.agentID
                    )
                    return await commitSettlement(schedule: schedule, inFlight: inFlight, record: record, activeRunIDUpdate: nil, now: now)
                }
                // Keep waiting for native `.submitted` verification without marking succeeded!
                return nil
            } else {
                // No message record found in `AgentMessageStore`:
                if let fallbackFailureReason {
                    let record = AgentScheduleRunRecord(
                        fireID: inFlight.fireID,
                        triggerKind: inFlight.triggerKind,
                        scheduledFor: inFlight.scheduledFor,
                        startedAt: inFlight.claimedAt,
                        finishedAt: now,
                        outcome: .failed,
                        detail: fallbackFailureReason,
                        messageID: inFlight.fireID,
                        targetAgentID: action.agentID
                    )
                    return await commitSettlement(schedule: schedule, inFlight: inFlight, record: record, activeRunIDUpdate: nil, now: now)
                }
                if isRestartRecovery || now.timeIntervalSince(dispatchBaseline) >= acceptanceTimeoutSeconds {
                    let record = AgentScheduleRunRecord(
                        fireID: inFlight.fireID,
                        triggerKind: inFlight.triggerKind,
                        scheduledFor: inFlight.scheduledFor,
                        startedAt: inFlight.claimedAt,
                        finishedAt: now,
                        outcome: .uncertain,
                        detail: "Scheduled message claim was interrupted before delivery could be confirmed; nothing was resent.",
                        messageID: inFlight.fireID,
                        targetAgentID: action.agentID
                    )
                    return await commitSettlement(schedule: schedule, inFlight: inFlight, record: record, activeRunIDUpdate: nil, now: now)
                }
                return nil
            }

        case .startWorkflow:
            let archive = try? await lookupWorkflowArchive()
            if let existingRun = archive?.runs.first(where: { $0.id == inFlight.fireID }) {
                let record = AgentScheduleRunRecord(
                    fireID: inFlight.fireID,
                    triggerKind: inFlight.triggerKind,
                    scheduledFor: inFlight.scheduledFor,
                    startedAt: inFlight.claimedAt,
                    finishedAt: now,
                    outcome: .succeeded,
                    detail: "Started workflow run \(existingRun.definition.name).",
                    workflowRunID: existingRun.id
                )
                let settled = await commitSettlement(
                    schedule: schedule,
                    inFlight: inFlight,
                    record: record,
                    activeRunIDUpdate: .some(existingRun.status.isTerminal ? nil : existingRun.id),
                    now: now
                )
                if settled != nil, !existingRun.status.isTerminal {
                    await reconcileStaleActiveRunIDs(targetID: schedule.id)
                }
                return settled
            }
            if isRestartRecovery || now.timeIntervalSince(dispatchBaseline) >= acceptanceTimeoutSeconds {
                let record = AgentScheduleRunRecord(
                    fireID: inFlight.fireID,
                    triggerKind: inFlight.triggerKind,
                    scheduledFor: inFlight.scheduledFor,
                    startedAt: inFlight.claimedAt,
                    finishedAt: now,
                    outcome: .uncertain,
                    detail: "Workflow start was interrupted before a Run could be verified; nothing was started again."
                )
                return await commitSettlement(schedule: schedule, inFlight: inFlight, record: record, activeRunIDUpdate: nil, now: now)
            }
            return nil
        }
    }

    private func commitSettlement(
        schedule: AgentSchedule,
        inFlight: AgentScheduleInFlightFire,
        record: AgentScheduleRunRecord,
        activeRunIDUpdate: UUID??,
        now: Date
    ) async -> AgentScheduleRunRecord? {
        do {
            // R14: Atomic compare-and-set on `inFlightFire?.fireID == fireID && phase == .dispatched`.
            // If another concurrent reconciliation already settled this fire, skip without overwriting or notifying.
            guard let updated = try await store.settleFire(
                id: schedule.id,
                fireID: inFlight.fireID,
                record: record,
                activeRunIDUpdate: activeRunIDUpdate,
                now: now
            ) else {
                return nil
            }
            await emitNotificationIfNeeded(schedule: updated, record: record)
            if !stopped { try? await syncTimeZonesIfNeeded() }
            return record
        } catch {
            onFailure("Could not persist schedule settlement: \(error.localizedDescription)")
            return nil
        }
    }

    /// True ONLY when `AgentMessageService` positively verified native submission receipt
    /// matching the pinned Agent identity (NEVER true for `.awaitingAcceptance` or wrong-session receipts!).
    package static func isVerifiedMessageAccepted(
        _ message: AgentMessage,
        expectedAction: AgentScheduleMessageAction
    ) -> Bool {
        guard
            message.agentID == expectedAction.agentID,
            message.instance.pluginID == expectedAction.expectedPluginID,
            !message.instance.conversationID.isEmpty,
            message.instance.conversationID == expectedAction.expectedConversationID,
            message.instance.workingDirectory == expectedAction.expectedWorkingDirectory,
            message.nativeEvent != nil else {
            return false
        }
        switch message.status {
        case .running, .succeeded:
            return true
        case .failed:
            // Post-acceptance turn failure (has nativeEvent + completedAt) still proves acceptance (TC13).
            return message.completedAt != nil
        case .pending, .writing, .awaitingAcceptance, .uncertain, .cancelled:
            return false
        }
    }

    private func recordMissedOneShot(_ schedule: AgentSchedule, scheduledFor: Date, now: Date) async {
        let record = AgentScheduleRunRecord(
            fireID: UUID(),
            triggerKind: .scheduled,
            scheduledFor: scheduledFor,
            startedAt: now,
            finishedAt: now,
            outcome: .missed,
            detail: "One-shot schedule missed by more than 24 hours and was disabled.",
            targetAgentID: targetAgentID(for: schedule)
        )
        do {
            let updated = try await store.recordNonDispatchedOutcome(
                id: schedule.id,
                expectedRevision: schedule.revision,
                record: record,
                nextRunAtUpdate: .some(nil),
                disableSchedule: true,
                now: now
            )
            await emitNotificationIfNeeded(schedule: updated, record: record)
        } catch {
            if !Self.isStaleCommitError(error) {
                onFailure(error.localizedDescription)
            }
        }
    }

    // MARK: - Preflight & Drift Checks

    /// Shared live availability check for both message targets and bound Workflow roles (R11).
    private func availabilityBusyReason(
        for live: AgentWorkflowInstance,
        isLocal: Bool,
        requireCapabilities: Bool
    ) async -> String? {
        if let capIssue = live.capabilityIssue {
            return capIssue
        }
        if requireCapabilities {
            guard let capabilities = live.capabilities, capabilities.maximumInputBytes > 0 else {
                return "Bound workflow Agent '\(live.displayName)' capabilities could not be verified."
            }
        }
        if let inputIssue = live.inputIssue {
            return inputIssue
        }
        if isLocal, await hasLocalChatDraft(live) {
            return "Target Agent \(live.displayName) has an unsent local chat draft."
        }
        switch live.readiness {
        case .ready:
            break
        case .busy:
            return "Target Agent \(live.displayName) is currently busy."
        case .draft:
            return "Target Agent \(live.displayName) has an unsent terminal draft."
        case .awaitingHuman:
            return "Target Agent \(live.displayName) is waiting for a human answer or approval."
        case .unavailable:
            return "Target Agent \(live.displayName) input is currently unavailable."
        }
        if isLocal {
            do {
                if let occupancyIssue = try await checkMessageAvailability(live.agentID, live) {
                    return occupancyIssue
                }
            } catch {
                return "Could not verify target Agent availability: \(error.localizedDescription)"
            }
        }
        return nil
    }

    private func evaluatePreflight(
        for schedule: AgentSchedule,
        now: Date,
        enforceOrbieDirectoryGuard: Bool
    ) async -> PreflightResult {
        switch schedule.action {
        case let .sendAgentMessage(action):
            do {
                try AgentScheduleWire.validatePlainText(action.text)
            } catch {
                return .fatalFailure(error.localizedDescription)
            }

            let instances: [AgentWorkflowInstance]
            do {
                instances = try await refreshInstances()
            } catch {
                return .busy("Could not verify target Agent state: \(error.localizedDescription)")
            }

            guard let candidate = instances.first(where: { $0.agentID == action.agentID && $0.hostID == store.hostID }) else {
                return .busy("Target Agent \(action.displayName ?? action.agentID.rawValue) is offline or exited.")
            }

            if let driftReason = messageIdentityDriftReason(candidate: candidate, expected: action) {
                return .driftPause(driftReason)
            }

            let live: AgentWorkflowInstance
            do {
                live = try await inspectInstance(candidate)
            } catch {
                return .busy("Target Agent \(candidate.displayName) could not be inspected: \(error.localizedDescription)")
            }

            if let driftReason = messageIdentityDriftReason(candidate: live, expected: action) {
                return .driftPause(driftReason)
            }

            do {
                try AgentScheduleWire.validateMessageDeliverySize(action.text, pluginMaximumInputBytes: live.capabilities?.maximumInputBytes)
            } catch {
                return .fatalFailure(error.localizedDescription)
            }

            if let busyReason = await availabilityBusyReason(for: live, isLocal: true, requireCapabilities: false) {
                return .busy(busyReason)
            }

            return .readyMessage(live)

        case let .startWorkflow(action):
            do {
                try AgentScheduleWire.validatePlainText(action.initialInputText, fieldName: "Workflow initial input", allowEmpty: true)
            } catch {
                return .fatalFailure(error.localizedDescription)
            }

            let archive: AgentWorkflowArchive
            do {
                archive = try await lookupWorkflowArchive()
            } catch {
                return .busy("Could not read workflow store: \(error.localizedDescription)")
            }

            // TC23: Enforce at most 1 non-terminal Workflow Run per schedule via dedicated `activeRunID`.
            var clearStaleActiveRunID: UUID?
            if let activeRunID = schedule.activeRunID {
                if let activeRun = archive.runs.first(where: { $0.id == activeRunID }), !activeRun.status.isTerminal {
                    return .busy("Previous workflow run '\(activeRun.definition.name)' is still \(activeRun.status.rawValue).")
                } else {
                    clearStaleActiveRunID = activeRunID
                }
            }

            // Verify workflow definition still exists at exact pinned revision (D3, TC22).
            let resolvedDefinition: AgentWorkflowDefinition
            do {
                if let custom = archive.definitions.first(where: { $0.id == action.definitionID }) {
                    guard custom.revision == action.expectedRevision else {
                        return .driftPause("Workflow configuration '\(custom.name)' changed (revision \(action.expectedRevision) → \(custom.revision)). Re-confirm to use the updated version.")
                    }
                } else if let scenario = AgentWorkflowScenario.builtIn(id: action.definitionID) {
                    guard AgentWorkflowScenario.currentVersion == action.expectedRevision else {
                        return .driftPause("Built-in workflow preset '\(scenario.title)' changed (version \(action.expectedRevision) → \(AgentWorkflowScenario.currentVersion)). Re-confirm to use the updated version.")
                    }
                } else {
                    return .driftPause("Workflow configuration '\(action.definitionName ?? action.definitionID.uuidString)' was deleted. Re-confirm or delete this schedule.")
                }
                resolvedDefinition = try archive.resolvedStartDefinition(
                    id: action.definitionID,
                    expectedRevision: action.expectedRevision,
                    presetOptions: action.presetOptions,
                    startRoomID: action.roomID
                ).definition
            } catch {
                return .driftPause("Workflow configuration changed or is no longer valid: \(error.localizedDescription)")
            }

            let expanded: AgentWorkflowDefinition
            do {
                expanded = try resolvedDefinition.applyingRoleOverrides(
                    bindings: action.roleBindings.isEmpty ? nil : action.roleBindings,
                    launchSpecs: action.roleLaunchSpecs.isEmpty ? nil : action.roleLaunchSpecs,
                    allowsCrossHost: true
                )
            } catch {
                return .driftPause("Saved workflow role bindings are no longer compatible: \(error.localizedDescription)")
            }

            // TC44 (W4): Reject any attachment references inside the expanded configuration.
            if !expanded.attachmentIDs.isEmpty {
                return .driftPause("Scheduled workflows support plain text only; remove attachments from '\(expanded.name)'.")
            }

            // R5: Re-verify OrbieDirectoryGuard for Orbie-owned schedules AND Orbie-triggered runs.
            if enforceOrbieDirectoryGuard, let orbieDir = await orbieDirectoryPath(), !orbieDir.isEmpty {
                do {
                    try validateOrbieWorkflowDirectories(
                        definition: expanded,
                        pinnedSnapshots: action.pinnedRoleSnapshots,
                        orbieDirectory: orbieDir
                    )
                } catch {
                    return .fatalFailure(error.localizedDescription)
                }
            }

            // R9-a: Verify target Room existence AND every participating Agent's Room membership
            // (both pinned bound roles AND `.fork` `.agent(forkTarget)` sources) BEFORE fetching Room catalogs.
            if let verifyRoomMembership {
                let effectiveLaunchSpecs = expanded.agentLaunchSpecs ?? action.roleLaunchSpecs
                let boundAgentIDs = action.pinnedRoleSnapshots.values.map(\.agentID)
                let memberIDs = workflowRoomMemberIDs(
                    definition: expanded,
                    boundAgentIDs: boundAgentIDs,
                    launchSpecs: effectiveLaunchSpecs
                )
                let requiresFresh = workflowRequiresFreshRoomVerification(
                    memberAgentIDs: memberIDs,
                    launchSpecs: effectiveLaunchSpecs
                )
                do {
                    try await verifyRoomMembership(action.roomID, memberIDs, requiresFresh)
                } catch let err as AgentScheduleError where err.code == "room_unavailable" {
                    return .busy(err.localizedDescription)
                } catch {
                    return .driftPause("Target Room or bound workflow Agent membership changed: \(error.localizedDescription)")
                }
            }

            // Resolve live instances for every pinned bound role (local and cross-Host).
            var localInstances: [AgentWorkflowInstance] = []
            var roomInstances: [AgentWorkflowInstance] = []
            let hasLocalPinned = action.pinnedRoleSnapshots.values.contains { $0.hostID == store.hostID }
            let hasRemotePinned = action.pinnedRoleSnapshots.values.contains { $0.hostID != store.hostID }
            if hasLocalPinned {
                do {
                    localInstances = try await refreshInstances()
                } catch {
                    return .busy("Could not inspect local Agents: \(error.localizedDescription)")
                }
            }
            if hasRemotePinned {
                do {
                    roomInstances = try await resolveRoomCatalog(action.roomID)
                } catch {
                    return .busy("Could not inspect remote Room Agents: \(error.localizedDescription)")
                }
            }

            var expectedInstances: [UUID: AgentWorkflowInstance] = [:]
            for (roleID, pinned) in action.pinnedRoleSnapshots {
                let isLocal = (pinned.hostID == store.hostID)
                let pool = isLocal ? localInstances : roomInstances
                guard let candidate = pool.first(where: { $0.agentID == pinned.agentID && $0.hostID == pinned.hostID }) else {
                    return .busy("Bound workflow Agent '\(pinned.displayName ?? pinned.agentID.rawValue)' is temporarily offline.")
                }

                let verified: AgentWorkflowInstance
                if isLocal {
                    do {
                        verified = try await inspectInstance(candidate)
                    } catch {
                        return .busy("Bound workflow Agent '\(candidate.displayName)' could not be inspected.")
                    }
                } else {
                    verified = candidate
                }

                guard pinned.matchesLiveIdentity(
                    pluginID: verified.pluginID,
                    conversationID: verified.conversationID,
                    workingDirectory: verified.workingDirectory
                ) else {
                    return .driftPause(
                        "Bound workflow Agent '\(pinned.displayName ?? pinned.agentID.rawValue)' changed plugin, conversation, or working directory. Re-confirm to use the new Agent state."
                    )
                }

                // R11: Enforce complete readiness, capability, input, local draft, and occupancy checks
                // so busy local & remote bound roles honor skip / deferRetry instead of failing on start!
                if let busyReason = await availabilityBusyReason(for: verified, isLocal: isLocal, requireCapabilities: true) {
                    return .busy(busyReason)
                }
                expectedInstances[roleID] = verified
            }

            return .readyWorkflow(expectedInstances: expectedInstances, clearStaleActiveRunID: clearStaleActiveRunID)
        }
    }

    private func messageIdentityDriftReason(
        candidate: AgentWorkflowInstance,
        expected: AgentScheduleMessageAction
    ) -> String? {
        let label = expected.displayName ?? expected.agentID.rawValue
        if candidate.pluginID != expected.expectedPluginID {
            return "Target Agent '\(label)' changed plugin (\(expected.expectedPluginID) → \(candidate.pluginID)). Re-confirm before sending."
        }
        if candidate.conversationID.isEmpty || candidate.conversationID != expected.expectedConversationID {
            return "Target Agent '\(label)' switched conversations. Re-confirm before sending."
        }
        if candidate.workingDirectory != expected.expectedWorkingDirectory {
            return "Target Agent '\(label)' changed working directory. Re-confirm before sending."
        }
        return nil
    }

    // MARK: - Save / Reconfirm Resolution & Authorization

    private static func enforceCallerScope(
        _ callerScope: AgentScheduleOwnerScope,
        on existing: AgentSchedule,
        updatedAction: AgentScheduleActionDraft?
    ) throws {
        switch callerScope {
        case .operatorManaged, .orbieManaged:
            return
        case let .agentSelf(callerAgentID, callerPluginID, callerConversationID):
            guard existing.ownerScope.matchesAgentSelf(
                agentID: callerAgentID,
                pluginID: callerPluginID,
                conversationID: callerConversationID
            ) else {
                throw AgentScheduleError(
                    "Agents may only manage their own self-created schedules for their current active conversation.",
                    code: "permission_denied"
                )
            }
            // R4 defense-in-depth: existing persisted action must still be a plain-text message targeting
            // this exact caller + plugin + conversation across all management operations (run-now, enable, disable, delete, update).
            guard case let .sendAgentMessage(existingMsg) = existing.action,
                  existingMsg.agentID == callerAgentID,
                  existingMsg.expectedPluginID == callerPluginID,
                  existingMsg.expectedConversationID == callerConversationID else {
                throw AgentScheduleError(
                    "Agents may only manage their own self-created plain-text message schedules for their current active conversation.",
                    code: "permission_denied"
                )
            }
            if let updatedAction {
                guard case let .sendAgentMessage(targetAgentID, _) = updatedAction, targetAgentID == callerAgentID else {
                    throw AgentScheduleError(
                        "Agents may only schedule plain-text messages to themselves; changing target or action type is forbidden.",
                        code: "permission_denied"
                    )
                }
            }
        }
    }

    /// Resolves action updates without silently re-pinning drifted targets on routine metadata/text edits (R6).
    private func resolveActionForUpdate(
        draft: AgentScheduleActionDraft,
        existing: AgentSchedule,
        callerScope: AgentScheduleOwnerScope
    ) async throws -> (action: AgentScheduleAction, targetChanged: Bool) {
        switch (existing.action, draft) {
        case let (.sendAgentMessage(oldMsg), .sendAgentMessage(agentID, newText)) where agentID == oldMsg.agentID:
            try AgentScheduleWire.validatePlainText(newText, fieldName: "Message text", allowEmpty: false)
            if newText != oldMsg.text {
                var pluginMaxBytes: Int?
                if let instances = try? await refreshInstances(),
                   let live = instances.first(where: { $0.agentID == agentID && $0.hostID == store.hostID }) {
                    pluginMaxBytes = live.capabilities?.maximumInputBytes
                }
                try AgentScheduleWire.validateMessageDeliverySize(newText, pluginMaximumInputBytes: pluginMaxBytes)
            }
            return (
                .sendAgentMessage(AgentScheduleMessageAction(
                    agentID: oldMsg.agentID,
                    displayName: oldMsg.displayName,
                    expectedPluginID: oldMsg.expectedPluginID,
                    expectedConversationID: oldMsg.expectedConversationID,
                    expectedWorkingDirectory: oldMsg.expectedWorkingDirectory,
                    text: newText
                )),
                false
            )

        case let (
            .startWorkflow(oldWF),
            .startWorkflow(
                definitionID,
                roomID,
                initialInputText,
                presetOptions,
                roleBindings,
                roleLaunchSpecs,
                authorizationDurationSeconds,
                notifyOnAgentCompletion,
                allowDirectoryMismatch,
                confirmedDirectoryFingerprint
            )
        ):
            let normalizedPresetOptions: AgentWorkflowPresetOptions?
            if let scenario = AgentWorkflowScenario.builtIn(id: definitionID) {
                normalizedPresetOptions = try presetOptions?.normalizedOrNil(for: scenario)
            } else {
                guard presetOptions == nil else {
                    throw AgentScheduleError("Preset options are only supported for built-in workflow presets.", code: "invalid_schedule")
                }
                normalizedPresetOptions = nil
            }
            let sameTargetStructure = definitionID == oldWF.definitionID
                && roomID == oldWF.roomID
                && normalizedPresetOptions == oldWF.presetOptions
                && roleBindings == oldWF.roleBindings
                && roleLaunchSpecs == oldWF.roleLaunchSpecs
            if sameTargetStructure {
                try AgentScheduleWire.validatePlainText(initialInputText, fieldName: "Workflow initial input", allowEmpty: true)
                guard (AgentScheduleWire.minimumAuthorizationDurationSeconds...AgentScheduleWire.maximumAuthorizationDurationSeconds).contains(authorizationDurationSeconds) else {
                    throw AgentScheduleError(
                        "Authorization duration must be between \(AgentScheduleWire.minimumAuthorizationDurationSeconds)s and \(AgentScheduleWire.maximumAuthorizationDurationSeconds)s.",
                        code: "invalid_schedule"
                    )
                }
                return (
                    .startWorkflow(AgentScheduleWorkflowAction(
                        definitionID: oldWF.definitionID,
                        definitionName: oldWF.definitionName,
                        expectedRevision: oldWF.expectedRevision,
                        presetOptions: oldWF.presetOptions,
                        roomID: oldWF.roomID,
                        roomName: oldWF.roomName,
                        initialInputText: initialInputText,
                        roleBindings: oldWF.roleBindings,
                        roleLaunchSpecs: oldWF.roleLaunchSpecs,
                        pinnedRoleSnapshots: oldWF.pinnedRoleSnapshots,
                        authorizationDurationSeconds: authorizationDurationSeconds,
                        notifyOnAgentCompletion: notifyOnAgentCompletion,
                        allowDirectoryMismatch: allowDirectoryMismatch,
                        confirmedDirectoryFingerprint: confirmedDirectoryFingerprint
                    )),
                    false
                )
            }
            let effectiveScope = (callerScope == .orbieManaged) ? .orbieManaged : (callerScope == .operatorManaged ? .operatorManaged : existing.ownerScope)
            let resolved = try await resolveAndPinAction(draft, ownerScope: effectiveScope)
            return (resolved, true)

        default:
            let effectiveScope = (callerScope == .orbieManaged) ? .orbieManaged : (callerScope == .operatorManaged ? .operatorManaged : existing.ownerScope)
            let resolved = try await resolveAndPinAction(draft, ownerScope: effectiveScope)
            return (resolved, true)
        }
    }

    private func resolveAndPinAction(
        _ draft: AgentScheduleActionDraft,
        ownerScope: AgentScheduleOwnerScope
    ) async throws -> AgentScheduleAction {
        switch draft {
        case let .sendAgentMessage(agentID, text):
            try AgentScheduleWire.validatePlainText(text, fieldName: "Message text", allowEmpty: false)
            if case let .agentSelf(ownerAgentID, ownerPluginID, ownerConversationID) = ownerScope {
                guard agentID == ownerAgentID else {
                    throw AgentScheduleError("Agents may only schedule messages to themselves.", code: "permission_denied")
                }
                let instances = try await refreshInstances()
                guard let candidate = instances.first(where: { $0.agentID == ownerAgentID && $0.hostID == store.hostID }) else {
                    throw AgentScheduleError("Could not locate your live Agent instance.", code: "not_found")
                }
                let live = try await inspectInstance(candidate)
                guard live.pluginID == ownerPluginID, !live.conversationID.isEmpty, live.conversationID == ownerConversationID else {
                    throw AgentScheduleError("Agent conversation changed while verifying ownership.", code: "permission_denied")
                }
                guard !live.workingDirectory.isEmpty else {
                    throw AgentScheduleError("Target Agent has no verified working directory.", code: "invalid_target")
                }
                try AgentScheduleWire.validateMessageDeliverySize(text, pluginMaximumInputBytes: live.capabilities?.maximumInputBytes)
                return .sendAgentMessage(AgentScheduleMessageAction(
                    agentID: live.agentID,
                    displayName: live.displayName,
                    expectedPluginID: live.pluginID,
                    expectedConversationID: live.conversationID,
                    expectedWorkingDirectory: live.workingDirectory,
                    text: text
                ))
            }

            let instances = try await refreshInstances()
            guard let candidate = instances.first(where: { $0.agentID == agentID && $0.hostID == store.hostID }) else {
                throw AgentScheduleError("Target Agent '\(agentID.rawValue)' was not found on this Host.", code: "not_found")
            }
            let live = try await inspectInstance(candidate)
            guard !live.conversationID.isEmpty else {
                throw AgentScheduleError("Target Agent '\(live.displayName)' must have an active native conversation before scheduling.", code: "invalid_target")
            }
            guard !live.workingDirectory.isEmpty else {
                throw AgentScheduleError("Target Agent '\(live.displayName)' has no verified working directory.", code: "invalid_target")
            }
            try AgentScheduleWire.validateMessageDeliverySize(text, pluginMaximumInputBytes: live.capabilities?.maximumInputBytes)
            return .sendAgentMessage(AgentScheduleMessageAction(
                agentID: live.agentID,
                displayName: live.displayName,
                expectedPluginID: live.pluginID,
                expectedConversationID: live.conversationID,
                expectedWorkingDirectory: live.workingDirectory,
                text: text
            ))

        case let .startWorkflow(
            definitionID,
            roomID,
            initialInputText,
            presetOptions,
            roleBindings,
            roleLaunchSpecs,
            authorizationDurationSeconds,
            notifyOnAgentCompletion,
            allowDirectoryMismatch,
            confirmedDirectoryFingerprint
        ):
            if ownerScope.isAgentSelf {
                throw AgentScheduleError("Ordinary Agents cannot create or update Workflow schedules.", code: "permission_denied")
            }
            try AgentScheduleWire.validatePlainText(initialInputText, fieldName: "Workflow initial input", allowEmpty: true)
            guard (AgentScheduleWire.minimumAuthorizationDurationSeconds...AgentScheduleWire.maximumAuthorizationDurationSeconds).contains(authorizationDurationSeconds) else {
                throw AgentScheduleError(
                    "Authorization duration must be between \(AgentScheduleWire.minimumAuthorizationDurationSeconds)s and \(AgentScheduleWire.maximumAuthorizationDurationSeconds)s.",
                    code: "invalid_schedule"
                )
            }

            let archive = try await lookupWorkflowArchive()
            let baseRevision: Int
            let normalizedPresetOptions: AgentWorkflowPresetOptions?
            if let scenario = AgentWorkflowScenario.builtIn(id: definitionID) {
                baseRevision = AgentWorkflowScenario.currentVersion
                normalizedPresetOptions = try presetOptions?.normalizedOrNil(for: scenario)
            } else if let custom = archive.definitions.first(where: { $0.id == definitionID }) {
                guard presetOptions == nil else {
                    throw AgentScheduleError("Preset options are only supported for built-in workflow presets.", code: "invalid_schedule")
                }
                baseRevision = custom.revision
                normalizedPresetOptions = nil
            } else {
                throw AgentScheduleError("Workflow configuration '\(definitionID.uuidString)' was not found.", code: "not_found")
            }

            let resolved = try archive.resolvedStartDefinition(
                id: definitionID,
                expectedRevision: baseRevision,
                presetOptions: normalizedPresetOptions,
                startRoomID: roomID
            )
            let expanded = try resolved.definition.applyingRoleOverrides(
                bindings: roleBindings.isEmpty ? nil : roleBindings,
                launchSpecs: roleLaunchSpecs.isEmpty ? nil : roleLaunchSpecs,
                allowsCrossHost: true
            )

            // TC44 (W4): Reject any attachment references in the expanded configuration.
            guard expanded.attachmentIDs.isEmpty else {
                throw AgentScheduleError(
                    "Scheduled workflows support plain text only; '\(expanded.name)' contains attachments.",
                    code: "attachments_unsupported"
                )
            }

            // TC31: Enforce OrbieDirectoryGuard on Orbie-owned Workflow schedules.
            if ownerScope == .orbieManaged, let orbieDir = await orbieDirectoryPath(), !orbieDir.isEmpty {
                try validateOrbieWorkflowDirectories(definition: expanded, pinnedSnapshots: [:], orbieDirectory: orbieDir)
            }

            // R9-a: Always verify Room existence and bound role membership on save/reconfirm
            // — including all-Auto-create workflows (empty bound list) and before remote Room catalog lookups.
            var boundTargetAgentIDs: [AgentID] = []
            for role in expanded.agents where expanded.agentInstanceIDs.contains(role.id) {
                if expanded.agentLaunchSpecs?[role.id] != nil {
                    continue
                }
                guard let target = expanded.agentTargets?[role.id] else {
                    throw AgentScheduleError("Role '\(role.name)' must be bound to an Agent or configured for auto-create.", code: "invalid_target")
                }
                boundTargetAgentIDs.append(target.agentID)
            }
            if let verifyRoomMembership {
                let effectiveLaunchSpecs = expanded.agentLaunchSpecs ?? roleLaunchSpecs
                let memberIDs = workflowRoomMemberIDs(
                    definition: expanded,
                    boundAgentIDs: boundTargetAgentIDs,
                    launchSpecs: effectiveLaunchSpecs
                )
                let requiresFresh = workflowRequiresFreshRoomVerification(
                    memberAgentIDs: memberIDs,
                    launchSpecs: effectiveLaunchSpecs
                )
                try await verifyRoomMembership(roomID, memberIDs, requiresFresh)
            }

            // Pin every bound (non-auto-create) role's live identity (plugin, non-empty conversation, workingDirectory).
            var localInstances: [AgentWorkflowInstance]?
            var roomInstances: [AgentWorkflowInstance]?
            var pinnedSnapshots: [UUID: AgentSchedulePinnedAgent] = [:]

            for role in expanded.agents where expanded.agentInstanceIDs.contains(role.id) {
                if expanded.agentLaunchSpecs?[role.id] != nil {
                    continue
                }
                guard let target = expanded.agentTargets?[role.id] else {
                    throw AgentScheduleError("Role '\(role.name)' must be bound to an Agent or configured for auto-create.", code: "invalid_target")
                }
                let pool: [AgentWorkflowInstance]
                if target.hostID == store.hostID {
                    if let cached = localInstances {
                        pool = cached
                    } else {
                        let loaded = try await refreshInstances()
                        localInstances = loaded
                        pool = loaded
                    }
                } else {
                    if let cached = roomInstances {
                        pool = cached
                    } else {
                        let loaded = try await resolveRoomCatalog(roomID)
                        roomInstances = loaded
                        pool = loaded
                    }
                }
                guard let candidate = pool.first(where: { $0.agentID == target.agentID && $0.hostID == target.hostID }) else {
                    throw AgentScheduleError("Role '\(role.name)' target Agent '\(target.agentID.rawValue)' is not currently available.", code: "invalid_target")
                }
                let live = (target.hostID == store.hostID) ? try await inspectInstance(candidate) : candidate
                guard !live.conversationID.isEmpty else {
                    throw AgentScheduleError("Role '\(role.name)' target Agent '\(live.displayName)' must have an active conversation before scheduling.", code: "invalid_target")
                }
                guard !live.workingDirectory.isEmpty else {
                    throw AgentScheduleError("Role '\(role.name)' target Agent '\(live.displayName)' has no verified working directory.", code: "invalid_target")
                }
                pinnedSnapshots[role.id] = AgentSchedulePinnedAgent(
                    agentID: live.agentID,
                    hostID: live.hostID,
                    pluginID: live.pluginID,
                    conversationID: live.conversationID,
                    workingDirectory: live.workingDirectory,
                    displayName: live.displayName
                )
            }

            let roomName = await resolveRoomName(roomID)
            if ownerScope == .orbieManaged, let orbieDir = await orbieDirectoryPath(), !orbieDir.isEmpty {
                try validateOrbieWorkflowDirectories(
                    definition: expanded,
                    pinnedSnapshots: pinnedSnapshots,
                    orbieDirectory: orbieDir
                )
            }
            return .startWorkflow(AgentScheduleWorkflowAction(
                definitionID: definitionID,
                definitionName: expanded.name,
                expectedRevision: baseRevision,
                presetOptions: normalizedPresetOptions,
                roomID: roomID,
                roomName: roomName,
                initialInputText: initialInputText,
                roleBindings: roleBindings,
                roleLaunchSpecs: roleLaunchSpecs,
                pinnedRoleSnapshots: pinnedSnapshots,
                authorizationDurationSeconds: authorizationDurationSeconds,
                notifyOnAgentCompletion: notifyOnAgentCompletion,
                allowDirectoryMismatch: allowDirectoryMismatch,
                confirmedDirectoryFingerprint: confirmedDirectoryFingerprint
            ))
        }
    }

    private func reconfirmAction(
        _ existing: AgentScheduleAction,
        ownerScope: AgentScheduleOwnerScope
    ) async throws -> AgentScheduleAction {
        switch existing {
        case let .sendAgentMessage(msg):
            return try await resolveAndPinAction(
                .sendAgentMessage(agentID: msg.agentID, text: msg.text),
                ownerScope: ownerScope
            )
        case let .startWorkflow(wf):
            return try await resolveAndPinAction(
                .startWorkflow(
                    definitionID: wf.definitionID,
                    roomID: wf.roomID,
                    initialInputText: wf.initialInputText,
                    presetOptions: wf.presetOptions,
                    roleBindings: wf.roleBindings,
                    roleLaunchSpecs: wf.roleLaunchSpecs,
                    authorizationDurationSeconds: wf.authorizationDurationSeconds,
                    notifyOnAgentCompletion: wf.notifyOnAgentCompletion,
                    allowDirectoryMismatch: wf.allowDirectoryMismatch,
                    confirmedDirectoryFingerprint: wf.confirmedDirectoryFingerprint
                ),
                ownerScope: ownerScope
            )
        }
    }

    private func enforceOrbieDirectoryGuardIfNeeded(action: AgentScheduleAction) async throws {
        guard case let .startWorkflow(wf) = action else { return }
        guard let orbieDir = await orbieDirectoryPath(), !orbieDir.isEmpty else { return }
        for (_, spec) in wf.roleLaunchSpecs {
            if let explicitDir = spec.workingDirectory, !explicitDir.isEmpty {
                try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
                    explicitDir,
                    orbieDirectory: orbieDir,
                    roleName: nil
                )
            }
        }
        if !wf.roleLaunchSpecs.isEmpty {
            for pinned in wf.pinnedRoleSnapshots.values where !pinned.workingDirectory.isEmpty {
                try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
                    pinned.workingDirectory,
                    orbieDirectory: orbieDir,
                    roleName: pinned.displayName
                )
            }
        }
        if let archive = try? await lookupWorkflowArchive(),
           let resolved = try? archive.resolvedStartDefinition(
               id: wf.definitionID,
               expectedRevision: wf.expectedRevision,
               presetOptions: wf.presetOptions,
               startRoomID: wf.roomID
           ).definition,
           let expanded = try? resolved.applyingRoleOverrides(
               bindings: wf.roleBindings.isEmpty ? nil : wf.roleBindings,
               launchSpecs: wf.roleLaunchSpecs.isEmpty ? nil : wf.roleLaunchSpecs,
               allowsCrossHost: true
           ) {
            try validateOrbieWorkflowDirectories(
                definition: expanded,
                pinnedSnapshots: wf.pinnedRoleSnapshots,
                orbieDirectory: orbieDir
            )
        }
    }

    private func validateOrbieWorkflowDirectories(
        definition: AgentWorkflowDefinition,
        pinnedSnapshots: [UUID: AgentSchedulePinnedAgent],
        orbieDirectory: String
    ) throws {
        if let specs = definition.agentLaunchSpecs, !specs.isEmpty {
            for (roleID, spec) in specs {
                let roleName = definition.agents.first(where: { $0.id == roleID })?.name
                if let explicitDir = spec.workingDirectory, !explicitDir.isEmpty {
                    try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
                        explicitDir,
                        orbieDirectory: orbieDirectory,
                        roleName: roleName
                    )
                } else if let defDir = definition.workingDirectory, !defDir.isEmpty {
                    try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
                        defDir,
                        orbieDirectory: orbieDirectory,
                        roleName: roleName
                    )
                } else {
                    for pinned in pinnedSnapshots.values where !pinned.workingDirectory.isEmpty {
                        try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
                            pinned.workingDirectory,
                            orbieDirectory: orbieDirectory,
                            roleName: roleName
                        )
                    }
                }
            }
        }
    }

    private func workflowRoomMemberIDs(
        definition: AgentWorkflowDefinition,
        boundAgentIDs: [AgentID],
        launchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]
    ) -> [AgentID] {
        var seen: Set<AgentID> = []
        var result: [AgentID] = []
        for id in boundAgentIDs where seen.insert(id).inserted {
            result.append(id)
        }
        for role in definition.agents where definition.agentInstanceIDs.contains(role.id) {
            guard let spec = launchSpecs[role.id],
                  spec.effectiveMode == .fork,
                  case let .agent(forkTarget) = spec.forkSource else {
                continue
            }
            if seen.insert(forkTarget.agentID).inserted {
                result.append(forkTarget.agentID)
            }
        }
        return result
    }

    private func workflowRequiresFreshRoomVerification(
        memberAgentIDs: [AgentID],
        launchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]
    ) -> Bool {
        if memberAgentIDs.contains(where: { $0.hostID != store.hostID }) {
            return true
        }
        for spec in launchSpecs.values {
            if let targetHost = spec.hostID, targetHost != store.hostID {
                return true
            }
            if case let .agent(forkTarget) = spec.forkSource, forkTarget.hostID != store.hostID {
                return true
            }
        }
        return false
    }

    // MARK: - Host TimeZone Tracking

    private func syncTimeZonesIfNeeded() async throws {
        // R1: Recompute & persist timezone updates atomically inside the store's serialized lock.
        try await store.syncHostTimeZones(timeZone: timeZoneProvider(), now: nowProvider())
    }

    // MARK: - Deduplicated Notifications (D5, TC24)

    private func emitNotificationIfNeeded(
        schedule: AgentSchedule,
        record: AgentScheduleRunRecord
    ) async {
        let shouldNotify: Bool
        switch record.outcome {
        case .succeeded:
            shouldNotify = schedule.notifyOnCompletion
        case .failed, .skipped, .missed, .uncertain:
            shouldNotify = schedule.notifyOnFailure
        }
        guard shouldNotify else { return }

        let eventID = "schedule:\(schedule.id.uuidString):\(record.fireID.uuidString):\(record.outcome.rawValue)"
        let claimed: Bool
        do {
            claimed = try await store.claimNotificationEvent(eventID: eventID)
        } catch {
            onFailure("Could not record schedule notification dedup state: \(error.localizedDescription)")
            return
        }
        guard claimed else { return }

        let title = "Schedule \(record.outcome.title): \(schedule.name)"
        let body = record.detail ?? "\(schedule.action.kindTitle) \(record.outcome.title.lowercased())."
        let event = AgentScheduleNotificationEvent(
            eventID: eventID,
            scheduleID: schedule.id,
            scheduleName: schedule.name,
            fireID: record.fireID,
            outcome: record.outcome,
            title: title,
            subtitle: schedule.needsReconfirmation ? "Re-confirmation required" : nil,
            body: body,
            agentID: record.targetAgentID,
            paneID: nil,
            target: AgentScheduleNotificationTarget(
                hostID: store.hostID,
                scheduleID: schedule.id,
                fireID: record.fireID
            )
        )
        await deliverNotification(event)
    }

    private func targetAgentID(for schedule: AgentSchedule) -> AgentID? {
        if case let .sendAgentMessage(msg) = schedule.action {
            return msg.agentID
        }
        return nil
    }
}
