import CtrlxServerCore
import CtrlxNetworking
import Foundation

extension AgentWorkflowService {
    /// Called only by local operator UI or an authenticated paired Viewer. Agent
    /// sockets expose the separately authorized finish operation, not this API.
    package func handle(
        _ request: ManageAgentWorkflows,
        operatorName: String = "Host",
        delegatedCaller: DelegatedWorkflowCaller? = nil
    ) async throws -> AgentWorkflowResponse {
        guard request.version == AgentWorkflowWire.version else {
            throw AgentWorkflowError("Update CtrlX to use this workflow protocol version.")
        }
        if !request.operation.isFixedSizeRead {
            guard try JSONEncoder().encode(request).count <= request.maximumEncodedBytes else {
                throw AgentWorkflowError("The workflow request is too large.")
            }
        }
        let archive = try await snapshot()
        guard (request.expectedHostID == nil && !request.operation.isMutation) || request.expectedHostID == archive.hostID else {
            throw AgentWorkflowError("The Host identity changed. Reload workflows before making changes.")
        }
        var response = AgentWorkflowResponse(hostID: archive.hostID)
        response.supportsNotificationRead = true
        let supportsRoomWorkflows = request.roomWorkflowVersion == AgentWorkflowWire.roomWorkflowVersion
        let supportsEnhancements = request.workflowEnhancementsVersion == AgentWorkflowWire.enhancementsVersion
        let supportsAcceptance = request.workflowAcceptanceVersion == AgentWorkflowWire.acceptanceVersion
        switch request.operation {
        case let .roomCatalog(roomID):
            try Self.requireRoomWorkflowVersion(request)
            guard let roomCatalogProvider else {
                throw AgentWorkflowError("Room workflow catalog is unavailable on this Host.")
            }
            let catalog = try await roomCatalogProvider(roomID)
            let remoteGroups = Dictionary(grouping: catalog.instances.filter { $0.hostID != archive.hostID }, by: \.hostID)
            // Reconcile every connected authorized remote Host (including 0-instance Hosts)
            // scoped strictly to `roomID` so other Rooms on the same Host are never wiped (#9).
            let connectedRemoteHostIDs = Set(
                catalog.hosts
                    .filter { $0.hostID != archive.hostID && $0.isConnected && $0.isAuthorized }
                    .map(\.hostID)
            ).union(remoteGroups.keys)
            for remoteHostID in connectedRemoteHostIDs {
                _ = try? await store.reconcileRemote(
                    hostID: remoteHostID,
                    roomID: roomID,
                    instances: remoteGroups[remoteHostID] ?? []
                )
            }
            response.roomCatalog = catalog
        case let .remoteWorkflow(remoteRequest):
            try Self.requireRoomWorkflowVersion(request)
            guard let delegatedRuntime else {
                throw AgentWorkflowError("Cross-Host Room workflow delegation is unavailable on this Host.")
            }
            response.remoteWorkflow = try await delegatedRuntime.handle(remoteRequest, caller: delegatedCaller)
        case let .remoteLaunchModelCatalog(roomID, targetHostID, pluginID, providerID, refresh, workingDirectory):
            try Self.requireRoomWorkflowVersion(request)
            guard targetHostID != archive.hostID else {
                throw AgentWorkflowError("Use the local launch catalog for Coordinator Host models.")
            }
            let trimmedPlugin = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPlugin.isEmpty else {
                throw AgentWorkflowError("Choose an Agent engine before loading remote models.")
            }
            guard let remotePeerClient else {
                throw AgentWorkflowError("Cross-Host remote model lookup is unavailable on this Host.")
            }
            response.launchCatalog = try await remotePeerClient.launchModelCatalog(
                targetHostID,
                roomID,
                trimmedPlugin,
                providerID,
                refresh,
                workingDirectory
            )
        case let .remoteInstanceModels(roomID, targetHostID, instanceID, refresh, expectedConversationID):
            try Self.requireRoomWorkflowVersion(request)
            guard targetHostID != archive.hostID else {
                throw AgentWorkflowError("Use the local model catalog for Coordinator Host Agents.")
            }
            guard
                let instance = archive.remoteInstancesByHost?[targetHostID]?.first(where: { $0.id == instanceID }),
                instance.hostID == targetHostID else {
                throw AgentWorkflowError("This remote Agent is no longer available. Refresh the Agent list.")
            }
            if let expected = expectedConversationID?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty {
                guard instance.conversationID == expected else {
                    throw AgentWorkflowError("The Agent changed conversations. Refresh the Agent list before choosing a model.")
                }
            }
            if let verifyRoomMembership {
                try await verifyRoomMembership(
                    roomID,
                    [WorkspaceRoomMember(hostID: instance.hostID, paneID: instance.workspacePane.paneID)]
                )
            }
            guard let remotePeerClient else {
                throw AgentWorkflowError("Cross-Host remote model lookup is unavailable on this Host.")
            }
            response.modelSnapshot = try await remotePeerClient.instanceModels(targetHostID, roomID, instance, refresh)
        case let .models(instanceID, refresh):
            guard let instance = archive.instances.first(where: { $0.id == instanceID }) else {
                throw AgentWorkflowError("This Agent is no longer available. Refresh the Agent list.")
            }
            response.modelSnapshot = try await models(instance, refresh)
        case let .launchCatalog(pluginID, providerID, refresh, workingDirectory):
            response.launchCatalog = try await launchCatalog(pluginID, providerID, refresh, workingDirectory)
        case let .terminal(pane):
            let matches = archive.runs.reversed().filter { run in
                guard supportsRoomWorkflows || !run.isCrossHost else { return false }
                return run.instances.contains { $0.workspacePane.isSamePane(as: pane) }
            }
            if let run = matches.first(where: { !$0.status.isTerminal }) ?? matches.first {
                response.run = await runState(run, in: archive)
            }
        case let .catalog(offset):
            let instances = offset == 0 ? try await refreshInstancesCatalog() : archive.instances
            response.instances = try Self.page(instances, offset: offset)
        case let .definitions(offset):
            let allDefinitions = archive.allDefinitions
            let visibleDefinitions = allDefinitions.filter { definition in
                (supportsEnhancements || (!definition.isReadOnlyBuiltIn && !definition.usesEnhancementsFeature))
                    && (supportsAcceptance || !definition.usesAcceptanceFeature)
            }
            let total = visibleDefinitions.count
            guard (0...total).contains(offset) else { throw AgentWorkflowError("The workflow list changed. Reload it.") }
            let slice = visibleDefinitions
                .dropFirst(offset)
                .prefix(AgentWorkflowWire.maximumPageItems)
                .map { definition in
                    AgentWorkflowDefinitionSummary(definition.resolvingAgents(in: archive.instances), includingAgents: true)
                }
            response.definitions = try Self.pageSlice(slice, totalCount: total, offset: offset)
        case let .definition(id):
            guard let definition = archive.definition(id: id) else {
                throw AgentWorkflowError("This workflow configuration no longer exists.")
            }
            if definition.isReadOnlyBuiltIn || definition.usesEnhancementsFeature {
                try Self.requireEnhancementsVersion(request)
            }
            if definition.usesAcceptanceFeature {
                try Self.requireAcceptanceVersion(request)
            }
            response.definition = definition
        case let .save(definition, expectedRevision, clearWorkingDirectory):
            let existing = archive.definition(id: definition.id)
            if definition.hasCrossHostBindings {
                throw AgentWorkflowError("Workflow configurations do not belong to a Room and cannot save remote Host bindings. Choose a Room and remote Agents when starting a run.")
            }
            if
                definition.isReadOnlyBuiltIn
                    || definition.usesEnhancementsFeature
                    || existing?.isReadOnlyBuiltIn == true
                    || existing?.usesEnhancementsFeature == true {
                try Self.requireEnhancementsVersion(request)
            }
            if definition.usesAcceptanceFeature || existing?.usesAcceptanceFeature == true {
                try Self.requireAcceptanceVersion(request)
            }
            response.definition = try await save(definition, expectedRevision: expectedRevision, clearWorkingDirectory: clearWorkingDirectory)
        case let .deleteDefinition(id, expectedRevision):
            let existing = archive.definition(id: id)
            if existing?.isReadOnlyBuiltIn == true || existing?.usesEnhancementsFeature == true {
                try Self.requireEnhancementsVersion(request)
            }
            if existing?.usesAcceptanceFeature == true {
                try Self.requireAcceptanceVersion(request)
            }
            try await deleteDefinition(id: id, expectedRevision: expectedRevision)
        case let .start(definitionID, expectedRevision, requestID, authorizationExpiresAt, initialInput, roleBindings, roleLaunchSpecs, notifyOnAgentCompletion, additionalAttachmentIDs, allowDirectoryMismatch, confirmedDirectoryFingerprint, presetOptions, startRoomID):
            let existing = archive.definition(id: definitionID)
            let requestsCrossHost = roleBindings?.values.contains(where: { $0.hostID != store.hostID }) == true
                || roleLaunchSpecs?.values.contains(where: { ($0.hostID ?? store.hostID) != store.hostID }) == true
            if requestsCrossHost {
                try Self.requireRoomWorkflowVersion(request)
            }
            if
                existing?.isReadOnlyBuiltIn == true
                    || existing?.usesEnhancementsFeature == true
                    || presetOptions?.isEmpty == false
                    || roleLaunchSpecs?.values.contains(where: \.usesEnhancementsFeature) == true {
                try Self.requireEnhancementsVersion(request)
            }
            if existing?.usesAcceptanceFeature == true || presetOptions?.acceptance == true {
                try Self.requireAcceptanceVersion(request)
            }
            let run: AgentWorkflowRun
            do {
                run = try await start(
                    definitionID: definitionID,
                    expectedRevision: expectedRevision,
                    requestID: requestID,
                    authorizationExpiresAt: authorizationExpiresAt,
                    initialInput: initialInput,
                    roleBindings: roleBindings,
                    roleLaunchSpecs: roleLaunchSpecs,
                    notifyOnAgentCompletion: notifyOnAgentCompletion,
                    additionalAttachmentIDs: additionalAttachmentIDs,
                    allowDirectoryMismatch: allowDirectoryMismatch,
                    confirmedDirectoryFingerprint: confirmedDirectoryFingerprint,
                    presetOptions: presetOptions,
                    startRoomID: startRoomID
                )
            } catch let rejection as AgentWorkflowStartRejection {
                response.startRejection = rejection
                break
            }
            let current = try await snapshot()
            response.run = await runState(run, in: current)
        case let .runs(offset):
            let visibleRuns = supportsRoomWorkflows
                ? archive.runs
                : archive.runs.filter { !$0.isCrossHost }
            let total = visibleRuns.count
            guard (0...total).contains(offset) else { throw AgentWorkflowError("The workflow list changed. Reload it.") }
            let configuration = await retryConfiguration()
            let slice = visibleRuns.reversed()
                .dropFirst(offset)
                .prefix(AgentWorkflowWire.maximumPageItems)
                .map {
                    AgentWorkflowRunSummary(
                        $0,
                        includingAgents: true,
                        automaticRetry: retryStatus(for: $0, in: archive, configuration: configuration),
                        backgroundWaitingInvocationIDs: archive.backgroundWaitingInvocationIDs(in: $0)
                    )
                }
            response.runs = try Self.pageSlice(slice, totalCount: total, offset: offset)
        case let .run(id):
            let run = try Self.run(id, in: archive)
            if run.isCrossHost {
                try Self.requireRoomWorkflowVersion(request)
            }
            response.run = await runState(run, in: archive)
        case let .acknowledgeNotification(runID, eventID):
            if try Self.run(runID, in: archive).isCrossHost {
                try Self.requireRoomWorkflowVersion(request)
            }
            try await acknowledgeNotification(runID: runID, eventID: eventID)
            let current = try await snapshot()
            response.run = try await runState(Self.run(runID, in: current), in: current)
        case let .acknowledgeCompletedNotifications(upToSequence):
            response.acknowledgedNotificationCount = try await acknowledgeCompletedNotifications(
                upToSequence: upToSequence,
                includeRoomWorkflows: supportsRoomWorkflows
            )
        case let .runDefinition(id):
            let run = try Self.run(id, in: archive)
            if run.isCrossHost {
                try Self.requireRoomWorkflowVersion(request)
            }
            response.definition = run.definition
        case let .invocations(runID, offset):
            let run = try Self.run(runID, in: archive)
            if run.isCrossHost {
                try Self.requireRoomWorkflowVersion(request)
            }
            let total = run.invocations.count
            guard (0...total).contains(offset) else { throw AgentWorkflowError("The workflow list changed. Reload it.") }
            let backgroundWaiting = archive.backgroundWaitingInvocationIDs(in: run)
            let slice = run.invocations
                .dropFirst(offset)
                .prefix(AgentWorkflowWire.maximumPageItems)
                .map { AgentWorkflowInvocationSummary($0, waitingForBackgroundWork: backgroundWaiting.contains($0.id)) }
            response.invocations = try Self.pageSlice(slice, totalCount: total, offset: offset)
        case let .text(runID, invocationID, part, offset):
            let run = try Self.run(runID, in: archive)
            if run.isCrossHost {
                try Self.requireRoomWorkflowVersion(request)
            }
            guard let invocation = run.invocations.first(where: { $0.id == invocationID }) else {
                throw AgentWorkflowError("This workflow invocation no longer exists.")
            }
            let text: String
            switch part {
            case .input: text = invocation.delivery.input.text
            case .result:
                guard let result = invocation.result else { throw AgentWorkflowError("The Agent has not produced a verified result yet.") }
                text = result.text
            }
            response.text = try Self.textPage(text, offset: offset)
        case let .decideApproval(runID, invocationID, revision, approve):
            if archive.runs.first(where: { $0.id == runID })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            let run = try await decideApproval(runID: runID, invocationID: invocationID, expectedRevision: revision, approve: approve, operatorName: operatorName)
            response.run = try await runState(run, in: snapshot())
        case let .pause(id, revision):
            if archive.runs.first(where: { $0.id == id })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            let run = try await pause(runID: id, expectedRevision: revision)
            response.run = try await runState(run, in: snapshot())
        case let .remindStep(runID, invocationID, revision):
            if archive.runs.first(where: { $0.id == runID })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            let run = try await remindStep(runID: runID, invocationID: invocationID, expectedRevision: revision)
            response.run = try await runState(run, in: snapshot())
        case let .checkInStep(runID, invocationID, revision):
            if archive.runs.first(where: { $0.id == runID })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            let run = try await checkInStep(runID: runID, invocationID: invocationID, expectedRevision: revision)
            response.run = try await runState(run, in: snapshot())
        case let .backgroundResult(runID, invocationID, offset):
            if archive.runs.first(where: { $0.id == runID })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            guard let backgroundRecovery else { throw AgentWorkflowError("Background reply review is unavailable on this Host.") }
            _ = try await refreshInstancesCatalog()
            let proof = try await backgroundRecovery.backgroundResult(runID: runID, invocationID: invocationID)
            response.backgroundResult = proof.descriptor
            response.text = try Self.textPage(proof.text, offset: offset)
        case let .acceptBackgroundResult(runID, invocationID, revision, sha256, expectedTurnID, confirmedLiveProcess, confirmedLaterConversation, confirmedUnrequestedCompletion):
            if archive.runs.first(where: { $0.id == runID })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            guard let backgroundRecovery else { throw AgentWorkflowError("Background reply review is unavailable on this Host.") }
            _ = try await refreshInstancesCatalog()
            let run = try await backgroundRecovery.acceptBackgroundResult(
                runID: runID,
                invocationID: invocationID,
                expectedRevision: revision,
                sha256: sha256,
                expectedTurnID: expectedTurnID,
                confirmedLiveProcess: confirmedLiveProcess,
                confirmedLaterConversation: confirmedLaterConversation,
                confirmedUnrequestedCompletion: confirmedUnrequestedCompletion
            )
            response.run = try await runState(run, in: snapshot())
        case let .retryUncertainStep(runID, invocationID, revision):
            if archive.runs.first(where: { $0.id == runID })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            let run = try await retryUncertainStep(runID: runID, invocationID: invocationID, expectedRevision: revision)
            response.run = try await runState(run, in: snapshot())
        case let .latestReply(runID, invocationID, offset):
            if archive.runs.first(where: { $0.id == runID })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            guard let backgroundRecovery else { throw AgentWorkflowError("Latest reply review is unavailable on this Host.") }
            _ = try await refreshInstancesCatalog()
            let proof = try await backgroundRecovery.latestReply(runID: runID, invocationID: invocationID)
            response.latestReply = proof.descriptor
            response.text = try Self.textPage(proof.reply.text, offset: offset)
        case let .acceptLatestReply(runID, invocationID, revision, turnID, sha256, confirmedUnrequestedCompletion):
            if archive.runs.first(where: { $0.id == runID })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            guard let backgroundRecovery else { throw AgentWorkflowError("Latest reply review is unavailable on this Host.") }
            _ = try await refreshInstancesCatalog()
            let run = try await backgroundRecovery.acceptLatestReply(
                runID: runID,
                invocationID: invocationID,
                expectedRevision: revision,
                turnID: turnID,
                sha256: sha256,
                confirmedUnrequestedCompletion: confirmedUnrequestedCompletion
            )
            response.run = try await runState(run, in: snapshot())
        case let .resume(id, revision, roundLimit):
            if archive.runs.first(where: { $0.id == id })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            let run = try await resume(runID: id, expectedRevision: revision, roundLimit: roundLimit)
            response.run = try await runState(run, in: snapshot())
        case let .renewAndResume(id, revision, roundLimit, expiresAt):
            if archive.runs.first(where: { $0.id == id })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            let run = try await resume(runID: id, expectedRevision: revision, roundLimit: roundLimit, authorizationExpiresAt: expiresAt)
            response.run = try await runState(run, in: snapshot())
        case let .end(id, revision):
            if archive.runs.first(where: { $0.id == id })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            let run = try await end(runID: id, expectedRevision: revision)
            response.run = try await runState(run, in: snapshot())
        case let .deleteRun(id, revision):
            if archive.runs.first(where: { $0.id == id })?.isCrossHost == true {
                try Self.requireRoomWorkflowVersion(request)
            }
            try await deleteRun(id: id, expectedRevision: revision)
        case let .attachments(ids):
            response.attachments = try await attachments(ids)
            response.supportsAttachmentReading = true
        case let .attachmentChunk(id, offset):
            response.attachmentChunk = try await attachmentChunk(id: id, offset: offset)
        case let .uploadAttachment(operation):
            let uploaded = try await uploadAttachment(operation)
            response.uploadedOffset = uploaded.offset
            response.attachments = uploaded.attachment.map { [$0] }
        case let .discardAttachments(ids):
            try await discardAttachments(ids)
        case let .linkConversion(sourceID, outputs):
            response.attachments = try await linkConversion(sourceID: sourceID, outputs: outputs)
        }
        if let runID = response.run?.summary.id {
            let current = try await snapshot()
            response.run?.notification = current.notification(for: runID)
            if let run = current.runs.first(where: { $0.id == runID }), run.status == .paused, run.restartRecoveryPending != true {
                if let backgroundRecovery {
                    let backgroundStatuses = await backgroundRecovery.backgroundReplyStatuses(in: run, archive: current)
                    let verifiableBackgroundIDs = await backgroundRecovery.verifiableBackgroundResultInvocationIDs(
                        in: run, archive: current, statuses: backgroundStatuses
                    )
                    response.backgroundResultInvocationIDs = verifiableBackgroundIDs
                    let recoverable = backgroundRecovery.recoverableUncertainInvocationIDs(
                        in: run, archive: current, backgroundStatuses: backgroundStatuses
                    )
                    response.recoverableUncertainInvocationIDs = recoverable.isEmpty ? nil : recoverable
                    let latestReplies = await backgroundRecovery.latestReplyInvocationIDs(
                        in: run, archive: current, backgroundStatuses: backgroundStatuses
                    )
                    response.latestReplyInvocationIDs = latestReplies.isEmpty ? nil : latestReplies
                } else {
                    let recoverable: [UUID] = run.pendingApproval == nil ? run.invocations.compactMap { call -> UUID? in
                        let receipt = current.pendingReceipts?[call.id]
                        guard
                            call.round == run.round,
                            let node = run.definition.nodes.first(where: { $0.id == call.nodeID }),
                            node.kind == .agent,
                            !run.definition.requiresApproval(node.id),
                            run.invocations.last(where: { $0.nodeID == call.nodeID && $0.round == run.round })?.id == call.id,
                            call.status == .uncertain || (call.status == .running && call.interruptedTurnID != nil),
                            !current.hasUnresolvedBackgroundCompletion(for: call),
                            receipt?.continuationFailure == nil,
                            receipt?.continuations?.contains(where: { $0.isRetired != true }) != true,
                            !current.hasPendingFinalCompletion(for: call),
                            !current.hasActiveApproval(for: call, in: run) else { return nil }
                        return call.id
                    } : []
                    response.recoverableUncertainInvocationIDs = recoverable.isEmpty ? nil : recoverable
                }
            }
        }
        guard try JSONEncoder().encode(response).count <= AgentWorkflowWire.maximumEncodedBytes else {
            throw AgentWorkflowError("The workflow response is too large. Read its input or result separately.")
        }
        return response
    }

