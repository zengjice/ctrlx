import CtrlxNetworking
import Foundation

/// Atomic JSON ledger for Host-owned Agent schedules (`<stateRoot>/Schedules/schedules.json`).
/// Fails closed on corrupt JSON, wrong `hostID`, or unknown schema version without overwriting disk.
package actor AgentScheduleStore {
    package nonisolated let fileURL: URL
    package nonisolated let hostID: UUID
    private let persistData: @Sendable (Data, URL) async throws -> Void
    private var cached: AgentScheduleArchive?
    private var loadFailure: AgentScheduleError?
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// FIFO serializer preventing actor reentrancy across `await persistData` (R1).
    private var mutationInProgress = false
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []

    private static let maximumDeliveredNotificationIDs = 256

    package init(
        fileURL: URL,
        hostID: UUID,
        persistData: (@Sendable (Data, URL) async throws -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.hostID = hostID
        self.persistData = persistData ?? { data, url in
            let directory = url.deletingLastPathComponent()
            let fm = FileManager.default
            if !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } else {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            }
            try data.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    package func changes() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream { continuation in
            observers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeObserver(id) }
            }
        }
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func notifyObservers() {
        for continuation in observers.values {
            continuation.yield(())
        }
    }

    package func snapshot() throws -> AgentScheduleArchive {
        try loadIfNeeded()
    }

    package func schedule(id: UUID) throws -> AgentSchedule? {
        try loadIfNeeded().schedules.first(where: { $0.id == id })
    }

    package func schedules() throws -> [AgentSchedule] {
        try loadIfNeeded().schedules
    }

    /// Inserts a brand-new schedule, enforcing the per-Agent 20-schedule quota for `.agentSelf`.
    package func insert(_ schedule: AgentSchedule) async throws -> AgentSchedule {
        guard schedule.hostID == hostID else {
            throw AgentScheduleError("Schedule belongs to a different Host.", code: "host_mismatch")
        }
        return try await mutate { archive in
            guard !archive.schedules.contains(where: { $0.id == schedule.id }) else {
                throw AgentScheduleError("Schedule '\(schedule.id.uuidString)' already exists.", code: "already_exists")
            }
            if let ownerAgentID = schedule.ownerScope.agentSelfOwnerID {
                let ownedCount = archive.schedules.count(where: { $0.ownerScope.agentSelfOwnerID == ownerAgentID })
                guard ownedCount < AgentScheduleWire.maximumAgentSelfSchedules else {
                    throw AgentScheduleError(
                        "Self-managed schedule limit reached (\(AgentScheduleWire.maximumAgentSelfSchedules) schedules per Agent, including disabled schedules).",
                        code: "quota_exceeded"
                    )
                }
            }
            archive.schedules.append(schedule)
            return schedule
        }
    }

    /// Optimistic-concurrency update requiring exact `expectedRevision`.
    package func update(
        id: UUID,
        expectedRevision: Int,
        now: Date,
        _ transform: (inout AgentSchedule) throws -> Void
    ) async throws -> AgentSchedule {
        try await mutate { archive in
            guard let index = archive.schedules.firstIndex(where: { $0.id == id }) else {
                throw AgentScheduleError("Schedule was not found.", code: "not_found")
            }
            guard archive.schedules[index].revision == expectedRevision else {
                throw AgentScheduleError(
                    "Schedule changed on the Host (expected revision \(expectedRevision), current \(archive.schedules[index].revision)). Reload and try again.",
                    code: "revision_conflict"
                )
            }
            var updated = archive.schedules[index]
            try transform(&updated)
            updated.revision += 1
            updated.updatedAt = now
            archive.schedules[index] = updated
            return updated
        }
    }

    /// Deletes a schedule with exact `expectedRevision` and optional in-lock authorization guard (R4).
    package func delete(
        id: UUID,
        expectedRevision: Int,
        validateCurrent: ((AgentSchedule) throws -> Void)? = nil
    ) async throws -> AgentSchedule {
        try await mutate { archive in
            guard let index = archive.schedules.firstIndex(where: { $0.id == id }) else {
                throw AgentScheduleError("Schedule was not found.", code: "not_found")
            }
            guard archive.schedules[index].revision == expectedRevision else {
                throw AgentScheduleError(
                    "Schedule changed on the Host (expected revision \(expectedRevision), current \(archive.schedules[index].revision)). Reload and try again.",
                    code: "revision_conflict"
                )
            }
            if let validateCurrent {
                try validateCurrent(archive.schedules[index])
            }
            return archive.schedules.remove(at: index)
        }
    }

    /// Atomically claims a fire (either `.deferredWaiting` or `.dispatched`) and persists BEFORE any execution.
    /// Enforces `expectedRevision`, enabled/unpaused state (R2), and optional atomic `clearStaleActiveRunID`.
    package func claimFire(
        id: UUID,
        expectedRevision: Int,
        fire: AgentScheduleInFlightFire,
        transitioningFromDeferredFireID: UUID? = nil,
        requireEnabled: Bool = true,
        requireNoReconfirmation: Bool = true,
        clearStaleActiveRunID: UUID? = nil,
        advanceNextRunAt: Date?? = nil,
        disableAfterClaim: Bool = false,
        maxAllowedDate: Date? = nil,
        currentDate: (@Sendable () -> Date)? = nil,
        now: Date
    ) async throws -> AgentSchedule {
        try await mutate { archive in
            guard let index = archive.schedules.firstIndex(where: { $0.id == id }) else {
                throw AgentScheduleError("Schedule was not found.", code: "not_found")
            }
            var updated = archive.schedules[index]
            guard updated.revision == expectedRevision else {
                throw AgentScheduleError(
                    "Schedule changed on the Host (expected revision \(expectedRevision), current \(updated.revision)). Reload and try again.",
                    code: "revision_conflict"
                )
            }
            if requireEnabled {
                guard updated.enabled else {
                    throw AgentScheduleError("Schedule is disabled.", code: "disabled")
                }
            }
            if requireNoReconfirmation {
                guard !updated.needsReconfirmation else {
                    throw AgentScheduleError("Schedule needs re-confirmation before running.", code: "needs_reconfirmation")
                }
            }
            if let expectedDeferredID = transitioningFromDeferredFireID {
                guard
                    let current = updated.inFlightFire,
                    current.phase == .deferredWaiting,
                    current.fireID == expectedDeferredID else {
                    throw AgentScheduleError("Deferred schedule fire is no longer pending.", code: "conflict")
                }
            } else {
                guard updated.inFlightFire == nil else {
                    throw AgentScheduleError("This schedule already has an execution in progress.", code: "in_flight")
                }
            }
            // R11-b: Enforce defer deadline INSIDE the serialized lock before writing `.dispatched`.
            if let maxAllowedDate, let currentDate, currentDate() >= maxAllowedDate {
                throw AgentScheduleError("Deferred retry window expired before dispatch.", code: "defer_expired")
            }
            if let staleRunID = clearStaleActiveRunID, updated.activeRunID == staleRunID {
                updated.activeRunID = nil
            }
            updated.inFlightFire = fire
            if let nextRunUpdate = advanceNextRunAt {
                updated.nextRunAt = nextRunUpdate
            }
            if disableAfterClaim {
                updated.enabled = false
            }
            updated.revision += 1
            updated.updatedAt = now
            archive.schedules[index] = updated
            return updated
        }
    }

    /// Updates deferred retry metadata / advances skipped cycle `nextRunAt` without stacking backlog.
    package func updateDeferredWait(
        id: UUID,
        expectedRevision: Int,
        fireID: UUID,
        lastDeferReason: String,
        advanceNextRunAt: Date? = nil,
        now: Date
    ) async throws -> AgentSchedule {
        try await mutate { archive in
            guard let index = archive.schedules.firstIndex(where: { $0.id == id }) else {
                throw AgentScheduleError("Schedule was not found.", code: "not_found")
            }
            var updated = archive.schedules[index]
            guard updated.revision == expectedRevision else {
                throw AgentScheduleError(
                    "Schedule changed on the Host (expected revision \(expectedRevision), current \(updated.revision)).",
                    code: "revision_conflict"
                )
            }
            guard updated.enabled, !updated.needsReconfirmation else {
                throw AgentScheduleError("Schedule is no longer active for deferred retry.", code: "disabled")
            }
            guard var current = updated.inFlightFire, current.phase == .deferredWaiting, current.fireID == fireID else {
                throw AgentScheduleError("Deferred schedule fire is no longer pending.", code: "conflict")
            }
            current.lastDeferReason = lastDeferReason
            current.attemptCount += 1
            updated.inFlightFire = current
            if let advanceNextRunAt {
                updated.nextRunAt = advanceNextRunAt
            }
            updated.revision += 1
            updated.updatedAt = now
            archive.schedules[index] = updated
            return updated
        }
    }

    /// Atomically reverts a `.dispatched` fire that aborted strictly BEFORE any terminal write or Run creation
    /// back to `.deferredWaiting` so `.deferRetry` still honors late pre-write busy/draft arrivals (R7).
    /// Requires `expectedRevision` so concurrent user edits/disables during `.dispatched` are never overwritten (R7/R3).
    package func revertDispatchedFireToDeferred(
        id: UUID,
        expectedRevision: Int,
        fireID: UUID,
        deferredFire: AgentScheduleInFlightFire,
        restoreEnabled: Bool,
        now: Date
    ) async throws -> AgentSchedule? {
        try await mutate { archive in
            guard let index = archive.schedules.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            var updated = archive.schedules[index]
            guard updated.revision == expectedRevision else {
                return nil
            }
            guard let current = updated.inFlightFire, current.fireID == fireID, current.phase == .dispatched else {
                return nil
            }
            updated.inFlightFire = deferredFire
            if restoreEnabled && !updated.needsReconfirmation {
                updated.enabled = true
            }
            updated.revision += 1
            updated.updatedAt = now
            archive.schedules[index] = updated
            return updated
        }
    }

    /// Atomically settles an in-flight `.dispatched` fire into `recentRuns` (capped at 20), preserving independent `activeRunID`.
    /// Returns `nil` (no-op) if `fireID` is no longer the active `.dispatched` fire, preventing stale concurrent settlement overwrites (R14).
    package func settleFire(
        id: UUID,
        fireID: UUID,
        record: AgentScheduleRunRecord,
        activeRunIDUpdate: UUID?? = nil,
        nextRunAtUpdate: Date?? = nil,
        disableSchedule: Bool = false,
        needsReconfirmation: Bool? = nil,
        pausedReason: String?? = nil,
        now: Date
    ) async throws -> AgentSchedule? {
        try await mutate { archive in
            guard let index = archive.schedules.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            var updated = archive.schedules[index]
            guard let current = updated.inFlightFire, current.fireID == fireID, current.phase == .dispatched else {
                return nil
            }
            updated.inFlightFire = nil
            updated.appendRunRecord(record)
            if let activeUpdate = activeRunIDUpdate {
                updated.activeRunID = activeUpdate
            }
            if let nextUpdate = nextRunAtUpdate {
                updated.nextRunAt = nextUpdate
            }
            if disableSchedule {
                updated.enabled = false
            }
            if let needsReconfirmation {
                updated.needsReconfirmation = needsReconfirmation
            }
            if let pausedUpdate = pausedReason {
                updated.pausedReason = pausedUpdate
            }
            updated.revision += 1
            updated.updatedAt = now
            archive.schedules[index] = updated
            return updated
        }
    }

    /// Records a direct skip, missed fire, or drift pause without entering `.dispatched`.
    /// Enforces `expectedRevision` (and optional `clearInFlightFireID` match) so stale preflight results never clobber concurrent edits (R2).
    package func recordNonDispatchedOutcome(
        id: UUID,
        expectedRevision: Int,
        record: AgentScheduleRunRecord,
        clearInFlightFireID: UUID? = nil,
        requireEnabled: Bool = true,
        requireNoReconfirmation: Bool = true,
        nextRunAtUpdate: Date?? = nil,
        disableSchedule: Bool = false,
        needsReconfirmation: Bool? = nil,
        pausedReason: String?? = nil,
        now: Date
    ) async throws -> AgentSchedule {
        try await mutate { archive in
            guard let index = archive.schedules.firstIndex(where: { $0.id == id }) else {
                throw AgentScheduleError("Schedule was not found.", code: "not_found")
            }
            var updated = archive.schedules[index]
            guard updated.revision == expectedRevision else {
                throw AgentScheduleError(
                    "Schedule changed on the Host (expected revision \(expectedRevision), current \(updated.revision)).",
                    code: "revision_conflict"
                )
            }
            if requireEnabled {
                guard updated.enabled else {
                    throw AgentScheduleError("Schedule is disabled.", code: "disabled")
                }
            }
            if requireNoReconfirmation {
                guard !updated.needsReconfirmation else {
                    throw AgentScheduleError("Schedule needs re-confirmation.", code: "needs_reconfirmation")
                }
            }
            if let clearID = clearInFlightFireID {
                guard updated.inFlightFire?.fireID == clearID, updated.inFlightFire?.phase == .deferredWaiting else {
                    throw AgentScheduleError("Deferred schedule fire is no longer pending.", code: "conflict")
                }
                updated.inFlightFire = nil
            } else {
                guard updated.inFlightFire == nil else {
                    throw AgentScheduleError("This schedule already has an execution in progress.", code: "in_flight")
                }
            }
            updated.appendRunRecord(record)
            if let nextUpdate = nextRunAtUpdate {
                updated.nextRunAt = nextUpdate
            }
            if disableSchedule {
                updated.enabled = false
            }
            if let needsReconfirmation {
                updated.needsReconfirmation = needsReconfirmation
            }
            if let pausedUpdate = pausedReason {
                updated.pausedReason = pausedUpdate
            }
            updated.revision += 1
            updated.updatedAt = now
            archive.schedules[index] = updated
            return updated
        }
    }

    package func clearActiveRunIfMatching(id: UUID, runID: UUID, now: Date) async throws {
        _ = try await mutate { archive in
            guard let index = archive.schedules.firstIndex(where: { $0.id == id }) else { return }
            guard archive.schedules[index].activeRunID == runID else { return }
            archive.schedules[index].activeRunID = nil
            archive.schedules[index].revision += 1
            archive.schedules[index].updatedAt = now
        }
    }

    /// Atomically updates Host timezone and recomputes future calendar `nextRunAt` under the FIFO mutation lock
    /// so concurrent schedule edits can never be overwritten by a stale pre-lock snapshot (R1).
    /// Schedules with an active `inFlightFire` are deferred untouched until settlement so neither `revision`
    /// is bumped mid-dispatch nor `timeZoneID` is prematurely stamped without recomputing `nextRunAt`.
    package func syncHostTimeZones(
        timeZone: TimeZone,
        now: Date
    ) async throws {
        let timeZoneID = timeZone.identifier
        _ = try await mutate { archive in
            for index in archive.schedules.indices {
                var updated = archive.schedules[index]
                guard updated.timeZoneID != timeZoneID else { continue }
                guard updated.inFlightFire == nil else { continue }
                let newNextRunAt: Date?
                if updated.enabled
                    && !updated.needsReconfirmation
                    && updated.trigger.usesHostCalendarTimeZone,
                    let currentNext = updated.nextRunAt,
                    currentNext > now {
                    newNextRunAt = updated.trigger.nextFireDate(after: now, in: timeZone)
                } else {
                    newNextRunAt = updated.nextRunAt
                }
                updated.timeZoneID = timeZoneID
                updated.nextRunAt = newNextRunAt
                updated.revision += 1
                updated.updatedAt = now
                archive.schedules[index] = updated
            }
        }
    }

    /// Durable deduplication gate for schedule notifications (TC24).
    /// Returns `true` only the first time `eventID` is claimed across restarts/reconnects.
    package func claimNotificationEvent(eventID: String) async throws -> Bool {
        try await mutate { archive in
            var delivered = archive.deliveredNotificationEventIDs ?? []
            if delivered.contains(eventID) {
                return false
            }
            delivered.append(eventID)
            if delivered.count > Self.maximumDeliveredNotificationIDs {
                delivered = Array(delivered.suffix(Self.maximumDeliveredNotificationIDs))
            }
            archive.deliveredNotificationEventIDs = delivered
            return true
        }
    }

    /// Used by tests simulating restart on the same storage file.
    package func reloadFromDisk() async throws -> AgentScheduleArchive {
        await acquireMutationLock()
        defer { releaseMutationLock() }
        cached = nil
        loadFailure = nil
        return try loadIfNeeded()
    }

    // MARK: - Private

    private func loadIfNeeded() throws -> AgentScheduleArchive {
        if let loadFailure {
            throw loadFailure
        }
        if let cached {
            return cached
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            let empty = AgentScheduleArchive(
                schemaVersion: AgentScheduleWire.archiveSchemaVersion,
                hostID: hostID,
                schedules: []
            )
            cached = empty
            return empty
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            let err = AgentScheduleError("Could not read schedule storage: \(error.localizedDescription)", code: "corrupt_store")
            loadFailure = err
            throw err
        }
        let decoded: AgentScheduleArchive
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            decoded = try decoder.decode(AgentScheduleArchive.self, from: data)
        } catch {
            let err = AgentScheduleError("Schedule storage is corrupted and was preserved without overwriting: \(error.localizedDescription)", code: "corrupt_store")
            loadFailure = err
            throw err
        }
        guard decoded.schemaVersion == AgentScheduleWire.archiveSchemaVersion else {
            let err = AgentScheduleError(
                "Unsupported schedule storage schema version \(decoded.schemaVersion) (expected \(AgentScheduleWire.archiveSchemaVersion)).",
                code: "unsupported_schema"
            )
            loadFailure = err
            throw err
        }
        guard decoded.hostID == hostID else {
            let err = AgentScheduleError(
                "Schedule storage belongs to a different Host (\(decoded.hostID.uuidString) != \(hostID.uuidString)).",
                code: "host_mismatch"
            )
            loadFailure = err
            throw err
        }
        cached = decoded
        return decoded
    }

    private func acquireMutationLock() async {
        if !mutationInProgress {
            mutationInProgress = true
            return
        }
        await withCheckedContinuation { continuation in
            mutationWaiters.append(continuation)
        }
    }

    private func releaseMutationLock() {
        if !mutationWaiters.isEmpty {
            let next = mutationWaiters.removeFirst()
            next.resume()
        } else {
            mutationInProgress = false
        }
    }

    private func mutate<T>(_ body: (inout AgentScheduleArchive) throws -> T) async throws -> T {
        await acquireMutationLock()
        defer { releaseMutationLock() }
        var working = try loadIfNeeded()
        let before = working
        let result = try body(&working)
        guard working != before else {
            return result
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(working)
        // Persist BEFORE committing to in-memory cache so write failure leaves memory == disk.
        try await persistData(encoded, fileURL)
        cached = working
        notifyObservers()
        return result
    }
}
