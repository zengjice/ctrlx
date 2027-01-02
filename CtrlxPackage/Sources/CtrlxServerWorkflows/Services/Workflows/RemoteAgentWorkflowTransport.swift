import CtrlxServerCore
import CtrlxNetworking
import Foundation

/// Transport abstraction connecting a Coordinator Host to paired Participant Hosts
/// over encrypted `.manageAgentWorkflows(.remoteWorkflow(...))` commands in production,
/// or directly in-memory during multi-Host unit tests.
package struct RemoteWorkflowPeerClient: Sendable {
    package var catalog: @Sendable (_ hostID: UUID, _ roomID: UUID, _ runID: UUID?) async throws -> RemoteWorkflowResponse
    package var reserve: @Sendable (_ hostID: UUID, _ roomID: UUID, _ runID: UUID, _ agentIDs: [AgentID], _ authorizationExpiresAt: Date) async throws -> Void
    package var releaseReservation: @Sendable (_ hostID: UUID, _ runID: UUID) async throws -> Void
    package var stageAttachmentChunk: @Sendable (_ hostID: UUID, _ request: RemoteWorkflowAttachmentChunkRequest) async throws -> Bool = { _, _ in true }
    package var dispatchInvocation: @Sendable (_ hostID: UUID, _ request: RemoteWorkflowDispatchRequest) async throws -> RemoteWorkflowInvocationSnapshot
    package var invocationStatus: @Sendable (_ hostID: UUID, _ runID: UUID, _ invocationID: UUID) async throws -> RemoteWorkflowInvocationSnapshot
    package var invocationResultText: @Sendable (_ hostID: UUID, _ runID: UUID, _ invocationID: UUID, _ offset: Int) async throws -> AgentWorkflowTextPage
    package var controlInvocation: @Sendable (_ hostID: UUID, _ roomID: UUID, _ runID: UUID, _ invocationID: UUID, _ action: RemoteWorkflowControlAction) async throws -> RemoteWorkflowInvocationSnapshot
    package var provisionRole: @Sendable (_ hostID: UUID, _ request: RemoteWorkflowProvisionRequest) async throws -> AgentWorkflowProvisionedResult
    package var recycleProvisionedRole: @Sendable (_ hostID: UUID, _ request: RemoteWorkflowRecycleRequest) async throws -> RemoteWorkflowRecycleOutcome = { _, _ in
        .skipped(reason: "Remote auto-recycle is unavailable on this Participant Host.")
    }
    package var verifyCandidate: @Sendable (_ hostID: UUID, _ roomID: UUID, _ directory: String, _ manifestText: String) async throws -> Void
    package var launchModelCatalog: @Sendable (
        _ hostID: UUID,
        _ roomID: UUID,
        _ pluginID: String,
        _ providerID: String?,
        _ refresh: Bool,
        _ workingDirectory: String?
    ) async throws -> AgentWorkflowLaunchCatalog = { _, _, _, _, _, _ in
        throw AgentWorkflowError("Remote model catalog lookup is unavailable on this Participant Host.")
    }
    package var instanceModels: @Sendable (
        _ hostID: UUID,
        _ roomID: UUID,
        _ instance: AgentWorkflowInstance,
        _ refresh: Bool
    ) async throws -> AgentModelSnapshot = { _, _, _, _ in
        throw AgentWorkflowError("Remote Agent model lookup is unavailable on this Participant Host.")
    }
    package var validateAcceptanceSupport: @Sendable (_ hostID: UUID) async throws -> Void = { _ in }

    package init(
        catalog: @escaping @Sendable (_ hostID: UUID, _ roomID: UUID, _ runID: UUID?) async throws -> RemoteWorkflowResponse,
        reserve: @escaping @Sendable (_ hostID: UUID, _ roomID: UUID, _ runID: UUID, _ agentIDs: [AgentID], _ authorizationExpiresAt: Date) async throws -> Void,
        releaseReservation: @escaping @Sendable (_ hostID: UUID, _ runID: UUID) async throws -> Void,
        stageAttachmentChunk: @escaping @Sendable (_ hostID: UUID, _ request: RemoteWorkflowAttachmentChunkRequest) async throws -> Bool = { _, _ in true },
        dispatchInvocation: @escaping @Sendable (_ hostID: UUID, _ request: RemoteWorkflowDispatchRequest) async throws -> RemoteWorkflowInvocationSnapshot,
        invocationStatus: @escaping @Sendable (_ hostID: UUID, _ runID: UUID, _ invocationID: UUID) async throws -> RemoteWorkflowInvocationSnapshot,
        invocationResultText: @escaping @Sendable (_ hostID: UUID, _ runID: UUID, _ invocationID: UUID, _ offset: Int) async throws -> AgentWorkflowTextPage,
        controlInvocation: @escaping @Sendable (_ hostID: UUID, _ roomID: UUID, _ runID: UUID, _ invocationID: UUID, _ action: RemoteWorkflowControlAction) async throws -> RemoteWorkflowInvocationSnapshot,
        provisionRole: @escaping @Sendable (_ hostID: UUID, _ request: RemoteWorkflowProvisionRequest) async throws -> AgentWorkflowProvisionedResult,
        recycleProvisionedRole: @escaping @Sendable (_ hostID: UUID, _ request: RemoteWorkflowRecycleRequest) async throws -> RemoteWorkflowRecycleOutcome = { _, _ in
            .skipped(reason: "Remote auto-recycle is unavailable on this Participant Host.")
        },
        verifyCandidate: @escaping @Sendable (_ hostID: UUID, _ roomID: UUID, _ directory: String, _ manifestText: String) async throws -> Void,
        launchModelCatalog: @escaping @Sendable (
            _ hostID: UUID,
            _ roomID: UUID,
            _ pluginID: String,
            _ providerID: String?,
            _ refresh: Bool,
            _ workingDirectory: String?
        ) async throws -> AgentWorkflowLaunchCatalog = { _, _, _, _, _, _ in
            throw AgentWorkflowError("Remote model catalog lookup is unavailable on this Participant Host.")
        },
        instanceModels: @escaping @Sendable (
            _ hostID: UUID,
            _ roomID: UUID,
            _ instance: AgentWorkflowInstance,
            _ refresh: Bool
        ) async throws -> AgentModelSnapshot = { _, _, _, _ in
            throw AgentWorkflowError("Remote Agent model lookup is unavailable on this Participant Host.")
        },
        validateAcceptanceSupport: @escaping @Sendable (_ hostID: UUID) async throws -> Void = { _ in }
    ) {
        self.catalog = catalog
        self.reserve = reserve
        self.releaseReservation = releaseReservation
        self.stageAttachmentChunk = stageAttachmentChunk
        self.dispatchInvocation = dispatchInvocation
        self.invocationStatus = invocationStatus
        self.invocationResultText = invocationResultText
        self.controlInvocation = controlInvocation
        self.provisionRole = provisionRole
        self.recycleProvisionedRole = recycleProvisionedRole
        self.verifyCandidate = verifyCandidate
        self.launchModelCatalog = launchModelCatalog
        self.instanceModels = instanceModels
        self.validateAcceptanceSupport = validateAcceptanceSupport
    }

    /// Reads the complete paged result text for a succeeded remote delegated invocation.
    package func fetchFullResultText(hostID: UUID, runID: UUID, invocationID: UUID) async throws -> String {
        var offset = 0
        var chunks: [String] = []
        while true {
            let page = try await invocationResultText(hostID, runID, invocationID, offset)
            chunks.append(page.text)
            guard let next = page.nextOffset else { break }
            guard next > offset else {
                throw AgentWorkflowError("Invalid remote workflow text pagination offset.")
            }
            offset = next
        }
        return chunks.joined()
    }
}