    private static func requireRoomWorkflowVersion(_ request: ManageAgentWorkflows) throws {
        guard request.roomWorkflowVersion == AgentWorkflowWire.roomWorkflowVersion else {
            throw AgentWorkflowError("Update CtrlX to create, edit, delete, or run cross-Host Room workflows.")
        }
    }

    private static func requireEnhancementsVersion(_ request: ManageAgentWorkflows) throws {
        guard request.workflowEnhancementsVersion == AgentWorkflowWire.enhancementsVersion else {
            throw AgentWorkflowError("Update CtrlX to use built-in preset configurations, auto-recycle, or Fork auto-create workflows.")
        }
    }

    private static func requireAcceptanceVersion(_ request: ManageAgentWorkflows) throws {
        guard request.workflowAcceptanceVersion == AgentWorkflowWire.acceptanceVersion else {
            throw AgentWorkflowError("Update CtrlX to use workflow acceptance testing (Design/Verify test cases and return-to-loop).")
        }
    }

    private func runState(_ run: AgentWorkflowRun, in archive: AgentWorkflowArchive) async -> AgentWorkflowRunState {
        let retry = run.status == .paused ? await retryStatus(for: run, in: archive, configuration: retryConfiguration()) : nil
        let isCrossHost = run.isCrossHost
        let hostNames = isCrossHost ? await hostDisplayNames() : [:]
        var state = AgentWorkflowRunState(
            run,
            currentInstances: isCrossHost ? archive.allInstances : archive.instances,
            automaticRetry: retry,
            backgroundWaitingInvocationIDs: archive.backgroundWaitingInvocationIDs(in: run)
        )
        state.hostNamesByHostID = hostNames.isEmpty ? nil : hostNames
        return state
    }

