import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

extension AgentWorkflowInvocationStatus {
    package var isTerminal: Bool {
        self == .succeeded || self == .failed || self == .cancelled
    }
}

/// Participant-Host durable record of an active Coordinator Host's cross-Host
/// Room Workflow reservation, persisted in `<stateRoot>/Workflows/delegated.json`.
public struct DelegatedWorkflowReservation: Codable, Equatable, Sendable {
    public let runID: UUID
    public let coordinatorPairID: String
    public let roomID: UUID
    public var agentIDs: [AgentID]
    public var authorizationExpiresAt: Date
    public let createdAt: Date

    public init(
        runID: UUID,
        coordinatorPairID: String,
        roomID: UUID,
        agentIDs: [AgentID],
        authorizationExpiresAt: Date,
        createdAt: Date = Date()
    ) {
        self.runID = runID
        self.coordinatorPairID = coordinatorPairID
        self.roomID = roomID
        self.agentIDs = agentIDs
        self.authorizationExpiresAt = authorizationExpiresAt
        self.createdAt = createdAt
    }
}

/// Staged attachment file verified and stored locally on a Participant Host
/// for a delegated cross-Host invocation (#7).
public struct DelegatedStagedAttachment: Codable, Equatable, Sendable {
    public let attachment: AgentWorkflowAttachment
    public let path: String

    public init(attachment: AgentWorkflowAttachment, path: String) {
        self.attachment = attachment
        self.path = path
    }
}

/// Participant-Host durable record of a single delegated Workflow invocation.
/// Survives Coordinator disconnect and Participant Host restarts so in-flight
/// `.writing` invocations fail closed to `.uncertain` instead of blindly resending.
public struct DelegatedWorkflowInvocation: Codable, Equatable, Sendable {
    public let runID: UUID
    public let invocationID: UUID
    public let coordinatorPairID: String
    public let roomID: UUID
    public var instance: AgentWorkflowInstance
    public let delivery: AgentWorkflowDelivery
    public let nodeID: UUID
    public let round: Int
    public let nodeName: String
    public let nodeCompletion: AgentWorkflowNode.Completion
    public let allowsFinish: Bool
    public let allowsLoopExit: Bool
    public let allowsLoopReentry: Bool?
    public let modelSelection: AgentModelSelection?
    public var stagedAttachments: [DelegatedStagedAttachment]?
    public var authorizationExpiresAt: Date
    public var status: AgentWorkflowInvocationStatus
    public var nativeTurnID: String?
    public var transcriptPath: String?
    public var stepTurn: AgentWorkflowStepTurn?
    /// Historical native turn keys (`turnID + transcriptPath`) already observed for this
    /// invocation so replayed `.submitted` events for older turns can never replace a newer turn.
    public var observedTurnKeys: [String]?
    /// Durable record of a newer unobserved `.submitted` turn whose rebind or ledger accept
    /// failed or arrived unconfirmed, surviving Participant Host restarts so stale turns
    /// cannot be decided before the newer turn is accepted.
    public var unconfirmedSubmission: PluginWorkflowTurn?
    public var finishRequest: AgentWorkflowFinishRequest?
    public var loopExitRequest: AgentWorkflowFinishRequest?
    public var acceptanceDecision: AgentWorkflowAcceptanceDecision?
    public var hasAskedQuestion: Bool
    public var resultText: String?
    public var resultCompletedAt: Date?
    public var issue: String?
    public var inputNotWritten: Bool
    public var retryDeferred: Bool
    public var retryDeferredReadiness: AgentWorkflowReadiness?
    public let createdAt: Date
    public var updatedAt: Date

    public var resultTurnID: String? {
        stepTurn?.id ?? nativeTurnID
    }

    public var resultTranscriptPath: String? {
        stepTurn?.transcriptPath ?? transcriptPath
    }

    public func submissionText() -> String {
        delivery.input.text
    }

    public var snapshot: RemoteWorkflowInvocationSnapshot {
        RemoteWorkflowInvocationSnapshot(
            runID: runID,
            invocationID: invocationID,
            status: status,
            instance: instance,
            nativeTurnID: nativeTurnID,
            transcriptPath: transcriptPath,
            stepTurn: stepTurn,
            finishRequest: finishRequest,
            loopExitRequest: loopExitRequest,
            acceptanceDecision: acceptanceDecision,
            hasAskedQuestion: hasAskedQuestion,
            issue: issue,
            resultCompletedAt: resultCompletedAt,
            resultTotalBytes: resultText?.utf8.count,
            inputNotWritten: inputNotWritten,
            retryDeferred: retryDeferred,
            retryDeferredReadiness: retryDeferredReadiness
        )
    }
}

/// Durable Participant-Host record of an auto-created pane provisioned on behalf of
/// a Coordinator Host, enabling strictly validated, idempotent remote auto-recycle (D2/D3).
public struct DelegatedProvisionedPane: Codable, Equatable, Sendable {
    public let coordinatorPairID: String
    public let roomID: UUID
    public let runID: UUID
    public let roleID: UUID
    public let creationID: UUID
    public var paneID: String
    public var serverID: String
    public let pluginID: String
    public var mode: AgentWorkflowAgentLaunchSpec.CreationMode?
    public var agentID: AgentID?
    public var processRuntimeID: String?
    public var conversationID: String?
    public var autoRecycle: Bool?
    public var humanTakenOver: Bool?
    public var recycleOutcome: RemoteWorkflowRecycleOutcome?
    public var forkRecoverySession: AgentWorkflowForkRecoverySession?
    public var forkRecoveryMessage: String?
    public var forkCopyBlockedReason: String?
    public var createdAt: Date?
    public var updatedAt: Date

    public init(
        coordinatorPairID: String,
        roomID: UUID,
        runID: UUID,
        roleID: UUID,
        creationID: UUID,
        paneID: String,
        serverID: String,
        pluginID: String,
        mode: AgentWorkflowAgentLaunchSpec.CreationMode? = nil,
        agentID: AgentID? = nil,
        processRuntimeID: String? = nil,
        conversationID: String? = nil,
        autoRecycle: Bool? = nil,
        humanTakenOver: Bool? = nil,
        recycleOutcome: RemoteWorkflowRecycleOutcome? = nil,
        forkRecoverySession: AgentWorkflowForkRecoverySession? = nil,
        forkRecoveryMessage: String? = nil,
        forkCopyBlockedReason: String? = nil,
        createdAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.coordinatorPairID = coordinatorPairID
        self.roomID = roomID
        self.runID = runID
        self.roleID = roleID
        self.creationID = creationID
        self.paneID = paneID
        self.serverID = serverID
        self.pluginID = pluginID
        self.mode = mode
        self.agentID = agentID
        self.processRuntimeID = processRuntimeID
        self.conversationID = conversationID
        self.autoRecycle = autoRecycle
        self.humanTakenOver = humanTakenOver
        self.recycleOutcome = recycleOutcome
        self.forkRecoverySession = forkRecoverySession
        self.forkRecoveryMessage = forkRecoveryMessage
        self.forkCopyBlockedReason = forkCopyBlockedReason
        self.createdAt = createdAt ?? updatedAt
        self.updatedAt = updatedAt
    }
}

package struct DelegatedWorkflowArchive: Codable, Equatable, Sendable {
    package static let currentSchemaVersion = 2
    package var schemaVersion = Self.currentSchemaVersion
    package let hostID: UUID
    package var reservations: [UUID: DelegatedWorkflowReservation] = [:]
    package var invocations: [UUID: DelegatedWorkflowInvocation] = [:]
    /// Durable tombstone set (`"<pairID>::<runID>" -> timestamp`) preventing late renewals or
    /// auto-create retries from resurrecting a released or revoked Run even across restarts (#5b).
    package var revokedOrReleasedRunKeys: [String: Date]?
    /// Durable ledger of panes provisioned on this Participant Host for cross-Host runs (D2/D3).
    package var provisionedPanes: [UUID: DelegatedProvisionedPane]?
}

