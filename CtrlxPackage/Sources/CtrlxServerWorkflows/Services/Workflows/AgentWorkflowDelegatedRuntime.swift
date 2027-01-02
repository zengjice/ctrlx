import CryptoKit
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxServerCore
import Foundation
import Synchronization

/// Verified E2EE caller identity extracted from the active `ConnectedViewer`
/// transport for cross-Host Room Workflow delegation checks.
public struct DelegatedWorkflowCaller: Equatable, Sendable {
    public let pairID: String
    public let publicKey: String
    public let keyID: String

    public init(pairID: String, publicKey: String, keyID: String) {
        self.pairID = pairID
        self.publicKey = publicKey
        self.keyID = keyID
    }
}

/// Participant-Host actor executing delegated cross-Host Room Workflow operations
/// after enforcing key-bound per-Viewer/per-Room authorization (`#1`) and sharing
/// local occupancy, input gate, writer, and native transcript verification (`#2`).
package actor AgentWorkflowDelegatedRuntime {
    package typealias AuthorizationCheck = @Sendable (_ caller: DelegatedWorkflowCaller, _ roomID: UUID) async -> Bool
    package typealias RoomMembershipProvider = @Sendable (_ roomID: UUID) async throws -> Set<AgentID>
    package typealias BindProvisionedMemberProvider = @Sendable (_ roomID: UUID, _ instance: AgentWorkflowInstance) async throws -> Void
    package typealias LocalOccupancyProvider = @Sendable () async throws -> Set<AgentID>
    package typealias CatalogProvider = @Sendable () async throws -> [AgentWorkflowInstance]
    package typealias LaunchCatalogProvider = @Sendable (
        _ pluginID: String?,
        _ providerID: String?,
        _ workingDirectory: String?,
        _ refresh: Bool
    ) async throws -> AgentWorkflowLaunchCatalog
    package typealias InspectProvider = @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    package typealias LoadModelsProvider = @Sendable (AgentWorkflowInstance, Bool) async throws -> AgentModelSnapshot
    package typealias ConfigureModelProvider = @Sendable (
        AgentWorkflowInstance,
        AgentModelSelection,
        AgentWorkflowModelInput
    ) async throws -> Void
    package typealias SubmitProvider = @MainActor @Sendable (
        AgentWorkflowInstance,
        URL,
        [URL],
        @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void,
        @escaping @MainActor @Sendable ([Int]) async throws -> Void
    ) async throws -> Void
    package typealias ProvisionRoleProvider = @Sendable (
        RemoteWorkflowProvisionRequest,
        AgentWorkflowWriteAuthorization,
        @escaping @Sendable () async throws -> Void,
        @escaping @Sendable (String, String, String?) async throws -> Void
    ) async throws -> AgentWorkflowProvisionedResult
    package typealias RecyclePaneProvider = @Sendable (
        DelegatedProvisionedPane,
        RemoteWorkflowRecycleRequest
    ) async throws -> RemoteWorkflowRecycleOutcome
    package typealias ProviderLookup = @Sendable (String) async -> (any AgentWorkflowProviding)?
    package typealias ReplyVerifierOverride = @Sendable (PluginWorkflowEvent, DelegatedWorkflowInvocation) async -> String?

    package nonisolated let delegatedStore: AgentWorkflowDelegatedStore
    private let gate: AgentWorkflowInputGate
    private let files: AgentInputFiles
    private let attachmentsRoot: URL
    private let isAuthorized: AuthorizationCheck
    private let roomMembers: RoomMembershipProvider
    private let bindProvisionedMember: BindProvisionedMemberProvider
    private let localOccupiedAgents: LocalOccupancyProvider
    private let checkInputOwner: @Sendable (AgentID) async throws -> Void
    private let refreshCatalog: CatalogProvider
    private let launchCatalog: LaunchCatalogProvider
    private let inspectInput: InspectProvider
    private let inspectForFollowUp: InspectProvider
    private let loadModels: LoadModelsProvider
    private let configureModel: ConfigureModelProvider
    private let submit: SubmitProvider
    private let provisionRole: ProvisionRoleProvider
    private let recyclePane: RecyclePaneProvider
    private let provider: ProviderLookup
    private let verifyReplyOverride: ReplyVerifierOverride?
    private let homeDirectory: @Sendable () -> String?
    private let now: @Sendable () -> Date
    package struct ForkCopyWALCallbacks: Sendable {
        package let onStarting: @Sendable (String) async throws -> Void
        package let onRolledBack: @Sendable () async -> Void
        package let onSessionCreated: @Sendable (AgentWorkflowForkRecoverySession) async throws -> Void

        package init(
            onStarting: @escaping @Sendable (String) async throws -> Void,
            onRolledBack: @escaping @Sendable () async -> Void,
            onSessionCreated: @escaping @Sendable (AgentWorkflowForkRecoverySession) async throws -> Void
        ) {
            self.onStarting = onStarting
            self.onRolledBack = onRolledBack
            self.onSessionCreated = onSessionCreated
        }
    }

    @TaskLocal package static var activeForkCopyWAL: ForkCopyWALCallbacks?

    package struct RecycleAuthorizationRevokedError: LocalizedError, Sendable {
        package let message: String

        package init(_ message: String = "Cross-Host Room Workflow delegation authorization was revoked before auto-recycle.") {
            self.message = message
        }

        package var errorDescription: String? {
            message
        }
    }

    package struct RecycleAuthorizationGuard: Sendable {
        package let verifyAsync: @Sendable () async throws -> Void
        package let verifySync: @Sendable () throws -> Void
        package let performClose: @Sendable (() throws -> Void) throws -> Void

        package init(
            verifyAsync: @escaping @Sendable () async throws -> Void,
            verifySync: @escaping @Sendable () throws -> Void,
            performClose: @escaping @Sendable (() throws -> Void) throws -> Void
        ) {
            self.verifyAsync = verifyAsync
            self.verifySync = verifySync
            self.performClose = performClose
        }
    }

    @TaskLocal package static var activeRecycleAuthorization: RecycleAuthorizationGuard?

    private struct PendingForkGuard {
        let coordinatorPairID: String
        let roomID: UUID
        let runID: UUID
        let roleID: UUID
        let pluginID: String
        let autoRecycle: Bool
        let forkGuard: AgentWorkflowStore.ProvisionedForkGuard
        let message: String
    }

    private var inFlightProvisionCreationIDs: Set<UUID> = []
    private var inFlightReleaseCounts: [UUID: Int] = [:]
    private var pendingForkGuards: [UUID: PendingForkGuard] = [:]

    package init(
        delegatedStore: AgentWorkflowDelegatedStore,
        gate: AgentWorkflowInputGate,
        temporaryDirectory: URL,
        isAuthorized: @escaping AuthorizationCheck,
        roomMembers: @escaping RoomMembershipProvider = { _ in
            throw AgentWorkflowError("Room membership verification is unavailable on this Participant Host.")
        },
        bindProvisionedMember: @escaping BindProvisionedMemberProvider = { _, _ in },
        localOccupiedAgents: @escaping LocalOccupancyProvider,
        checkInputOwner: @escaping @Sendable (AgentID) async throws -> Void = { _ in },
        refreshCatalog: @escaping CatalogProvider,
        launchCatalog: @escaping LaunchCatalogProvider = { _, _, _, _ in AgentWorkflowLaunchCatalog(engines: [], sessions: []) },
        inspectInput: @escaping InspectProvider,
        inspectForFollowUp: InspectProvider? = nil,
        loadModels: @escaping LoadModelsProvider = { _, _ in
            throw AgentWorkflowError("Step model configuration is unavailable on this Participant Host.")
        },
        configureModel: @escaping ConfigureModelProvider = { _, _, _ in
            throw AgentWorkflowError("Step model configuration is unavailable on this Participant Host.")
        },
        submit: @escaping SubmitProvider,
        provisionRole: @escaping ProvisionRoleProvider = { _, _, _, _ in
            throw AgentWorkflowError("Runtime Agent auto-creation is unavailable on this Participant Host.")
        },
        recyclePane: @escaping RecyclePaneProvider = { _, _ in
            .skipped(reason: "Auto-recycle is unavailable on this Participant Host.")
        },
        provider: @escaping ProviderLookup = { _ in nil },
        verifyReplyOverride: ReplyVerifierOverride? = nil,
        homeDirectory: @escaping @Sendable () -> String? = { FileManager.default.homeDirectoryForCurrentUser.path },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.delegatedStore = delegatedStore
        self.gate = gate
        self.files = AgentInputFiles(directory: temporaryDirectory)
        self.attachmentsRoot = temporaryDirectory.appendingPathComponent("staged-attachments", isDirectory: true)
        self.isAuthorized = isAuthorized
        self.roomMembers = roomMembers
        self.bindProvisionedMember = bindProvisionedMember
        self.localOccupiedAgents = localOccupiedAgents
        self.checkInputOwner = checkInputOwner
        self.refreshCatalog = refreshCatalog
        self.launchCatalog = launchCatalog
        self.inspectInput = inspectInput
        self.inspectForFollowUp = inspectForFollowUp ?? inspectInput
        self.loadModels = loadModels
        self.configureModel = configureModel
        self.submit = submit
        self.provisionRole = provisionRole
        self.recyclePane = recyclePane
        self.provider = provider
        self.verifyReplyOverride = verifyReplyOverride
        self.homeDirectory = homeDirectory
        self.now = now
        let root = attachmentsRoot
        Task { await delegatedStore.setAttachmentsRoot(root) }
    }

    package func handle(_ request: RemoteWorkflowRequest, caller: DelegatedWorkflowCaller?) async throws -> RemoteWorkflowResponse {
        guard let caller, !caller.pairID.isEmpty, !caller.publicKey.isEmpty, !caller.keyID.isEmpty else {
            throw AgentWorkflowError("Cross-Host workflow delegation requires an authenticated paired connection.")
        }
        await delegatedStore.setAttachmentsRoot(attachmentsRoot)
        switch request {
        case let .catalog(roomID, runID):
            try await requireAuthorization(caller: caller, roomID: roomID)
            if let runID {
                // #1/#9: Already-started Run inspection uses the snapshotted reserved Agents for
                // `(caller.pairID, roomID, runID)` so moving a member mid-run never stalls an
                // in-flight Run, while never exposing arbitrary Agents outside that Run.
                let reserved = try await delegatedStore.reservedAgentIDs(
                    runID: runID,
                    coordinatorPairID: caller.pairID,
                    roomID: roomID
                ) ?? []
                let instances = reserved.isEmpty
                    ? []
                    : try await refreshCatalog().filter { reserved.contains($0.agentID) }
                try await requireAuthorization(caller: caller, roomID: roomID)
                return RemoteWorkflowResponse(
                    instances: instances,
                    homeDirectory: homeDirectory(),
                    supportsRemoteModels: true
                )
            }
            let allowedMembers = try await roomMembers(roomID)
            let instances = try await refreshCatalog().filter { allowedMembers.contains($0.agentID) }
            let launch = try? await launchCatalog(nil, nil, nil, false)
            let currentAllowedMembers = try await roomMembers(roomID)
            let authorizedInstances = instances.filter { currentAllowedMembers.contains($0.agentID) }
            try await requireAuthorization(caller: caller, roomID: roomID)
            return RemoteWorkflowResponse(
                instances: authorizedInstances,
                homeDirectory: homeDirectory(),
                launchCatalog: launch,
                supportsRemoteModels: true
            )

        case let .reserve(roomID, runID, agentIDs, authorizationExpiresAt):
            let authEpoch = await delegatedStore.revocationEpoch(for: caller.pairID)
            try await requireAuthorization(caller: caller, roomID: roomID)
            guard agentIDs.allSatisfy({ $0.hostID == delegatedStore.hostID }) else {
                throw AgentWorkflowStartRejection("All reserved Agents must belong to this Participant Host.")
            }
            let isExistingRunRenewal = (try? await delegatedStore.hasReservation(
                runID: runID,
                coordinatorPairID: caller.pairID,
                roomID: roomID
            )) == true
            if !isExistingRunRenewal {
                let allowedMembers = try await roomMembers(roomID)
                guard agentIDs.allSatisfy({ allowedMembers.contains($0) }) else {
                    throw AgentWorkflowStartRejection("One or more requested Agents do not belong to the authorized Room.")
                }
            }
            let localOccupied = try await localOccupiedAgents()
            for agentID in agentIDs {
                try await checkInputOwner(agentID)
            }
            let stillAuthorized = await isAuthorized(caller, roomID)
            _ = try await delegatedStore.reserve(
                runID: runID,
                coordinatorPairID: caller.pairID,
                roomID: roomID,
                agentIDs: agentIDs,
                authorizationExpiresAt: authorizationExpiresAt,
                localOccupiedAgents: localOccupied,
                isStillAuthorized: stillAuthorized,
                expectedRevocationEpoch: authEpoch
            )
            return RemoteWorkflowResponse(reserved: true)

        case let .releaseReservation(runID):
            inFlightReleaseCounts[runID, default: 0] += 1
            defer {
                if let count = inFlightReleaseCounts[runID] {
                    if count <= 1 {
                        inFlightReleaseCounts.removeValue(forKey: runID)
                    } else {
                        inFlightReleaseCounts[runID] = count - 1
                    }
                }
            }
            var busyAgentIDs: Set<AgentID> = []
            if (try? await delegatedStore.hasPendingAutoRecyclePanes(runID: runID, coordinatorPairID: caller.pairID)) == true {
                let liveInstances = (try? await refreshCatalog()) ?? []
                busyAgentIDs = Set(liveInstances.compactMap { instance in
                    switch instance.readiness {
                    case .busy,
                         .awaitingHuman,
                         .draft:
                        instance.agentID
                    case .ready,
                         .unavailable:
                        nil
                    }
                })
            }
            try await delegatedStore.releaseReservation(
                runID: runID,
                coordinatorPairID: caller.pairID,
                busyAgentIDs: busyAgentIDs
            )
            return RemoteWorkflowResponse(reserved: false)

        case let .stageAttachmentChunk(chunk):
            try await requireAuthorization(caller: caller, roomID: chunk.roomID)
            let complete = try await stageAttachmentChunk(chunk, caller: caller)
            return RemoteWorkflowResponse(stagedAttachmentComplete: complete)

        case let .dispatchInvocation(dispatch):
            try await requireAuthorization(caller: caller, roomID: dispatch.roomID)
            let snapshot = try await dispatchInvocation(dispatch, caller: caller)
            return RemoteWorkflowResponse(invocation: snapshot)

        case let .invocationStatus(runID, invocationID):
            let snapshot = try await delegatedStore.invocationSnapshot(
                runID: runID,
                invocationID: invocationID,
                coordinatorPairID: caller.pairID
            )
            return RemoteWorkflowResponse(invocation: snapshot)

        case let .invocationResultText(runID, invocationID, offset):
            let page = try await delegatedStore.resultTextPage(
                runID: runID,
                invocationID: invocationID,
                coordinatorPairID: caller.pairID,
                offset: offset
            )
            return RemoteWorkflowResponse(resultText: page)

        case let .controlInvocation(roomID, runID, invocationID, action):
            try await requireAuthorization(caller: caller, roomID: roomID)
            switch action {
            case .cancel:
                let updated = try await delegatedStore.cancelInvocation(
                    runID: runID,
                    invocationID: invocationID,
                    coordinatorPairID: caller.pairID,
                    roomID: roomID
                )
                return RemoteWorkflowResponse(invocation: updated.snapshot)
            case let .remindStep(prompt, expectedWorkingDirectory):
                do {
                    let updated = try await sendFollowUpPrompt(
                        roomID: roomID,
                        runID: runID,
                        invocationID: invocationID,
                        caller: caller,
                        prompt: prompt,
                        expectedWorkingDirectory: expectedWorkingDirectory,
                        useFollowUpInspection: false
                    )
                    return RemoteWorkflowResponse(invocation: updated.snapshot)
                } catch let error as AgentWorkflowInputNotWritten {
                    return RemoteWorkflowResponse(inputNotWrittenReason: error.reason)
                }
            case let .checkIn(prompt, expectedWorkingDirectory):
                do {
                    let updated = try await sendFollowUpPrompt(
                        roomID: roomID,
                        runID: runID,
                        invocationID: invocationID,
                        caller: caller,
                        prompt: prompt,
                        expectedWorkingDirectory: expectedWorkingDirectory,
                        useFollowUpInspection: true
                    )
                    return RemoteWorkflowResponse(invocation: updated.snapshot)
                } catch let error as AgentWorkflowInputNotWritten {
                    return RemoteWorkflowResponse(inputNotWrittenReason: error.reason)
                }
            }

        case let .provisionRole(provision):
            let authEpoch = await delegatedStore.revocationEpoch(for: caller.pairID)
            try await requireAuthorization(caller: caller, roomID: provision.roomID)
            // R7: Detect an in-flight provisioning request BEFORE reading `pendingForkGuards`
            // or `delegatedStore` so a concurrent retry while a temporary pre-dispatch WAL is
            // on disk receives a retryable in-flight error instead of persisting a permanent block.
            guard inFlightProvisionCreationIDs.insert(provision.record.creationID).inserted else {
                throw AgentWorkflowError("This role is already being launched on the Participant Host. Wait for it to finish before retrying.")
            }
            defer { inFlightProvisionCreationIDs.remove(provision.record.creationID) }
            let shouldAutoRecycle = provision.spec.shouldAutoRecycle && provision.record.autoRecycle == true
            // R7: If an earlier Fork attempt created a child session or had an unknown ACP outcome
            // and persisting its guard failed transiently, flush that guard to `delegatedStore`
            // BEFORE allowing any retry to run `provisionRole` again.
            if let pending = pendingForkGuards[provision.record.creationID] {
                guard
                    pending.coordinatorPairID == caller.pairID,
                    pending.runID == provision.runID,
                    pending.roomID == provision.roomID,
                    pending.roleID == provision.roleID else {
                    throw AgentWorkflowError("The provision request does not match this Participant Host's provisioned role record.")
                }
                switch pending.forkGuard {
                case let .recoverySession(session):
                    try await delegatedStore.recordProvisionedPaneForkRecovery(
                        coordinatorPairID: pending.coordinatorPairID,
                        roomID: pending.roomID,
                        runID: pending.runID,
                        roleID: pending.roleID,
                        creationID: provision.record.creationID,
                        pluginID: pending.pluginID,
                        autoRecycle: pending.autoRecycle,
                        session: session,
                        message: pending.message
                    )
                    pendingForkGuards.removeValue(forKey: provision.record.creationID)
                    return RemoteWorkflowResponse(
                        forkRecoverySession: session,
                        forkRecoveryMessage: pending.message
                    )
                case let .copyBlocked(reason):
                    try await delegatedStore.recordProvisionedPaneForkCopyBlocked(
                        coordinatorPairID: pending.coordinatorPairID,
                        roomID: pending.roomID,
                        runID: pending.runID,
                        roleID: pending.roleID,
                        creationID: provision.record.creationID,
                        pluginID: pending.pluginID,
                        autoRecycle: pending.autoRecycle,
                        reason: reason
                    )
                    pendingForkGuards.removeValue(forKey: provision.record.creationID)
                    return RemoteWorkflowResponse(forkCopyBlockedReason: reason)
                }
            }
            var effectiveProvision = provision
            if
                let existing = try await delegatedStore.provisionedPane(
                    creationID: provision.record.creationID,
                    coordinatorPairID: caller.pairID,
                    runID: provision.runID
                ) {
                // R5/R7: Replays must match the originally provisioned Room, Role, Plugin, Mode,
                // auto-recycle setting, and Participant's persisted pane/process/Fork evidence
                // before reading or mutating any binding/reservation state.
                guard existing.roomID == provision.roomID, existing.roleID == provision.roleID else {
                    throw AgentWorkflowError("The provision request does not match this Participant Host's provisioned role record.")
                }
                guard existing.pluginID == provision.spec.pluginID else {
                    throw AgentWorkflowError("The provision request plugin does not match this Participant Host's provisioned role record.")
                }
                let existingEffectiveMode = existing.mode ?? ((existing.forkRecoverySession != nil || existing.forkCopyBlockedReason != nil) ? .fork : nil)
                if let existingEffectiveMode, existingEffectiveMode != provision.spec.effectiveMode {
                    throw AgentWorkflowError("Provisioned pane creation mode cannot be changed after creation.")
                }
                // R4: Reject any replay attempting to change initial auto-recycle authorization.
                if let existingAutoRecycle = existing.autoRecycle, existingAutoRecycle != shouldAutoRecycle {
                    throw AgentWorkflowError("Provisioned pane auto-recycle authorization cannot be changed after creation.")
                }
                // R7: Treat Participant's persisted Fork recovery, pane, and process provenance
                // as authoritative so a replayed request cannot inject a conflicting
                // `forkRecoverySession` / `paneID` / `observedProcessRuntimeID` to bypass WAL guards.
                if
                    let requestedRecovery = provision.record.forkRecoverySession,
                    existing.forkRecoverySession?.sessionID != requestedRecovery.sessionID {
                    throw AgentWorkflowError("The provision request's Fork recovery session conflicts with this Participant Host's recorded Fork evidence.")
                }
                if existing.paneID.isEmpty {
                    if let requestedPaneID = provision.record.paneID, !requestedPaneID.isEmpty {
                        throw AgentWorkflowError("The provision request's pane identity conflicts with this Participant Host's provisioned role record.")
                    }
                } else {
                    if let requestedPaneID = provision.record.paneID, !requestedPaneID.isEmpty, requestedPaneID != existing.paneID {
                        throw AgentWorkflowError("The provision request's pane identity conflicts with this Participant Host's provisioned role record.")
                    }
                    if let requestedServerID = provision.record.serverID, !requestedServerID.isEmpty, !existing.serverID.isEmpty, requestedServerID != existing.serverID {
                        throw AgentWorkflowError("The provision request's pane server conflicts with this Participant Host's provisioned role record.")
                    }
                }
                if
                    let existingRuntimeID = existing.processRuntimeID, !existingRuntimeID.isEmpty,
                    let requestedRuntimeID = provision.record.observedProcessRuntimeID, !requestedRuntimeID.isEmpty,
                    requestedRuntimeID != existingRuntimeID {
                    throw AgentWorkflowError("The provision request's process identity conflicts with this Participant Host's provisioned role record.")
                }
                if let recovery = existing.forkRecoverySession, existing.paneID.isEmpty {
                    // Launch failed before a tmux pane was created; return persisted recovery directly.
                    return RemoteWorkflowResponse(
                        forkRecoverySession: recovery,
                        forkRecoveryMessage: existing.forkRecoveryMessage
                            ?? "Fork already created native session \(recovery.sessionID). Resume manually (\(recovery.recoveryCommand)) instead of creating a duplicate Fork."
                    )
                }
                if let blockedReason = existing.forkCopyBlockedReason, existing.paneID.isEmpty {
                    return RemoteWorkflowResponse(forkCopyBlockedReason: blockedReason)
                }
                // R5/R7: If this `creationID` was already bound on Participant Host (e.g. Coordinator
                // lost the previous success reply over the network), first verify the Run is still
                // active/authorized and the Agent still belongs to the authorized Room (never
                // migrating a user-moved Agent back via `bindProvisionedMember`), or refuse
                // duplicate Fork if the pane already exited!
                if let boundAgentID = existing.agentID {
                    let expiresAt = provision.authorizationExpiresAt ?? now().addingTimeInterval(3_600)
                    try await delegatedStore.validateReservationEligibility(
                        boundAgentID,
                        runID: provision.runID,
                        coordinatorPairID: caller.pairID,
                        roomID: provision.roomID,
                        authorizationExpiresAt: expiresAt,
                        isStillAuthorized: await isAuthorized(caller, provision.roomID),
                        expectedRevocationEpoch: authEpoch
                    )
                    let liveInstances = (try? await refreshCatalog()) ?? []
                    if
                        let liveBound = liveInstances.first(where: { candidate in
                            candidate.agentID == boundAgentID
                                && (existing.processRuntimeID?.isEmpty != false || candidate.processRuntimeID == existing.processRuntimeID)
                                && (existing.conversationID?.isEmpty != false || candidate.conversationID == existing.conversationID)
                        }) {
                        let currentMembers = try await roomMembers(provision.roomID)
                        guard currentMembers.contains(liveBound.agentID) else {
                            throw AgentWorkflowError("The provisioned Agent is no longer a member of the authorized Room.")
                        }
                        try await delegatedStore.addReservedAgent(
                            liveBound.agentID,
                            runID: provision.runID,
                            coordinatorPairID: caller.pairID,
                            roomID: provision.roomID,
                            authorizationExpiresAt: expiresAt,
                            isStillAuthorized: await isAuthorized(caller, provision.roomID),
                            expectedRevocationEpoch: authEpoch
                        )
                        return RemoteWorkflowResponse(provisionedInstance: liveBound)
                    }
                    if let recovery = existing.forkRecoverySession {
                        return RemoteWorkflowResponse(
                            forkRecoverySession: recovery,
                            forkRecoveryMessage: existing.forkRecoveryMessage
                                ?? "Forked session \(recovery.sessionID) was already created before the tab closed. Resume manually (\(recovery.recoveryCommand)) instead of creating a duplicate Fork."
                        )
                    }
                    if provision.spec.effectiveMode == .fork {
                        let detail = existing.conversationID?.isEmpty == false ? " (session ID: \(existing.conversationID!))" : ""
                        return RemoteWorkflowResponse(
                            forkCopyBlockedReason: "A forked Agent\(detail) was already created for this role before the tab closed or changed. CtrlX will not create a duplicate fork automatically."
                        )
                    }
                }
                // R1 & R7: Authoritatively project Participant's persisted pane, process
                // provenance, and Fork recovery/block state onto `patchedRecord` (clearing any
                // stale caller-side `forkCopyBlockedReason` once Participant confirmed rollback,
                // and preventing caller fields from masking local WAL or recovery evidence).
                var patchedRecord = effectiveProvision.record
                let authoritativePaneID = existing.paneID.isEmpty ? nil : existing.paneID
                let authoritativeServerID = existing.serverID.isEmpty ? nil : existing.serverID
                let authoritativeRuntimeID = existing.processRuntimeID.flatMap { $0.isEmpty ? nil : $0 }
                let changed =
                    patchedRecord.paneID != authoritativePaneID
                        || patchedRecord.serverID != authoritativeServerID
                        || patchedRecord.observedProcessRuntimeID != authoritativeRuntimeID
                        || patchedRecord.forkRecoverySession != existing.forkRecoverySession
                        || patchedRecord.forkCopyBlockedReason != existing.forkCopyBlockedReason
                if changed {
                    patchedRecord.paneID = authoritativePaneID
                    patchedRecord.serverID = authoritativeServerID
                    patchedRecord.observedProcessRuntimeID = authoritativeRuntimeID
                    patchedRecord.forkRecoverySession = existing.forkRecoverySession
                    patchedRecord.forkCopyBlockedReason = existing.forkCopyBlockedReason
                    effectiveProvision = RemoteWorkflowProvisionRequest(
                        roomID: effectiveProvision.roomID,
                        runID: effectiveProvision.runID,
                        roleID: effectiveProvision.roleID,
                        roleName: effectiveProvision.roleName,
                        spec: effectiveProvision.spec,
                        record: patchedRecord,
                        authorizationExpiresAt: effectiveProvision.authorizationExpiresAt,
                        resolvedWorkingDirectory: effectiveProvision.resolvedWorkingDirectory,
                        followedSession: effectiveProvision.followedSession,
                        forkSource: effectiveProvision.forkSource,
                        pinnedForkSource: effectiveProvision.pinnedForkSource
                    )
                }
            } else {
                // R7: Without a Participant-side creation record, a remote request may only
                // initiate a new launch (or carry a conservative `forkCopyBlockedReason`);
                // reject any caller-supplied pane, process, or Fork recovery identity so an
                // authorized caller can never claim an unrelated existing pane on this Host.
                let hasCallerPaneOrRecoveryIdentity =
                    provision.record.paneID?.isEmpty == false
                        || provision.record.serverID?.isEmpty == false
                        || provision.record.observedProcessRuntimeID?.isEmpty == false
                        || provision.record.forkRecoverySession != nil
                guard !hasCallerPaneOrRecoveryIdentity else {
                    throw AgentWorkflowError("The provision request references pane or Fork recovery state that has no creation record on this Participant Host.")
                }
            }
            let allowedMembers = try await roomMembers(provision.roomID)
            let expectedForkSourceAgentID: AgentID?
            if provision.spec.effectiveMode == .fork {
                // R5: Validate the exact source identity that provisioning will actually fork from,
                // and reject any conflicting `pinnedForkSource` / `forkSource` combination.
                let sourceAgentID: AgentID?
                switch provision.spec.forkSource {
                case let .agent(target):
                    guard let pinned = provision.pinnedForkSource else {
                        throw AgentWorkflowError("Missing Start-pinned Fork source identity for cross-Host Room auto-create.")
                    }
                    guard pinned.agentID == target.agentID, pinned.pluginID == provision.spec.pluginID else {
                        throw AgentWorkflowError("Fork source target does not match the Start-pinned Fork source identity.")
                    }
                    if let forkSource = provision.forkSource {
                        guard
                            forkSource.agentID == pinned.agentID,
                            forkSource.processID == pinned.processID,
                            forkSource.processRuntimeID == pinned.processRuntimeID,
                            forkSource.conversationID == pinned.conversationID else {
                            throw AgentWorkflowError("Conflicting Fork source fields in cross-Host Room auto-create request.")
                        }
                    }
                    sourceAgentID = pinned.agentID
                case .role:
                    guard let forkSource = provision.forkSource else {
                        throw AgentWorkflowError("Missing upstream Fork source role instance for cross-Host Room auto-create.")
                    }
                    guard forkSource.pluginID == provision.spec.pluginID else {
                        throw AgentWorkflowError("Upstream Fork source role engine does not match this role.")
                    }
                    if let pinned = provision.pinnedForkSource {
                        guard
                            pinned.agentID == forkSource.agentID,
                            pinned.processID == forkSource.processID,
                            pinned.processRuntimeID == forkSource.processRuntimeID,
                            pinned.conversationID == forkSource.conversationID else {
                            throw AgentWorkflowError("Conflicting pinnedForkSource and forkSource fields in cross-Host Room auto-create request.")
                        }
                    }
                    sourceAgentID = forkSource.agentID
                case nil:
                    sourceAgentID = nil
                }
                guard let sourceAgentID else {
                    throw AgentWorkflowError("Missing Fork source identity for cross-Host Room auto-create.")
                }
                guard sourceAgentID.hostID == delegatedStore.hostID else {
                    throw AgentWorkflowError("Fork source must belong to this Participant Host.")
                }
                guard allowedMembers.contains(sourceAgentID) else {
                    throw AgentWorkflowError("The Fork source Agent is no longer a member of the authorized Room.")
                }
                expectedForkSourceAgentID = sourceAgentID
            } else {
                expectedForkSourceAgentID = nil
            }
            let expiresAt = provision.authorizationExpiresAt ?? now().addingTimeInterval(3_600)
            // #2: Acquire a tracked, revocable provisioning permit so revoking delegation or
            // ending the Run immediately aborts launch & folder-trust before starting an Agent.
            let trustAuth = try await delegatedStore.authorizeProvisioning(
                runID: provision.runID,
                coordinatorPairID: caller.pairID,
                roomID: provision.roomID,
                expiresAt: expiresAt,
                isStillAuthorized: await isAuthorized(caller, provision.roomID),
                expectedRevocationEpoch: authEpoch
            )
            let authCheck = isAuthorized
            let storeRef = delegatedStore
            let roomMembersRef = roomMembers
            let verifyBeforeLaunch: @Sendable () async throws -> Void = {
                func verifyActiveAuthorization() async throws {
                    let stillAuth = await authCheck(caller, provision.roomID)
                    let active = await storeRef.isProvisioningActive(
                        runID: provision.runID,
                        coordinatorPairID: caller.pairID,
                        roomID: provision.roomID,
                        permit: trustAuth,
                        isStillAuthorized: stillAuth,
                        expectedRevocationEpoch: authEpoch
                    )
                    guard active else {
                        throw AgentWorkflowError("Cross-Host Room Workflow delegation authorization was revoked or the run ended before launch.")
                    }
                }
                try await verifyActiveAuthorization()
                let currentMembers = try await roomMembersRef(provision.roomID)
                if let expectedForkSourceAgentID {
                    guard currentMembers.contains(expectedForkSourceAgentID) else {
                        throw AgentWorkflowError("The Fork source Agent is no longer a member of the authorized Room.")
                    }
                }
                // R5 / #4: Re-verify authorization, permit, revocation epoch, and expiry AFTER
                // awaiting the fresh Room query so revocation or Room deletion during preparation
                // cannot proceed to tmux creation or native Fork dispatch.
                try await verifyActiveAuthorization()
            }
            let result: AgentWorkflowProvisionedResult
            let onPaneCreated: @Sendable (String, String, String?) async throws -> Void = { paneID, serverID, _ in
                try await storeRef.recordProvisionedPane(
                    coordinatorPairID: caller.pairID,
                    roomID: provision.roomID,
                    runID: provision.runID,
                    roleID: provision.roleID,
                    creationID: provision.record.creationID,
                    paneID: paneID,
                    serverID: serverID,
                    pluginID: provision.spec.pluginID,
                    mode: provision.spec.effectiveMode,
                    autoRecycle: shouldAutoRecycle
                )
            }
            let walCallbacks = ForkCopyWALCallbacks(
                onStarting: { reason in
                    let stillAuth = await authCheck(caller, provision.roomID)
                    try await storeRef.recordProvisionedPaneForkCopyStartingIfActive(
                        coordinatorPairID: caller.pairID,
                        roomID: provision.roomID,
                        runID: provision.runID,
                        roleID: provision.roleID,
                        creationID: provision.record.creationID,
                        pluginID: provision.spec.pluginID,
                        autoRecycle: shouldAutoRecycle,
                        reason: reason,
                        permit: trustAuth,
                        isStillAuthorized: stillAuth,
                        expectedRevocationEpoch: authEpoch
                    )
                },
                onRolledBack: {
                    try? await storeRef.clearProvisionedPaneForkCopyBlocked(
                        creationID: provision.record.creationID,
                        coordinatorPairID: caller.pairID,
                        runID: provision.runID
                    )
                },
                onSessionCreated: { session in
                    try await storeRef.recordProvisionedPaneForkRecovery(
                        coordinatorPairID: caller.pairID,
                        roomID: provision.roomID,
                        runID: provision.runID,
                        roleID: provision.roleID,
                        creationID: provision.record.creationID,
                        pluginID: provision.spec.pluginID,
                        autoRecycle: shouldAutoRecycle,
                        session: session,
                        message: "Forked session \(session.sessionID) was already created before the tab finished starting. Resume manually (\(session.recoveryCommand)) instead of creating a duplicate Fork."
                    )
                }
            )
            do {
                try await verifyBeforeLaunch()
                result = try await Self.$activeForkCopyWAL.withValue(walCallbacks) {
                    try await provisionRole(effectiveProvision, trustAuth, verifyBeforeLaunch, onPaneCreated)
                }
                try await verifyBeforeLaunch()
            } catch let forkError as AgentForkService.WorkflowForkCreatedSessionError {
                await delegatedStore.finishProvisioning(runID: provision.runID, permit: trustAuth)
                pendingForkGuards[provision.record.creationID] = PendingForkGuard(
                    coordinatorPairID: caller.pairID,
                    roomID: provision.roomID,
                    runID: provision.runID,
                    roleID: provision.roleID,
                    pluginID: provision.spec.pluginID,
                    autoRecycle: shouldAutoRecycle,
                    forkGuard: .recoverySession(forkError.createdSession),
                    message: forkError.localizedDescription
                )
                try await delegatedStore.recordProvisionedPaneForkRecovery(
                    coordinatorPairID: caller.pairID,
                    roomID: provision.roomID,
                    runID: provision.runID,
                    roleID: provision.roleID,
                    creationID: provision.record.creationID,
                    pluginID: provision.spec.pluginID,
                    autoRecycle: shouldAutoRecycle,
                    session: forkError.createdSession,
                    message: forkError.localizedDescription
                )
                pendingForkGuards.removeValue(forKey: provision.record.creationID)
                return RemoteWorkflowResponse(
                    forkRecoverySession: forkError.createdSession,
                    forkRecoveryMessage: forkError.localizedDescription
                )
            } catch let forkUnknown as AgentForkService.WorkflowForkOutcomeUnknownError {
                await delegatedStore.finishProvisioning(runID: provision.runID, permit: trustAuth)
                pendingForkGuards[provision.record.creationID] = PendingForkGuard(
                    coordinatorPairID: caller.pairID,
                    roomID: provision.roomID,
                    runID: provision.runID,
                    roleID: provision.roleID,
                    pluginID: provision.spec.pluginID,
                    autoRecycle: shouldAutoRecycle,
                    forkGuard: .copyBlocked(forkUnknown.reason),
                    message: forkUnknown.reason
                )
                try await delegatedStore.recordProvisionedPaneForkCopyBlocked(
                    coordinatorPairID: caller.pairID,
                    roomID: provision.roomID,
                    runID: provision.runID,
                    roleID: provision.roleID,
                    creationID: provision.record.creationID,
                    pluginID: provision.spec.pluginID,
                    autoRecycle: shouldAutoRecycle,
                    reason: forkUnknown.reason
                )
                pendingForkGuards.removeValue(forKey: provision.record.creationID)
                return RemoteWorkflowResponse(forkCopyBlockedReason: forkUnknown.reason)
            } catch {
                await delegatedStore.finishProvisioning(runID: provision.runID, permit: trustAuth)
                throw error
            }
            await delegatedStore.finishProvisioning(runID: provision.runID, permit: trustAuth)
            // R7: Keep any persisted `forkRecoverySession` on `DelegatedProvisionedPane` even after
            // binding succeeds so if the success reply is lost in transit and the pane later exits,
            // retries for this `creationID` still refuse duplicate Fork.
            try await delegatedStore.recordProvisionedPane(
                coordinatorPairID: caller.pairID,
                roomID: provision.roomID,
                runID: provision.runID,
                roleID: provision.roleID,
                creationID: provision.record.creationID,
                paneID: result.instance.paneID,
                serverID: result.instance.workspacePane.serverID,
                pluginID: result.instance.pluginID,
                mode: provision.spec.effectiveMode,
                autoRecycle: shouldAutoRecycle,
                agentID: result.instance.agentID,
                processRuntimeID: result.instance.processRuntimeID,
                conversationID: result.instance.conversationID
            )
            // R5/R7: Verify the Run is still active and authorized BEFORE mutating Room membership
            // via `bindProvisionedMember`, while still reserving AFTER bind succeeds (#6b).
            try await delegatedStore.validateReservationEligibility(
                result.instance.agentID,
                runID: provision.runID,
                coordinatorPairID: caller.pairID,
                roomID: provision.roomID,
                authorizationExpiresAt: expiresAt,
                isStillAuthorized: await isAuthorized(caller, provision.roomID),
                expectedRevocationEpoch: authEpoch
            )
            // #6b: Bind the newly created Agent into the target Room BEFORE reserving it for
            // execution so a bind failure pauses the Run rather than executing an unbound Agent.
            try await bindProvisionedMember(provision.roomID, result.instance)
            try await delegatedStore.addReservedAgent(
                result.instance.agentID,
                runID: provision.runID,
                coordinatorPairID: caller.pairID,
                roomID: provision.roomID,
                authorizationExpiresAt: expiresAt,
                isStillAuthorized: await isAuthorized(caller, provision.roomID),
                expectedRevocationEpoch: authEpoch
            )
            return RemoteWorkflowResponse(
                provisionedInstance: result.instance,
                launchedModelSelection: result.launchedModelSelection
            )

        case let .recycleProvisionedRole(recycle):
            let authEpoch = await delegatedStore.revocationEpoch(for: caller.pairID)
            try await requireAuthorization(caller: caller, roomID: recycle.roomID)
            if inFlightProvisionCreationIDs.contains(recycle.creationID) {
                return RemoteWorkflowResponse(
                    recycleOutcome: .retryLater(reason: "Participant Host is still finishing launch before auto-recycle.")
                )
            }
            if (inFlightReleaseCounts[recycle.runID] ?? 0) > 0 {
                return RemoteWorkflowResponse(
                    recycleOutcome: .retryLater(reason: "Participant Host is still finishing reservation release before auto-recycle.")
                )
            }
            guard
                let record = try await delegatedStore.provisionedPane(
                    creationID: recycle.creationID,
                    coordinatorPairID: caller.pairID,
                    runID: recycle.runID
                ) else {
                // Never recycle a pane this Participant Host has no authentic provisioning record for.
                return RemoteWorkflowResponse(
                    recycleOutcome: .skipped(reason: "No matching provisioned Agent record exists on this Participant Host.")
                )
            }
            guard record.roomID == recycle.roomID, record.roleID == recycle.roleID else {
                throw AgentWorkflowError("The recycle request does not match this Participant Host's provisioned role record.")
            }
            guard record.autoRecycle == true else {
                return RemoteWorkflowResponse(
                    recycleOutcome: .skipped(reason: "Auto-recycle was not enabled when this role was provisioned on this Participant Host.")
                )
            }
            if let prior = record.recycleOutcome {
                switch prior {
                case .recycled,
                     .skipped:
                    return RemoteWorkflowResponse(recycleOutcome: prior)
                case .retryLater:
                    break
                }
            }
            if
                (try? await delegatedStore.hasReservation(
                    runID: recycle.runID,
                    coordinatorPairID: caller.pairID,
                    roomID: recycle.roomID
                )) == true {
                return RemoteWorkflowResponse(
                    recycleOutcome: .retryLater(reason: "Participant Host is waiting for reservation release before auto-recycle.")
                )
            }
            let recyclePermit = await delegatedStore.registerRecyclePermit(
                runID: recycle.runID,
                coordinatorPairID: caller.pairID,
                roomID: recycle.roomID
            )
            if
                await delegatedStore.wasRoomRevoked(
                    since: authEpoch,
                    coordinatorPairID: caller.pairID,
                    roomID: recycle.roomID
                ) {
                await delegatedStore.unregisterRecyclePermit(runID: recycle.runID, permit: recyclePermit)
                throw AgentWorkflowError("Cross-Host Room Workflow delegation authorization was revoked before auto-recycle.")
            }
            let launchFailed = Mutex(false)
            let authGuard = RecycleAuthorizationGuard(
                verifyAsync: { [self] in
                    do {
                        try await self.requireAuthorization(caller: caller, roomID: recycle.roomID)
                    } catch {
                        throw RecycleAuthorizationRevokedError(error.localizedDescription)
                    }
                    guard
                        recyclePermit.isUnused || launchFailed.withLock { $0 },
                        !(await self.delegatedStore.wasRoomRevoked(
                            since: authEpoch,
                            coordinatorPairID: caller.pairID,
                            roomID: recycle.roomID
                        )) else {
                        throw RecycleAuthorizationRevokedError()
                    }
                },
                verifySync: {
                    guard recyclePermit.isUnused else {
                        throw RecycleAuthorizationRevokedError()
                    }
                },
                performClose: { start in
                    var startError: Error?
                    do {
                        try recyclePermit.perform {
                            do {
                                try start()
                            } catch {
                                startError = error
                                throw error
                            }
                        }
                    } catch {
                        if let startError {
                            launchFailed.withLock { $0 = true }
                            throw startError
                        }
                        throw RecycleAuthorizationRevokedError()
                    }
                }
            )
            let outcome: RemoteWorkflowRecycleOutcome
            do {
                outcome = try await Self.$activeRecycleAuthorization.withValue(authGuard) {
                    try await recyclePane(record, recycle)
                }
                await delegatedStore.unregisterRecyclePermit(runID: recycle.runID, permit: recyclePermit)
            } catch let revoked as RecycleAuthorizationRevokedError {
                await delegatedStore.unregisterRecyclePermit(runID: recycle.runID, permit: recyclePermit)
                throw AgentWorkflowError(revoked.message)
            } catch {
                await delegatedStore.unregisterRecyclePermit(runID: recycle.runID, permit: recyclePermit)
                throw error
            }
            if !recyclePermit.wasDispatched {
                do {
                    try await authGuard.verifyAsync()
                } catch let revoked as RecycleAuthorizationRevokedError {
                    throw AgentWorkflowError(revoked.message)
                }
            }
            switch outcome {
            case .recycled,
                 .skipped:
                let persisted = try await delegatedStore.recordProvisionedPaneRecycleOutcome(
                    creationID: recycle.creationID,
                    coordinatorPairID: caller.pairID,
                    runID: recycle.runID,
                    outcome: outcome
                )
                return RemoteWorkflowResponse(recycleOutcome: persisted)
            case .retryLater:
                return RemoteWorkflowResponse(recycleOutcome: outcome)
            }

        case let .verifyCandidate(roomID, directory, manifestText):
            try await requireAuthorization(caller: caller, roomID: roomID)
            let catalog = (try? await refreshCatalog()) ?? []
            let allowedDir = try await delegatedStore.isAuthorizedCandidateDirectory(
                directory,
                coordinatorPairID: caller.pairID,
                roomID: roomID,
                catalogInstances: catalog
            )
            guard allowedDir else {
                throw AgentWorkflowError("Candidate verification folder does not match an active reserved Agent in this Room.")
            }
            let candidate = try AgentWorkflowCandidate.parse(from: manifestText)
            try await candidate.verify(in: directory)
            return RemoteWorkflowResponse(verifiedCandidate: true)

        case let .launchModelCatalog(roomID, pluginID, providerID, refresh, workingDirectory):
            try await requireAuthorization(caller: caller, roomID: roomID)
            _ = try await roomMembers(roomID)
            let trimmedPlugin = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPlugin.isEmpty else {
                throw AgentWorkflowError("Choose an Agent engine before loading remote models.")
            }
            let catalog = try await launchCatalog(trimmedPlugin, providerID, workingDirectory, refresh)
            _ = try await roomMembers(roomID)
            try await requireAuthorization(caller: caller, roomID: roomID)
            return RemoteWorkflowResponse(launchCatalog: catalog, supportsRemoteModels: true)

        case let .instanceModels(roomID, instance, refresh):
            try await requireAuthorization(caller: caller, roomID: roomID)
            guard instance.hostID == delegatedStore.hostID else {
                throw AgentWorkflowError("The requested Agent does not belong to this Participant Host.")
            }
            let allowedMembers = try await roomMembers(roomID)
            guard allowedMembers.contains(instance.agentID) else {
                throw AgentWorkflowError("This Agent no longer belongs to the authorized Room.")
            }
            let liveInstances = try await refreshCatalog()
            guard let live = liveInstances.first(where: { $0.agentID == instance.agentID && $0.pluginID == instance.pluginID }) else {
                throw AgentWorkflowError("This Agent is no longer available on this Participant Host. Refresh the Agent list.")
            }
            guard
                live.matchesProcess(instance),
                instance.conversationID.isEmpty || live.conversationID == instance.conversationID else {
                throw AgentWorkflowError("The Agent restarted or changed conversations. Refresh the Agent list before choosing a model.")
            }
            let snapshot = try await loadModels(live, refresh)
            guard snapshot.runtimeID == instance.processRuntimeID else {
                throw AgentWorkflowError("The Agent restarted. Refresh the Agent list before choosing a model.")
            }
            if !instance.conversationID.isEmpty, let snapshotConversation = snapshot.conversationID {
                guard snapshotConversation == instance.conversationID else {
                    throw AgentWorkflowError("The Agent changed conversations. Refresh the Agent list before choosing a model.")
                }
            }
            let postLiveInstances = try await refreshCatalog()
            guard
                let postLive = postLiveInstances.first(where: { $0.agentID == instance.agentID && $0.pluginID == instance.pluginID }),
                postLive.matchesProcess(instance),
                instance.conversationID.isEmpty || postLive.conversationID == instance.conversationID else {
                throw AgentWorkflowError("The Agent restarted or changed conversations. Refresh the Agent list before choosing a model.")
            }
            let postAllowedMembers = try await roomMembers(roomID)
            guard postAllowedMembers.contains(instance.agentID) else {
                throw AgentWorkflowError("This Agent no longer belongs to the authorized Room.")
            }
            try await requireAuthorization(caller: caller, roomID: roomID)
            return RemoteWorkflowResponse(modelSnapshot: snapshot, supportsRemoteModels: true)
        }
    }

    private static func catalogProvesDifferentCaller(
        _ catalog: [AgentWorkflowInstance],
        peer: PluginIngressPeer,
        event: PluginEvent
    ) -> Bool {
        catalog.contains { entry in
            guard peer.contains(processID: entry.processID, runtimeID: entry.processRuntimeID) else {
                return false
            }
            if entry.pluginID != event.pluginID { return true }
            if let pane = event.tmuxPane, !pane.isEmpty, entry.paneID != pane { return true }
            return !entry.conversationID.isEmpty && entry.conversationID != event.sessionID
        }
    }

    /// Records an unconfirmed `.submitted` event routed by `PluginEventDispatcher`
    /// when pane/process binding was not yet settled (`withCurrentEvent == false`),
    /// preventing a later delegated command from binding onto the superseded earlier turn.
    package func receiveUnconfirmedSubmission(_ event: PluginEvent, peer: PluginIngressPeer) async {
        guard
            let workflow = event.workflow,
            workflow.kind == .submitted,
            !workflow.nativeTurnID.isEmpty else {
            return
        }
        let turn = PluginWorkflowTurn(nativeTurnID: workflow.nativeTurnID, transcriptPath: workflow.transcriptPath)
        let targetInvocationID: UUID?
        if let direct = try? await delegatedStore.matchingActiveInvocation(
            pluginID: event.pluginID,
            paneID: event.tmuxPane,
            sessionID: event.sessionID,
            peer: peer
        ) {
            targetInvocationID = direct.invocationID
        } else if !event.sessionID.isEmpty {
            targetInvocationID = try? await delegatedStore.liveConversationInvocationID(
                pluginID: event.pluginID,
                paneID: event.tmuxPane,
                sessionID: event.sessionID
            )
        } else {
            targetInvocationID = nil
        }
        guard let targetInvocationID else { return }
        if let catalog = try? await refreshCatalog(),
           Self.catalogProvesDifferentCaller(catalog, peer: peer, event: event) {
            return
        }
        await delegatedStore.recordUnconfirmedSubmission(invocationID: targetInvocationID, turn: turn)
    }

    /// Processes native plugin events from local Agents on this Participant Host.
    /// Returns `true` when the event matched an active delegated invocation.
    @discardableResult
    package func receivePluginEvent(_ event: PluginEvent, peer: PluginIngressPeer) async -> Bool {
        let submittedTurn: PluginWorkflowTurn? = if let workflow = event.workflow, workflow.kind == .submitted, !workflow.nativeTurnID.isEmpty {
            .init(nativeTurnID: workflow.nativeTurnID, transcriptPath: workflow.transcriptPath)
        } else {
            nil
        }
        var matchedInvocation = try? await delegatedStore.matchingActiveInvocation(
            pluginID: event.pluginID,
            paneID: event.tmuxPane,
            sessionID: event.sessionID,
            peer: peer
        )
        if matchedInvocation == nil,
           !event.sessionID.isEmpty,
           let liveConversationID = try? await delegatedStore.liveConversationInvocationID(
               pluginID: event.pluginID,
               paneID: event.tmuxPane,
               sessionID: event.sessionID
           ) {
            do {
                let catalog = try await refreshCatalog()
                if let candidate = try await delegatedStore.matchingActiveResumedInvocation(
                    pluginID: event.pluginID,
                    paneID: event.tmuxPane,
                    sessionID: event.sessionID,
                    peer: peer,
                    catalogInstances: catalog
                ) {
                    do {
                        let live = try await inspectForFollowUp(candidate.instance)
                        if live.matchesBinding(candidate.instance),
                           AgentWorkflowDelegatedStore.matchesDelegatedCaller(bound: candidate.invocation.instance, candidate: live),
                           candidate.invocation.instance.matchesConversation(live) {
                            matchedInvocation = try await delegatedStore.rebindResumedInstance(
                                invocationID: candidate.invocation.invocationID,
                                instance: live
                            )
                        } else if let submittedTurn,
                                  live.conversationID.isEmpty || live.conversationID == candidate.invocation.instance.conversationID {
                            await delegatedStore.recordUnconfirmedSubmission(
                                invocationID: candidate.invocation.invocationID,
                                turn: submittedTurn
                            )
                        }
                    } catch {
                        if let submittedTurn {
                            await delegatedStore.recordUnconfirmedSubmission(
                                invocationID: candidate.invocation.invocationID,
                                turn: submittedTurn
                            )
                        }
                    }
                } else if let submittedTurn {
                    // Catalog refresh succeeded without a bound resumed candidate (e.g. `[]`
                    // or empty `conversationID`). Fail closed unless the catalog positively
                    // proves `peer` belongs to a different non-empty conversation, plugin, or pane.
                    if !Self.catalogProvesDifferentCaller(catalog, peer: peer, event: event) {
                        await delegatedStore.recordUnconfirmedSubmission(invocationID: liveConversationID, turn: submittedTurn)
                    }
                }
            } catch {
                if let submittedTurn {
                    await delegatedStore.recordUnconfirmedSubmission(invocationID: liveConversationID, turn: submittedTurn)
                }
            }
        }
        guard let invocation = matchedInvocation else {
            return false
        }
        if event.state?.openForm != nil {
            _ = try? await delegatedStore.markQuestion(invocationID: invocation.invocationID)
            return true
        }
        guard let workflowEvent = event.workflow else { return false }
        let turnID = workflowEvent.nativeTurnID
        let transcriptPath = workflowEvent.transcriptPath
        switch workflowEvent.kind {
        case .submitted:
            let prompt = workflowEvent.text.isEmpty ? invocation.submissionText() : workflowEvent.text
            do {
                _ = try await delegatedStore.accept(
                    invocationID: invocation.invocationID,
                    turnID: turnID,
                    transcriptPath: transcriptPath,
                    conversationID: event.sessionID,
                    prompt: prompt
                )
            } catch {
                if let submittedTurn {
                    await delegatedStore.recordUnconfirmedSubmission(
                        invocationID: invocation.invocationID,
                        turn: submittedTurn
                    )
                }
            }
            return true

        case .failed:
            let reason = workflowEvent.text.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try? await delegatedStore.recordFailed(
                invocationID: invocation.invocationID,
                turnID: turnID,
                transcriptPath: transcriptPath,
                reason: reason.isEmpty ? "The delegated Agent failed to complete this step." : reason
            )
            return true

        case .interrupted:
            let reason = workflowEvent.text.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try? await delegatedStore.recordInterrupted(
                invocationID: invocation.invocationID,
                turnID: turnID,
                transcriptPath: transcriptPath,
                reason: reason.isEmpty ? "The delegated Agent turn was interrupted." : reason
            )
            return true

        case .stopCandidate:
            guard !workflowEvent.hasPendingWork else {
                // Background work still running — keep invocation `.running`.
                return true
            }
            // #4: Ignore stale/unmatched Stop candidates before even running transcript verification.
            guard
                [.running, .uncertain].contains(invocation.status),
                let expectedTurnID = invocation.resultTurnID,
                expectedTurnID == turnID else {
                return true
            }
            if let expectedPath = invocation.resultTranscriptPath, !expectedPath.isEmpty, transcriptPath != expectedPath {
                return true
            }
            let verifiedText = await verifyReplyText(
                event: workflowEvent,
                invocation: invocation
            )
            if let verifiedText {
                _ = try? await delegatedStore.recordSucceeded(
                    invocationID: invocation.invocationID,
                    turnID: turnID,
                    transcriptPath: transcriptPath,
                    text: verifiedText
                )
            } else {
                _ = try? await delegatedStore.markUncertain(
                    invocationID: invocation.invocationID,
                    reason: "Could not verify the delegated Agent's final reply from its native transcript. Inspect the Agent terminal before continuing."
                )
            }
            return true
        }
    }

    // MARK: - Private Helpers

    private func requireAuthorization(caller: DelegatedWorkflowCaller, roomID: UUID) async throws {
        guard await isAuthorized(caller, roomID) else {
            throw AgentWorkflowError("Cross-Host Room Workflow delegation is not authorized on this Participant Host for this Coordinator or Room. Enable delegation in Settings → Remote Access on the Participant Host.")
        }
    }

    private func stageAttachmentChunk(
        _ chunk: RemoteWorkflowAttachmentChunkRequest,
        caller: DelegatedWorkflowCaller
    ) async throws -> Bool {
        let reserved = try await delegatedStore.hasActiveReservation(
            runID: chunk.runID,
            coordinatorPairID: caller.pairID,
            roomID: chunk.roomID
        )
        guard reserved else {
            throw AgentWorkflowError("This cross-Host workflow run is not reserved on this Participant Host.")
        }
        guard
            chunk.attachment.byteCount > 0,
            chunk.attachment.byteCount <= 20 * 1_024 * 1_024,
            chunk.offset >= 0,
            chunk.data.count <= AgentWorkflowWire.attachmentChunkBytes,
            chunk.offset + chunk.data.count <= chunk.attachment.byteCount else {
            throw AgentWorkflowError("Invalid delegated attachment chunk bounds.")
        }
        let ext = Self.safeAttachmentExtension(for: chunk.attachment)
        await delegatedStore.beginAttachmentStaging(forInvocationID: chunk.invocationID, runID: chunk.runID)
        let dir = attachmentsRoot.appendingPathComponent(chunk.invocationID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let targetURL = dir.appendingPathComponent("\(chunk.attachment.id.uuidString).\(ext)")
        if chunk.offset == 0 {
            try chunk.data.write(to: targetURL, options: .atomic)
        } else {
            guard FileManager.default.fileExists(atPath: targetURL.path) else {
                throw AgentWorkflowError("Delegated attachment chunk arrived out of order.")
            }
            let handle = try FileHandle(forWritingTo: targetURL)
            defer { try? handle.close() }
            let endOffset = try handle.seekToEnd()
            guard Int(endOffset) == chunk.offset else {
                throw AgentWorkflowError("Delegated attachment chunk offset mismatch.")
            }
            try handle.write(contentsOf: chunk.data)
        }
        if chunk.isLast {
            let finalData = try Data(contentsOf: targetURL)
            guard finalData.count == chunk.attachment.byteCount else {
                try? FileManager.default.removeItem(at: targetURL)
                throw AgentWorkflowError("Delegated attachment size mismatch after transfer.")
            }
            let digest = SHA256.hash(data: finalData).map { String(format: "%02x", $0) }.joined()
            guard digest.caseInsensitiveCompare(chunk.attachment.sha256) == .orderedSame else {
                try? FileManager.default.removeItem(at: targetURL)
                throw AgentWorkflowError("Delegated attachment checksum verification failed.")
            }
            await delegatedStore.recordStagedAttachment(
                DelegatedStagedAttachment(attachment: chunk.attachment, path: targetURL.path),
                forInvocationID: chunk.invocationID
            )
            return true
        }
        return false
    }

    private static func safeAttachmentExtension(for attachment: AgentWorkflowAttachment) -> String {
        switch attachment.mediaType {
        case "image/png":
            return "png"
        case "image/jpeg":
            return "jpg"
        default:
            let ext = URL(fileURLWithPath: attachment.name).pathExtension
                .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            return ext.isEmpty ? "bin" : String(ext.prefix(12))
        }
    }

    private func dispatchInvocation(
        _ request: RemoteWorkflowDispatchRequest,
        caller: DelegatedWorkflowCaller
    ) async throws -> RemoteWorkflowInvocationSnapshot {
        let plan = try await delegatedStore.beginDispatch(request, coordinatorPairID: caller.pairID)
        switch plan {
        case let .existing(existing):
            return existing.snapshot
        case let .begin(delegated):
            let text = delegated.submissionText()
            do {
                try await MainActor.run {
                    try AgentInputWriter.validate(text, instance: delegated.instance)
                }
            } catch {
                let updated = try await delegatedStore.markInputNotWritten(
                    invocationID: delegated.invocationID,
                    reason: error.localizedDescription,
                    retryDeferred: false
                )
                return updated.snapshot
            }

            // #7: Prepare optional step model configuration target before staging files.
            let claim = gate.claim(paneID: delegated.instance.paneID)
            var preparedModelTarget: PreparedModelTarget?
            if let modelSelection = request.modelSelection {
                _ = modelSelection
                do {
                    let snapshot = try await loadModels(delegated.instance, false)
                    guard snapshot.runtimeID == delegated.instance.processRuntimeID else {
                        throw AgentWorkflowError("The Agent restarted before configuring its model.")
                    }
                    guard let conversationID = snapshot.conversationID, !conversationID.isEmpty else {
                        throw AgentWorkflowError("The active Agent conversation could not be verified before configuring its model.")
                    }
                    preparedModelTarget = PreparedModelTarget(
                        runtimeID: snapshot.runtimeID,
                        conversationID: conversationID,
                        expectedSelection: snapshot.selection
                    )
                } catch let error as AgentWorkflowInspectionUnavailable {
                    let updated = try await delegatedStore.markInputNotWritten(
                        invocationID: delegated.invocationID,
                        reason: error.localizedDescription,
                        retryDeferred: true,
                        retryDeferredReadiness: .unavailable
                    )
                    return updated.snapshot
                } catch {
                    let updated = try await delegatedStore.markInputNotWritten(
                        invocationID: delegated.invocationID,
                        reason: error.localizedDescription,
                        retryDeferred: false
                    )
                    return updated.snapshot
                }
            }

            // #7: Prepare staged native image files when the invocation carries image attachments.
            var imageFiles: [URL] = []
            let requiredAttachmentIDs = delegated.delivery.input.attachmentIDs
            if !requiredAttachmentIDs.isEmpty {
                do {
                    let staged = try await delegatedStore.stagedAttachments(forInvocationID: delegated.invocationID)
                    let stagedByID = Dictionary(uniqueKeysWithValues: staged.map { ($0.attachment.id, $0) })
                    var resolved: [DelegatedStagedAttachment] = []
                    for id in requiredAttachmentIDs {
                        guard let item = stagedByID[id] else {
                            throw AgentWorkflowError("A workflow attachment was not staged on the Participant Host before dispatch.")
                        }
                        resolved.append(item)
                    }
                    let nativeImages = resolved.filter { ["image/png", "image/jpeg"].contains($0.attachment.mediaType) }
                    if !nativeImages.isEmpty {
                        guard ["codex", "claude-code", "traex", "antigravity"].contains(delegated.instance.pluginID) else {
                            throw AgentWorkflowError("This Agent cannot receive native workflow images.")
                        }
                        for img in nativeImages {
                            try imageFiles.append(await files.create(DroppedPathFormatter.escape(path: img.path)))
                        }
                    }
                } catch {
                    for file in imageFiles {
                        try? await files.remove(file)
                    }
                    let updated = try await delegatedStore.markInputNotWritten(
                        invocationID: delegated.invocationID,
                        reason: error.localizedDescription,
                        retryDeferred: false
                    )
                    return updated.snapshot
                }
            }

            let file: URL
            do {
                file = try await files.create(text)
            } catch {
                for imageFile in imageFiles {
                    try? await files.remove(imageFile)
                }
                let updated = try await delegatedStore.markInputNotWritten(
                    invocationID: delegated.invocationID,
                    reason: "Could not stage delegated input file: \(error.localizedDescription)",
                    retryDeferred: false
                )
                return updated.snapshot
            }
            defer {
                let cleanupURLs = [file] + imageFiles
                Task {
                    for url in cleanupURLs {
                        try? await files.remove(url)
                    }
                }
            }

            let inspectProvider = inspectInput
            let submitProvider = submit
            let gateRef = gate
            let checkOwner = checkInputOwner
            let authCheck = isAuthorized
            let storeRef = delegatedStore
            let configureProvider = configureModel
            let instance = delegated.instance
            let runID = delegated.runID
            let invocationID = delegated.invocationID
            let roomID = delegated.roomID
            let modelSelection = request.modelSelection
            let modelTarget = preparedModelTarget
            let totalWrites = imageFiles.count + 1
            let configureAction: (@MainActor @Sendable (AgentWorkflowInstance, AgentWorkflowWriteAuthorization) async throws -> Void)?
            if let selection = modelSelection {
                configureAction = { live, authorization in
                    do {
                        try await configureProvider(
                            live,
                            selection,
                            AgentWorkflowModelInput(
                                claim: claim,
                                authorization: authorization,
                                target: modelTarget
                            )
                        )
                    } catch let error as AgentWorkflowInspectionUnavailable {
                        throw AgentWorkflowRetryDeferredError(reason: error.localizedDescription)
                    }
                }
            } else {
                configureAction = nil
            }
            let authorizeAction: @Sendable () async throws -> AgentWorkflowWriteAuthorization = {
                try await checkOwner(instance.agentID)
                let stillAuthorized = await authCheck(caller, roomID)
                return try await storeRef.authorizeWrite(
                    runID: runID,
                    invocationID: invocationID,
                    coordinatorPairID: caller.pairID,
                    roomID: roomID,
                    allowedStatuses: [.writing],
                    numberOfWrites: totalWrites,
                    isStillAuthorized: stillAuthorized
                )
            }
            do {
                try await writeOnMainActor(
                    gate: gateRef,
                    instance: instance,
                    file: file,
                    images: imageFiles,
                    claim: claim,
                    deferTransientReadiness: true,
                    inspectProvider: inspectProvider,
                    submitProvider: submitProvider,
                    authorize: authorizeAction,
                    configure: configureAction
                )
                let updated = try await delegatedStore.markAwaitingAcceptance(invocationID: invocationID)
                return updated.snapshot
            } catch let error as AgentWorkflowRetryDeferredError {
                let updated = try await delegatedStore.markInputNotWritten(
                    invocationID: invocationID,
                    reason: error.reason,
                    retryDeferred: true,
                    retryDeferredReadiness: error.readiness
                )
                return updated.snapshot
            } catch let error as AgentWorkflowInputNotWritten {
                let updated = try await delegatedStore.markInputNotWritten(
                    invocationID: invocationID,
                    reason: error.reason,
                    retryDeferred: false
                )
                return updated.snapshot
            } catch {
                let updated = try await delegatedStore.markUncertain(
                    invocationID: invocationID,
                    reason: "Delegated terminal submission for run \(runID.uuidString) could not be confirmed: \(error.localizedDescription)"
                )
                return updated.snapshot
            }
        }
    }

    @MainActor
    private func writeOnMainActor(
        gate: AgentWorkflowInputGate,
        instance: AgentWorkflowInstance,
        file: URL,
        images: [URL],
        claim: AgentWorkflowInputGate.Claim,
        deferTransientReadiness: Bool,
        inspectProvider: @escaping InspectProvider,
        submitProvider: @escaping SubmitProvider,
        authorize: @escaping @Sendable () async throws -> AgentWorkflowWriteAuthorization,
        configure: (@MainActor @Sendable (AgentWorkflowInstance, AgentWorkflowWriteAuthorization) async throws -> Void)?
    ) async throws {
        let writer = AgentInputWriter(
            gate: gate,
            inspect: { target in
                do {
                    return try await inspectProvider(target)
                } catch let error as AgentWorkflowInspectionUnavailable {
                    if deferTransientReadiness {
                        throw AgentWorkflowRetryDeferredError(reason: error.localizedDescription)
                    }
                    throw AgentWorkflowInputNotWritten(reason: error.localizedDescription)
                }
            },
            submit: { live, inputFile, submittedImages, beforeWrite, imagesReady in
                try await submitProvider(live, inputFile, submittedImages, beforeWrite, imagesReady)
            }
        )
        try await writer.write(
            instance: instance,
            file: file,
            images: images,
            claim: claim,
            deferTransientReadiness: deferTransientReadiness,
            authorize: authorize,
            configure: configure
        )
    }

    private func sendFollowUpPrompt(
        roomID: UUID,
        runID: UUID,
        invocationID: UUID,
        caller: DelegatedWorkflowCaller,
        prompt: String,
        expectedWorkingDirectory: String? = nil,
        useFollowUpInspection: Bool
    ) async throws -> DelegatedWorkflowInvocation {
        guard
            let invocation = try await delegatedStore.invocation(id: invocationID),
            invocation.runID == runID,
            invocation.coordinatorPairID == caller.pairID,
            invocation.roomID == roomID else {
            throw AgentWorkflowError("Delegated workflow invocation not found.")
        }
        guard invocation.status == .running else {
            throw AgentWorkflowError("This delegated step is no longer running.")
        }
        let file = try await files.create(prompt)
        defer {
            Task { try? await files.remove(file) }
        }
        let claim = gate.claim(paneID: invocation.instance.paneID)
        let inspectProvider = useFollowUpInspection ? inspectForFollowUp : inspectInput
        let checkOwner = checkInputOwner
        let authCheck = isAuthorized
        let storeRef = delegatedStore
        var instance = invocation.instance
        if let expectedWorkingDirectory, !expectedWorkingDirectory.isEmpty {
            instance.workingDirectory = expectedWorkingDirectory
        }
        let targetInstance = instance
        try await writeOnMainActor(
            gate: gate,
            instance: targetInstance,
            file: file,
            images: [],
            claim: claim,
            deferTransientReadiness: false,
            inspectProvider: inspectProvider,
            submitProvider: submit,
            authorize: {
                try await checkOwner(targetInstance.agentID)
                let stillAuthorized = await authCheck(caller, roomID)
                return try await storeRef.authorizeWrite(
                    runID: runID,
                    invocationID: invocationID,
                    coordinatorPairID: caller.pairID,
                    roomID: roomID,
                    allowedStatuses: [.running],
                    numberOfWrites: 1,
                    isStillAuthorized: stillAuthorized
                )
            },
            configure: nil
        )
        return invocation
    }

    private func verifyReplyText(
        event: PluginWorkflowEvent,
        invocation: DelegatedWorkflowInvocation
    ) async -> String? {
        if let verifyReplyOverride {
            return await verifyReplyOverride(event, invocation)
        }
        // #4: Production transcript verification is strictly fail-closed — NEVER fall back
        // to raw unverified `event.text` when the transcript is missing, unreadable, or incomplete.
        guard let provider = await provider(invocation.instance.pluginID), !event.transcriptPath.isEmpty else {
            return nil
        }
        let prompt = invocation.stepTurn?.prompt ?? invocation.submissionText()
        let parser = provider.workflowTranscript(
            conversationID: invocation.instance.conversationID,
            nativeTurnID: event.nativeTurnID,
            prompt: prompt,
            candidate: event.text
        )
        guard let transcript = try? AgentWorkflowTranscriptFile(path: event.transcriptPath, parser: parser) else {
            return nil
        }
        for attempt in 0..<5 {
            if let poll = try? await transcript.poll(), let outcome = poll.outcome {
                switch outcome {
                case let .succeeded(answer):
                    return answer
                case .failed,
                     .interrupted:
                    return nil
                }
            }
            if attempt < 4 {
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        return nil
    }
}