    private static func run(_ id: UUID, in archive: AgentWorkflowArchive) throws -> AgentWorkflowRun {
        guard let run = archive.runs.first(where: { $0.id == id }) else {
            throw AgentWorkflowError("This workflow run no longer exists.")
        }
        return run
    }

    private static func page<Item>(_ items: [Item], offset: Int) throws -> AgentWorkflowPage<Item> {
        guard (0...items.count).contains(offset) else { throw AgentWorkflowError("The workflow list changed. Reload it.") }
        let slice = Array(items.dropFirst(offset).prefix(AgentWorkflowWire.maximumPageItems))
        return try pageSlice(slice, totalCount: items.count, offset: offset)
    }

    private static func pageSlice<Item>(_ slice: [Item], totalCount: Int, offset: Int) throws -> AgentWorkflowPage<Item> {
        guard (0...totalCount).contains(offset) else { throw AgentWorkflowError("The workflow list changed. Reload it.") }
        let encoder = JSONEncoder()
        let budget = AgentWorkflowWire.maximumEncodedBytes / 2
        var selected: [Item] = []
        selected.reserveCapacity(slice.count)
        // Exact compact JSON array length: "[" + items joined by "," + "]".
        var encodedBytes = 2
        for item in slice {
            let itemBytes = try encoder.encode(item).count
            let nextBytes = encodedBytes + (selected.isEmpty ? 0 : 1) + itemBytes
            guard nextBytes <= budget else { break }
            selected.append(item)
            encodedBytes = nextBytes
        }
        guard !selected.isEmpty || offset == totalCount else { throw AgentWorkflowError("A workflow list entry is too large.") }
        let next = offset + selected.count
        return .init(items: selected, nextOffset: next < totalCount ? next : nil)
    }

    private static func textPage(_ text: String, offset: Int) throws -> AgentWorkflowTextPage {
        let bytes = Array(text.utf8)
        guard (0...bytes.count).contains(offset), offset == bytes.count || bytes[offset] & 0xC0 != 0x80 else {
            throw AgentWorkflowError("Invalid workflow text offset.")
        }
        var end = min(bytes.count, offset + AgentWorkflowWire.textPageBytes)
        while end < bytes.count, bytes[end] & 0xC0 == 0x80 {
            end -= 1
        }
        guard let page = String(bytes: bytes[offset..<end], encoding: .utf8) else {
            throw AgentWorkflowError("The workflow text is not valid UTF-8.")
        }
        return .init(text: page, nextOffset: end < bytes.count ? end : nil, totalBytes: bytes.count)
    }
}
