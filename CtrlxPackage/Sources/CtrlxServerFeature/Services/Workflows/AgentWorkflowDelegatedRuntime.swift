import CryptoKit
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Verified E2EE caller identity extracted from the active `ConnectedViewer`
/// transport for cross-Host Project Workflow delegation checks.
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

/// Participant-Host actor executing delegated cross-Host Project Workflow operations
/// after enforcing key-bound per-Viewer/per-Project authorization (`#1`) and sharing
/// local occupancy, input gate, writer, and native transcript verification (`#2`).
actor AgentWorkflowDelegatedRuntime {
    typealias AuthorizationCheck = @Sendable (_ caller: DelegatedWorkflowCaller, _ projectID: UUID) async -> Bool
    typealias ProjectMembershipProvider = @Sendable (_ projectID: UUID) async throws -> Set<AgentID>
    typealias BindProvisionedMemberProvider = @Sendable (_ projectID: UUID, _ instance: AgentWorkflowInstance) async throws -> Void
    typealias LocalOccupancyProvider = @Sendable () async throws -> Set<AgentID>
    typealias CatalogProvider = @Sendable () async throws -> [AgentWorkflowInstance]
    typealias LaunchCatalogProvider = @Sendable (
        _ pluginID: String?,
        _ providerID: String?,
        _ workingDirectory: String?,
        _ refresh: Bool
    ) async throws -> AgentWorkflowLaunchCatalog
    typealias InspectProvider = @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    typealias LoadModelsProvider = @Sendable (AgentWorkflowInstance, Bool) async throws -> AgentModelSnapshot
    typealias ConfigureModelProvider = @Sendable (
        AgentWorkflowInstance,
        AgentModelSelection,
        AgentWorkflowModelInput
    ) async throws -> Void
    typealias SubmitProvider = @MainActor @Sendable (
        AgentWorkflowInstance,
        URL,
        [URL],
        @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void,
        @escaping @MainActor @Sendable ([Int]) async throws -> Void
    ) async throws -> Void
    typealias ProvisionRoleProvider = @Sendable (
        RemoteWorkflowProvisionRequest,
        AgentWorkflowWriteAuthorization,
        @escaping @Sendable () async throws -> Void
    ) async throws -> AgentWorkflowProvisionedResult
    typealias ProviderLookup = @Sendable (String) async -> (any AgentWorkflowProviding)?
    typealias ReplyVerifierOverride = @Sendable (PluginWorkflowEvent, DelegatedWorkflowInvocation) async -> String?

    let delegatedStore: AgentWorkflowDelegatedStore
    private let gate: AgentWorkflowInputGate
    private let files: AgentInputFiles
    private let attachmentsRoot: URL
    private let isAuthorized: AuthorizationCheck
    private let projectMembers: ProjectMembershipProvider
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
    private let provider: ProviderLookup
    private let verifyReplyOverride: ReplyVerifierOverride?
    private let homeDirectory: @Sendable () -> String?
    private let now: @Sendable () -> Date

    init(
        delegatedStore: AgentWorkflowDelegatedStore,
        gate: AgentWorkflowInputGate,
        temporaryDirectory: URL,
        isAuthorized: @escaping AuthorizationCheck,
        projectMembers: @escaping ProjectMembershipProvider = { _ in
            throw AgentWorkflowError("Project membership verification is unavailable on this Participant Host.")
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
        provisionRole: @escaping ProvisionRoleProvider = { _, _, _ in
            throw AgentWorkflowError("Runtime Agent auto-creation is unavailable on this Participant Host.")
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
        self.projectMembers = projectMembers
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
        self.provider = provider
        self.verifyReplyOverride = verifyReplyOverride
        self.homeDirectory = homeDirectory
        self.now = now
        let root = attachmentsRoot
        Task { await delegatedStore.setAttachmentsRoot(root) }
    }

    func handle(_ request: RemoteWorkflowRequest, caller: DelegatedWorkflowCaller?) async throws -> RemoteWorkflowResponse {
        guard let caller, !caller.pairID.isEmpty, !caller.publicKey.isEmpty, !caller.keyID.isEmpty else {
            throw AgentWorkflowError("Cross-Host workflow delegation requires an authenticated paired connection.")
        }
        await delegatedStore.setAttachmentsRoot(attachmentsRoot)
        switch request {
        case let .catalog(projectID, runID):
            try await requireAuthorization(caller: caller, projectID: projectID)
            if let runID {
                // #1/#9: Already-started Run inspection uses the snapshotted reserved Agents for
                // `(caller.pairID, projectID, runID)` so moving a member mid-run never stalls an
                // in-flight Run, while never exposing arbitrary Agents outside that Run.
                let reserved = try await delegatedStore.reservedAgentIDs(
                    runID: runID,
                    coordinatorPairID: caller.pairID,
                    projectID: projectID
                ) ?? []
                let instances = reserved.isEmpty
                    ? []
                    : try await refreshCatalog().filter { reserved.contains($0.agentID) }
                try await requireAuthorization(caller: caller, projectID: projectID)
                return RemoteWorkflowResponse(
                    instances: instances,
                    homeDirectory: homeDirectory(),
                    supportsRemoteModels: true
                )
            }
            let allowedMembers = try await projectMembers(projectID)
            let instances = try await refreshCatalog().filter { allowedMembers.contains($0.agentID) }
            let launch = try? await launchCatalog(nil, nil, nil, false)
            let currentAllowedMembers = try await projectMembers(projectID)
            let authorizedInstances = instances.filter { currentAllowedMembers.contains($0.agentID) }
            try await requireAuthorization(caller: caller, projectID: projectID)
            return RemoteWorkflowResponse(
                instances: authorizedInstances,
                homeDirectory: homeDirectory(),
                launchCatalog: launch,
                supportsRemoteModels: true
            )

        case let .reserve(projectID, runID, agentIDs, authorizationExpiresAt):
            let authEpoch = await delegatedStore.revocationEpoch(for: caller.pairID)
            try await requireAuthorization(caller: caller, projectID: projectID)
            guard agentIDs.allSatisfy({ $0.hostID == delegatedStore.hostID }) else {
                throw AgentWorkflowStartRejection("All reserved Agents must belong to this Participant Host.")
            }
            let isExistingRunRenewal = (try? await delegatedStore.hasReservation(
                runID: runID,
                coordinatorPairID: caller.pairID,
                projectID: projectID
            )) == true
            if !isExistingRunRenewal {
                let allowedMembers = try await projectMembers(projectID)
                guard agentIDs.allSatisfy({ allowedMembers.contains($0) }) else {
                    throw AgentWorkflowStartRejection("One or more requested Agents do not belong to the authorized Project.")
                }
            }
            let localOccupied = try await localOccupiedAgents()
            for agentID in agentIDs {
                try await checkInputOwner(agentID)
            }
            let stillAuthorized = await isAuthorized(caller, projectID)
            _ = try await delegatedStore.reserve(
                runID: runID,
                coordinatorPairID: caller.pairID,
                projectID: projectID,
                agentIDs: agentIDs,
                authorizationExpiresAt: authorizationExpiresAt,
                localOccupiedAgents: localOccupied,
                isStillAuthorized: stillAuthorized,
                expectedRevocationEpoch: authEpoch
            )
            return RemoteWorkflowResponse(reserved: true)

        case let .releaseReservation(runID):
            try await delegatedStore.releaseReservation(runID: runID, coordinatorPairID: caller.pairID)
            return RemoteWorkflowResponse(reserved: false)

        case let .stageAttachmentChunk(chunk):
            try await requireAuthorization(caller: caller, projectID: chunk.projectID)
            let complete = try await stageAttachmentChunk(chunk, caller: caller)
            return RemoteWorkflowResponse(stagedAttachmentComplete: complete)

        case let .dispatchInvocation(dispatch):
            try await requireAuthorization(caller: caller, projectID: dispatch.projectID)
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

        case let .controlInvocation(projectID, runID, invocationID, action):
            try await requireAuthorization(caller: caller, projectID: projectID)
            switch action {
            case .cancel:
                let updated = try await delegatedStore.cancelInvocation(
                    runID: runID,
                    invocationID: invocationID,
                    coordinatorPairID: caller.pairID,
                    projectID: projectID
                )
                return RemoteWorkflowResponse(invocation: updated.snapshot)
            case let .remindStep(prompt):
                let updated = try await sendFollowUpPrompt(
                    projectID: projectID,
                    runID: runID,
                    invocationID: invocationID,
                    caller: caller,
                    prompt: prompt,
                    useFollowUpInspection: false
                )
                return RemoteWorkflowResponse(invocation: updated.snapshot)
            case let .checkIn(prompt):
                let updated = try await sendFollowUpPrompt(
                    projectID: projectID,
                    runID: runID,
                    invocationID: invocationID,
                    caller: caller,
                    prompt: prompt,
                    useFollowUpInspection: true
                )
                return RemoteWorkflowResponse(invocation: updated.snapshot)
            }

        case let .provisionRole(provision):
            let authEpoch = await delegatedStore.revocationEpoch(for: caller.pairID)
            try await requireAuthorization(caller: caller, projectID: provision.projectID)
            _ = try await projectMembers(provision.projectID)
            let expiresAt = provision.authorizationExpiresAt ?? now().addingTimeInterval(3_600)
            // #2: Acquire a tracked, revocable provisioning permit so revoking delegation or
            // ending the Run immediately aborts launch & folder-trust before starting an Agent.
            let trustAuth = try await delegatedStore.authorizeProvisioning(
                runID: provision.runID,
                coordinatorPairID: caller.pairID,
                projectID: provision.projectID,
                expiresAt: expiresAt,
                isStillAuthorized: await isAuthorized(caller, provision.projectID),
                expectedRevocationEpoch: authEpoch
            )
            let authCheck = isAuthorized
            let storeRef = delegatedStore
            let verifyBeforeLaunch: @Sendable () async throws -> Void = {
                let stillAuth = await authCheck(caller, provision.projectID)
                let active = await storeRef.isProvisioningActive(
                    runID: provision.runID,
                    coordinatorPairID: caller.pairID,
                    projectID: provision.projectID,
                    permit: trustAuth,
                    isStillAuthorized: stillAuth
                )
                guard active else {
                    throw AgentWorkflowError("Cross-Host Project Workflow delegation authorization was revoked or the run ended before launch.")
                }
            }
            let result: AgentWorkflowProvisionedResult
            do {
                try await verifyBeforeLaunch()
                result = try await provisionRole(provision, trustAuth, verifyBeforeLaunch)
                try await verifyBeforeLaunch()
            } catch {
                await delegatedStore.finishProvisioning(runID: provision.runID, permit: trustAuth)
                throw error
            }
            await delegatedStore.finishProvisioning(runID: provision.runID, permit: trustAuth)
            // #6b: Bind the newly created Agent into the target Project BEFORE reserving it for
            // execution so a bind failure pauses the Run rather than executing an unbound Agent.
            try await bindProvisionedMember(provision.projectID, result.instance)
            try await delegatedStore.addReservedAgent(
                result.instance.agentID,
                runID: provision.runID,
                coordinatorPairID: caller.pairID,
                projectID: provision.projectID,
                authorizationExpiresAt: expiresAt,
                isStillAuthorized: await isAuthorized(caller, provision.projectID),
                expectedRevocationEpoch: authEpoch
            )
            return RemoteWorkflowResponse(
                provisionedInstance: result.instance,
                launchedModelSelection: result.launchedModelSelection
            )

        case let .verifyCandidate(projectID, directory, manifestText):
            try await requireAuthorization(caller: caller, projectID: projectID)
            let catalog = (try? await refreshCatalog()) ?? []
            let allowedDir = try await delegatedStore.isAuthorizedCandidateDirectory(
                directory,
                coordinatorPairID: caller.pairID,
                projectID: projectID,
                catalogInstances: catalog
            )
            guard allowedDir else {
                throw AgentWorkflowError("Candidate verification directory does not match an active reserved Agent in this Project.")
            }
            let candidate = try AgentWorkflowCandidate.parse(from: manifestText)
            try await candidate.verify(in: directory)
            return RemoteWorkflowResponse(verifiedCandidate: true)

        case let .launchModelCatalog(projectID, pluginID, providerID, refresh, workingDirectory):
            try await requireAuthorization(caller: caller, projectID: projectID)
            _ = try await projectMembers(projectID)
            let trimmedPlugin = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPlugin.isEmpty else {
                throw AgentWorkflowError("Choose an Agent engine before loading remote models.")
            }
            let catalog = try await launchCatalog(trimmedPlugin, providerID, workingDirectory, refresh)
            _ = try await projectMembers(projectID)
            try await requireAuthorization(caller: caller, projectID: projectID)
            return RemoteWorkflowResponse(launchCatalog: catalog, supportsRemoteModels: true)

        case let .instanceModels(projectID, instance, refresh):
            try await requireAuthorization(caller: caller, projectID: projectID)
            guard instance.hostID == delegatedStore.hostID else {
                throw AgentWorkflowError("The requested Agent does not belong to this Participant Host.")
            }
            let allowedMembers = try await projectMembers(projectID)
            guard allowedMembers.contains(instance.agentID) else {
                throw AgentWorkflowError("This Agent no longer belongs to the authorized Project.")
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
            let postAllowedMembers = try await projectMembers(projectID)
            guard postAllowedMembers.contains(instance.agentID) else {
                throw AgentWorkflowError("This Agent no longer belongs to the authorized Project.")
            }
            try await requireAuthorization(caller: caller, projectID: projectID)
            return RemoteWorkflowResponse(modelSnapshot: snapshot, supportsRemoteModels: true)
        }
    }

    /// Processes native plugin events from local Agents on this Participant Host.
    /// Returns `true` when the event matched an active delegated invocation.
    @discardableResult
    func receivePluginEvent(_ event: PluginEvent, peer: PluginIngressPeer) async -> Bool {
        guard
            let invocation = try? await delegatedStore.matchingActiveInvocation(
                pluginID: event.pluginID,
                paneID: event.tmuxPane,
                sessionID: event.sessionID,
                peer: peer
            ) else {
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
            _ = try? await delegatedStore.accept(
                invocationID: invocation.invocationID,
                turnID: turnID,
                transcriptPath: transcriptPath,
                conversationID: event.sessionID,
                prompt: prompt
            )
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

    private func requireAuthorization(caller: DelegatedWorkflowCaller, projectID: UUID) async throws {
        guard await isAuthorized(caller, projectID) else {
            throw AgentWorkflowError("Cross-Host Project Workflow delegation is not authorized on this Participant Host for this Coordinator or Project. Enable delegation in Settings → Remote Access on the Participant Host.")
        }
    }

    private func stageAttachmentChunk(
        _ chunk: RemoteWorkflowAttachmentChunkRequest,
        caller: DelegatedWorkflowCaller
    ) async throws -> Bool {
        let reserved = try await delegatedStore.hasActiveReservation(
            runID: chunk.runID,
            coordinatorPairID: caller.pairID,
            projectID: chunk.projectID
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
                        retryDeferred: true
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
            let projectID = delegated.projectID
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
                let stillAuthorized = await authCheck(caller, projectID)
                return try await storeRef.authorizeWrite(
                    runID: runID,
                    invocationID: invocationID,
                    coordinatorPairID: caller.pairID,
                    projectID: projectID,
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
                    retryDeferred: true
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
                    throw AgentWorkflowRetryDeferredError(reason: error.localizedDescription)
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
            authorize: authorize,
            configure: configure
        )
    }

    private func sendFollowUpPrompt(
        projectID: UUID,
        runID: UUID,
        invocationID: UUID,
        caller: DelegatedWorkflowCaller,
        prompt: String,
        useFollowUpInspection: Bool
    ) async throws -> DelegatedWorkflowInvocation {
        guard
            let invocation = try await delegatedStore.invocation(id: invocationID),
            invocation.runID == runID,
            invocation.coordinatorPairID == caller.pairID,
            invocation.projectID == projectID else {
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
        let instance = invocation.instance
        try await writeOnMainActor(
            gate: gate,
            instance: instance,
            file: file,
            images: [],
            claim: claim,
            inspectProvider: inspectProvider,
            submitProvider: submit,
            authorize: {
                try await checkOwner(instance.agentID)
                let stillAuthorized = await authCheck(caller, projectID)
                return try await storeRef.authorizeWrite(
                    runID: runID,
                    invocationID: invocationID,
                    coordinatorPairID: caller.pairID,
                    projectID: projectID,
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