/// Composes the local Host's `AgentWorkflowTransport` with `RemoteWorkflowPeerClient`
/// so local Agents continue using the exact local terminal queue while remote Participant
/// Host Agents dispatch through delegated E2EE RPCs without ever blindingly resending on
/// transport uncertainty.
package enum RemoteAgentWorkflowTransport {
    /// Decodes a `RemoteWorkflowRequest.controlInvocation` response on Coordinator Host,
    /// reconstructing confirmed pre-commit rejections (`AgentWorkflowInputNotWritten`) while
    /// keeping missing snapshots or transport errors fail-closed without blind rollback.
    package static func decodeControlInvocationResponse(
        _ response: RemoteWorkflowResponse
    ) throws -> RemoteWorkflowInvocationSnapshot {
        if let reason = response.inputNotWrittenReason {
            throw AgentWorkflowInputNotWritten(reason: reason)
        }
        guard let snapshot = response.invocation else {
            throw AgentWorkflowError("Participant Host did not return a control snapshot.")
        }
        return snapshot
    }

    package static func compose(
        localHostID: UUID,
        store: AgentWorkflowStore,
        local: AgentWorkflowTransport,
        remote: RemoteWorkflowPeerClient,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> AgentWorkflowTransport {
        AgentWorkflowTransport(
            inspect: { instance in
                if instance.hostID == localHostID {
                    return try await local.inspect(instance)
                }
                let archive = try await store.snapshot()
                guard
                    let run = archive.runs.first(where: {
                        !$0.status.isTerminal && $0.instances.contains { $0.agentID == instance.agentID }
                    }),
                    let roomID = run.effectiveRoomID else {
                    throw AgentWorkflowInspectionUnavailable()
                }
                let response: RemoteWorkflowResponse
                do {
                    // Use run-scoped catalog lookup so moving a member mid-run never stalls
                    // an already-started Run waiting to dispatch to that snapshotted Agent.
                    response = try await remote.catalog(instance.hostID, roomID, run.id)
                } catch {
                    throw AgentWorkflowInspectionUnavailable()
                }
                let instances = response.instances ?? []
                let scopedIDs = Set(run.instances.filter { $0.hostID == instance.hostID }.map(\.agentID))
                _ = try? await store.reconcileRemote(
                    hostID: instance.hostID,
                    roomID: roomID,
                    instances: instances,
                    scopedAgentIDs: scopedIDs
                )
                guard let live = instances.first(where: { $0.matchesBinding(instance) || ($0.agentID == instance.agentID && $0.pluginID == instance.pluginID) }) else {
                    throw AgentWorkflowError("The remote Agent '\(instance.displayName)' is no longer available on its Host.")
                }
                return live
            },
            prepare: { invocation, instance in
                if instance.hostID == localHostID {
                    try await local.prepare(invocation, instance)
                    return
                }
                let archive = try await store.snapshot()
                guard
                    let run = archive.runs.first(where: { $0.id == invocation.delivery.runID }),
                    run.effectiveRoomID != nil else {
                    throw AgentWorkflowError("Cross-Host workflow dispatch requires a Room-bound workflow.")
                }
                guard run.definition.nodes.contains(where: { $0.id == invocation.nodeID }) else {
                    throw AgentWorkflowError("The workflow step could not be found.")
                }
            },
            write: { invocation, instance in
                if instance.hostID == localHostID {
                    try await local.write(invocation, instance)
                    return
                }
                try await dispatchRemote(invocation: invocation, instance: instance, store: store, remote: remote, beforeSubmit: nil, now: now)
            },
            writeWithDeadlineCheck: { invocation, instance, beforeSubmit in
                if instance.hostID == localHostID {
                    try await local.deliver(invocation, instance: instance, beforeSubmit: beforeSubmit)
                    return
                }
                try await dispatchRemote(invocation: invocation, instance: instance, store: store, remote: remote, beforeSubmit: beforeSubmit, now: now)
            },
            discard: { invocationID in
                await local.discard(invocationID)
            }
        )
    }

    private static func dispatchRemote(
        invocation: AgentWorkflowInvocation,
        instance: AgentWorkflowInstance,
        store: AgentWorkflowStore,
        remote: RemoteWorkflowPeerClient,
        beforeSubmit: AgentWorkflowTransport.DeadlineCheck?,
        now: @escaping @Sendable () -> Date
    ) async throws {
        do {
            try beforeSubmit?()
        } catch {
            throw AgentWorkflowInputNotWritten(reason: error.localizedDescription)
        }
        let archive = try await store.snapshot()
        guard
            let run = archive.runs.first(where: { $0.id == invocation.delivery.runID }),
            let roomID = run.effectiveRoomID,
            let node = run.definition.nodes.first(where: { $0.id == invocation.nodeID }) else {
            throw AgentWorkflowInputNotWritten(reason: "The cross-Host workflow run or step no longer exists.")
        }
        let expectedControlRevision = run.controlRevision
        let verifyStillActiveBeforeSend: @Sendable () async throws -> Void = {
            if Task.isCancelled {
                throw AgentWorkflowInputNotWritten(reason: "Remote workflow submission was cancelled before sending.")
            }
            do {
                try beforeSubmit?()
            } catch {
                throw AgentWorkflowInputNotWritten(reason: error.localizedDescription)
            }
            let freshArchive = try await store.snapshot()
            guard
                let freshRun = freshArchive.runs.first(where: { $0.id == run.id }),
                [.running, .finishing].contains(freshRun.status),
                freshRun.controlRevision == expectedControlRevision,
                freshRun.authorizationExpiresAt > now(),
                freshRun.invocations.first(where: { $0.id == invocation.id })?.status == .writing else {
                throw AgentWorkflowInputNotWritten(
                    reason: "The workflow was paused, ended, or expired before remote submission. Nothing was sent."
                )
            }
        }
        try await verifyStillActiveBeforeSend()
        let modelSelection = try? await store.modelSelection(for: invocation)
        // #7: Transfer & stage step attachments onto the Participant Host in 64 KiB chunks BEFORE
        // dispatching so native images and `ctrlx workflow attachments` work across Hosts.
        var stagedAttachmentIDs: [UUID] = []
        if !invocation.delivery.input.attachmentIDs.isEmpty {
            do {
                let attachmentFiles = try await store.invocationAttachments(
                    invocation,
                    instance: instance,
                    status: .writing,
                    now: now()
                )
                for file in attachmentFiles {
                    let rawData = try Data(contentsOf: file.url)
                    let total = rawData.count
                    guard total > 0 else {
                        throw AgentWorkflowInputNotWritten(reason: "Workflow attachment '\(file.attachment.name)' is empty.")
                    }
                    let chunkSize = AgentWorkflowWire.attachmentChunkBytes
                    var offset = 0
                    while offset < total {
                        try await verifyStillActiveBeforeSend()
                        let end = min(total, offset + chunkSize)
                        let chunk = rawData.subdata(in: offset..<end)
                        let isLast = end == total
                        _ = try await remote.stageAttachmentChunk(
                            instance.hostID,
                            RemoteWorkflowAttachmentChunkRequest(
                                roomID: roomID,
                                runID: run.id,
                                invocationID: invocation.id,
                                attachment: file.attachment,
                                offset: offset,
                                data: chunk,
                                isLast: isLast
                            )
                        )
                        offset = end
                    }
                    stagedAttachmentIDs.append(file.attachment.id)
                }
            } catch let error as AgentWorkflowInputNotWritten {
                throw error
            } catch {
                throw AgentWorkflowInputNotWritten(reason: "Could not stage workflow attachments on remote Host: \(error.localizedDescription)")
            }
        }
        // #7a: Re-verify deadline, Run status, and control revision right before final dispatch
        // so pausing or cancelling during multi-chunk attachment upload never sends a remote task.
        try await verifyStillActiveBeforeSend()
        let request = RemoteWorkflowDispatchRequest(
            roomID: roomID,
            runID: run.id,
            invocation: invocation,
            instance: instance,
            nodeName: node.name,
            nodeCompletion: node.completion,
            allowsFinish: node.allowsFinish,
            allowsLoopExit: run.definition.loopExit?.source == node.id,
            allowsLoopReentry: run.definition.isLoopReentrySource(node.id) ? true : nil,
            modelSelection: modelSelection,
            authorizationExpiresAt: run.authorizationExpiresAt,
            stagedAttachmentIDs: stagedAttachmentIDs.isEmpty ? nil : stagedAttachmentIDs
        )
        // Once we call `remote.dispatchInvocation`, ANY transport error / disconnect / lost reply
        // MUST NOT throw `AgentWorkflowInputNotWritten` — it throws a generic error so Runner
        // transitions to `.uncertain` and reconciles on reconnect instead of blindingly resending.
        let snapshot = try await remote.dispatchInvocation(instance.hostID, request)
        if snapshot.retryDeferred {
            throw AgentWorkflowRetryDeferredError(
                reason: snapshot.issue ?? "Remote Agent inspection is temporarily unavailable.",
                readiness: snapshot.retryDeferredReadiness ?? .unavailable
            )
        }
        if snapshot.inputNotWritten {
            throw AgentWorkflowInputNotWritten(reason: snapshot.issue ?? "Remote Participant Host rejected or cancelled input before submission.")
        }
        if snapshot.status == .cancelled {
            throw AgentWorkflowError(snapshot.issue ?? "Remote Participant Host cancelled this step while submission may have started. Verify the Agent terminal before continuing.")
        }
        if snapshot.status == .uncertain {
            throw AgentWorkflowError(snapshot.issue ?? "Remote submission could not be confirmed. Verify the Agent terminal before continuing.")
        }
        if snapshot.status == .failed {
            throw AgentWorkflowError(snapshot.issue ?? "Remote Participant Host failed to dispatch this step.")
        }
        // `.awaitingAcceptance`, `.running`, or `.succeeded`: input was accepted/sent on Participant Host.
        // Subsequent reconciliation in `AgentWorkflowService.reconcileRemoteRuns()` brings remote
        // accepted / completion / result state back into the Coordinator ledger.
    }
}
