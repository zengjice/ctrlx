import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// The public invocation ID only selects a task. Authority comes from the
/// socket peer's verified process ancestry and the run's frozen node grant.
package actor AgentWorkflowAgentService {
    private let store: AgentWorkflowStore
    private let delegatedStore: AgentWorkflowDelegatedStore?
    private let inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    private let synchronizeEvents: @Sendable (UUID) async throws -> Void
    private let synchronizeDelegatedEvents: @Sendable () async throws -> Void
    private let refreshInstances: @Sendable () async throws -> Void
    private let provider: @Sendable (String) async -> (any AgentWorkflowProviding)?
    private let now: @Sendable () -> Date
    private let attachmentReader = AgentWorkflowAttachmentReader()

    package init(
        store: AgentWorkflowStore,
        delegatedStore: AgentWorkflowDelegatedStore? = nil,
        inspect: @escaping @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance,
        synchronizeEvents: @escaping @Sendable (UUID) async throws -> Void,
        synchronizeDelegatedEvents: @escaping @Sendable () async throws -> Void = { },
        refreshInstances: @escaping @Sendable () async throws -> Void = { },
        provider: @escaping @Sendable (String) async -> (any AgentWorkflowProviding)? = { _ in nil },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.delegatedStore = delegatedStore
        self.inspect = inspect
        self.synchronizeEvents = synchronizeEvents
        self.synchronizeDelegatedEvents = synchronizeDelegatedEvents
        self.refreshInstances = refreshInstances
        self.provider = provider
        self.now = now
    }

    package func handle(_ request: JSONRPCRequest, peer: PluginIngressPeer?) async -> JSONRPCResponse {
        if request.method == "workflow.status" {
            return await status(request, peer: peer)
        }
        if request.method == "workflow.attachments" {
            return await attachments(request, peer: peer)
        }
        let completesStep = request.method == "workflow.completeStep"
        let exitsLoop = request.method == "workflow.exitLoop"
        let returnsToLoop = request.method == "workflow.returnToLoop"
        guard completesStep || exitsLoop || returnsToLoop || request.method == "workflow.finish" else {
            return .methodNotFound(id: request.id, request.method)
        }
        guard
            Set(request.params.keys) == (completesStep ? ["invocationId"] : ["invocationId", "reason"]),
            let rawID = request.params["invocationId"]?.stringValue,
            let invocationID = UUID(uuidString: rawID),
            let reason = completesStep ? "Step complete" : request.params["reason"]?.stringValue,
            !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            reason.utf8.count <= 8_192 else {
            return .invalidParams(id: request.id, completesStep ? "Expected the invocationId supplied with this step." : "Expected invocationId and a nonempty reason of at most 8192 UTF-8 bytes.")
        }
        guard let peer else {
            return denied(request.id, "Cannot verify the workflow command's caller.")
        }
        do {
            // R1: Read the initial local archive once and pin local turn identities
            // synchronously before any further awaits. For non-local commands, drain
            // acknowledged ingress frames (including any in-flight `DelegatedRuntime.receivePluginEvent`
            // for a follow-up turn) before capturing `initialDelegated`. Pure local invocations
            // never touch `delegatedStore` or `synchronizeDelegatedEvents`.
            let preflightLocal = try await store.snapshot()
            let isKnownLocalInvocation = preflightLocal.runs.contains { run in
                run.invocations.contains { $0.id == invocationID }
            }
            let initialLoopExitTurn = exitsLoop ? loopExitTurn(for: invocationID, in: preflightLocal) : nil
            let initialAcceptanceTurn = initialAcceptanceTurn(for: invocationID, in: preflightLocal)
            let initialDelegatedResult: Result<DelegatedWorkflowInvocation?, Error>?
            if !isKnownLocalInvocation, let delegatedStore {
                try await synchronizeDelegatedEvents()
                do {
                    initialDelegatedResult = .success(try await delegatedStore.invocation(id: invocationID))
                } catch {
                    initialDelegatedResult = .failure(error)
                }
            } else {
                initialDelegatedResult = nil
            }
            var archive = try await commandArchive(peer: peer, initial: preflightLocal)
            guard
                let initial = ownedInvocation(
                    invocationID,
                    in: archive,
                    peer: peer,
                    allowingPendingSyncCandidate: !exitsLoop
                ) else {
                let initialDelegated = try initialDelegatedResult?.get()
                if let delegatedResponse = try await handleDelegatedCommand(
                    request: request,
                    invocationID: invocationID,
                    initialInvocation: initialDelegated,
                    completesStep: completesStep,
                    exitsLoop: exitsLoop,
                    returnsToLoop: returnsToLoop,
                    reason: reason,
                    peer: peer,
                    catalogInstances: archive.instances
                ) {
                    return delegatedResponse
                }
                return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
            }
            let completesAutomatically = completesStep
                && initial.run.definition.nodes.first(where: { $0.id == initial.invocation.nodeID })?.completion == .replyEnded
            if completesAutomatically, !initial.isAuthorized {
                return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
            }
            let canRetryFirstBindingSync = !completesAutomatically && !exitsLoop
                && allowsPendingFirstBinding(
                    invocation: initial.invocation,
                    run: initial.run,
                    bound: initial.bound,
                    instance: initial.instance
                )
            let rawPendingConversationID = archive.pendingReceipts?[invocationID]?.conversationID
            let pendingConversationID = rawPendingConversationID.flatMap { $0.isEmpty ? nil : $0 }

            let preSyncLive: AgentWorkflowInstance?
            var callerAuthorizedBeforeSync = initial.isAuthorized
            if !initial.isAuthorized, initial.instance.conversationID.isEmpty {
                if let pendingConversationID {
                    var pendingInstance = initial.instance
                    pendingInstance.conversationID = pendingConversationID
                    guard
                        let verified = try await inspectOwnedInstance(pendingInstance),
                        verified.matchesBinding(pendingInstance) else {
                        return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                    }
                    preSyncLive = verified
                } else {
                    // A fresh first delivery has no bound or catalog conversation ID yet;
                    // synchronize the queued submission receipt before live session verification.
                    preSyncLive = nil
                }
            } else if
                let verified = try await inspectOwnedInstance(initial.instance),
                verified.matchesBinding(initial.instance) {
                preSyncLive = verified
            } else if canRetryFirstBindingSync {
                // First delivery on a lazy-session plugin may create conversation B while
                // both the bound record and catalog still cache stale conversation A.
                callerAuthorizedBeforeSync = false
                if let pendingConversationID {
                    if pendingConversationID == initial.instance.conversationID {
                        return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                    }
                    var pendingInstance = initial.instance
                    pendingInstance.conversationID = pendingConversationID
                    guard
                        let verified = try await inspectOwnedInstance(pendingInstance),
                        verified.matchesBinding(pendingInstance) else {
                        return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                    }
                    preSyncLive = verified
                } else {
                    preSyncLive = nil
                }
            } else {
                return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
            }
            let requestedTurn: PluginWorkflowTurn?
            if exitsLoop {
                guard let initialLoopExitTurn else {
                    throw AgentWorkflowError("This step has no accepted Agent turn for loop exit.")
                }
                requestedTurn = initialLoopExitTurn
            } else {
                requestedTurn = nil
            }
            let owned: OwnedInvocation
            let live: AgentWorkflowInstance
            if !completesAutomatically {
                if !exitsLoop, let initialAcceptanceTurn, initialAcceptanceTurn.stoppedWithoutCompletion {
                    throw AgentWorkflowError(
                        returnsToLoop
                            ? "This step needs a current accepted Agent turn before it can return to the workflow loop."
                            : "This step needs a current accepted Agent turn before it can be completed."
                    )
                }
                if callerAuthorizedBeforeSync {
                    try await synchronizeEvents(invocationID)
                } else {
                    do {
                        try await synchronizeEvents(invocationID)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                    }
                }
                archive = try await store.snapshot()
                guard let refreshed = ownedInvocation(invocationID, in: archive, peer: peer) else {
                    return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                }
                owned = refreshed
                if !exitsLoop, let initialAcceptanceTurn {
                    guard
                        refreshed.invocation.resultTurnID == initialAcceptanceTurn.resultTurnID,
                        initialAcceptanceTurn.transcriptPath == nil || refreshed.invocation.resultTranscriptPath == initialAcceptanceTurn.transcriptPath,
                        refreshed.invocation.stepTurn?.id == initialAcceptanceTurn.stepTurnID else {
                        throw AgentWorkflowError("The Agent started another turn while verifying this completion request.")
                    }
                }
                if let preSyncLive, preSyncLive.matchesBinding(refreshed.instance) {
                    live = preSyncLive
                } else {
                    guard
                        let refreshedLive = try await inspectOwnedInstance(refreshed.instance),
                        refreshedLive.matchesBinding(refreshed.instance) else {
                        return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                    }
                    live = refreshedLive
                }
            } else {
                guard let preSyncLive else {
                    return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                }
                owned = initial
                live = preSyncLive
            }
            let run = owned.run
            let invocation = owned.invocation
            let updated: AgentWorkflowRun
            if completesAutomatically {
                updated = run
            } else if let requestedTurn {
                guard
                    invocation.resultTurnID == requestedTurn.nativeTurnID,
                    invocation.resultTranscriptPath == requestedTurn.transcriptPath else {
                    throw AgentWorkflowError("The Agent started another turn while verifying the loop exit request.")
                }
                guard let provider = await provider(live.pluginID) else {
                    throw AgentWorkflowError("The Agent's workflow plugin is unavailable.")
                }
                let reference = archive.pendingReceipts?[invocationID]?.submissionReference(for: invocation, pluginID: live.pluginID)
                let parser = provider.workflowTranscript(
                    conversationID: live.conversationID, nativeTurnID: requestedTurn.nativeTurnID,
                    prompt: invocation.stepTurn?.prompt ?? invocation.submissionText(pluginID: live.pluginID), candidate: ""
                )
                let transcript = try AgentWorkflowTranscriptFile(path: requestedTurn.transcriptPath, parser: parser)
                let verified: AgentWorkflowTranscriptFile.VerifiedSubmission
                let verifiedUniqueOwnership: Bool
                if archive.hasUnresolvedBackgroundCompletion(for: invocation) {
                    guard
                        case let .current(currentProof) = try await transcript.submissionOwnership(
                            of: requestedTurn,
                            hookStartedAt: reference?.hookStartedAt,
                            nativeStart: reference?.nativeStart
                        ) else {
                        throw AgentWorkflowError("The current native record does not match this workflow step.")
                    }
                    verified = currentProof
                    verifiedUniqueOwnership = true
                } else {
                    guard let currentProof = try await transcript.verifyCurrentSubmission(requestedTurn) else {
                        throw AgentWorkflowError("The current native record does not match this workflow step.")
                    }
                    verified = currentProof
                    verifiedUniqueOwnership = false
                }
                guard try await inspectOwnedInstance(live)?.matchesBinding(live) == true else {
                    throw AgentWorkflowError("The Agent changed while verifying the current turn.")
                }
                try await synchronizeEvents(invocationID)
                updated = try await store.requestLoopExit(
                    runID: run.id, invocationID: invocationID, instance: live,
                    verifiedTranscript: verified,
                    verifiedUniqueOwnership: verifiedUniqueOwnership,
                    reason: reason, now: now()
                )
            } else {
                guard
                    await !store.isConversationSuperseded(
                        for: live,
                        expectedTurnID: invocation.resultTurnID,
                        expectedPath: invocation.resultTranscriptPath
                    ) else {
                    throw AgentWorkflowError("The current Agent turn does not match this workflow step. Complete or finish from the active workflow turn, or pause the workflow to review replies.")
                }
                let hasUnresolvedBackground = archive.hasUnresolvedBackgroundCompletion(for: invocation)
                var verifiedBackgroundCurrent: AgentWorkflowTranscriptFile.VerifiedSubmission?
                if hasUnresolvedBackground {
                    guard
                        let turnID = invocation.resultTurnID, !turnID.isEmpty,
                        let path = invocation.resultTranscriptPath, !path.isEmpty,
                        let plugin = await provider(live.pluginID) else {
                        throw AgentWorkflowError("The current Agent turn could not be verified while a saved background reply is pending. Pause the workflow to review replies.")
                    }
                    let prompt = invocation.stepTurn?.prompt ?? invocation.submissionText(pluginID: live.pluginID)
                    let reference = archive.pendingReceipts?[invocationID]?.submissionReference(for: invocation, pluginID: live.pluginID)
                    let parser = plugin.workflowTranscript(
                        conversationID: live.conversationID,
                        nativeTurnID: turnID,
                        prompt: prompt,
                        candidate: ""
                    )
                    let transcript: AgentWorkflowTranscriptFile
                    do {
                        transcript = try AgentWorkflowTranscriptFile(path: path, parser: parser)
                    } catch {
                        throw AgentWorkflowError("The native transcript is unavailable while verifying this completion request. Pause the workflow to review replies.")
                    }
                    let ownership = try await transcript.submissionOwnership(
                        of: .init(nativeTurnID: turnID, transcriptPath: path),
                        hookStartedAt: reference?.hookStartedAt,
                        nativeStart: reference?.nativeStart
                    )
                    guard case let .current(verified) = ownership else {
                        throw AgentWorkflowError("The current Agent turn could not be proven stable and current while a saved background reply is pending. Complete or finish from the active workflow turn, or pause the workflow to review replies.")
                    }
                    verifiedBackgroundCurrent = verified
                } else if
                    let turnID = invocation.resultTurnID, !turnID.isEmpty,
                    let path = invocation.resultTranscriptPath, !path.isEmpty,
                    let plugin = await provider(live.pluginID) {
                    let prompt = invocation.stepTurn?.prompt ?? invocation.submissionText(pluginID: live.pluginID)
                    let reference = archive.pendingReceipts?[invocationID]?.submissionReference(for: invocation, pluginID: live.pluginID)
                    let parser = plugin.workflowTranscript(
                        conversationID: live.conversationID,
                        nativeTurnID: turnID,
                        prompt: prompt,
                        candidate: ""
                    )
                    do {
                        let transcript = try AgentWorkflowTranscriptFile(path: path, parser: parser)
                        let ownership = try await transcript.submissionOwnership(
                            of: .init(nativeTurnID: turnID, transcriptPath: path),
                            hookStartedAt: reference?.hookStartedAt,
                            nativeStart: reference?.nativeStart
                        )
                        switch ownership {
                        case .followedByLaterSubmission,
                             .invalidated:
                            throw AgentWorkflowError("The current Agent turn does not match this workflow step. Complete or finish from the active workflow turn, or pause the workflow to review replies.")
                        case .current,
                             .unstable:
                            break
                        }
                    } catch let error as CocoaError where error.code == .fileNoSuchFile {
                        // Allow synthetic environments without a flushed transcript file when
                        // the live conversation has not been superseded.
                    }
                }
                try await synchronizeEvents(invocationID)
                guard try await inspectOwnedInstance(live)?.matchesBinding(live) == true else {
                    throw AgentWorkflowError("The Agent changed while verifying the completion request.")
                }
                if returnsToLoop {
                    updated = try await store.requestLoopReentry(
                        runID: run.id,
                        invocationID: invocationID,
                        instance: live,
                        expectedResultTurnID: invocation.resultTurnID,
                        expectedTranscriptPath: invocation.resultTranscriptPath,
                        expectedStepTurnID: invocation.stepTurn?.id,
                        verifiedBackgroundTurn: verifiedBackgroundCurrent,
                        reason: reason,
                        now: now()
                    )
                } else {
                    updated = try await store.requestCompletionOrFinish(
                        runID: run.id,
                        invocationID: invocationID,
                        instance: live,
                        expectedResultTurnID: invocation.resultTurnID,
                        expectedTranscriptPath: invocation.resultTranscriptPath,
                        expectedStepTurnID: invocation.stepTurn?.id,
                        verifiedBackgroundTurn: verifiedBackgroundCurrent,
                        completesStep: completesStep,
                        reason: reason,
                        now: now()
                    )
                }
            }
            return JSONRPCResponse(id: request.id, result: [
                "runId": .string(updated.id.uuidString),
                "invocationId": .string(invocationID.uuidString),
                "status": .string(updated.status.rawValue),
                "message": .string(completesAutomatically
                    ? "This step completes automatically when the reply ends; no explicit completion request is needed. The Host still verifies the final reply before handoff."
                    : completesStep
                    ? "Step completion saved. Provide this turn's final result; downstream handoff waits for verification and an unpaused workflow."
                    : returnsToLoop
                    ? "Return-to-loop saved. Provide this turn's structured failure report; handoff back to the loop triage step waits for verification and an unpaused workflow."
                    : exitsLoop
                    ? "Loop exit saved. Provide this turn's final result; the after-loop step waits for verification and an unpaused workflow."
                    : updated.status == .paused
                    ? "Finish request saved. The workflow remains paused until an operator continues it."
                    : "Finish request saved. The workflow will complete after the Host verifies this turn's final result."),
            ])
        } catch let error as AgentWorkflowError {
            return denied(request.id, error.localizedDescription)
        } catch {
            return .internalError(id: request.id, "Could not save the workflow completion request: \(error.localizedDescription)")
        }
    }

    private static let invocationNotFoundOrUnownedMessage =
        "No workflow invocation matching this ID is owned by this caller. Verify the exact --invocation UUID supplied with this step."

    private func denied(_ id: String, _ message: String) -> JSONRPCResponse {
        .init(id: id, error: .init(code: "workflow_denied", message: message))
    }

    private struct OwnedInvocation {
        package let run: AgentWorkflowRun
        package let invocation: AgentWorkflowInvocation
        package let bound: AgentWorkflowInstance
        package let instance: AgentWorkflowInstance
        package let isAuthorized: Bool
    }

    private func ownedInvocation(
        _ invocationID: UUID,
        in archive: AgentWorkflowArchive,
        peer: PluginIngressPeer,
        allowingPendingSyncCandidate: Bool = false
    ) -> OwnedInvocation? {
        guard
            let run = archive.runs.first(where: { $0.invocations.contains { $0.id == invocationID } }),
            let invocation = run.invocations.first(where: { $0.id == invocationID }),
            let bound = run.instance(for: invocation),
            var instance = archive.instances.first(where: {
                ($0.matchesProcess(bound) || ($0.agentID == bound.agentID && $0.pluginID == bound.pluginID))
                    && peer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID)
            }) else {
            return nil
        }
        if instance.conversationID.isEmpty, !bound.conversationID.isEmpty {
            instance.conversationID = bound.conversationID
        }
        let isAuthorized = !bound.conversationID.isEmpty
            && (bound.matchesBinding(instance) || (invocation.nativeTurnID != nil && instance.matchesConversation(bound)))
        if isAuthorized {
            return .init(run: run, invocation: invocation, bound: bound, instance: instance, isAuthorized: true)
        }
        guard allowingPendingSyncCandidate else {
            return nil
        }
        let isExplicitStep = run.definition.nodes.first(where: { $0.id == invocation.nodeID })?.completion == .explicit
        let matchesPendingContinuation = isExplicitStep
            && invocation.continuationInstance?.matchesBinding(instance) == true
        let matchesPendingFirstBinding = canSynchronizePendingFirstBinding(
            invocation: invocation,
            run: run,
            bound: bound,
            instance: instance,
            archive: archive
        )
        guard matchesPendingContinuation || matchesPendingFirstBinding else {
            return nil
        }
        return .init(run: run, invocation: invocation, bound: bound, instance: instance, isAuthorized: false)
    }

    private func allowsPendingFirstBinding(
        invocation: AgentWorkflowInvocation,
        run: AgentWorkflowRun,
        bound: AgentWorkflowInstance,
        instance: AgentWorkflowInstance
    ) -> Bool {
        guard
            invocation.nativeTurnID == nil,
            [.writing, .awaitingAcceptance, .uncertain].contains(invocation.status),
            instance.matchesProcess(bound),
            AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: instance.pluginID) else {
            return false
        }
        if bound.conversationID.isEmpty {
            return true
        }
        let calls = run.invocations.filter { $0.delivery.toAgentID == bound.id }
        let written = calls.filter { [.writing, .awaitingAcceptance, .uncertain].contains($0.status) }
        return written.count == 1 && written[0].id == invocation.id
            && calls.allSatisfy { $0.nativeTurnID == nil && $0.result == nil }
    }

    private func canSynchronizePendingFirstBinding(
        invocation: AgentWorkflowInvocation,
        run: AgentWorkflowRun,
        bound: AgentWorkflowInstance,
        instance: AgentWorkflowInstance,
        archive: AgentWorkflowArchive
    ) -> Bool {
        guard allowsPendingFirstBinding(invocation: invocation, run: run, bound: bound, instance: instance) else {
            return false
        }
        if
            let pendingConversationID = archive.pendingReceipts?[invocation.id]?.conversationID,
            !pendingConversationID.isEmpty,
            !instance.conversationID.isEmpty,
            pendingConversationID != instance.conversationID {
            return false
        }
        if bound.conversationID.isEmpty {
            return true
        }
        return (try? AgentWorkflowExecution(validating: run))?.canBindFirstConversation(instance, invocationID: invocation.id) == true
    }

    private func inspectOwnedInstance(_ instance: AgentWorkflowInstance) async throws -> AgentWorkflowInstance? {
        do {
            return try await inspect(instance)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private struct InitialTurnSnapshot {
        let resultTurnID: String
        let transcriptPath: String?
        let stepTurnID: String?
        let stoppedWithoutCompletion: Bool
    }

    private func initialAcceptanceTurn(for invocationID: UUID, in archive: AgentWorkflowArchive) -> InitialTurnSnapshot? {
        for run in archive.runs {
            guard let invocation = run.invocations.first(where: { $0.id == invocationID }) else { continue }
            guard run.definition.isLoopReentrySource(invocation.nodeID) else { return nil }
            guard let turnID = invocation.resultTurnID, !turnID.isEmpty else { return nil }
            let stoppedWithoutCompletion = invocation.stepTurn?.stopped == true && invocation.stepTurn?.completionRequested != true
            return InitialTurnSnapshot(
                resultTurnID: turnID,
                transcriptPath: invocation.resultTranscriptPath,
                stepTurnID: invocation.stepTurn?.id,
                stoppedWithoutCompletion: stoppedWithoutCompletion
            )
        }
        return nil
    }

    private func loopExitTurn(for invocationID: UUID, in archive: AgentWorkflowArchive) -> PluginWorkflowTurn? {
        guard
            let invocation = archive.runs.lazy.flatMap(\.invocations).first(where: { $0.id == invocationID }),
            let turnID = invocation.resultTurnID, let path = invocation.resultTranscriptPath else {
            return nil
        }
        return .init(nativeTurnID: turnID, transcriptPath: path)
    }

    private func status(_ request: JSONRPCRequest, peer: PluginIngressPeer?) async -> JSONRPCResponse {
        guard
            Set(request.params.keys) == ["invocationId"], let raw = request.params["invocationId"]?.stringValue,
            let id = UUID(uuidString: raw) else { return .invalidParams(id: request.id, "Expected the invocationId supplied with this task.") }
        guard let peer else { return denied(request.id, "Cannot verify the workflow command's caller.") }
        do {
            let archive = try await commandArchive(peer: peer)
            guard let owned = ownedInvocation(id, in: archive, peer: peer) else {
                if let delegatedStatus = try await delegatedStatusResponse(
                    requestID: request.id,
                    invocationID: id,
                    peer: peer,
                    catalogInstances: archive.instances
                ) {
                    return delegatedStatus
                }
                return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
            }
            guard
                let live = try await inspectOwnedInstance(owned.instance),
                live.matchesBinding(owned.instance) else {
                return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
            }
            let run = owned.run
            let invocation = owned.invocation
            let backgroundTurn: PluginWorkflowTurn? = (!run.status.isTerminal && [.running, .uncertain].contains(invocation.status))
                ? archive.unresolvedBackgroundTurn(for: invocation)
                : nil
            let waitingForBackgroundWork = [.running, .finishing].contains(run.status)
                && invocation.status == .running
                && invocation.stepTurn?.stopped != true
                && backgroundTurn != nil
            let statusHint: String? = if let backgroundTurn {
                if waitingForBackgroundWork {
                    if run.status == .finishing {
                        "Finish was requested and a reply was already received for turn \(backgroundTurn.nativeTurnID), but Host is waiting for unfinished background work (hasPendingWork: true) before completing the workflow. Pause the workflow to review the saved reply if a background task is stuck."
                    } else {
                        "Reply already received for turn \(backgroundTurn.nativeTurnID); Host is waiting for unfinished background work (hasPendingWork: true) before handoff. Pause the workflow to review the saved reply if a background task is stuck."
                    }
                } else if run.status == .paused {
                    "Workflow is paused with a saved background reply for turn \(backgroundTurn.nativeTurnID) awaiting verification or operator review."
                } else {
                    nil
                }
            } else {
                nil
            }
            return .init(id: request.id, result: [
                "runId": .string(run.id.uuidString), "invocationId": .string(id.uuidString),
                "nodeId": .string(invocation.nodeID.uuidString), "round": .int(invocation.round),
                "runStatus": .string(run.status.rawValue), "status": .string(invocation.status.rawValue),
                "nativeAccepted": .bool(invocation.nativeTurnID != nil),
                "completionRequested": .bool(invocation.stepTurn?.completionRequested == true),
                "finishRequested": .bool(run.finishRequest?.invocationID == id),
                "loopExitRequested": .bool(run.loopExitRequest?.invocationID == id),
                "loopReentryRequested": .bool(invocation.acceptanceDecision?.outcome == .returnToLoop),
                "acceptanceDecision": invocation.acceptanceDecision.map { .string($0.outcome.rawValue) } ?? .null,
                "automaticResumeAttempted": .bool(invocation.automaticResumeAttempted == true),
                "backgroundReplyReceived": .bool(backgroundTurn != nil),
                "backgroundTurnId": backgroundTurn.map { .string($0.nativeTurnID) } ?? .null,
                "waitingForBackgroundWork": .bool(waitingForBackgroundWork),
                "statusHint": statusHint.map(JSONValue.string) ?? .null,
                "issue": invocation.issue.map(JSONValue.string) ?? .null,
            ])
        } catch { return denied(request.id, error.localizedDescription) }
    }

    private func commandArchive(
        peer: PluginIngressPeer,
        initial preloaded: AgentWorkflowArchive? = nil
    ) async throws -> AgentWorkflowArchive {
        let initial = if let preloaded { preloaded } else { try await store.snapshot() }
        if initial.instances.contains(where: { peer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID) }) {
            return initial
        }
        // A replacement process still needs discovery. Existing callers are
        // inspected below without waiting for unrelated directory entries.
        try await refreshInstances()
        return try await store.snapshot()
    }

    private func attachments(_ request: JSONRPCRequest, peer: PluginIngressPeer?) async -> JSONRPCResponse {
        guard
            Set(request.params.keys) == ["invocationId"],
            let rawID = request.params["invocationId"]?.stringValue,
            let invocationID = UUID(uuidString: rawID) else {
            return .invalidParams(id: request.id, "Expected the invocationId supplied with this task.")
        }
        guard let peer else { return denied(request.id, "Cannot verify the workflow command's caller.") }
        do {
            let archive = try await commandArchive(peer: peer)
            let files: [AgentWorkflowAttachmentFile]
            if let owned = ownedInvocation(invocationID, in: archive, peer: peer) {
                guard
                    let live = try await inspectOwnedInstance(owned.instance),
                    live.matchesBinding(owned.instance) else {
                    return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                }
                let invocation = owned.invocation
                let instance = owned.instance
                let fetched = try await store.invocationAttachments(invocation, instance: live, status: .running, now: now())
                try await attachmentReader.validate(fetched)
                guard
                    let current = try await inspectOwnedInstance(instance),
                    current.matchesBinding(instance) else {
                    return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                }
                let authorized = try await store.invocationAttachments(invocation, instance: current, status: .running, now: now())
                guard authorized == fetched else { throw AgentWorkflowError("The authorized attachments changed.") }
                files = fetched
            } else if
                let delegatedStore,
                let delegatedOwned = try await delegatedStore.ownedInvocation(
                    invocationID: invocationID,
                    peer: peer,
                    catalogInstances: archive.instances
                ) {
                guard
                    let live = try await inspectOwnedInstance(delegatedOwned.instance),
                    matchesLiveDelegatedCaller(live: live, owned: delegatedOwned) else {
                    return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                }
                let fetched = try await delegatedStore.delegatedAttachmentFiles(
                    invocationID: invocationID,
                    instance: live,
                    now: now()
                )
                try await attachmentReader.validate(fetched)
                guard
                    let current = try await inspectOwnedInstance(delegatedOwned.instance),
                    matchesLiveDelegatedCaller(live: current, owned: delegatedOwned) else {
                    return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
                }
                let authorized = try await delegatedStore.delegatedAttachmentFiles(
                    invocationID: invocationID,
                    instance: current,
                    now: now()
                )
                guard authorized == fetched else { throw AgentWorkflowError("The authorized attachments changed.") }
                files = fetched
            } else {
                return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
            }
            return JSONRPCResponse(id: request.id, result: [
                "invocationId": .string(invocationID.uuidString),
                "attachments": .array(files.map { file in
                    var details: [String: JSONValue] = [
                        "id": .string(file.attachment.id.uuidString),
                        "name": .string(file.attachment.name),
                        "mediaType": .string(file.attachment.mediaType),
                        "sha256": .string(file.attachment.sha256),
                        "path": .string(file.url.path),
                        "readWith": .string(file.attachment.mediaType.hasPrefix("image/") ? "Use your image-reading tool to inspect this image." : "Read the full UTF-8 text file."),
                    ]
                    if let conversion = file.attachment.conversion {
                        details["conversion"] = .object([
                            "sourceName": .string(conversion.sourceName),
                            "sourceSHA256": .string(conversion.sourceSHA256),
                            "description": .string(conversion.description),
                        ])
                    }
                    return .object(details)
                }),
            ])
        } catch let error as AgentWorkflowError {
            return denied(request.id, error.localizedDescription)
        } catch {
            return .internalError(id: request.id, "Could not verify the workflow attachments: \(error.localizedDescription)")
        }
    }

    // MARK: - Participant-Host Delegated Command Verification

    private func matchesLiveDelegatedCaller(
        live: AgentWorkflowInstance,
        owned: (invocation: DelegatedWorkflowInvocation, instance: AgentWorkflowInstance)
    ) -> Bool {
        let matchesInspected = live.matchesBinding(owned.instance)
            || (owned.invocation.instance.conversationID.isEmpty && live.matchesProcess(owned.instance))
        return matchesInspected
            && AgentWorkflowDelegatedStore.matchesDelegatedCaller(bound: owned.invocation.instance, candidate: live)
    }

    private func handleDelegatedCommand(
        request: JSONRPCRequest,
        invocationID: UUID,
        initialInvocation: DelegatedWorkflowInvocation?,
        completesStep: Bool,
        exitsLoop: Bool,
        returnsToLoop: Bool,
        reason: String,
        peer: PluginIngressPeer,
        catalogInstances: [AgentWorkflowInstance]
    ) async throws -> JSONRPCResponse? {
        guard let delegatedStore else { return nil }
        try await synchronizeDelegatedEvents()
        guard let owned = try await delegatedStore.ownedInvocation(
            invocationID: invocationID,
            peer: peer,
            catalogInstances: catalogInstances
        ) else {
            return nil
        }
        let capturedInvocation = initialInvocation ?? owned.invocation
        let capturedTurnID = capturedInvocation.resultTurnID
        let capturedTranscriptPath = capturedInvocation.resultTranscriptPath
        let capturedStepTurn = capturedInvocation.stepTurn
        guard
            let live = try await inspectOwnedInstance(owned.instance),
            matchesLiveDelegatedCaller(live: live, owned: owned) else {
            return denied(request.id, Self.invocationNotFoundOrUnownedMessage)
        }
        if completesStep && capturedInvocation.nodeCompletion == .replyEnded,
           try await delegatedStore.isInvocationLive(invocationID) {
            return JSONRPCResponse(id: request.id, result: [
                "runId": .string(capturedInvocation.runID.uuidString),
                "invocationId": .string(invocationID.uuidString),
                "status": .string("running"),
                "message": .string("This step completes automatically when the reply ends; no explicit completion request is needed. The Host still verifies the final reply before handoff."),
            ])
        }
        guard capturedInvocation.status == .running, let expectedResultTurnID = capturedTurnID, !expectedResultTurnID.isEmpty else {
            throw AgentWorkflowError(
                returnsToLoop
                    ? "This step needs a current accepted Agent turn before it can return to the workflow loop."
                    : "This step needs a current accepted Agent turn before it can be completed."
            )
        }
        if capturedInvocation.nodeCompletion == .explicit || completesStep || returnsToLoop {
            guard capturedInvocation.nodeCompletion == .explicit else {
                throw AgentWorkflowError("This step does not accept explicit completion requests.")
            }
            guard
                let step = capturedStepTurn,
                !step.id.isEmpty,
                !step.stopped || step.completionRequested else {
                throw AgentWorkflowError(
                    returnsToLoop
                        ? "This step needs a current accepted Agent turn before it can return to the workflow loop."
                        : "This step needs a current accepted Agent turn before it can be completed."
                )
            }
        } else if let step = capturedStepTurn {
            guard !step.stopped || step.completionRequested else {
                throw AgentWorkflowError("This step needs a current accepted Agent turn before it can be completed.")
            }
        }
        // Drain any ingress frames acknowledged during `refreshInstances` / `inspectOwnedInstance`
        // so a newer turn started mid-verification rejects this stale command cleanly.
        try await synchronizeDelegatedEvents()
        let updated = try await delegatedStore.requestCompletionOrFinish(
            invocationID: invocationID,
            instance: live,
            expectedResultTurnID: expectedResultTurnID,
            expectedTranscriptPath: capturedTranscriptPath,
            expectedStepTurnID: capturedStepTurn?.id,
            completesStep: completesStep,
            exitsLoop: exitsLoop,
            returnsToLoop: returnsToLoop,
            reason: reason
        )
        return JSONRPCResponse(id: request.id, result: [
            "runId": .string(updated.runID.uuidString),
            "invocationId": .string(invocationID.uuidString),
            "status": .string(updated.status.rawValue),
            "message": .string(completesStep
                ? "Step completion saved. Provide this turn's final result; downstream handoff waits for verification and an unpaused workflow."
                : returnsToLoop
                ? "Return-to-loop saved. Provide this turn's structured failure report; handoff back to the loop triage step waits for verification and an unpaused workflow."
                : exitsLoop
                ? "Loop exit saved. Provide this turn's final result; the after-loop step waits for verification and an unpaused workflow."
                : "Finish request saved. The workflow will complete after the Host verifies this turn's final result."),
        ])
    }

    private func delegatedStatusResponse(
        requestID: String,
        invocationID: UUID,
        peer: PluginIngressPeer,
        catalogInstances: [AgentWorkflowInstance]
    ) async throws -> JSONRPCResponse? {
        guard let delegatedStore else { return nil }
        try await synchronizeDelegatedEvents()
        guard let owned = try await delegatedStore.ownedInvocation(
            invocationID: invocationID,
            peer: peer,
            catalogInstances: catalogInstances
        ) else {
            return nil
        }
        guard
            let live = try await inspectOwnedInstance(owned.instance),
            matchesLiveDelegatedCaller(live: live, owned: owned) else {
            return denied(requestID, Self.invocationNotFoundOrUnownedMessage)
        }
        let invocation = owned.invocation
        return .init(id: requestID, result: [
            "runId": .string(invocation.runID.uuidString),
            "invocationId": .string(invocationID.uuidString),
            "nodeId": .string(invocation.nodeID.uuidString),
            "round": .int(invocation.round),
            "runStatus": .string(
                invocation.status.isTerminal ? "completed" : (invocation.status == .uncertain ? "paused" : "running")
            ),
            "status": .string(invocation.status.rawValue),
            "nativeAccepted": .bool(invocation.nativeTurnID != nil),
            "completionRequested": .bool(invocation.stepTurn?.completionRequested == true),
            "finishRequested": .bool(invocation.finishRequest != nil),
            "loopExitRequested": .bool(invocation.loopExitRequest != nil),
            "loopReentryRequested": .bool(invocation.acceptanceDecision?.outcome == .returnToLoop),
            "acceptanceDecision": invocation.acceptanceDecision.map { .string($0.outcome.rawValue) } ?? .null,
            "automaticResumeAttempted": .bool(false),
            "backgroundReplyReceived": .bool(false),
            "backgroundTurnId": .null,
            "waitingForBackgroundWork": .bool(false),
            "statusHint": .null,
            "issue": invocation.issue.map(JSONValue.string) ?? .null,
        ])
    }
}