/// Durable Participant-Host store for cross-Host Room Workflow reservations and
/// delegated invocations. Shares Agent occupancy with local `AgentWorkflowStore`
/// and `AgentWorkflowInputGate`.
package actor AgentWorkflowDelegatedStore {
    private struct TrackedProvisioningPermit {
        let runID: UUID
        let coordinatorPairID: String
        let roomID: UUID
        let expiresAt: Date
        let permit: AgentWorkflowWriteAuthorization
    }

    private let fileURL: URL
    package nonisolated let hostID: UUID
    private let inputGate: AgentWorkflowInputGate?
    private let now: @Sendable () -> Date
    private var archive: DelegatedWorkflowArchive?
    private var attachmentsRoot: URL?
    private struct RevocationEvent {
        package let sequence: UInt64
        /// `nil` means full Coordinator revocation/unpair; non-nil lists the still-authorized Rooms.
        package let keepingRooms: Set<UUID>?
    }

    private var writeAuthorizations: [UUID: [AgentWorkflowWriteAuthorization]] = [:]
    private var provisioningPermits: [TrackedProvisioningPermit] = []
    private var recyclePermits: [TrackedProvisioningPermit] = []
    private var revokedOrReleasedRunKeys: Set<String> = []
    /// Per-Coordinator revocation event log closing in-flight `.reserve` / `.provisionRole` races
    /// for revoked Projects without falsely rejecting still-authorized Rooms when narrowing (#5b/#2).
    private var revocationSequence: UInt64 = 0
    private var revocationEventsByPairID: [String: [RevocationEvent]] = [:]
    private var stagingRunByInvocation: [UUID: UUID] = [:]
    private var stagedAttachmentsByInvocation: [UUID: [DelegatedStagedAttachment]] = [:]
    /// In-memory record of an unobserved `.submitted` turn whose rebind/accept failed
    /// transiently (mirroring local `AgentWorkflowStore.isConversationSuperseded`) so a
    /// subsequent command cannot bind a completion/acceptance decision onto the stale turn.
    private var unconfirmedSubmissionsByInvocation: [UUID: PluginWorkflowTurn] = [:]
    /// Superseded unconfirmed turn keys that failed to persist during a transient write error
    /// and must be archived into `observedTurnKeys` on the next successful commit or flush.
    private var pendingArchivedTurnKeysByInvocation: [UUID: [String]] = [:]

    package init(
        fileURL: URL,
        hostID: UUID,
        inputGate: AgentWorkflowInputGate? = nil,
        attachmentsRoot: URL? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.hostID = hostID
        self.inputGate = inputGate
        self.attachmentsRoot = attachmentsRoot
        self.now = now
    }

    package func setAttachmentsRoot(_ url: URL) {
        let changed = attachmentsRoot != url
        attachmentsRoot = url
        if changed {
            sweepOrphanedAttachmentDirectories()
        }
    }

    package func beginAttachmentStaging(forInvocationID invocationID: UUID, runID: UUID) {
        stagingRunByInvocation[invocationID] = runID
    }

    package func endAttachmentStaging(forInvocationID invocationID: UUID, completed: Bool) {
        if completed {
            stagingRunByInvocation.removeValue(forKey: invocationID)
        }
    }

    package func removeStagedAttachments(forInvocationID invocationID: UUID) {
        stagingRunByInvocation.removeValue(forKey: invocationID)
        stagedAttachmentsByInvocation.removeValue(forKey: invocationID)
        if let root = attachmentsRoot {
            let dir = root.appendingPathComponent(invocationID.uuidString, isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    package func sweepOrphanedAttachmentDirectories(olderThan graceSeconds: TimeInterval = 0) {
        guard let root = attachmentsRoot else { return }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return
        }
        let refTime = now()
        let activeInvocationIDs: Set<UUID>
        if let current = try? load() {
            activeInvocationIDs = Set(
                current.invocations.values
                    .filter { isLiveOccupancyInvocation($0, in: current) }
                    .map(\.invocationID)
            )
        } else {
            activeInvocationIDs = []
        }
        for entry in entries {
            guard let id = UUID(uuidString: entry.lastPathComponent) else { continue }
            if activeInvocationIDs.contains(id) || stagingRunByInvocation[id] != nil || stagedAttachmentsByInvocation[id] != nil {
                continue
            }
            if graceSeconds > 0,
               let modDate = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               refTime.timeIntervalSince(modDate) < graceSeconds {
                continue
            }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    private func runKey(coordinatorPairID: String, runID: UUID) -> String {
        "\(coordinatorPairID)::\(runID.uuidString)"
    }

    private func isRunRevokedOrReleased(
        coordinatorPairID: String,
        runID: UUID,
        in current: DelegatedWorkflowArchive
    ) -> Bool {
        let key = runKey(coordinatorPairID: coordinatorPairID, runID: runID)
        return revokedOrReleasedRunKeys.contains(key) || current.revokedOrReleasedRunKeys?[key] != nil
    }

    private func recordRevokedOrReleased(
        coordinatorPairID: String,
        runID: UUID,
        in updated: inout DelegatedWorkflowArchive,
        at refTime: Date
    ) {
        let key = runKey(coordinatorPairID: coordinatorPairID, runID: runID)
        revokedOrReleasedRunKeys.insert(key)
        var persisted = updated.revokedOrReleasedRunKeys ?? [:]
        persisted[key] = refTime
        updated.revokedOrReleasedRunKeys = persisted
    }

    private func isLiveOccupancyInvocation(
        _ invocation: DelegatedWorkflowInvocation,
        in current: DelegatedWorkflowArchive
    ) -> Bool {
        guard [.writing, .awaitingAcceptance, .running, .uncertain].contains(invocation.status) else {
            return false
        }
        // #2b/#8b: Keep revoked/released `.uncertain` invocations persisted for audit and
        // no-blind-resend protection, but release local occupancy and event matching once
        // the Coordinator relationship for this Run has been terminated.
        return !isRunRevokedOrReleased(
            coordinatorPairID: invocation.coordinatorPairID,
            runID: invocation.runID,
            in: current
        )
    }

    package func wasRoomRevoked(
        since epoch: UInt64,
        coordinatorPairID: String,
        roomID: UUID
    ) -> Bool {
        guard let events = revocationEventsByPairID[coordinatorPairID] else { return false }
        return events.contains { event in
            guard event.sequence > epoch else { return false }
            guard let keepingRooms = event.keepingRooms else { return true }
            return !keepingRooms.contains(roomID)
        }
    }

    /// Returns whether `(runID, coordinatorPairID, roomID)` already owns a reservation
    /// (including expired reservations kept alive by active/uncertain invocations for renewal #5).
    package func hasReservation(runID: UUID, coordinatorPairID: String, roomID: UUID) throws -> Bool {
        let current = try load()
        guard let existing = current.reservations[runID] else { return false }
        return existing.coordinatorPairID == coordinatorPairID && existing.roomID == roomID
    }

    /// Returns the snapshotted Agent IDs reserved for an already-started Run so run-scoped
    /// inspection/recovery continues even if a member was later moved out of the Room (#1/#9).
    package func reservedAgentIDs(
        runID: UUID,
        coordinatorPairID: String,
        roomID: UUID
    ) throws -> Set<AgentID>? {
        let current = try load()
        var ids: Set<AgentID> = []
        if
            let reservation = current.reservations[runID],
            reservation.coordinatorPairID == coordinatorPairID,
            reservation.roomID == roomID {
            ids.formUnion(reservation.agentIDs)
        }
        for invocation in current.invocations.values where
            invocation.runID == runID
                && invocation.coordinatorPairID == coordinatorPairID
                && invocation.roomID == roomID
                && isLiveOccupancyInvocation(invocation, in: current) {
            ids.insert(invocation.instance.agentID)
        }
        return ids.isEmpty ? nil : ids
    }

    package func snapshot() throws -> DelegatedWorkflowArchive {
        try load()
    }

    package func revocationEpoch(for coordinatorPairID: String) -> UInt64 {
        revocationEventsByPairID[coordinatorPairID]?.last?.sequence ?? 0
    }

    package func activeReservedAgentIDs(at timestamp: Date? = nil) throws -> Set<AgentID> {
        let current = try load()
        let refTime = timestamp ?? now()
        syncGateReservations(in: current, at: refTime)
        var reserved: Set<AgentID> = []
        for reservation in current.reservations.values where reservation.authorizationExpiresAt > refTime {
            reserved.formUnion(reservation.agentIDs)
        }
        for invocation in current.invocations.values where isLiveOccupancyInvocation(invocation, in: current) {
            reserved.insert(invocation.instance.agentID)
        }
        return reserved
    }

    package func conflictingReservation(for agentIDs: Set<AgentID>, excludingRunID: UUID? = nil, at timestamp: Date? = nil) throws -> DelegatedWorkflowReservation? {
        let current = try load()
        let refTime = timestamp ?? now()
        syncGateReservations(in: current, at: refTime)
        guard !agentIDs.isEmpty else { return nil }
        for reservation in current.reservations.values {
            if reservation.runID == excludingRunID { continue }
            guard reservation.authorizationExpiresAt > refTime else { continue }
            if !Set(reservation.agentIDs).isDisjoint(with: agentIDs) {
                return reservation
            }
        }
        return nil
    }

    /// Atomically reserves `agentIDs` on this Participant Host for `runID`.
    /// Idempotent for the exact same `(runID, coordinatorPairID, roomID, agentIDs)`.
    /// Rejects if any requested Agent is already occupied locally or by another active reservation/invocation.
    @discardableResult
    package func reserve(
        runID: UUID,
        coordinatorPairID: String,
        roomID: UUID,
        agentIDs: [AgentID],
        authorizationExpiresAt: Date,
        localOccupiedAgents: Set<AgentID>,
        isStillAuthorized: Bool = true,
        expectedRevocationEpoch: UInt64? = nil
    ) throws -> DelegatedWorkflowReservation {
        guard isStillAuthorized else {
            throw AgentWorkflowError("Cross-Host Room Workflow delegation authorization was revoked.")
        }
        if let expectedRevocationEpoch, wasRoomRevoked(since: expectedRevocationEpoch, coordinatorPairID: coordinatorPairID, roomID: roomID) {
            throw AgentWorkflowError("Cross-Host Room Workflow delegation authorization was revoked.")
        }
        let refTime = now()
        guard authorizationExpiresAt > refTime else {
            throw AgentWorkflowError("The workflow authorization has expired.")
        }
        let requestedSet = Set(agentIDs)
        guard !requestedSet.isEmpty else {
            throw AgentWorkflowError("At least one Participant Host Agent must be specified for reservation.")
        }
        guard requestedSet.allSatisfy({ $0.hostID == hostID }) else {
            throw AgentWorkflowStartRejection("All reserved Agents must belong to this Participant Host.")
        }
        var updated = try load()
        pruneExpired(in: &updated, at: refTime)

        // #5b: Never allow a late start or renewal request to resurrect an already ended or revoked Run.
        guard !isRunRevokedOrReleased(coordinatorPairID: coordinatorPairID, runID: runID, in: updated) else {
            throw AgentWorkflowError("This cross-Host workflow run was already ended or revoked.")
        }

        if var existing = updated.reservations[runID] {
            guard
                existing.coordinatorPairID == coordinatorPairID,
                existing.roomID == roomID,
                requestedSet.isSubset(of: Set(existing.agentIDs)) else {
                throw AgentWorkflowError("A conflicting cross-Host reservation already exists for this workflow run.")
            }
            if authorizationExpiresAt <= existing.authorizationExpiresAt {
                return existing
            }
            // #5: Renewal of an existing Run's reservation extends both the reservation and any
            // non-terminal invocations on this Participant Host after checking live conflicts.
            if !localOccupiedAgents.isDisjoint(with: requestedSet) {
                throw AgentWorkflowStartRejection("One or more Participant Host Agents are already busy in an unfinished local workflow.")
            }
            for other in updated.reservations.values where other.runID != runID && other.authorizationExpiresAt > refTime {
                if !Set(other.agentIDs).isDisjoint(with: requestedSet) {
                    throw AgentWorkflowStartRejection("One or more Participant Host Agents are already reserved by another cross-Host workflow.")
                }
            }
            for invocation in updated.invocations.values where invocation.runID != runID && isLiveOccupancyInvocation(invocation, in: updated) {
                if requestedSet.contains(invocation.instance.agentID) {
                    throw AgentWorkflowStartRejection("One or more Participant Host Agents have an unfinished delegated workflow step.")
                }
            }
            let claimID = UUID()
            guard inputGate?.tryClaimDelegatedWorkflowAgents(requestedSet, claimID: claimID) ?? true else {
                throw AgentWorkflowStartRejection("One or more Participant Host Agents are already busy in an unfinished local or cross-Host workflow.")
            }
            defer { inputGate?.releaseDelegatedWorkflowClaim(claimID: claimID) }

            existing.authorizationExpiresAt = authorizationExpiresAt
            updated.reservations[runID] = existing
            for (id, var invocation) in updated.invocations where
                invocation.runID == runID
                    && invocation.coordinatorPairID == coordinatorPairID
                    && !invocation.status.isTerminal {
                invocation.authorizationExpiresAt = max(invocation.authorizationExpiresAt, authorizationExpiresAt)
                invocation.updatedAt = refTime
                updated.invocations[id] = invocation
            }
            try commit(updated)
            return existing
        }

        if !localOccupiedAgents.isDisjoint(with: requestedSet) {
            throw AgentWorkflowStartRejection("One or more Participant Host Agents are already busy in an unfinished local workflow.")
        }
        for other in updated.reservations.values where other.authorizationExpiresAt > refTime {
            if !Set(other.agentIDs).isDisjoint(with: requestedSet) {
                throw AgentWorkflowStartRejection("One or more Participant Host Agents are already reserved by another cross-Host workflow.")
            }
        }
        for invocation in updated.invocations.values where invocation.runID != runID && isLiveOccupancyInvocation(invocation, in: updated) {
            if requestedSet.contains(invocation.instance.agentID) {
                throw AgentWorkflowStartRejection("One or more Participant Host Agents have an unfinished delegated workflow step.")
            }
        }

        let claimID = UUID()
        guard inputGate?.tryClaimDelegatedWorkflowAgents(requestedSet, claimID: claimID) ?? true else {
            throw AgentWorkflowStartRejection("One or more Participant Host Agents are already busy in an unfinished local or cross-Host workflow.")
        }
        defer { inputGate?.releaseDelegatedWorkflowClaim(claimID: claimID) }

        let reservation = DelegatedWorkflowReservation(
            runID: runID,
            coordinatorPairID: coordinatorPairID,
            roomID: roomID,
            agentIDs: agentIDs,
            authorizationExpiresAt: authorizationExpiresAt,
            createdAt: refTime
        )
        updated.reservations[runID] = reservation
        try commit(updated)
        return reservation
    }

    /// Issues a tracked, revocable write authorization for remote Auto-create provisioning (#2)
    /// so revoking delegation or releasing the run cancels folder-trust / launch immediately.
    package func authorizeProvisioning(
        runID: UUID,
        coordinatorPairID: String,
        roomID: UUID,
        expiresAt: Date,
        isStillAuthorized: Bool,
        expectedRevocationEpoch: UInt64? = nil
    ) throws -> AgentWorkflowWriteAuthorization {
        guard isStillAuthorized else {
            throw AgentWorkflowError("Cross-Host Room Workflow delegation authorization was revoked.")
        }
        if let expectedRevocationEpoch, wasRoomRevoked(since: expectedRevocationEpoch, coordinatorPairID: coordinatorPairID, roomID: roomID) {
            throw AgentWorkflowError("Cross-Host Room Workflow delegation authorization was revoked.")
        }
        let refTime = now()
        guard expiresAt > refTime else {
            throw AgentWorkflowError("The workflow authorization has expired.")
        }
        let current = try load()
        guard !isRunRevokedOrReleased(coordinatorPairID: coordinatorPairID, runID: runID, in: current) else {
            throw AgentWorkflowError("This cross-Host workflow run was already ended or revoked.")
        }
        if let existing = current.reservations[runID] {
            guard existing.coordinatorPairID == coordinatorPairID, existing.roomID == roomID else {
                throw AgentWorkflowError("Cannot provision a role for a reservation belonging to another Coordinator Host.")
            }
        }
        let permit = AgentWorkflowWriteAuthorization(expiresAt: expiresAt, numberOfWrites: 4, now: now)
        provisioningPermits.append(
            TrackedProvisioningPermit(
                runID: runID,
                coordinatorPairID: coordinatorPairID,
                roomID: roomID,
                expiresAt: expiresAt,
                permit: permit
            )
        )
        return permit
    }

    package func isProvisioningActive(
        runID: UUID,
        coordinatorPairID: String,
        roomID: UUID,
        permit: AgentWorkflowWriteAuthorization,
        isStillAuthorized: Bool,
        expectedRevocationEpoch: UInt64? = nil
    ) -> Bool {
        guard
            isStillAuthorized,
            !revokedOrReleasedRunKeys.contains(runKey(coordinatorPairID: coordinatorPairID, runID: runID)) else {
            return false
        }
        if let expectedRevocationEpoch, wasRoomRevoked(since: expectedRevocationEpoch, coordinatorPairID: coordinatorPairID, roomID: roomID) {
            return false
        }
        let refTime = now()
        return provisioningPermits.contains {
            $0.permit === permit
                && $0.runID == runID
                && $0.coordinatorPairID == coordinatorPairID
                && $0.roomID == roomID
                && $0.expiresAt > refTime
        }
    }

    package func finishProvisioning(runID: UUID, permit: AgentWorkflowWriteAuthorization) {
        provisioningPermits.removeAll { $0.runID == runID && $0.permit === permit }
    }

    package func registerRecyclePermit(
        runID: UUID,
        coordinatorPairID: String,
        roomID: UUID,
        expiresAt: Date = .distantFuture
    ) -> AgentWorkflowWriteAuthorization {
        let permit = AgentWorkflowWriteAuthorization(expiresAt: expiresAt, now: now)
        recyclePermits.append(TrackedProvisioningPermit(
            runID: runID,
            coordinatorPairID: coordinatorPairID,
            roomID: roomID,
            expiresAt: expiresAt,
            permit: permit
        ))
        return permit
    }

    package func unregisterRecyclePermit(runID: UUID, permit: AgentWorkflowWriteAuthorization) {
        recyclePermits.removeAll { $0.runID == runID && $0.permit === permit }
    }

    /// Durably records a pane provisioned on this Participant Host (both on early
    /// `onPaneCreated` before readiness wait and after binding) so remote auto-recycle
    /// can validate `(coordinatorPairID, runID, creationID, paneID)` and stay idempotent (D2/D3).
    package func recordProvisionedPane(
        coordinatorPairID: String,
        roomID: UUID,
        runID: UUID,
        roleID: UUID,
        creationID: UUID,
        paneID: String,
        serverID: String,
        pluginID: String,
        mode: AgentWorkflowAgentLaunchSpec.CreationMode? = nil,
        autoRecycle: Bool? = nil,
        agentID: AgentID? = nil,
        processRuntimeID: String? = nil,
        conversationID: String? = nil
    ) throws {
        var updated = try load()
        var map = updated.provisionedPanes ?? [:]
        let timestamp = now()
        if var existing = map[creationID] {
            guard existing.coordinatorPairID == coordinatorPairID, existing.runID == runID, existing.roleID == roleID else {
                throw AgentWorkflowError("Provisioned pane creation ID conflict.")
            }
            guard existing.pluginID == pluginID else {
                throw AgentWorkflowError("Provisioned pane plugin cannot be changed after creation.")
            }
            let existingEffectiveMode = existing.mode ?? ((existing.forkRecoverySession != nil || existing.forkCopyBlockedReason != nil) ? .fork : nil)
            if let existingEffectiveMode, let mode, existingEffectiveMode != mode {
                throw AgentWorkflowError("Provisioned pane creation mode cannot be changed after creation.")
            }
            if existing.mode == nil, let mode {
                existing.mode = mode
            }
            // R4: Auto-recycle authorization is immutable after initial creation; reject conflicting replays.
            if let existingAutoRecycle = existing.autoRecycle, let autoRecycle, existingAutoRecycle != autoRecycle {
                throw AgentWorkflowError("Provisioned pane auto-recycle authorization cannot be changed after creation.")
            }
            if existing.autoRecycle == nil, let autoRecycle {
                existing.autoRecycle = autoRecycle
            }
            let samePane = !existing.paneID.isEmpty && existing.paneID == paneID && existing.serverID == serverID
            if samePane {
                // R1: Never overwrite the originally observed process identity on the same pane.
                if let recordedRuntimeID = existing.processRuntimeID,
                   let incomingRuntimeID = processRuntimeID,
                   !incomingRuntimeID.isEmpty,
                   recordedRuntimeID != incomingRuntimeID {
                    throw AgentWorkflowError("The provisioned Agent process changed before binding.")
                }
            } else if !existing.paneID.isEmpty {
                // Controlled Fresh pane recreation after the previous pane disappeared resets process provenance.
                existing.processRuntimeID = nil
                existing.agentID = nil
                existing.conversationID = nil
                if agentID == nil {
                    existing.recycleOutcome = nil
                }
            }
            existing.paneID = paneID
            existing.serverID = serverID
            if let agentID {
                existing.agentID = agentID
            }
            if let processRuntimeID, !processRuntimeID.isEmpty, existing.processRuntimeID == nil {
                existing.processRuntimeID = processRuntimeID
            }
            if let conversationID, !conversationID.isEmpty { existing.conversationID = conversationID }
            existing.updatedAt = timestamp
            map[creationID] = existing
        } else {
            map[creationID] = DelegatedProvisionedPane(
                coordinatorPairID: coordinatorPairID,
                roomID: roomID,
                runID: runID,
                roleID: roleID,
                creationID: creationID,
                paneID: paneID,
                serverID: serverID,
                pluginID: pluginID,
                mode: mode,
                agentID: agentID,
                processRuntimeID: processRuntimeID,
                conversationID: conversationID,
                autoRecycle: autoRecycle,
                createdAt: timestamp,
                updatedAt: timestamp
            )
        }
        updated.provisionedPanes = map
        try commit(updated)
    }

    package func recordProvisionedPaneForkRecovery(
        coordinatorPairID: String,
        roomID: UUID,
        runID: UUID,
        roleID: UUID,
        creationID: UUID,
        pluginID: String,
        autoRecycle: Bool?,
        session: AgentWorkflowForkRecoverySession,
        message: String
    ) throws {
        var updated = try load()
        var map = updated.provisionedPanes ?? [:]
        let timestamp = now()
        if var existing = map[creationID] {
            guard existing.coordinatorPairID == coordinatorPairID, existing.runID == runID, existing.roleID == roleID else {
                throw AgentWorkflowError("Provisioned pane creation ID conflict.")
            }
            guard existing.pluginID == pluginID else {
                throw AgentWorkflowError("Provisioned pane plugin cannot be changed after creation.")
            }
            if let existingMode = existing.mode, existingMode != .fork {
                throw AgentWorkflowError("Provisioned pane creation mode cannot be changed after creation.")
            }
            existing.mode = .fork
            if let existingAutoRecycle = existing.autoRecycle, let autoRecycle, existingAutoRecycle != autoRecycle {
                throw AgentWorkflowError("Provisioned pane auto-recycle authorization cannot be changed after creation.")
            }
            if existing.autoRecycle == nil, let autoRecycle {
                existing.autoRecycle = autoRecycle
            }
            existing.forkRecoverySession = session
            existing.forkRecoveryMessage = message
            existing.forkCopyBlockedReason = nil
            existing.updatedAt = timestamp
            map[creationID] = existing
        } else {
            map[creationID] = DelegatedProvisionedPane(
                coordinatorPairID: coordinatorPairID,
                roomID: roomID,
                runID: runID,
                roleID: roleID,
                creationID: creationID,
                paneID: "",
                serverID: "",
                pluginID: pluginID,
                mode: .fork,
                autoRecycle: autoRecycle,
                forkRecoverySession: session,
                forkRecoveryMessage: message,
                createdAt: timestamp,
                updatedAt: timestamp
            )
        }
        updated.provisionedPanes = map
        try commit(updated)
    }

    package func recordProvisionedPaneForkRecoveryByCreationID(
        creationID: UUID,
        runID: UUID,
        session: AgentWorkflowForkRecoverySession,
        message: String? = nil
    ) throws {
        var updated = try load()
        guard
            var map = updated.provisionedPanes,
            var existing = map[creationID],
            existing.runID == runID else { return }
        existing.mode = .fork
        existing.forkRecoverySession = session
        existing.forkCopyBlockedReason = nil
        if let message { existing.forkRecoveryMessage = message }
        existing.updatedAt = now()
        map[creationID] = existing
        updated.provisionedPanes = map
        try commit(updated)
    }

    /// Atomically verifies the provisioning permit, delegation authorization, revocation epoch,
    /// and expiry inside the store actor before persisting the write-ahead anti-duplicate Fork
    /// guard (R5/R7).
    package func recordProvisionedPaneForkCopyStartingIfActive(
        coordinatorPairID: String,
        roomID: UUID,
        runID: UUID,
        roleID: UUID,
        creationID: UUID,
        pluginID: String,
        autoRecycle: Bool? = nil,
        reason: String,
        permit: AgentWorkflowWriteAuthorization,
        isStillAuthorized: Bool,
        expectedRevocationEpoch: UInt64? = nil
    ) throws {
        guard isProvisioningActive(
            runID: runID,
            coordinatorPairID: coordinatorPairID,
            roomID: roomID,
            permit: permit,
            isStillAuthorized: isStillAuthorized,
            expectedRevocationEpoch: expectedRevocationEpoch
        ) else {
            throw AgentWorkflowError("Cross-Host Room Workflow delegation authorization was revoked or the run ended before native Fork.")
        }
        try recordProvisionedPaneForkCopyBlocked(
            coordinatorPairID: coordinatorPairID,
            roomID: roomID,
            runID: runID,
            roleID: roleID,
            creationID: creationID,
            pluginID: pluginID,
            autoRecycle: autoRecycle,
            reason: reason
        )
    }

    /// Durably records that a side-effectful native Fork failed with unknown copy outcome
    /// so retries for the same `creationID` never duplicate the Fork (R7).
    package func recordProvisionedPaneForkCopyBlocked(
        coordinatorPairID: String,
        roomID: UUID,
        runID: UUID,
        roleID: UUID,
        creationID: UUID,
        pluginID: String,
        autoRecycle: Bool? = nil,
        reason: String
    ) throws {
        var updated = try load()
        var map = updated.provisionedPanes ?? [:]
        let timestamp = now()
        if var existing = map[creationID] {
            guard existing.coordinatorPairID == coordinatorPairID, existing.runID == runID, existing.roleID == roleID else {
                throw AgentWorkflowError("Provisioned pane creation ID conflict.")
            }
            guard existing.pluginID == pluginID else {
                throw AgentWorkflowError("Provisioned pane plugin cannot be changed after creation.")
            }
            if let existingMode = existing.mode, existingMode != .fork {
                throw AgentWorkflowError("Provisioned pane creation mode cannot be changed after creation.")
            }
            existing.mode = .fork
            if let existingAutoRecycle = existing.autoRecycle, let autoRecycle, existingAutoRecycle != autoRecycle {
                throw AgentWorkflowError("Provisioned pane auto-recycle authorization cannot be changed after creation.")
            }
            if existing.autoRecycle == nil, let autoRecycle {
                existing.autoRecycle = autoRecycle
            }
            existing.forkCopyBlockedReason = reason
            existing.updatedAt = timestamp
            map[creationID] = existing
        } else {
            map[creationID] = DelegatedProvisionedPane(
                coordinatorPairID: coordinatorPairID,
                roomID: roomID,
                runID: runID,
                roleID: roleID,
                creationID: creationID,
                paneID: "",
                serverID: "",
                pluginID: pluginID,
                mode: .fork,
                autoRecycle: autoRecycle,
                forkCopyBlockedReason: reason,
                createdAt: timestamp,
                updatedAt: timestamp
            )
        }
        updated.provisionedPanes = map
        try commit(updated)
    }

    /// Clears a write-ahead `forkCopyBlockedReason` ONLY when a plugin confirmed a
    /// zero-copy rollback and neither a pane nor a recovery session exists (R7).
    package func clearProvisionedPaneForkCopyBlocked(
        creationID: UUID,
        coordinatorPairID: String,
        runID: UUID
    ) throws {
        var updated = try load()
        guard
            var map = updated.provisionedPanes,
            var existing = map[creationID],
            existing.coordinatorPairID == coordinatorPairID,
            existing.runID == runID,
            existing.forkCopyBlockedReason != nil,
            existing.forkRecoverySession == nil,
            existing.paneID.isEmpty else {
            return
        }
        existing.forkCopyBlockedReason = nil
        existing.updatedAt = now()
        map[creationID] = existing
        updated.provisionedPanes = map
        try commit(updated)
    }

    /// Pins the first process runtime identity observed during startup readiness wait (R1)
    /// without overwriting an already recorded runtime ID.
    package func recordObservedProcessRuntimeID(
        creationID: UUID,
        runID: UUID,
        processRuntimeID: String
    ) throws {
        guard !processRuntimeID.isEmpty else { return }
        var updated = try load()
        guard
            var map = updated.provisionedPanes,
            var existing = map[creationID],
            existing.runID == runID,
            !isRunRevokedOrReleased(coordinatorPairID: existing.coordinatorPairID, runID: runID, in: updated),
            existing.processRuntimeID == nil else { return }
        existing.processRuntimeID = processRuntimeID
        existing.updatedAt = now()
        map[creationID] = existing
        updated.provisionedPanes = map
        try commit(updated)
    }

    /// Permanently skips auto-recycle when the launching process was replaced before binding (R1).
    package func markProvisionedPaneProcessChanged(
        creationID: UUID,
        runID: UUID
    ) throws {
        var updated = try load()
        guard
            var map = updated.provisionedPanes,
            var existing = map[creationID],
            existing.runID == runID,
            existing.recycleOutcome == nil else { return }
        existing.recycleOutcome = .skipped(reason: "Kept open because the Agent process changed during startup.")
        existing.updatedAt = now()
        map[creationID] = existing
        updated.provisionedPanes = map
        try commit(updated)
    }

    package func hasPendingAutoRecyclePanes(runID: UUID, coordinatorPairID: String) throws -> Bool {
        let current = try load()
        return current.provisionedPanes?.values.contains {
            $0.coordinatorPairID == coordinatorPairID
                && $0.runID == runID
                && $0.autoRecycle == true
                && $0.recycleOutcome == nil
        } == true
    }

    package func markProvisionedPaneHumanTakenOver(paneID: String, serverID: String? = nil) throws {
        var updated = try load()
        guard var map = updated.provisionedPanes else { return }
        var changed = false
        let timestamp = now()
        for (creationID, var record) in map where record.humanTakenOver != true && record.recycleOutcome == nil {
            if !record.paneID.isEmpty, record.paneID == paneID, serverID == nil || record.serverID.isEmpty || record.serverID == serverID {
                record.humanTakenOver = true
                record.updatedAt = timestamp
                map[creationID] = record
                changed = true
            }
        }
        if changed {
            updated.provisionedPanes = map
            try commit(updated)
        }
    }

    package func provisionedPane(
        creationID: UUID,
        coordinatorPairID: String,
        runID: UUID
    ) throws -> DelegatedProvisionedPane? {
        let current = try load()
        guard let record = current.provisionedPanes?[creationID] else { return nil }
        guard record.coordinatorPairID == coordinatorPairID, record.runID == runID else {
            throw AgentWorkflowError("This Coordinator is not authorized to recycle the requested Agent tab.")
        }
        return record
    }

    @discardableResult
    package func recordProvisionedPaneRecycleOutcome(
        creationID: UUID,
        coordinatorPairID: String,
        runID: UUID,
        outcome: RemoteWorkflowRecycleOutcome
    ) throws -> RemoteWorkflowRecycleOutcome {
        var updated = try load()
        guard
            var map = updated.provisionedPanes,
            var record = map[creationID],
            record.coordinatorPairID == coordinatorPairID,
            record.runID == runID else { return outcome }
        if let existing = record.recycleOutcome {
            switch existing {
            case .recycled, .skipped:
                return existing
            case .retryLater:
                break
            }
        }
        record.recycleOutcome = outcome
        record.updatedAt = now()
        map[creationID] = record
        updated.provisionedPanes = map
        try commit(updated)
        return outcome
    }

    package func validateReservationEligibility(
        _ agentID: AgentID,
        runID: UUID,
        coordinatorPairID: String,
        roomID: UUID,
        authorizationExpiresAt: Date,
        isStillAuthorized: Bool = true,
        expectedRevocationEpoch: UInt64? = nil
    ) throws {
        var current = try load()
        try validateReservationEligibility(
            agentID,
            runID: runID,
            coordinatorPairID: coordinatorPairID,
            roomID: roomID,
            authorizationExpiresAt: authorizationExpiresAt,
            isStillAuthorized: isStillAuthorized,
            expectedRevocationEpoch: expectedRevocationEpoch,
            in: &current,
            at: now()
        )
    }

    private func validateReservationEligibility(
        _ agentID: AgentID,
        runID: UUID,
        coordinatorPairID: String,
        roomID: UUID,
        authorizationExpiresAt: Date,
        isStillAuthorized: Bool,
        expectedRevocationEpoch: UInt64?,
        in updated: inout DelegatedWorkflowArchive,
        at refTime: Date
    ) throws {
        guard isStillAuthorized else {
            throw AgentWorkflowError("Cross-Host Room Workflow delegation authorization was revoked.")
        }
        if let expectedRevocationEpoch, wasRoomRevoked(since: expectedRevocationEpoch, coordinatorPairID: coordinatorPairID, roomID: roomID) {
            throw AgentWorkflowError("Cross-Host Room Workflow delegation authorization was revoked.")
        }
        guard agentID.hostID == hostID else {
            throw AgentWorkflowError("The provisioned Agent does not belong to this Participant Host.")
        }
        guard authorizationExpiresAt > refTime else {
            throw AgentWorkflowError("The workflow authorization has expired.")
        }
        guard !isRunRevokedOrReleased(coordinatorPairID: coordinatorPairID, runID: runID, in: updated) else {
            throw AgentWorkflowError("This cross-Host workflow run was already ended or revoked.")
        }
        pruneExpired(in: &updated, at: refTime)
        for other in updated.reservations.values where other.runID != runID && other.authorizationExpiresAt > refTime {
            if other.agentIDs.contains(agentID) {
                throw AgentWorkflowStartRejection("This Participant Host Agent is already reserved by another cross-Host workflow.")
            }
        }
        if let existing = updated.reservations[runID] {
            guard existing.coordinatorPairID == coordinatorPairID, existing.roomID == roomID else {
                throw AgentWorkflowError("Cannot update a reservation belonging to another Coordinator Host.")
            }
        }
        let claimID = UUID()
        guard inputGate?.tryClaimDelegatedWorkflowAgents([agentID], claimID: claimID) ?? true else {
            throw AgentWorkflowStartRejection("This Participant Host Agent is already busy in an unfinished local or cross-Host workflow.")
        }
        inputGate?.releaseDelegatedWorkflowClaim(claimID: claimID)
    }

    package func addReservedAgent(
        _ agentID: AgentID,
        runID: UUID,
        coordinatorPairID: String,
        roomID: UUID,
        authorizationExpiresAt: Date,
        isStillAuthorized: Bool = true,
        expectedRevocationEpoch: UInt64? = nil
    ) throws {
        let refTime = now()
        var updated = try load()
        try validateReservationEligibility(
            agentID,
            runID: runID,
            coordinatorPairID: coordinatorPairID,
            roomID: roomID,
            authorizationExpiresAt: authorizationExpiresAt,
            isStillAuthorized: isStillAuthorized,
            expectedRevocationEpoch: expectedRevocationEpoch,
            in: &updated,
            at: refTime
        )
        let claimID = UUID()
        guard inputGate?.tryClaimDelegatedWorkflowAgents([agentID], claimID: claimID) ?? true else {
            throw AgentWorkflowStartRejection("This Participant Host Agent is already busy in an unfinished local or cross-Host workflow.")
        }
        defer { inputGate?.releaseDelegatedWorkflowClaim(claimID: claimID) }

        if var existing = updated.reservations[runID] {
            if !existing.agentIDs.contains(agentID) {
                existing.agentIDs.append(agentID)
                updated.reservations[runID] = existing
                try commit(updated)
            }
        } else {
            updated.reservations[runID] = DelegatedWorkflowReservation(
                runID: runID,
                coordinatorPairID: coordinatorPairID,
                roomID: roomID,
                agentIDs: [agentID],
                authorizationExpiresAt: authorizationExpiresAt,
                createdAt: refTime
            )
            try commit(updated)
        }
    }

    package func releaseReservation(runID: UUID, coordinatorPairID: String, busyAgentIDs: Set<AgentID> = []) throws {
        let refTime = now()
        for entry in provisioningPermits where entry.runID == runID && entry.coordinatorPairID == coordinatorPairID {
            entry.permit.revoke()
        }
        provisioningPermits.removeAll { $0.runID == runID && $0.coordinatorPairID == coordinatorPairID }

        var updated = try load()
        let wasAlreadyRecorded = updated.revokedOrReleasedRunKeys?[runKey(coordinatorPairID: coordinatorPairID, runID: runID)] != nil
        recordRevokedOrReleased(coordinatorPairID: coordinatorPairID, runID: runID, in: &updated, at: refTime)
        var changed = !wasAlreadyRecorded
        if let existing = updated.reservations[runID], existing.coordinatorPairID == coordinatorPairID {
            updated.reservations.removeValue(forKey: runID)
            changed = true
        }
        var activeBusyAgents = busyAgentIDs
        var activeBusyPaneKeys: Set<String> = []
        var finalizedUnconfirmedIDs: Set<UUID> = []
        for (id, var invocation) in updated.invocations where invocation.runID == runID && invocation.coordinatorPairID == coordinatorPairID {
            let wasDispatched = revokeWriteAuthorizations(forInvocationID: id)
            removeStagedAttachments(forInvocationID: id)
            finalizedUnconfirmedIDs.insert(id)
            if !invocation.status.isTerminal {
                if invocation.status == .writing || invocation.status == .awaitingAcceptance
                    || (invocation.status == .running && invocation.stepTurn?.stopped != true) {
                    activeBusyAgents.insert(invocation.instance.agentID)
                    activeBusyPaneKeys.insert("\(invocation.instance.workspacePane.serverID)::\(invocation.instance.paneID)")
                }
                if invocation.status == .writing {
                    if wasDispatched {
                        // #2b: Terminal submission may have already started; never report unwritten.
                        invocation.status = .uncertain
                        invocation.inputNotWritten = false
                        invocation.issue = "This cross-Host workflow reservation was released while terminal submission was in flight. Verify the Agent terminal before continuing."
                    } else {
                        invocation.status = .cancelled
                        invocation.inputNotWritten = true
                    }
                } else {
                    invocation.status = .cancelled
                }
                _ = finalizeUnconfirmedSubmissions(for: &invocation)
                invocation.updatedAt = refTime
                updated.invocations[id] = invocation
                changed = true
            } else if finalizeUnconfirmedSubmissions(for: &invocation) {
                invocation.updatedAt = refTime
                updated.invocations[id] = invocation
                changed = true
            }
        }
        if var panes = updated.provisionedPanes {
            for (creationID, var pane) in panes where pane.coordinatorPairID == coordinatorPairID
                && pane.runID == runID
                && pane.autoRecycle == true
                && pane.recycleOutcome == nil {
                if pane.humanTakenOver == true {
                    pane.recycleOutcome = .skipped(reason: "Kept open because you interacted with this Agent tab.")
                    pane.updatedAt = refTime
                    panes[creationID] = pane
                    changed = true
                } else if
                    (pane.agentID.map { activeBusyAgents.contains($0) } == true)
                        || (!pane.paneID.isEmpty && activeBusyPaneKeys.contains("\(pane.serverID)::\(pane.paneID)")) {
                    pane.recycleOutcome = .skipped(reason: "Kept open because the Agent was still busy when the workflow ended. Close it manually when done.")
                    pane.updatedAt = refTime
                    panes[creationID] = pane
                    changed = true
                }
            }
            updated.provisionedPanes = panes
        }
        for (stagedInvID, stagedRunID) in stagingRunByInvocation where stagedRunID == runID {
            removeStagedAttachments(forInvocationID: stagedInvID)
        }
        if changed {
            try commit(updated, skippingUnconfirmedBackfillFor: finalizedUnconfirmedIDs)
        }
        for id in finalizedUnconfirmedIDs {
            unconfirmedSubmissionsByInvocation.removeValue(forKey: id)
            pendingArchivedTurnKeysByInvocation.removeValue(forKey: id)
        }
        sweepOrphanedAttachmentDirectories(olderThan: 60)
    }

    /// Called when a paired Coordinator is unpaired, revoked, or has its allowed Project
    /// set narrowed (#2). Removes disallowed reservations and immediately revokes all
    /// tracked in-flight write and provisioning authorizations so suspended writers/launchers
    /// never touch the terminal or launch a new Agent.
    package func revokeCoordinator(pairID: String, keepingRooms: Set<UUID>? = nil) throws {
        revocationSequence &+= 1
        let event = RevocationEvent(sequence: revocationSequence, keepingRooms: keepingRooms)
        if keepingRooms == nil {
            revocationEventsByPairID[pairID] = [event]
        } else {
            revocationEventsByPairID[pairID, default: []].append(event)
        }
        let refTime = now()
        var updated = try load()
        var changed = false
        var revokedRunIDs = Set(
            updated.reservations.values
                .filter { reservation in
                    guard reservation.coordinatorPairID == pairID else { return false }
                    if let keepingRooms {
                        return !keepingRooms.contains(reservation.roomID)
                    }
                    return true
                }
                .map(\.runID)
        )
        for entry in provisioningPermits where entry.coordinatorPairID == pairID {
            let isRevokedRoom = keepingRooms.map { !$0.contains(entry.roomID) } ?? true
            guard isRevokedRoom else { continue }
            entry.permit.revoke()
            revokedRunIDs.insert(entry.runID)
        }
        provisioningPermits.removeAll { entry in
            guard entry.coordinatorPairID == pairID else { return false }
            return keepingRooms.map { !$0.contains(entry.roomID) } ?? true
        }
        for entry in recyclePermits where entry.coordinatorPairID == pairID {
            let isRevokedRoom = keepingRooms.map { !$0.contains(entry.roomID) } ?? true
            guard isRevokedRoom else { continue }
            entry.permit.revoke()
        }
        recyclePermits.removeAll { entry in
            guard entry.coordinatorPairID == pairID else { return false }
            return keepingRooms.map { !$0.contains(entry.roomID) } ?? true
        }
        for runID in revokedRunIDs {
            recordRevokedOrReleased(coordinatorPairID: pairID, runID: runID, in: &updated, at: refTime)
            changed = true
            if updated.reservations.removeValue(forKey: runID) != nil {
                changed = true
            }
        }
        var finalizedUnconfirmedIDs: Set<UUID> = []
        for (id, var invocation) in updated.invocations where invocation.coordinatorPairID == pairID {
            let isRevokedRoom: Bool = if let keepingRooms {
                !keepingRooms.contains(invocation.roomID)
            } else {
                true
            }
            guard isRevokedRoom else { continue }
            finalizedUnconfirmedIDs.insert(id)
            let wasRecorded = updated.revokedOrReleasedRunKeys?[runKey(coordinatorPairID: pairID, runID: invocation.runID)] != nil
            recordRevokedOrReleased(coordinatorPairID: pairID, runID: invocation.runID, in: &updated, at: refTime)
            if !wasRecorded {
                changed = true
            }
            let wasDispatched = revokeWriteAuthorizations(forInvocationID: id)
            if invocation.status == .writing {
                if wasDispatched {
                    // #2b: Terminal write already launched before revocation; fail closed to `.uncertain`.
                    invocation.status = .uncertain
                    invocation.inputNotWritten = false
                    invocation.issue = "Cross-Host workflow delegation authorization was revoked while terminal submission was in flight. Verify the Agent terminal before continuing."
                } else {
                    invocation.status = .cancelled
                    invocation.inputNotWritten = true
                    invocation.issue = "Cross-Host workflow delegation authorization was revoked."
                }
                _ = finalizeUnconfirmedSubmissions(for: &invocation)
                invocation.updatedAt = refTime
                updated.invocations[id] = invocation
                removeStagedAttachments(forInvocationID: id)
                changed = true
            } else if !invocation.status.isTerminal {
                // #2b/#8b: Transition already-accepted/running invocations to `.uncertain` so
                // Coordinator reconciles into paused recovery instead of stalling in `.running`.
                invocation.status = .uncertain
                invocation.inputNotWritten = false
                invocation.issue = "Cross-Host workflow delegation authorization was revoked while this step was running. Inspect the Agent terminal before continuing."
                _ = finalizeUnconfirmedSubmissions(for: &invocation)
                invocation.updatedAt = refTime
                updated.invocations[id] = invocation
                removeStagedAttachments(forInvocationID: id)
                changed = true
            } else if invocation.status.isTerminal {
                if finalizeUnconfirmedSubmissions(for: &invocation) {
                    invocation.updatedAt = refTime
                    updated.invocations[id] = invocation
                    changed = true
                }
                removeStagedAttachments(forInvocationID: id)
            }
        }
        for (stagedInvID, stagedRunID) in stagingRunByInvocation where revokedRunIDs.contains(stagedRunID) {
            removeStagedAttachments(forInvocationID: stagedInvID)
        }
        if changed {
            try commit(updated, skippingUnconfirmedBackfillFor: finalizedUnconfirmedIDs)
        }
        for id in finalizedUnconfirmedIDs {
            unconfirmedSubmissionsByInvocation.removeValue(forKey: id)
            pendingArchivedTurnKeysByInvocation.removeValue(forKey: id)
        }
        sweepOrphanedAttachmentDirectories(olderThan: 60)
    }

    /// Verifies that an active reservation exists for `(runID, coordinatorPairID, roomID)`
    /// before staging attachments or dispatching work.
    package func hasActiveReservation(
        runID: UUID,
        coordinatorPairID: String,
        roomID: UUID,
        at timestamp: Date? = nil
    ) throws -> Bool {
        let current = try load()
        let refTime = timestamp ?? now()
        guard
            let reservation = current.reservations[runID],
            reservation.coordinatorPairID == coordinatorPairID,
            reservation.roomID == roomID,
            reservation.authorizationExpiresAt > refTime else {
            return false
        }
        return true
    }

    package func recordStagedAttachment(_ staged: DelegatedStagedAttachment, forInvocationID invocationID: UUID) {
        var list = stagedAttachmentsByInvocation[invocationID] ?? []
        list.removeAll { $0.attachment.id == staged.attachment.id }
        list.append(staged)
        stagedAttachmentsByInvocation[invocationID] = list
    }

    package func stagedAttachments(forInvocationID invocationID: UUID) throws -> [DelegatedStagedAttachment] {
        if let inMemory = stagedAttachmentsByInvocation[invocationID], !inMemory.isEmpty {
            return inMemory
        }
        return try load().invocations[invocationID]?.stagedAttachments ?? []
    }

    /// Issues a tracked, revocable `AgentWorkflowWriteAuthorization` right before terminal
    /// submission, re-checking live delegation authorization, reservation, and invocation status (#2).
    package func authorizeWrite(
        runID: UUID,
        invocationID: UUID,
        coordinatorPairID: String,
        roomID: UUID,
        allowedStatuses: Set<AgentWorkflowInvocationStatus>,
        numberOfWrites: Int = 1,
        isStillAuthorized: Bool
    ) throws -> AgentWorkflowWriteAuthorization {
        guard isStillAuthorized else {
            throw AgentWorkflowInputNotWritten(reason: "Cross-Host Room Workflow delegation authorization was revoked. Nothing was sent.")
        }
        let refTime = now()
        let current = try load()
        guard
            let reservation = current.reservations[runID],
            reservation.coordinatorPairID == coordinatorPairID,
            reservation.roomID == roomID,
            reservation.authorizationExpiresAt > refTime else {
            throw AgentWorkflowInputNotWritten(reason: "This cross-Host workflow run is no longer active or its reservation was released. Nothing was sent.")
        }
        guard
            let invocation = current.invocations[invocationID],
            invocation.runID == runID,
            invocation.coordinatorPairID == coordinatorPairID,
            invocation.roomID == roomID,
            allowedStatuses.contains(invocation.status),
            invocation.authorizationExpiresAt > refTime else {
            throw AgentWorkflowInputNotWritten(reason: "This delegated workflow step is no longer active. Nothing was sent.")
        }
        let auth = AgentWorkflowWriteAuthorization(
            expiresAt: min(invocation.authorizationExpiresAt, reservation.authorizationExpiresAt),
            numberOfWrites: numberOfWrites,
            now: now
        )
        writeAuthorizations[invocationID, default: []].append(auth)
        return auth
    }

    @discardableResult
    package func revokeWriteAuthorizations(forInvocationID invocationID: UUID) -> Bool {
        guard let permits = writeAuthorizations.removeValue(forKey: invocationID) else { return false }
        var anyDispatched = false
        for permit in permits where permit.revoke() {
            anyDispatched = true
        }
        return anyDispatched
    }

    /// Returns whether `directory` matches an active reserved Agent or delegated invocation
    /// workspace for `(coordinatorPairID, roomID)` (#1).
    package func isAuthorizedCandidateDirectory(
        _ directory: String,
        coordinatorPairID: String,
        roomID: UUID,
        catalogInstances: [AgentWorkflowInstance]
    ) throws -> Bool {
        let normalizedTarget = AgentWorkflowDirectoryPath.normalize(directory, homeDirectory: nil)
        guard !normalizedTarget.isEmpty else { return false }
        let current = try load()
        let refTime = now()
        var reservedAgents: Set<AgentID> = []
        for reservation in current.reservations.values where
            reservation.coordinatorPairID == coordinatorPairID
                && reservation.roomID == roomID
                && reservation.authorizationExpiresAt > refTime {
            reservedAgents.formUnion(reservation.agentIDs)
        }
        for invocation in current.invocations.values where
            invocation.coordinatorPairID == coordinatorPairID && invocation.roomID == roomID {
            let norm = AgentWorkflowDirectoryPath.normalize(invocation.instance.workingDirectory, homeDirectory: nil)
            if !norm.isEmpty, norm == normalizedTarget {
                return true
            }
            if !invocation.status.isTerminal {
                reservedAgents.insert(invocation.instance.agentID)
            }
        }
        for instance in catalogInstances where reservedAgents.contains(instance.agentID) {
            let norm = AgentWorkflowDirectoryPath.normalize(instance.workingDirectory, homeDirectory: nil)
            if !norm.isEmpty, norm == normalizedTarget {
                return true
            }
        }
        return false
    }

    /// Persists `.writing` BEFORE any terminal input is launched.
    /// If the invocation was already persisted earlier, returns the existing durable record
    /// without re-entering `.writing` so retries never blindly double-submit.
    package enum DispatchPlan: Sendable {
        case existing(DelegatedWorkflowInvocation)
        case begin(DelegatedWorkflowInvocation)
    }

    package func beginDispatch(
        _ request: RemoteWorkflowDispatchRequest,
        coordinatorPairID: String
    ) throws -> DispatchPlan {
        let refTime = now()
        var updated = try load()
        if let existing = updated.invocations[request.invocation.id] {
            guard existing.coordinatorPairID == coordinatorPairID, existing.runID == request.runID else {
                throw AgentWorkflowError("This invocation ID belongs to another workflow.")
            }
            return .existing(existing)
        }
        guard
            let reservation = updated.reservations[request.runID],
            reservation.coordinatorPairID == coordinatorPairID,
            reservation.roomID == request.roomID,
            reservation.agentIDs.contains(request.instance.agentID),
            reservation.authorizationExpiresAt > refTime else {
            throw AgentWorkflowError("This Agent is not reserved for the cross-Host workflow run.")
        }
        guard request.authorizationExpiresAt > refTime else {
            throw AgentWorkflowError("The workflow authorization has expired.")
        }
        guard request.instance.hostID == hostID else {
            throw AgentWorkflowError("The target Agent does not belong to this Participant Host.")
        }
        var supersededIDs: Set<UUID> = []
        for (otherID, var other) in updated.invocations where
            other.runID == request.runID
                && other.coordinatorPairID == coordinatorPairID
                && other.invocationID != request.invocation.id
                && !other.status.isTerminal
                && (other.instance.agentID == request.instance.agentID
                    || other.instance.matchesConversation(request.instance)) {
            _ = revokeWriteAuthorizations(forInvocationID: otherID)
            removeStagedAttachments(forInvocationID: otherID)
            other.status = .failed
            if other.issue == nil || other.issue?.isEmpty == true {
                other.issue = "Superseded by a newer workflow invocation on this Agent."
            }
            _ = finalizeUnconfirmedSubmissions(for: &other)
            other.updatedAt = refTime
            updated.invocations[otherID] = other
            supersededIDs.insert(otherID)
        }
        let staged = stagedAttachmentsByInvocation[request.invocation.id]
        let invocation = DelegatedWorkflowInvocation(
            runID: request.runID,
            invocationID: request.invocation.id,
            coordinatorPairID: coordinatorPairID,
            roomID: request.roomID,
            instance: request.instance,
            delivery: request.invocation.delivery,
            nodeID: request.invocation.nodeID,
            round: request.invocation.round,
            nodeName: request.nodeName,
            nodeCompletion: request.nodeCompletion,
            allowsFinish: request.allowsFinish,
            allowsLoopExit: request.allowsLoopExit,
            allowsLoopReentry: request.allowsLoopReentry,
            modelSelection: request.modelSelection,
            stagedAttachments: staged?.isEmpty == false ? staged : nil,
            authorizationExpiresAt: min(request.authorizationExpiresAt, reservation.authorizationExpiresAt),
            status: .writing,
            nativeTurnID: nil,
            transcriptPath: nil,
            stepTurn: nil,
            finishRequest: nil,
            loopExitRequest: nil,
            acceptanceDecision: nil,
            hasAskedQuestion: false,
            resultText: nil,
            resultCompletedAt: nil,
            issue: nil,
            inputNotWritten: false,
            retryDeferred: false,
            createdAt: refTime,
            updatedAt: refTime
        )
        updated.invocations[invocation.invocationID] = invocation
        try commit(updated, skippingUnconfirmedBackfillFor: supersededIDs)
        for id in supersededIDs {
            unconfirmedSubmissionsByInvocation.removeValue(forKey: id)
            pendingArchivedTurnKeysByInvocation.removeValue(forKey: id)
        }
        return .begin(invocation)
    }

    @discardableResult
    package func markAwaitingAcceptance(invocationID: UUID) throws -> DelegatedWorkflowInvocation {
        var updated = try load()
        guard var invocation = updated.invocations[invocationID] else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        if invocation.status == .writing {
            invocation.status = .awaitingAcceptance
            invocation.issue = nil
            invocation.inputNotWritten = false
            invocation.retryDeferred = false
            invocation.retryDeferredReadiness = nil
            invocation.updatedAt = now()
            updated.invocations[invocationID] = invocation
            try commit(updated)
        }
        return invocation
    }

    @discardableResult
    package func markInputNotWritten(
        invocationID: UUID,
        reason: String,
        retryDeferred: Bool,
        retryDeferredReadiness: AgentWorkflowReadiness? = nil
    ) throws -> DelegatedWorkflowInvocation {
        var updated = try load()
        guard var invocation = updated.invocations[invocationID] else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        if invocation.status == .writing {
            invocation.status = .pending
            invocation.issue = reason
            invocation.inputNotWritten = !retryDeferred
            invocation.retryDeferred = retryDeferred
            invocation.retryDeferredReadiness = retryDeferred ? retryDeferredReadiness : nil
            invocation.updatedAt = now()
            // Remove the unwritten attempt so a subsequent verified Coordinator retry can dispatch cleanly
            // while returning the failure snapshot for this RPC.
            updated.invocations.removeValue(forKey: invocationID)
            try commit(updated)
        }
        return invocation
    }

    @discardableResult
    package func markUncertain(invocationID: UUID, reason: String) throws -> DelegatedWorkflowInvocation {
        var updated = try load()
        guard var invocation = updated.invocations[invocationID] else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        guard isLiveOccupancyInvocation(invocation, in: updated) else {
            return invocation
        }
        if [.writing, .awaitingAcceptance, .running].contains(invocation.status) {
            invocation.status = .uncertain
            invocation.issue = reason
            invocation.updatedAt = now()
            updated.invocations[invocationID] = invocation
            try commit(updated)
        }
        return invocation
    }

    @discardableResult
    package func cancelInvocation(
        runID: UUID,
        invocationID: UUID,
        coordinatorPairID: String,
        roomID: UUID
    ) throws -> DelegatedWorkflowInvocation {
        var updated = try load()
        guard
            var invocation = updated.invocations[invocationID],
            invocation.runID == runID,
            invocation.coordinatorPairID == coordinatorPairID,
            invocation.roomID == roomID else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        let wasDispatched = revokeWriteAuthorizations(forInvocationID: invocationID)
        removeStagedAttachments(forInvocationID: invocationID)
        if !invocation.status.isTerminal {
            if invocation.status == .writing {
                if wasDispatched {
                    invocation.status = .uncertain
                    invocation.inputNotWritten = false
                    invocation.issue = "Cancelled by Coordinator Host while terminal submission was in flight. Verify the Agent terminal before continuing."
                } else {
                    invocation.status = .cancelled
                    invocation.inputNotWritten = true
                    invocation.issue = "Cancelled by Coordinator Host."
                }
            } else {
                invocation.status = .cancelled
                invocation.issue = "Cancelled by Coordinator Host."
            }
            _ = finalizeUnconfirmedSubmissions(for: &invocation)
            invocation.updatedAt = now()
            updated.invocations[invocationID] = invocation
            try commit(updated, skippingUnconfirmedBackfillFor: [invocationID])
            unconfirmedSubmissionsByInvocation.removeValue(forKey: invocationID)
            pendingArchivedTurnKeysByInvocation.removeValue(forKey: invocationID)
        } else if finalizeUnconfirmedSubmissions(for: &invocation) {
            invocation.updatedAt = now()
            updated.invocations[invocationID] = invocation
            try commit(updated, skippingUnconfirmedBackfillFor: [invocationID])
            unconfirmedSubmissionsByInvocation.removeValue(forKey: invocationID)
            pendingArchivedTurnKeysByInvocation.removeValue(forKey: invocationID)
        }
        return invocation
    }

    @discardableResult
    package func accept(
        invocationID: UUID,
        turnID: String,
        transcriptPath: String,
        conversationID: String?,
        prompt: String
    ) throws -> DelegatedWorkflowInvocation {
        var updated = try load()
        guard var invocation = updated.invocations[invocationID] else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        guard isLiveOccupancyInvocation(invocation, in: updated) else {
            return invocation
        }
        let key = Self.turnKey(turnID: turnID, transcriptPath: transcriptPath)
        var effectiveInstance = invocation.instance
        if let conversationID, !conversationID.isEmpty, effectiveInstance.conversationID.isEmpty {
            effectiveInstance.conversationID = conversationID
        }
        var seen = effectiveSessionObservedTurnKeys(
            for: invocation,
            effectiveInstance: effectiveInstance,
            transcriptPath: transcriptPath,
            in: updated
        )
        let isInitialAcceptance = invocation.nativeTurnID == nil
        var acceptedTurnTransition = false
        if isInitialAcceptance {
            if !seen.contains(key) {
                invocation.instance = effectiveInstance
                invocation.nativeTurnID = turnID
                invocation.transcriptPath = transcriptPath
                if invocation.nodeCompletion == .explicit {
                    invocation.stepTurn = AgentWorkflowStepTurn(id: turnID, transcriptPath: transcriptPath, prompt: prompt)
                    invocation.acceptanceDecision = nil
                    invocation.finishRequest = nil
                    invocation.loopExitRequest = nil
                }
                seen.insert(key)
                var ordered = invocation.observedTurnKeys ?? []
                if !ordered.contains(key) {
                    ordered.append(key)
                }
                invocation.observedTurnKeys = ordered
                acceptedTurnTransition = true
            }
        } else if invocation.nodeCompletion == .explicit,
                  invocation.stepTurn?.completionRequested != true,
                  !seen.contains(key),
                  invocation.stepTurn?.id != turnID || invocation.stepTurn?.transcriptPath != transcriptPath {
            invocation.instance = effectiveInstance
            var ordered = invocation.observedTurnKeys ?? Array(Self.effectiveObservedTurnKeys(for: invocation))
            if !ordered.contains(key) {
                ordered.append(key)
            }
            invocation.observedTurnKeys = ordered
            invocation.stepTurn = AgentWorkflowStepTurn(id: turnID, transcriptPath: transcriptPath, prompt: prompt)
            invocation.acceptanceDecision = nil
            invocation.finishRequest = nil
            invocation.loopExitRequest = nil
            acceptedTurnTransition = true
        }
        var didBindConversation = false
        if !acceptedTurnTransition,
           invocation.resultTurnID == turnID,
           invocation.instance.conversationID.isEmpty,
           !effectiveInstance.conversationID.isEmpty {
            invocation.instance.conversationID = effectiveInstance.conversationID
            didBindConversation = true
        }
        guard acceptedTurnTransition || didBindConversation else {
            return invocation
        }
        if acceptedTurnTransition {
            invocation.status = .running
            invocation.issue = nil
            archiveUnconfirmedSubmissions(into: &invocation, excludingKey: key)
            invocation.unconfirmedSubmission = nil
        }
        invocation.updatedAt = now()
        updated.invocations[invocationID] = invocation
        try commit(updated, skippingUnconfirmedBackfillFor: acceptedTurnTransition ? [invocationID] : [])
        if acceptedTurnTransition {
            unconfirmedSubmissionsByInvocation.removeValue(forKey: invocationID)
            pendingArchivedTurnKeysByInvocation.removeValue(forKey: invocationID)
        }
        return invocation
    }

    @discardableResult
    private func finalizeUnconfirmedSubmissions(for invocation: inout DelegatedWorkflowInvocation) -> Bool {
        let beforeCount = invocation.observedTurnKeys?.count ?? 0
        let hadPersisted = invocation.unconfirmedSubmission != nil
        archiveUnconfirmedSubmissions(into: &invocation)
        invocation.unconfirmedSubmission = nil
        return hadPersisted || (invocation.observedTurnKeys?.count ?? 0) != beforeCount
    }

    private func appendObservedTurnKey(_ key: String, to invocation: inout DelegatedWorkflowInvocation) {
        var ordered = invocation.observedTurnKeys ?? Array(Self.effectiveObservedTurnKeys(for: invocation))
        if !ordered.contains(key) {
            ordered.append(key)
        }
        invocation.observedTurnKeys = ordered
    }

    private func recordPendingArchivedTurnKey(_ key: String, for invocationID: UUID) {
        var pending = pendingArchivedTurnKeysByInvocation[invocationID] ?? []
        if !pending.contains(key) {
            pending.append(key)
            pendingArchivedTurnKeysByInvocation[invocationID] = pending
        }
    }

    private func archiveUnconfirmedSubmissions(
        into invocation: inout DelegatedWorkflowInvocation,
        excludingKey: String? = nil
    ) {
        var keys: [String] = pendingArchivedTurnKeysByInvocation[invocation.invocationID] ?? []
        for turn in [unconfirmedSubmissionsByInvocation[invocation.invocationID], invocation.unconfirmedSubmission].compactMap({ $0 })
            where !turn.nativeTurnID.isEmpty {
            keys.append(Self.turnKey(turnID: turn.nativeTurnID, transcriptPath: turn.transcriptPath))
        }
        guard !keys.isEmpty else { return }
        for pendingKey in keys where pendingKey != excludingKey {
            appendObservedTurnKey(pendingKey, to: &invocation)
        }
    }

    /// Records a genuinely unobserved `.submitted` turn whose follow-up verification,
    /// ingress confirmation, or ledger commit failed so `requestCompletionOrFinish` fails
    /// closed (including across Participant Host restarts) instead of binding a decision
    /// onto the superseded earlier turn.
    package func recordUnconfirmedSubmission(
        invocationID: UUID,
        turn: PluginWorkflowTurn
    ) {
        guard !turn.nativeTurnID.isEmpty else { return }
        let key = Self.turnKey(turnID: turn.nativeTurnID, transcriptPath: turn.transcriptPath)
        if var updated = try? load() {
            guard
                var invocation = updated.invocations[invocationID],
                isLiveOccupancyInvocation(invocation, in: updated),
                invocation.stepTurn?.completionRequested != true else {
                return
            }
            let seen = effectiveSessionObservedTurnKeys(
                for: invocation,
                effectiveInstance: invocation.instance,
                transcriptPath: turn.transcriptPath,
                in: updated
            )
            guard !seen.contains(key) else { return }
            for prior in [unconfirmedSubmissionsByInvocation[invocationID], invocation.unconfirmedSubmission].compactMap({ $0 })
                where !prior.nativeTurnID.isEmpty {
                let priorKey = Self.turnKey(turnID: prior.nativeTurnID, transcriptPath: prior.transcriptPath)
                if priorKey != key {
                    recordPendingArchivedTurnKey(priorKey, for: invocationID)
                }
            }
            archiveUnconfirmedSubmissions(into: &invocation, excludingKey: key)
            unconfirmedSubmissionsByInvocation[invocationID] = turn
            if invocation.unconfirmedSubmission != turn || !(pendingArchivedTurnKeysByInvocation[invocationID]?.isEmpty ?? true) {
                invocation.unconfirmedSubmission = turn
                invocation.updatedAt = now()
                updated.invocations[invocationID] = invocation
                try? commit(updated)
            }
            return
        }
        if let prior = unconfirmedSubmissionsByInvocation[invocationID], !prior.nativeTurnID.isEmpty {
            let priorKey = Self.turnKey(turnID: prior.nativeTurnID, transcriptPath: prior.transcriptPath)
            if priorKey != key {
                recordPendingArchivedTurnKey(priorKey, for: invocationID)
            }
        }
        unconfirmedSubmissionsByInvocation[invocationID] = turn
    }

    /// Flushes any in-memory unconfirmed submissions and superseded archived turn keys
    /// to `delegated.json` once storage is writable (used before shutdown and on command denial).
    package func flushPendingUnconfirmedSubmissions() throws {
        guard !unconfirmedSubmissionsByInvocation.isEmpty || !pendingArchivedTurnKeysByInvocation.isEmpty else {
            return
        }
        var updated = try load()
        let result = applyUnconfirmedBackfill(into: &updated)
        if result.changed {
            try commit(updated)
        } else {
            for id in result.flushedArchivedIDs {
                pendingArchivedTurnKeysByInvocation.removeValue(forKey: id)
            }
        }
    }

    @discardableResult
    package func recordSucceeded(
        invocationID: UUID,
        turnID: String,
        transcriptPath: String,
        text: String
    ) throws -> DelegatedWorkflowInvocation {
        var updated = try load()
        guard var invocation = updated.invocations[invocationID] else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        // #4/#2b: Must still be live (not revoked/released), accepted first, and match turn + transcript.
        guard
            isLiveOccupancyInvocation(invocation, in: updated),
            [.running, .uncertain].contains(invocation.status) else {
            return invocation
        }
        guard let expectedTurnID = invocation.resultTurnID, expectedTurnID == turnID else {
            return invocation
        }
        if let expectedPath = invocation.resultTranscriptPath, !expectedPath.isEmpty, transcriptPath != expectedPath {
            return invocation
        }
        if invocation.nodeCompletion == .explicit {
            guard var step = invocation.stepTurn, step.id == turnID else {
                return invocation
            }
            let hasExplicitDecision = invocation.allowsLoopReentry != true || invocation.acceptanceDecision != nil
            let requested = hasExplicitDecision
                && (step.completionRequested
                    || invocation.finishRequest != nil
                    || invocation.loopExitRequest != nil)
            step.stopped = true
            invocation.stepTurn = step
            if !requested {
                // Multi-reply explicit step ended a turn without calling complete-step/finish/exit-loop yet.
                invocation.status = .running
                invocation.updatedAt = now()
                updated.invocations[invocationID] = invocation
                try commit(updated)
                return invocation
            }
        }
        invocation.status = .succeeded
        invocation.resultText = text
        invocation.resultCompletedAt = now()
        invocation.issue = nil
        _ = finalizeUnconfirmedSubmissions(for: &invocation)
        invocation.updatedAt = now()
        updated.invocations[invocationID] = invocation
        try commit(updated, skippingUnconfirmedBackfillFor: [invocationID])
        unconfirmedSubmissionsByInvocation.removeValue(forKey: invocationID)
        pendingArchivedTurnKeysByInvocation.removeValue(forKey: invocationID)
        removeStagedAttachments(forInvocationID: invocationID)
        return invocation
    }

    @discardableResult
    package func recordFailed(
        invocationID: UUID,
        turnID: String? = nil,
        transcriptPath: String? = nil,
        reason: String
    ) throws -> DelegatedWorkflowInvocation {
        var updated = try load()
        guard var invocation = updated.invocations[invocationID] else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        guard
            isLiveOccupancyInvocation(invocation, in: updated),
            [.running, .uncertain].contains(invocation.status) else { return invocation }
        if let expectedTurnID = invocation.resultTurnID, let turnID, !turnID.isEmpty, expectedTurnID != turnID {
            return invocation
        }
        if let expectedPath = invocation.resultTranscriptPath, !expectedPath.isEmpty, let transcriptPath, !transcriptPath.isEmpty, expectedPath != transcriptPath {
            return invocation
        }
        invocation.status = .failed
        invocation.issue = reason
        _ = finalizeUnconfirmedSubmissions(for: &invocation)
        invocation.updatedAt = now()
        updated.invocations[invocationID] = invocation
        try commit(updated, skippingUnconfirmedBackfillFor: [invocationID])
        unconfirmedSubmissionsByInvocation.removeValue(forKey: invocationID)
        pendingArchivedTurnKeysByInvocation.removeValue(forKey: invocationID)
        removeStagedAttachments(forInvocationID: invocationID)
        return invocation
    }

    @discardableResult
    package func recordInterrupted(
        invocationID: UUID,
        turnID: String? = nil,
        transcriptPath: String? = nil,
        reason: String
    ) throws -> DelegatedWorkflowInvocation {
        var updated = try load()
        guard var invocation = updated.invocations[invocationID] else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        guard
            isLiveOccupancyInvocation(invocation, in: updated),
            [.running, .uncertain].contains(invocation.status) else { return invocation }
        if let expectedTurnID = invocation.resultTurnID, let turnID, !turnID.isEmpty, expectedTurnID != turnID {
            return invocation
        }
        if let expectedPath = invocation.resultTranscriptPath, !expectedPath.isEmpty, let transcriptPath, !transcriptPath.isEmpty, expectedPath != transcriptPath {
            return invocation
        }
        invocation.status = .uncertain
        invocation.issue = reason
        invocation.acceptanceDecision = nil
        invocation.finishRequest = nil
        invocation.loopExitRequest = nil
        invocation.stepTurn?.completionRequested = false
        invocation.updatedAt = now()
        updated.invocations[invocationID] = invocation
        try commit(updated)
        return invocation
    }

    @discardableResult
    package func markQuestion(invocationID: UUID) throws -> DelegatedWorkflowInvocation? {
        var updated = try load()
        guard
            var invocation = updated.invocations[invocationID],
            isLiveOccupancyInvocation(invocation, in: updated) else { return nil }
        if !invocation.hasAskedQuestion {
            invocation.hasAskedQuestion = true
            invocation.updatedAt = now()
            updated.invocations[invocationID] = invocation
            try commit(updated)
        }
        return invocation
    }

    /// Invoked locally on Participant Host by `AgentWorkflowAgentService` after verifying
    /// the socket peer's process ancestry via `PluginIngressPeer` and live process inspection.
    @discardableResult
    package func requestCompletionOrFinish(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        expectedResultTurnID: String? = nil,
        expectedTranscriptPath: String? = nil,
        expectedStepTurnID: String? = nil,
        completesStep: Bool,
        exitsLoop: Bool,
        returnsToLoop: Bool = false,
        reason: String
    ) throws -> DelegatedWorkflowInvocation {
        var updated = try load()
        guard var invocation = updated.invocations[invocationID] else {
            throw AgentWorkflowError("No delegated workflow invocation matches this ID.")
        }
        guard isLiveOccupancyInvocation(invocation, in: updated) else {
            throw AgentWorkflowError("This delegated workflow step is no longer active.")
        }
        let timestamp = now()
        guard invocation.authorizationExpiresAt > timestamp else {
            throw AgentWorkflowError("The workflow authorization has expired.")
        }
        guard Self.matchesDelegatedCaller(bound: invocation.instance, candidate: instance) else {
            throw AgentWorkflowError("This caller does not own the delegated workflow invocation.")
        }
        if !invocation.instance.matchesProcess(instance) {
            guard canRebindResumedProcess(invocation, in: updated), invocation.instance.matchesConversation(instance) else {
                throw AgentWorkflowError("This caller does not own the delegated workflow invocation.")
            }
            invocation.instance = instance
        } else if invocation.instance.conversationID.isEmpty, !instance.conversationID.isEmpty {
            invocation.instance.conversationID = instance.conversationID
        }
        guard invocation.status == .running, let nativeTurnID = invocation.nativeTurnID, !nativeTurnID.isEmpty else {
            throw AgentWorkflowError(
                returnsToLoop
                    ? "This step needs a current accepted Agent turn before it can return to the workflow loop."
                    : "This step needs a current accepted Agent turn before it can be completed."
            )
        }
        if let expectedResultTurnID, invocation.resultTurnID != expectedResultTurnID {
            throw AgentWorkflowError("The Agent started another turn while verifying this completion request.")
        }
        if let expectedTranscriptPath, !expectedTranscriptPath.isEmpty, invocation.resultTranscriptPath != expectedTranscriptPath {
            throw AgentWorkflowError("The Agent changed its native transcript while verifying this completion request.")
        }
        if let expectedStepTurnID, invocation.stepTurn?.id != expectedStepTurnID {
            throw AgentWorkflowError("The Agent started another turn while verifying this completion request.")
        }
        for pendingTurn in [unconfirmedSubmissionsByInvocation[invocationID], invocation.unconfirmedSubmission].compactMap({ $0 }) {
            let pendingKey = Self.turnKey(turnID: pendingTurn.nativeTurnID, transcriptPath: pendingTurn.transcriptPath)
            let seen = effectiveSessionObservedTurnKeys(
                for: invocation,
                effectiveInstance: invocation.instance,
                transcriptPath: pendingTurn.transcriptPath,
                in: updated
            )
            if seen.contains(pendingKey) {
                if unconfirmedSubmissionsByInvocation[invocationID] == pendingTurn {
                    unconfirmedSubmissionsByInvocation.removeValue(forKey: invocationID)
                }
                if invocation.unconfirmedSubmission == pendingTurn {
                    invocation.unconfirmedSubmission = nil
                }
            } else if pendingTurn.nativeTurnID != invocation.resultTurnID
                || (!pendingTurn.transcriptPath.isEmpty && pendingTurn.transcriptPath != invocation.resultTranscriptPath) {
                try? flushPendingUnconfirmedSubmissions()
                throw AgentWorkflowError("The Agent started a newer turn that has not been accepted yet. Retry after verification.")
            }
        }
        if invocation.nodeCompletion == .explicit || completesStep || returnsToLoop {
            guard invocation.nodeCompletion == .explicit else {
                throw AgentWorkflowError("This step does not accept explicit completion requests.")
            }
            guard
                let step = invocation.stepTurn,
                !step.id.isEmpty,
                !step.stopped || step.completionRequested else {
                throw AgentWorkflowError(
                    returnsToLoop
                        ? "This step needs a current accepted Agent turn before it can return to the workflow loop."
                        : "This step needs a current accepted Agent turn before it can be completed."
                )
            }
        } else if let step = invocation.stepTurn {
            guard !step.stopped || step.completionRequested else {
                throw AgentWorkflowError("This step needs a current accepted Agent turn before it can be completed.")
            }
        }
        if completesStep {
            if invocation.allowsLoopReentry == true {
                if invocation.acceptanceDecision?.outcome == .returnToLoop {
                    throw AgentWorkflowError("This acceptance verification step already requested return-to-loop. Finish the turn to hand off its failure report instead of marking it passed.")
                }
                if invocation.acceptanceDecision == nil {
                    invocation.acceptanceDecision = .init(outcome: .passed, reason: nil, decidedAt: timestamp)
                }
            }
            if var step = invocation.stepTurn {
                step.completionRequested = true
                invocation.stepTurn = step
            }
        } else if returnsToLoop {
            guard invocation.allowsLoopReentry == true else {
                throw AgentWorkflowError("This step is not authorized to return to the workflow loop.")
            }
            let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedReason.isEmpty else {
                throw AgentWorkflowError("A non-empty reason is required to return to the workflow loop.")
            }
            if invocation.acceptanceDecision?.outcome == .passed
                || (invocation.stepTurn?.completionRequested == true && invocation.acceptanceDecision == nil) {
                throw AgentWorkflowError("This acceptance verification step already requested completion to advance. It cannot also return to the workflow loop.")
            }
            if invocation.acceptanceDecision == nil {
                invocation.acceptanceDecision = .init(outcome: .returnToLoop, reason: trimmedReason, decidedAt: timestamp)
            }
            if var step = invocation.stepTurn {
                step.completionRequested = true
                invocation.stepTurn = step
            }
        } else if exitsLoop {
            guard invocation.allowsLoopExit else {
                throw AgentWorkflowError("This step is not authorized to exit the loop.")
            }
            invocation.loopExitRequest = AgentWorkflowFinishRequest(
                invocationID: invocationID,
                reason: reason,
                requestedAt: timestamp
            )
            if var step = invocation.stepTurn {
                step.completionRequested = true
                invocation.stepTurn = step
            }
        } else {
            guard invocation.allowsFinish else {
                throw AgentWorkflowError("This step is not authorized to finish the workflow.")
            }
            invocation.finishRequest = AgentWorkflowFinishRequest(
                invocationID: invocationID,
                reason: reason,
                requestedAt: timestamp
            )
            if var step = invocation.stepTurn {
                step.completionRequested = true
                invocation.stepTurn = step
            }
        }
        invocation.updatedAt = timestamp
        updated.invocations[invocationID] = invocation
        try commit(updated)
        return invocation
    }

    package func invocation(id: UUID) throws -> DelegatedWorkflowInvocation? {
        try load().invocations[id]
    }

    package func isInvocationLive(_ invocationID: UUID) throws -> Bool {
        let current = try load()
        guard let invocation = current.invocations[invocationID] else { return false }
        return isLiveOccupancyInvocation(invocation, in: current)
    }

    package func invocationSnapshot(runID: UUID, invocationID: UUID, coordinatorPairID: String) throws -> RemoteWorkflowInvocationSnapshot {
        let current = try load()
        guard let invocation = current.invocations[invocationID], invocation.runID == runID, invocation.coordinatorPairID == coordinatorPairID else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        return invocation.snapshot
    }

    package func resultTextPage(runID: UUID, invocationID: UUID, coordinatorPairID: String, offset: Int) throws -> AgentWorkflowTextPage {
        let current = try load()
        guard let invocation = current.invocations[invocationID], invocation.runID == runID, invocation.coordinatorPairID == coordinatorPairID else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        guard let text = invocation.resultText else {
            throw AgentWorkflowError("The delegated Agent has not produced a verified result yet.")
        }
        let bytes = Array(text.utf8)
        guard (0...bytes.count).contains(offset), offset == bytes.count || bytes[offset] & 0xC0 != 0x80 else {
            throw AgentWorkflowError("Invalid delegated workflow text offset.")
        }
        var end = min(bytes.count, offset + AgentWorkflowWire.textPageBytes)
        while end < bytes.count, bytes[end] & 0xC0 == 0x80 {
            end -= 1
        }
        guard let page = String(bytes: bytes[offset..<end], encoding: .utf8) else {
            throw AgentWorkflowError("The delegated workflow text is not valid UTF-8.")
        }
        return AgentWorkflowTextPage(text: page, nextOffset: end < bytes.count ? end : nil, totalBytes: bytes.count)
    }

    package static func matchesDelegatedCaller(
        bound: AgentWorkflowInstance,
        candidate: AgentWorkflowInstance
    ) -> Bool {
        if bound.matchesBinding(candidate) {
            return true
        }
        if bound.conversationID.isEmpty, bound.matchesProcess(candidate) {
            return true
        }
        return bound.matchesConversation(candidate)
    }

    private static func turnKey(turnID: String, transcriptPath: String) -> String {
        "\(turnID)\u{0}\(transcriptPath)"
    }

    private static func effectiveObservedTurnKeys(for invocation: DelegatedWorkflowInvocation) -> Set<String> {
        var keys = Set(invocation.observedTurnKeys ?? [])
        if let nativeTurnID = invocation.nativeTurnID, !nativeTurnID.isEmpty {
            keys.insert(turnKey(turnID: nativeTurnID, transcriptPath: invocation.transcriptPath ?? ""))
        }
        if let step = invocation.stepTurn, !step.id.isEmpty {
            keys.insert(turnKey(turnID: step.id, transcriptPath: step.transcriptPath))
        }
        return keys
    }

    private func effectiveSessionObservedTurnKeys(
        for invocation: DelegatedWorkflowInvocation,
        effectiveInstance: AgentWorkflowInstance,
        transcriptPath: String,
        in archive: DelegatedWorkflowArchive
    ) -> Set<String> {
        var keys = Self.effectiveObservedTurnKeys(for: invocation)
        if let pending = pendingArchivedTurnKeysByInvocation[invocation.invocationID] {
            keys.formUnion(pending)
        }
        for other in archive.invocations.values where other.invocationID != invocation.invocationID {
            let sameSession = other.instance.matchesConversation(effectiveInstance)
                || other.instance.matchesProcess(effectiveInstance)
                || (other.instance.agentID == effectiveInstance.agentID
                    && other.instance.pluginID == effectiveInstance.pluginID
                    && !transcriptPath.isEmpty
                    && (other.transcriptPath == transcriptPath || other.stepTurn?.transcriptPath == transcriptPath))
            if sameSession {
                keys.formUnion(Self.effectiveObservedTurnKeys(for: other))
                if let unconfirmed = other.unconfirmedSubmission, !unconfirmed.nativeTurnID.isEmpty {
                    keys.insert(Self.turnKey(turnID: unconfirmed.nativeTurnID, transcriptPath: unconfirmed.transcriptPath))
                }
                if let unconfirmed = unconfirmedSubmissionsByInvocation[other.invocationID], !unconfirmed.nativeTurnID.isEmpty {
                    keys.insert(Self.turnKey(turnID: unconfirmed.nativeTurnID, transcriptPath: unconfirmed.transcriptPath))
                }
                if let pending = pendingArchivedTurnKeysByInvocation[other.invocationID] {
                    keys.formUnion(pending)
                }
            }
        }
        return keys
    }

    private func canRebindResumedProcess(
        _ invocation: DelegatedWorkflowInvocation,
        in current: DelegatedWorkflowArchive
    ) -> Bool {
        guard
            isLiveOccupancyInvocation(invocation, in: current),
            invocation.nodeCompletion == .explicit,
            [.running, .uncertain].contains(invocation.status),
            let nativeTurnID = invocation.nativeTurnID, !nativeTurnID.isEmpty,
            !invocation.instance.conversationID.isEmpty else {
            return false
        }
        return true
    }

    package func ownedInvocation(
        invocationID: UUID,
        peer: PluginIngressPeer,
        catalogInstances: [AgentWorkflowInstance]
    ) throws -> (invocation: DelegatedWorkflowInvocation, instance: AgentWorkflowInstance)? {
        let current = try load()
        guard let invocation = current.invocations[invocationID] else { return nil }
        let bound = invocation.instance
        if peer.contains(processID: bound.processID, runtimeID: bound.processRuntimeID) {
            return (invocation, bound)
        }
        if let matched = catalogInstances.first(where: { candidate in
            guard peer.contains(processID: candidate.processID, runtimeID: candidate.processRuntimeID) else {
                return false
            }
            if bound.matchesProcess(candidate) {
                return Self.matchesDelegatedCaller(bound: bound, candidate: candidate)
            }
            return canRebindResumedProcess(invocation, in: current)
                && Self.matchesDelegatedCaller(bound: bound, candidate: candidate)
        }) {
            return (invocation, matched)
        }
        return nil
    }

    private static func prefersActiveInvocation(
        _ lhs: DelegatedWorkflowInvocation,
        over rhs: DelegatedWorkflowInvocation
    ) -> Bool {
        let lhsRank = lhs.status == .running ? 0 : (lhs.status == .uncertain ? 2 : 1)
        let rhsRank = rhs.status == .running ? 0 : (rhs.status == .uncertain ? 2 : 1)
        if lhsRank != rhsRank {
            return lhsRank < rhsRank
        }
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt > rhs.createdAt
        }
        return lhs.invocationID.uuidString > rhs.invocationID.uuidString
    }

    package func matchingActiveInvocation(
        pluginID: String,
        paneID: String?,
        sessionID: String? = nil,
        peer: PluginIngressPeer
    ) throws -> DelegatedWorkflowInvocation? {
        let current = try load()
        let active = current.invocations.values
            .filter { isLiveOccupancyInvocation($0, in: current) }
            .sorted(by: Self.prefersActiveInvocation)
        return active.first { invocation in
            guard invocation.instance.pluginID == pluginID else { return false }
            if let paneID, !paneID.isEmpty, invocation.instance.paneID != paneID {
                return false
            }
            if let sessionID, !sessionID.isEmpty, !invocation.instance.conversationID.isEmpty,
               invocation.instance.conversationID != sessionID {
                return false
            }
            return peer.contains(processID: invocation.instance.processID, runtimeID: invocation.instance.processRuntimeID)
        }
    }

    package func liveConversationInvocationID(
        pluginID: String,
        paneID: String?,
        sessionID: String
    ) throws -> UUID? {
        guard !sessionID.isEmpty else { return nil }
        let current = try load()
        return current.invocations.values
            .filter { invocation in
                guard canRebindResumedProcess(invocation, in: current) else { return false }
                guard invocation.instance.pluginID == pluginID else { return false }
                if let paneID, !paneID.isEmpty, invocation.instance.paneID != paneID {
                    return false
                }
                return invocation.instance.conversationID == sessionID
            }
            .min(by: Self.prefersActiveInvocation)?
            .invocationID
    }

    package func matchingActiveResumedInvocation(
        pluginID: String,
        paneID: String?,
        sessionID: String,
        peer: PluginIngressPeer,
        catalogInstances: [AgentWorkflowInstance]
    ) throws -> (invocation: DelegatedWorkflowInvocation, instance: AgentWorkflowInstance)? {
        guard !sessionID.isEmpty else { return nil }
        let current = try load()
        let active = current.invocations.values
            .filter { canRebindResumedProcess($0, in: current) }
            .sorted(by: Self.prefersActiveInvocation)
        for invocation in active {
            guard invocation.instance.pluginID == pluginID else { continue }
            if let paneID, !paneID.isEmpty, invocation.instance.paneID != paneID {
                continue
            }
            guard invocation.instance.conversationID == sessionID else {
                continue
            }
            if let matched = catalogInstances.first(where: {
                Self.matchesDelegatedCaller(bound: invocation.instance, candidate: $0)
                    && invocation.instance.matchesConversation($0)
                    && peer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID)
            }) {
                return (invocation, matched)
            }
        }
        return nil
    }

    @discardableResult
    package func rebindResumedInstance(
        invocationID: UUID,
        instance: AgentWorkflowInstance
    ) throws -> DelegatedWorkflowInvocation? {
        var updated = try load()
        guard
            var invocation = updated.invocations[invocationID],
            canRebindResumedProcess(invocation, in: updated),
            Self.matchesDelegatedCaller(bound: invocation.instance, candidate: instance),
            invocation.instance.matchesConversation(instance) else {
            return nil
        }
        if !invocation.instance.matchesProcess(instance) {
            invocation.instance = instance
            invocation.updatedAt = now()
            updated.invocations[invocationID] = invocation
            try commit(updated)
        }
        return invocation
    }

    package func delegatedAttachmentFiles(
        invocationID: UUID,
        instance: AgentWorkflowInstance,
        now timestamp: Date
    ) throws -> [AgentWorkflowAttachmentFile] {
        let current = try load()
        guard
            let invocation = current.invocations[invocationID],
            invocation.status == .running,
            isLiveOccupancyInvocation(invocation, in: current),
            invocation.authorizationExpiresAt > timestamp,
            invocation.instance.matchesProcess(instance) || canRebindResumedProcess(invocation, in: current),
            Self.matchesDelegatedCaller(bound: invocation.instance, candidate: instance) else {
            throw AgentWorkflowError("This delegated invocation is no longer authorized to read workflow attachments.")
        }
        let staged = invocation.stagedAttachments ?? stagedAttachmentsByInvocation[invocationID] ?? []
        let byID = Dictionary(uniqueKeysWithValues: staged.map { ($0.attachment.id, $0) })
        return try invocation.delivery.input.attachmentIDs.map { id in
            guard let item = byID[id] else {
                throw AgentWorkflowError("A delegated workflow attachment is missing on this Participant Host.")
            }
            return AgentWorkflowAttachmentFile(attachment: item.attachment, url: URL(fileURLWithPath: item.path))
        }
    }

    // MARK: - Persistence

    private func load() throws -> DelegatedWorkflowArchive {
        if let archive {
            return archive
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            let empty = DelegatedWorkflowArchive(hostID: hostID)
            archive = empty
            inputGate?.reserveDelegatedWorkflowAgents([])
            return empty
        }
        let rawData = try Data(contentsOf: fileURL)
        // Retired trial v1 Project delegated workflow archives are reset cleanly on upgrade
        // (paired devices remain paired; cross-Host Room Workflows require explicit re-authorization).
        struct SchemaProbe: Decodable {
            let schemaVersion: Int
            let hostID: UUID
        }
        if let probe = try? JSONDecoder().decode(SchemaProbe.self, from: rawData), probe.schemaVersion == 1, probe.hostID == hostID {
            let empty = DelegatedWorkflowArchive(hostID: hostID)
            try commit(empty)
            inputGate?.reserveDelegatedWorkflowAgents([])
            return empty
        }
        var loaded = try JSONDecoder().decode(DelegatedWorkflowArchive.self, from: rawData)
        guard loaded.schemaVersion == DelegatedWorkflowArchive.currentSchemaVersion, loaded.hostID == hostID else {
            throw AgentWorkflowError("The saved delegated workflow state belongs to another Host or uses an unsupported format.")
        }
        let refTime = now()
        var mutated = false
        for (id, var invocation) in loaded.invocations where invocation.status == .writing {
            // Crash/restart mid-write: NEVER resend automatically.
            invocation.status = .uncertain
            invocation.issue = "Participant Host restarted while submitting this delegated step. Verify the Agent terminal before continuing; nothing will be resent automatically."
            invocation.updatedAt = refTime
            loaded.invocations[id] = invocation
            mutated = true
        }
        if let persistedTombstones = loaded.revokedOrReleasedRunKeys {
            revokedOrReleasedRunKeys.formUnion(persistedTombstones.keys)
        }
        if pruneExpired(in: &loaded, at: refTime) {
            mutated = true
        }
        archive = loaded
        syncGateReservations(in: loaded, at: refTime)
        if mutated {
            try persist(loaded)
        }
        return loaded
    }

    @discardableResult
    private func pruneExpired(in archive: inout DelegatedWorkflowArchive, at refTime: Date) -> Bool {
        let retentionWindow: TimeInterval = 30 * 86_400
        let activeInvocationRunIDs = Set(
            archive.invocations.values
                .filter { isLiveOccupancyInvocation($0, in: archive) }
                .map(\.runID)
        )
        // #5a/#1/#9: Keep expired reservation records across Participant restarts (bounded to
        // 30 days until explicitly released or revoked) so an already-started Run preserves its
        // original member snapshot for Renew & Continue even after a member moved out of the
        // Project, while execution locks & `inputGate` remain strictly gated on
        // `authorizationExpiresAt > refTime` or active invocations.
        let before = archive.reservations.count
        archive.reservations = archive.reservations.filter { runID, reservation in
            reservation.authorizationExpiresAt > refTime
                || activeInvocationRunIDs.contains(runID)
                || refTime.timeIntervalSince(reservation.authorizationExpiresAt) < retentionWindow
        }
        var changed = archive.reservations.count != before
        // #2b/#8b: Retain revoked/released invocation audit records for 30 days to prevent
        // late blind resends, then prune aged orphaned records of any status so disk stays
        // bounded and tombstones never expire before their associated invocations.
        let beforeInvocations = archive.invocations.count
        archive.invocations = archive.invocations.filter { _, invocation in
            if isRunRevokedOrReleased(coordinatorPairID: invocation.coordinatorPairID, runID: invocation.runID, in: archive) {
                return refTime.timeIntervalSince(invocation.updatedAt) < retentionWindow
            }
            return true
        }
        if archive.invocations.count != beforeInvocations {
            changed = true
        }
        if var panes = archive.provisionedPanes {
            let beforePanes = panes.count
            panes = panes.filter { _, record in
                // R7/AC2: Retain all unsettled creation, Fork guard, and pending auto-recycle
                // evidence across 30-day retention boundaries. Only confirmed empty rolled-back
                // shells or settled records belonging to a revoked/released Run expire after
                // `retentionWindow`.
                let isEmptyRolledBackShell =
                    record.paneID.isEmpty
                    && record.agentID == nil
                    && record.forkRecoverySession == nil
                    && record.forkCopyBlockedReason == nil
                if isEmptyRolledBackShell {
                    return refTime.timeIntervalSince(record.updatedAt) < retentionWindow
                }
                if record.autoRecycle == true, record.recycleOutcome == nil {
                    return true
                }
                if isRunRevokedOrReleased(
                    coordinatorPairID: record.coordinatorPairID,
                    runID: record.runID,
                    in: archive
                ) {
                    return refTime.timeIntervalSince(record.updatedAt) < retentionWindow
                }
                return true
            }
            if panes.count != beforePanes {
                archive.provisionedPanes = panes.isEmpty ? nil : panes
                changed = true
            }
        }
        let remainingInvocationRunKeys = Set(
            archive.invocations.values.map { runKey(coordinatorPairID: $0.coordinatorPairID, runID: $0.runID) }
        )
        let remainingPaneRunKeys = Set(
            (archive.provisionedPanes?.values ?? [:].values).map { runKey(coordinatorPairID: $0.coordinatorPairID, runID: $0.runID) }
        )
        if var tombstones = archive.revokedOrReleasedRunKeys {
            let beforeTombstones = tombstones.count
            tombstones = tombstones.filter { key, timestamp in
                remainingInvocationRunKeys.contains(key)
                    || remainingPaneRunKeys.contains(key)
                    || refTime.timeIntervalSince(timestamp) < retentionWindow
            }
            if tombstones.count != beforeTombstones {
                archive.revokedOrReleasedRunKeys = tombstones.isEmpty ? nil : tombstones
                changed = true
            }
        }
        return changed
    }

    @discardableResult
    private func applyUnconfirmedBackfill(
        into merged: inout DelegatedWorkflowArchive,
        skippingInvocationIDs skippedIDs: Set<UUID> = []
    ) -> (changed: Bool, flushedArchivedIDs: Set<UUID>) {
        let candidateIDs = Set(unconfirmedSubmissionsByInvocation.keys).union(pendingArchivedTurnKeysByInvocation.keys)
        guard !candidateIDs.isEmpty else { return (false, []) }
        let timestamp = now()
        var changed = false
        var flushedArchivedIDs: Set<UUID> = []
        for id in candidateIDs where !skippedIDs.contains(id) {
            guard var inv = merged.invocations[id] else { continue }
            var invChanged = false
            if let pendingKeys = pendingArchivedTurnKeysByInvocation[id], !pendingKeys.isEmpty {
                let beforeCount = inv.observedTurnKeys?.count ?? 0
                for key in pendingKeys {
                    appendObservedTurnKey(key, to: &inv)
                }
                if (inv.observedTurnKeys?.count ?? 0) != beforeCount {
                    invChanged = true
                }
                flushedArchivedIDs.insert(id)
            }
            if let pendingTurn = unconfirmedSubmissionsByInvocation[id],
               isLiveOccupancyInvocation(inv, in: merged),
               inv.stepTurn?.completionRequested != true {
                let pendingKey = Self.turnKey(turnID: pendingTurn.nativeTurnID, transcriptPath: pendingTurn.transcriptPath)
                let seen = effectiveSessionObservedTurnKeys(
                    for: inv,
                    effectiveInstance: inv.instance,
                    transcriptPath: pendingTurn.transcriptPath,
                    in: merged
                )
                if !seen.contains(pendingKey), inv.unconfirmedSubmission != pendingTurn {
                    if let existing = inv.unconfirmedSubmission, !existing.nativeTurnID.isEmpty {
                        let existingKey = Self.turnKey(turnID: existing.nativeTurnID, transcriptPath: existing.transcriptPath)
                        if existingKey != pendingKey {
                            appendObservedTurnKey(existingKey, to: &inv)
                        }
                    }
                    inv.unconfirmedSubmission = pendingTurn
                    invChanged = true
                }
            }
            if invChanged {
                inv.updatedAt = timestamp
                merged.invocations[id] = inv
                changed = true
            }
        }
        return (changed, flushedArchivedIDs)
    }

    private func commit(
        _ updated: DelegatedWorkflowArchive,
        skippingUnconfirmedBackfillFor skippedIDs: Set<UUID> = []
    ) throws {
        var merged = updated
        let backfill = applyUnconfirmedBackfill(into: &merged, skippingInvocationIDs: skippedIDs)
        try persist(merged)
        archive = merged
        for id in backfill.flushedArchivedIDs {
            pendingArchivedTurnKeysByInvocation.removeValue(forKey: id)
        }
        syncGateReservations(in: merged, at: now())
    }

    private func persist(_ value: DelegatedWorkflowArchive) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(value)
        try data.write(to: fileURL, options: .atomic)
    }

    private func syncGateReservations(in archive: DelegatedWorkflowArchive, at refTime: Date) {
        guard let inputGate else { return }
        var expiries: [AgentID: Date] = [:]
        for reservation in archive.reservations.values where reservation.authorizationExpiresAt > refTime {
            for agentID in reservation.agentIDs {
                if let existing = expiries[agentID] {
                    expiries[agentID] = max(existing, reservation.authorizationExpiresAt)
                } else {
                    expiries[agentID] = reservation.authorizationExpiresAt
                }
            }
        }
        var activeInvocations: Set<AgentID> = []
        for invocation in archive.invocations.values where isLiveOccupancyInvocation(invocation, in: archive) {
            activeInvocations.insert(invocation.instance.agentID)
        }
        inputGate.reserveDelegatedWorkflowAgents(expiries: expiries, activeInvocations: activeInvocations)
    }
}
