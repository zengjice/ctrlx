import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// Continue reconciles saved evidence for the original delivery.
package struct AgentWorkflowResultRecovery: Sendable {
    package let store: AgentWorkflowStore
    package let inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    package var inspectReadiness: (@Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance)?
    package var inspectActiveSession: (@Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance)?
    package var activeSessionCommitGuard: (@Sendable (AgentWorkflowInstance) async -> (@Sendable () -> Bool))?
    package let provider: @Sendable (String) async -> (any AgentWorkflowProviding)?
    package var synchronizeIngress: @Sendable () async throws -> Void = { }
    package let readers = AgentWorkflowTranscriptReaders()
    package var transcriptPath: @Sendable (AgentWorkflowInstance) async throws -> String? = { _ in nil }
    package var originalProcessHasExited: @Sendable (AgentWorkflowInstance) -> Bool = { instance in
        @Dependency(AgentProcessExitClient.self) var process
        return process.hasExited(instance.processID, instance.processRuntimeID)
    }

    package init(
        store: AgentWorkflowStore,
        inspect: @escaping @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance,
        inspectReadiness: (@Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance)? = nil,
        inspectActiveSession: (@Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance)? = nil,
        activeSessionCommitGuard: (@Sendable (AgentWorkflowInstance) async -> (@Sendable () -> Bool))? = nil,
        provider: @escaping @Sendable (String) async -> (any AgentWorkflowProviding)?,
        synchronizeIngress: @escaping @Sendable () async throws -> Void = { },
        transcriptPath: @escaping @Sendable (AgentWorkflowInstance) async throws -> String? = { _ in nil },
        originalProcessHasExited: @escaping @Sendable (AgentWorkflowInstance) -> Bool = { instance in
            @Dependency(AgentProcessExitClient.self) var process
            return process.hasExited(instance.processID, instance.processRuntimeID)
        }
    ) {
        self.store = store
        self.inspect = inspect
        self.inspectReadiness = inspectReadiness
        self.inspectActiveSession = inspectActiveSession
        self.activeSessionCommitGuard = activeSessionCommitGuard
        self.provider = provider
        self.synchronizeIngress = synchronizeIngress
        self.transcriptPath = transcriptPath
        self.originalProcessHasExited = originalProcessHasExited
    }

    package func liveReadiness(_ instance: AgentWorkflowInstance) async throws -> AgentWorkflowInstance {
        if let inspectReadiness {
            return try await inspectReadiness(instance)
        }
        return try await inspect(instance)
    }

    package func liveActiveSession(_ instance: AgentWorkflowInstance) async throws -> AgentWorkflowInstance {
        if let inspectActiveSession {
            return try await inspectActiveSession(instance)
        }
        return try await liveReadiness(instance)
    }

    package static func isIdleForOperatorAction(_ readiness: AgentWorkflowReadiness) -> Bool {
        switch readiness {
        case .ready,
             .draft:
            true
        case .busy,
             .awaitingHuman,
             .unavailable:
            false
        }
    }

    package enum BackgroundReplyStatus: Equatable, Sendable {
        /// Saved background reply is intact in the native transcript AND currently
        /// reviewable by the operator (`backgroundResult` can succeed right now).
        case verifiable
        /// Original live process is still bound and native evidence positively
        /// proves the target turn's background work is still actively running.
        case liveBackgroundWorkActive
        /// Saved background reply exists and is not proven superseded, but cannot be
        /// reviewed right now (e.g. live process busy/awaiting input, approval node
        /// awaiting process exit, or conversation tab not restored). Blocks retry.
        case temporarilyUnreviewable
        /// Native transcript or metadata is missing, unreadable, truncated, or incomplete.
        /// Fail-closed: blocks retry and does not advertise an unusable review button.
        case unavailableOrIncomplete
        /// Positive native evidence proves later records superseded or interrupted the reply.
        case provenSuperseded(interruptedReason: String?)
    }

    private func verifyLiveProcessIdleForInterruption(_ bound: AgentWorkflowInstance, in archive: AgentWorkflowArchive) async -> Bool {
        guard let candidate = archive.instances.first(where: { $0.matchesBinding(bound) }) else {
            return false
        }
        guard
            let live = try? await liveReadiness(candidate),
            live.matchesBinding(bound),
            live.capabilityIssue == nil,
            Self.isIdleForOperatorAction(live.readiness) else {
            return false
        }
        return true
    }

    private func canVerifyActiveBackgroundTurn(
        invocation: AgentWorkflowInvocation,
        receipt: AgentWorkflowPendingReceipt,
        turn: PluginWorkflowTurn,
        bound: AgentWorkflowInstance,
        live: AgentWorkflowInstance,
        plugin: any AgentWorkflowProviding
    ) async -> AgentWorkflowTranscriptFile.VerifiedTranscriptSnapshot? {
        let prompt = invocation.stepTurn?.prompt ?? invocation.submissionText(pluginID: bound.pluginID)
        let boundary = invocation.isOriginalDelivery(turn, receipt: receipt, pluginID: bound.pluginID)
            ? receipt.originalSubmissionStart : receipt.selectedSubmission?.nativeStart
        let hookStartedAt = receipt.selectedSubmission?.submittedAt ?? receipt.submittedHookStartedAt
        let anchor = boundary.map {
            AgentWorkflowTranscriptFile.SubmissionAnchor(
                turnID: turn.nativeTurnID,
                boundary: $0,
                hookStartedAt: hookStartedAt
            )
        }
        do {
            let reader = try await readers.reader(
                turn: turn,
                instance: live,
                prompt: prompt,
                provider: plugin,
                anchor: anchor,
                forDelivery: true
            )
            guard let input = try await reader.verifyDelivery(turn, input: prompt) else { return nil }
            if let boundary {
                guard let actual = input.nativeStart, boundary.identifies(actual) else { return nil }
            }
            var snapshot = input.snapshot
            let parser = plugin.workflowTranscript(
                conversationID: live.conversationID,
                nativeTurnID: turn.nativeTurnID,
                prompt: prompt,
                candidate: ""
            )
            if !parser.startMarkers.isEmpty {
                let ownershipFile = try AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: parser)
                guard
                    case let .intact(hasLaterTurns) = try await ownershipFile.verifyBackgroundTurnOwnership(
                        of: turn,
                        hookStartedAt: hookStartedAt,
                        nativeStart: boundary ?? input.nativeStart
                    ),
                    !hasLaterTurns,
                    let verifiedSnapshot = await ownershipFile.verifiedSnapshot(at: turn.transcriptPath) else { return nil }
                snapshot = verifiedSnapshot
            }
            guard
                !(await store.isConversationSuperseded(
                    for: live,
                    expectedTurnID: turn.nativeTurnID,
                    expectedPath: turn.transcriptPath
                )),
                snapshot.isCurrent else {
                return nil
            }
            return snapshot
        } catch {
            return nil
        }
    }

    private func canVerifyBackgroundTranscript(
        invocation: AgentWorkflowInvocation,
        receipt: AgentWorkflowPendingReceipt,
        turn: PluginWorkflowTurn,
        bound: AgentWorkflowInstance,
        live: AgentWorkflowInstance,
        savedText: String,
        plugin: any AgentWorkflowProviding
    ) async -> Bool {
        let trimmedSaved = savedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSaved.isEmpty else { return false }
        let prompt = invocation.stepTurn?.prompt ?? invocation.submissionText(pluginID: bound.pluginID)
        let boundary = invocation.isOriginalDelivery(turn, receipt: receipt, pluginID: bound.pluginID)
            ? receipt.originalSubmissionStart : receipt.selectedSubmission?.nativeStart
        let hookStartedAt = receipt.selectedSubmission?.submittedAt ?? receipt.submittedHookStartedAt
        let anchor = boundary.map {
            AgentWorkflowTranscriptFile.SubmissionAnchor(
                turnID: turn.nativeTurnID,
                boundary: $0,
                hookStartedAt: hookStartedAt
            )
        }
        do {
            let reader = try await readers.reader(
                turn: turn,
                instance: live,
                prompt: prompt,
                provider: plugin,
                anchor: anchor,
                forDelivery: true
            )
            guard let input = try await reader.verifyDelivery(turn, input: prompt) else { return false }
            if let boundary {
                guard let actual = input.nativeStart, boundary.identifies(actual) else { return false }
            }
            let parser = plugin.workflowTranscript(
                conversationID: live.conversationID,
                nativeTurnID: turn.nativeTurnID,
                prompt: prompt,
                candidate: trimmedSaved
            )
            if !parser.startMarkers.isEmpty {
                let ownershipFile = try AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: parser)
                guard
                    case .intact = try await ownershipFile.verifyBackgroundTurnOwnership(
                        of: turn,
                        hookStartedAt: hookStartedAt,
                        nativeStart: boundary ?? input.nativeStart
                    ) else { return false }
            }
            let file = try AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: parser)
            guard
                let (outcome, end) = try await file.verifiedOutcome(for: input, hasStop: true),
                case let .succeeded(text)? = outcome,
                !end.hasPartialRecord else { return false }
            let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmedText.isEmpty
                && trimmedText == trimmedSaved
                && !AgentAuthenticationFailure.matches(pluginID: bound.pluginID, text: text)
        } catch {
            return false
        }
    }

    private func backgroundReviewTarget(
        for invocation: AgentWorkflowInvocation,
        in run: AgentWorkflowRun,
        receipt: AgentWorkflowPendingReceipt,
        turn: PluginWorkflowTurn,
        bound: AgentWorkflowInstance,
        owner: AgentWorkflowInstance,
        exited: Bool,
        archive: AgentWorkflowArchive
    ) async -> AgentWorkflowInstance? {
        guard
            run.pendingApproval == nil,
            !archive.hasActiveApproval(for: invocation.id, agentID: bound.agentID, in: run),
            let node = run.definition.nodes.first(where: { $0.id == invocation.nodeID }),
            node.kind == .agent,
            receipt.conversationID == bound.conversationID,
            receipt.continuationFailure == nil,
            receipt.continuations?.contains(where: { $0.isRetired != true }) != true,
            let resolved = receipt.resolvedCompletionEvidence(for: turn),
            resolved.event.kind == .stopCandidate,
            resolved.event.hasPendingWork else {
            return nil
        }
        let requiresApproval = run.definition.requiresApproval(invocation.nodeID)
        if requiresApproval, node.completion == .explicit, invocation.stepTurn?.completionRequested != true {
            return nil
        }
        if exited {
            guard
                let candidate = archive.instances.first(where: {
                    $0.matchesConversation(bound)
                        && !$0.matchesProcess(bound)
                        && !$0.matchesProcess(owner)
                        && $0.capabilityIssue == nil
                }) else { return nil }
            return candidate
        }
        guard !requiresApproval else { return nil }
        let liveOwner = !originalProcessHasExited(owner) ? owner : bound
        guard let candidate = archive.instances.first(where: { $0.matchesBinding(liveOwner) }) else {
            return nil
        }
        guard
            let live = try? await liveReadiness(candidate),
            live.matchesBinding(liveOwner),
            live.capabilityIssue == nil,
            Self.isIdleForOperatorAction(live.readiness) else {
            return nil
        }
        return live
    }

    package func backgroundReplyStatus(
        for invocation: AgentWorkflowInvocation,
        in run: AgentWorkflowRun,
        receipt: AgentWorkflowPendingReceipt,
        turn: PluginWorkflowTurn,
        bound: AgentWorkflowInstance,
        archive: AgentWorkflowArchive
    ) async -> BackgroundReplyStatus {
        guard bound.hostID == store.hostID else { return .unavailableOrIncomplete }
        let resolved = receipt.resolvedCompletionEvidence(for: turn)
        let owner = resolved?.writer ?? bound
        let exited = originalProcessHasExited(bound) && originalProcessHasExited(owner)
        guard let plugin = await provider(bound.pluginID) else { return .unavailableOrIncomplete }
        let savedText = resolved?.event.text ?? ""
        if let native = plugin as? any AgentNativeReplyVerifying {
            guard
                let status = try? await native.backgroundReplyStatus(
                    conversationID: bound.conversationID,
                    nativeTurnID: turn.nativeTurnID,
                    transcriptPath: turn.transcriptPath,
                    savedReplyText: savedText
                ) else { return .unavailableOrIncomplete }
            switch status {
            case .invalidated:
                return .unavailableOrIncomplete
            case .active:
                if exited {
                    if
                        let target = await backgroundReviewTarget(
                            for: invocation, in: run, receipt: receipt, turn: turn,
                            bound: bound, owner: owner, exited: true, archive: archive
                        ),
                        await canVerifyBackgroundTranscript(
                            invocation: invocation, receipt: receipt, turn: turn,
                            bound: bound, live: target, savedText: savedText, plugin: plugin
                        ) {
                        return .verifiable
                    }
                    return .unavailableOrIncomplete
                }
                guard
                    !originalProcessHasExited(bound),
                    !originalProcessHasExited(owner),
                    let candidate = archive.instances.first(where: { $0.matchesBinding(owner) }),
                    let live = try? await liveActiveSession(candidate),
                    live.matchesBinding(owner),
                    live.capabilityIssue == nil,
                    await canVerifyActiveBackgroundTurn(
                        invocation: invocation, receipt: receipt, turn: turn,
                        bound: bound, live: live, plugin: plugin
                    ) != nil else {
                    return .unavailableOrIncomplete
                }
                return .liveBackgroundWorkActive
            case .unknown:
                // When original processes have already exited, verify the saved transcript
                // directly so missing auxiliary summary metadata does not hide an intact reply,
                // while missing or truncated transcripts remain `.unavailableOrIncomplete`.
                if
                    exited,
                    let target = await backgroundReviewTarget(
                        for: invocation, in: run, receipt: receipt, turn: turn,
                        bound: bound, owner: owner, exited: true, archive: archive
                    ),
                    await canVerifyBackgroundTranscript(
                        invocation: invocation, receipt: receipt, turn: turn,
                        bound: bound, live: target, savedText: savedText, plugin: plugin
                    ) {
                    return .verifiable
                }
                return .unavailableOrIncomplete
            case .intact:
                guard
                    let target = await backgroundReviewTarget(
                        for: invocation, in: run, receipt: receipt, turn: turn,
                        bound: bound, owner: owner, exited: exited, archive: archive
                    ) else {
                    return .temporarilyUnreviewable
                }
                let ok = await canVerifyBackgroundTranscript(
                    invocation: invocation, receipt: receipt, turn: turn,
                    bound: bound, live: target, savedText: savedText, plugin: plugin
                )
                return ok ? .verifiable : .unavailableOrIncomplete
            case let .superseded(interruptedReason):
                if let interruptedReason {
                    if exited {
                        return .provenSuperseded(interruptedReason: interruptedReason)
                    }
                    if await verifyLiveProcessIdleForInterruption(owner, in: archive) {
                        return .provenSuperseded(interruptedReason: interruptedReason)
                    }
                    return .temporarilyUnreviewable
                }
                // Same-turn interim reply overwrite without explicit interruption
                // proof requires confirmed exit of both original and emitting processes.
                return exited ? .provenSuperseded(interruptedReason: nil) : .temporarilyUnreviewable
            }
        }
        let prompt = invocation.stepTurn?.prompt ?? invocation.submissionText(pluginID: bound.pluginID)
        let candidate = savedText.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let parser = plugin.workflowTranscript(
                conversationID: bound.conversationID,
                nativeTurnID: turn.nativeTurnID,
                prompt: prompt,
                candidate: candidate
            )
            let file = try AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: parser)
            if !parser.startMarkers.isEmpty {
                let boundary = invocation.isOriginalDelivery(turn, receipt: receipt, pluginID: bound.pluginID)
                    ? receipt.originalSubmissionStart : receipt.selectedSubmission?.nativeStart
                let hookStartedAt = receipt.selectedSubmission?.submittedAt ?? receipt.submittedHookStartedAt
                var verifiedStart = boundary
                if invocation.isOriginalDelivery(turn, receipt: receipt, pluginID: bound.pluginID) {
                    let anchor = boundary.map { AgentWorkflowTranscriptFile.SubmissionAnchor(turnID: turn.nativeTurnID, boundary: $0, hookStartedAt: hookStartedAt) }
                    let reader = try await readers.reader(turn: turn, instance: bound, prompt: prompt, provider: plugin, anchor: anchor, forDelivery: true)
                    guard let proof = try await reader.verifyDelivery(turn, input: prompt), try await file.start(at: proof) else {
                        return .unavailableOrIncomplete
                    }
                    if let boundary {
                        guard let actual = proof.nativeStart, boundary.identifies(actual) else {
                            return .unavailableOrIncomplete
                        }
                    }
                    verifiedStart = boundary ?? proof.nativeStart
                }
                let ownershipFile = try AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: parser)
                guard
                    case .intact = try await ownershipFile.verifyBackgroundTurnOwnership(
                        of: turn,
                        hookStartedAt: hookStartedAt,
                        nativeStart: verifiedStart
                    ) else {
                    return .unavailableOrIncomplete
                }
            }
            guard let (outcome, end) = try await file.verifiedOutcome(at: turn.transcriptPath, hasStop: true), !end.hasPartialRecord else {
                return .unavailableOrIncomplete
            }
            switch outcome {
            case let .interrupted(reason)?:
                if exited {
                    return .provenSuperseded(interruptedReason: reason)
                }
                if await verifyLiveProcessIdleForInterruption(owner, in: archive) {
                    return .provenSuperseded(interruptedReason: reason)
                }
                return .temporarilyUnreviewable
            case .failed?:
                return exited ? .provenSuperseded(interruptedReason: nil) : .temporarilyUnreviewable
            case let .succeeded(text)?:
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if exited, !trimmed.isEmpty, !candidate.isEmpty, trimmed != candidate {
                    return .provenSuperseded(interruptedReason: nil)
                }
                if !trimmed.isEmpty, trimmed == candidate {
                    let target = await backgroundReviewTarget(
                        for: invocation, in: run, receipt: receipt, turn: turn,
                        bound: bound, owner: owner, exited: exited, archive: archive
                    )
                    return target != nil ? .verifiable : .temporarilyUnreviewable
                }
                return .temporarilyUnreviewable
            case nil:
                return .unavailableOrIncomplete
            }
        } catch {
            return .unavailableOrIncomplete
        }
    }

    package func backgroundReplyStatuses(in run: AgentWorkflowRun, archive: AgentWorkflowArchive) async -> [UUID: BackgroundReplyStatus] {
        guard run.status == .paused else { return [:] }
        var statuses: [UUID: BackgroundReplyStatus] = [:]
        for call in run.invocations where call.round == run.round && [.uncertain, .running].contains(call.status) {
            guard
                run.invocations.last(where: { $0.nodeID == call.nodeID && $0.round == run.round })?.id == call.id,
                let receipt = archive.pendingReceipts?[call.id],
                let turn = archive.unresolvedBackgroundTurn(for: call),
                turn.nativeTurnID == call.resultTurnID,
                turn.transcriptPath == call.resultTranscriptPath,
                let bound = run.instance(for: call),
                bound.hostID == store.hostID else { continue }
            statuses[call.id] = await backgroundReplyStatus(
                for: call, in: run, receipt: receipt, turn: turn, bound: bound, archive: archive
            )
        }
        return statuses
    }

    package func isLiveBackgroundWorkActive(
        for invocation: AgentWorkflowInvocation,
        in run: AgentWorkflowRun,
        archive: AgentWorkflowArchive
    ) async -> Bool {
        guard
            let receipt = archive.pendingReceipts?[invocation.id],
            let turn = archive.unresolvedBackgroundTurn(for: invocation),
            turn.nativeTurnID == invocation.resultTurnID,
            turn.transcriptPath == invocation.resultTranscriptPath,
            let bound = run.instance(for: invocation),
            bound.hostID == store.hostID else {
            return false
        }
        return await backgroundReplyStatus(
            for: invocation, in: run, receipt: receipt, turn: turn, bound: bound, archive: archive
        ) == .liveBackgroundWorkActive
    }

    /// Re-synchronizes ingress and re-verifies live identity, receipt, and active
    /// native background evidence immediately before handing off to `store.resume`.
    package func verifyActiveBackgroundMonitoringBeforeCommit(
        for invocation: AgentWorkflowInvocation,
        in run: AgentWorkflowRun,
        receipt: AgentWorkflowPendingReceipt,
        turn: PluginWorkflowTurn,
        bound: AgentWorkflowInstance
    ) async throws -> AgentWorkflowStore.ResumedBackgroundMonitoring {
        try await synchronizeIngress()
        let latestArchive = try await store.snapshot()
        guard
            let latestRun = latestArchive.runs.first(where: { $0.id == run.id }),
            latestRun.revision == run.revision,
            latestRun.controlRevision == run.controlRevision,
            latestRun.status == .paused,
            let latestCall = latestRun.invocations.first(where: { $0.id == invocation.id }),
            latestCall.status == .uncertain,
            latestCall.round == latestRun.round,
            latestCall.resultTurnID == turn.nativeTurnID,
            latestCall.resultTranscriptPath == turn.transcriptPath,
            latestArchive.pendingReceipts?[invocation.id] == receipt,
            !latestArchive.hasPendingFinalCompletion(for: latestCall),
            latestArchive.unresolvedBackgroundTurn(for: latestCall) == turn,
            let latestBound = latestRun.instance(for: latestCall),
            latestBound.hostID == store.hostID,
            latestBound.matchesBinding(bound),
            let resolved = receipt.resolvedCompletionEvidence(for: turn),
            resolved.event.kind == .stopCandidate,
            resolved.event.hasPendingWork else {
            throw AgentWorkflowError("The workflow changed. Reload before continuing.")
        }
        let owner = resolved.writer ?? latestBound
        guard
            !originalProcessHasExited(latestBound),
            !originalProcessHasExited(owner),
            let candidate = latestArchive.instances.first(where: { $0.matchesBinding(owner) }) else {
            throw AgentWorkflowError("The workflow changed. Reload before continuing.")
        }
        let live = try await liveActiveSession(candidate)
        let savedText = resolved.event.text
        guard
            live.matchesBinding(owner),
            live.capabilityIssue == nil,
            let plugin = await provider(latestBound.pluginID),
            let native = plugin as? any AgentNativeReplyVerifying,
            (try? await native.backgroundReplyStatus(
                conversationID: latestBound.conversationID,
                nativeTurnID: turn.nativeTurnID,
                transcriptPath: turn.transcriptPath,
                savedReplyText: savedText
            )) == .active,
            let transcriptSnapshot = await canVerifyActiveBackgroundTurn(
                invocation: latestCall, receipt: receipt, turn: turn,
                bound: latestBound, live: live, plugin: plugin
            ) else {
            throw AgentWorkflowError("The workflow changed. Reload before continuing.")
        }
        let sessionCommitGuard: @Sendable () -> Bool = if let activeSessionCommitGuard {
            await activeSessionCommitGuard(live)
        } else {
            {
                if live.pluginID == "antigravity" {
                    @Dependency(AntigravityProcessSessionClient.self) var antigravity
                    switch antigravity.livePresenceAtLaunch(String(live.processID), live.processRuntimeID, nil) {
                    case let .verified(liveID, _):
                        return liveID.caseInsensitiveCompare(live.conversationID) == .orderedSame
                    case .absent,
                         .unknown:
                        return false
                    case .unavailable:
                        return true
                    }
                }
                return true
            }
        }
        let expectedConversationID = latestBound.conversationID
        let expectedTurnID = turn.nativeTurnID
        let expectedPath = turn.transcriptPath
        let verifyAtCommit: @Sendable () -> Bool = {
            guard sessionCommitGuard() else { return false }
            return native.isActiveBackgroundTurnUnchangedSync(
                conversationID: expectedConversationID,
                nativeTurnID: expectedTurnID,
                transcriptPath: expectedPath,
                savedReplyText: savedText
            )
        }
        return .init(
            turn: turn,
            bound: latestBound,
            writer: live,
            expectedReceipt: receipt,
            transcriptSnapshot: transcriptSnapshot,
            verifyAtCommit: verifyAtCommit
        )
    }

    package func verifiableBackgroundResultInvocationIDs(
        in run: AgentWorkflowRun,
        archive: AgentWorkflowArchive,
        statuses: [UUID: BackgroundReplyStatus]? = nil
    ) async -> [UUID] {
        guard run.status == .paused else { return [] }
        let resolved: [UUID: BackgroundReplyStatus] = if let statuses {
            statuses
        } else {
            await backgroundReplyStatuses(in: run, archive: archive)
        }
        return run.invocations.compactMap { call in
            guard call.round == run.round, resolved[call.id] == .verifiable else { return nil }
            return call.id
        }
    }

    package func recover(_ original: AgentWorkflowRun) async throws -> AgentWorkflowRun {
        guard original.status == .paused, !original.definition.agentInstanceIDs.isEmpty else { return original }
        try await synchronizeIngress()
        let archive = try await store.snapshot()
        var run = try archive.runAfterReceiptConfirmation(original)
        if run.hasNewFailure(since: original) || run.hasNewInterruption(since: original) {
            return run
        }
        let reconciled = run
        for invocation in reconciled.invocations {
            let receipt = archive.pendingReceipts?[invocation.id]
            guard
                receipt?.continuationFailure == nil,
                receipt?.continuations?.contains(where: { $0.isRetired != true }) != true,
                [.uncertain, .running].contains(invocation.status) || (invocation.status == .awaitingAcceptance && receipt != nil),
                var bound = reconciled.instance(for: invocation),
                bound.hostID == store.hostID,
                let node = original.definition.nodes.first(where: { $0.id == invocation.nodeID }) else { continue }
            let turn: PluginWorkflowTurn
            var discovered: AgentWorkflowTranscriptFile.VerifiedSubmission?
            let needsAcceptance = invocation.nativeTurnID == nil
            if needsAcceptance {
                if let receipt {
                    bound.conversationID = receipt.conversationID
                    turn = receipt.turn
                } else {
                    guard invocation.status == .uncertain, archive.earlyCompletions?[invocation.id]?.isEmpty != false else { continue }
                    guard
                        let current = archive.instances.first(where: {
                            $0.agentID == bound.agentID && $0.pluginID == bound.pluginID && $0.workspacePane.isSamePane(as: bound.workspacePane)
                        }), !current.conversationID.isEmpty,
                        bound.conversationID.isEmpty || bound.conversationID == current.conversationID else {
                        throw AgentWorkflowError("\(bound.displayName): Restore the original task's conversation before continuing. Nothing was resent.")
                    }
                    let live = try await inspect(current)
                    guard live.matchesBinding(current) else { throw AgentWorkflowInspectionUnavailable() }
                    if let issue = live.capabilityIssue {
                        throw AgentWorkflowError(issue)
                    }
                    guard let path = try await transcriptPath(live), let plugin = await provider(live.pluginID) else {
                        throw AgentWorkflowError("\(bound.displayName): No verified native transcript is available to recover the missing submission receipt. Nothing was resent.")
                    }
                    let file = try AgentWorkflowTranscriptFile(path: path, parser: plugin.workflowTranscript(
                        conversationID: live.conversationID, nativeTurnID: "", prompt: invocation.submissionText(pluginID: live.pluginID), candidate: ""
                    ))
                    guard let proof = try await file.findSubmission(prompt: invocation.submissionText(pluginID: live.pluginID), notBefore: invocation.createdAt, path: path) else {
                        throw AgentWorkflowError("\(bound.displayName): The original task input was not found in the verified native transcript. Nothing was resent.")
                    }
                    discovered = proof
                    bound = live
                    turn = proof.turn
                }
            } else {
                guard let turnID = invocation.resultTurnID, let path = invocation.resultTranscriptPath else { continue }
                turn = .init(nativeTurnID: turnID, transcriptPath: path)
            }
            guard !turn.nativeTurnID.isEmpty else { continue }
            let isBackgroundTurn = receipt?.hasUnresolvedBackgroundTurn(for: turn) == true
            if isBackgroundTurn {
                guard let receipt else { continue }
                let bgStatus = await backgroundReplyStatus(for: invocation, in: run, receipt: receipt, turn: turn, bound: bound, archive: archive)
                guard case let .provenSuperseded(interruptedReason) = bgStatus else { continue }
                try await synchronizeIngress()
                let latestArchive = try await store.snapshot()
                guard latestArchive.pendingReceipts?[invocation.id] == receipt else { continue }
                let recheckStatus = await backgroundReplyStatus(for: invocation, in: run, receipt: receipt, turn: turn, bound: bound, archive: latestArchive)
                guard recheckStatus == bgStatus else { continue }
                let owner = receipt.resolvedCompletionEvidence(for: turn)?.writer ?? bound
                let ownerExited = originalProcessHasExited(bound) && originalProcessHasExited(owner)
                if interruptedReason == nil {
                    guard ownerExited else { continue }
                }
                try Task.checkCancellation()
                let message = interruptedReason
                    ?? "\(bound.displayName)'s saved interim background reply was superseded by later native output without a verified Stop. Open the run details to review the latest reply or mark this step for retry; nothing was resent."
                if !run.definition.requiresApproval(invocation.nodeID) {
                    let verified: AgentWorkflowInstance
                    if !ownerExited {
                        guard let candidate = latestArchive.instances.first(where: { $0.matchesBinding(owner) }) else {
                            continue
                        }
                        let live = try await liveReadiness(candidate)
                        guard
                            live.matchesBinding(owner),
                            live.capabilityIssue == nil,
                            Self.isIdleForOperatorAction(live.readiness) else {
                            continue
                        }
                        verified = live
                    } else if let candidate = latestArchive.instances.first(where: { $0.matchesConversation(bound) }) {
                        let live = try await inspect(candidate)
                        guard live.matchesBinding(candidate) else {
                            throw AgentWorkflowError("The Agent changed while recovering its result.")
                        }
                        verified = live
                    } else {
                        verified = bound
                    }
                    run = try await store.recoverResult(
                        invocation: invocation, in: run, turn: turn, instance: verified,
                        catalogConversation: latestArchive.instances.first(where: { $0.matchesProcess(verified) })?.conversationID,
                        completion: receipt.resolvedCompletion(for: turn), outcome: .interrupted(message), nativeEnd: nil,
                        now: Date(), discoveredSubmission: nil, candidateVerified: false, clearSupersededBackgroundReceipt: receipt
                    )
                    return run
                } else {
                    run = try await store.clearSupersededBackgroundTurn(
                        invocation: invocation,
                        in: run,
                        turn: turn,
                        expectedReceipt: receipt,
                        reason: message
                    )
                    return run
                }
            }
            let canSucceed = node.completion != .explicit || invocation.stepTurn?.completionRequested == true
            let completion = receipt?.resolvedCompletion(for: turn)
            if let completion, AgentWorkflowArchive.isSettledInterruption(completion, for: invocation) {
                continue
            }
            let knownFailure = completion?.kind == .failed
                || completion.map { AgentAuthenticationFailure.matches(pluginID: bound.pluginID, text: $0.text) } == true
            let knownInterruption = completion.map { $0.kind == .interrupted && !$0.hasPendingWork } == true
            let canCheckNativeInterruption = (!needsAcceptance || receipt != nil)
                && !run.definition.requiresApproval(invocation.nodeID)
                && invocation.interruptedTurnID == nil
                && [.uncertain, .running].contains(invocation.status)
            // Operator pause keeps accepted work running. Continue can check a
            // missing Stop without first forcing the delivery into uncertainty.
            let missingStop = original.automaticRetrySuppressed == true && !needsAcceptance
                && completion == nil && invocation.interruptedTurnID == nil && invocation.hasAskedQuestion != true
            guard
                invocation.status == .uncertain || (invocation.status == .awaitingAcceptance && receipt != nil) || receipt?.needsResultRecovery == true || knownFailure || knownInterruption || missingStop,
                canSucceed || needsAcceptance || knownFailure || knownInterruption || canCheckNativeInterruption else { continue }
            let current: AgentWorkflowInstance
            if needsAcceptance {
                if
                    receipt != nil, !archive.instances.contains(where: { $0.matchesProcess(bound) }),
                    let instance = archive.instances.first(where: { $0.matchesConversation(bound) }) {
                    current = instance
                } else {
                    current = bound
                }
            } else if let instance = archive.instances.first(where: { $0.matchesConversation(bound) }) {
                current = instance
            } else if archive.instances.contains(where: { $0.matchesProcess(bound) }) {
                current = bound
            } else {
                throw AgentWorkflowError("\(bound.displayName): Restore the accepted task's conversation in its Agent tab before continuing. Nothing was resent.")
            }
            let live: AgentWorkflowInstance
            do {
                live = try await inspect(current)
            } catch is AgentWorkflowInspectionUnavailable where invocation.status == .awaitingAcceptance {
                continue
            }
            guard live.matchesBinding(current) else { throw AgentWorkflowError("The Agent changed while recovering its result.") }
            if needsAcceptance, let issue = live.capabilityIssue {
                throw AgentWorkflowError(issue)
            }
            guard
                let (outcome, nativeEnd) = try await nativeOutcome(
                    for: invocation, turn: turn, instance: live, receipt: receipt, completion: completion, discovered: discovered,
                    allowNativeInterruptionCheck: canCheckNativeInterruption
                ) else { continue }
            let interruptionOnly = !(canSucceed || needsAcceptance || knownFailure)
            if interruptionOnly {
                switch outcome {
                case .interrupted,
                     .failed: break
                case .succeeded: continue
                }
            }
            try await synchronizeIngress()
            let verified = try await inspect(live)
            guard verified.matchesBinding(live) else { throw AgentWorkflowError("The Agent changed while recovering its result.") }
            if discovered != nil, try await transcriptPath(verified) != turn.transcriptPath {
                throw AgentWorkflowError("The Agent transcript changed while recovering its missing receipt. Try continuing again.")
            }
            try Task.checkCancellation()
            let result: AgentWorkflowTranscriptOutcome?
            var candidateVerified = false
            if case let .succeeded(answer) = outcome, AgentAuthenticationFailure.matches(pluginID: live.pluginID, text: answer) {
                result = .failed(answer)
            } else if case .succeeded = outcome, !canSucceed {
                // Explicit steps can accept the delivery and wait for a completion request.
                result = nil
            } else if case let .succeeded(answer) = outcome {
                do {
                    candidateVerified = try await run.verifyCandidateResult(answer, fromNode: invocation.nodeID, invocationID: invocation.id)
                    result = outcome
                } catch {
                    result = .failed(error.localizedDescription)
                }
            } else {
                result = outcome
            }
            run = try await store.recoverResult(
                invocation: invocation, in: run, turn: turn, instance: verified,
                catalogConversation: archive.instances.first(where: { $0.matchesProcess(verified) })?.conversationID,
                completion: completion, outcome: result, nativeEnd: nativeEnd, now: Date(), discoveredSubmission: discovered,
                candidateVerified: candidateVerified
            )
            if run.hasNewFailure(since: original) || run.hasNewInterruption(since: original) {
                return run
            }
        }
        return run
    }

    private func nativeOutcome(
        for invocation: AgentWorkflowInvocation, turn: PluginWorkflowTurn, instance: AgentWorkflowInstance,
        receipt: AgentWorkflowPendingReceipt?, completion: PluginWorkflowEvent?, discovered: AgentWorkflowTranscriptFile.VerifiedSubmission? = nil,
        allowNativeInterruptionCheck: Bool = false
    ) async throws -> (AgentWorkflowTranscriptOutcome, AgentWorkflowTranscriptFile.VerifiedRecoveryEnd?)? {
        if let completion, completion.kind == .failed {
            return (.failed(completion.text), nil)
        }
        guard let provider = await provider(instance.pluginID) else { return nil }
        let candidate = completion?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = invocation.stepTurn?.prompt ?? invocation.submissionText(pluginID: instance.pluginID)
        var transcriptOutcome: (AgentWorkflowTranscriptOutcome, AgentWorkflowTranscriptFile.VerifiedRecoveryEnd?)?
        var deliveryVerifiedForTurn = invocation.nativeTurnID != nil
        do {
            let parser = provider.workflowTranscript(conversationID: instance.conversationID, nativeTurnID: turn.nativeTurnID, prompt: prompt, candidate: candidate ?? "")
            let proof: AgentWorkflowTranscriptFile.VerifiedSubmission?
            if discovered == nil, !parser.startMarkers.isEmpty, invocation.isOriginalDelivery(turn, receipt: receipt, pluginID: instance.pluginID) {
                proof = try await readers.delivery(for: invocation, turn: turn, instance: instance, receipt: receipt, provider: provider)
            } else {
                proof = nil
            }
            if discovered != nil || parser.startMarkers.isEmpty || !invocation.isOriginalDelivery(turn, receipt: receipt, pluginID: instance.pluginID) || proof != nil {
                if discovered != nil || parser.startMarkers.isEmpty || proof != nil {
                    deliveryVerifiedForTurn = true
                }
                let file = try AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: parser)
                var ready = true
                if let proof {
                    ready = try await file.start(at: proof)
                    if ready {
                        try await store.rememberDelivery(proof, invocationID: invocation.id)
                    }
                }
                if ready {
                    let recovered = if let discovered {
                        try await file.verifiedOutcome(for: discovered, hasStop: completion?.kind == .stopCandidate)
                    } else {
                        try await file.verifiedOutcome(at: turn.transcriptPath)
                    }
                    if let (result, end) = recovered, let outcome = result {
                        if case let .succeeded(text) = outcome, completion?.corroboratesAnswer(text) == false {
                            transcriptOutcome = nil
                        } else {
                            transcriptOutcome = (outcome, end)
                        }
                    }
                }
            }
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            transcriptOutcome = nil
        }
        if let transcriptOutcome {
            return transcriptOutcome
        }
        // A persisted, unsettled `.interrupted` hook event settles once the
        // original delivery has been verified, even when the terminal already
        // returned to a plain prompt without a later explicit input.
        if
            deliveryVerifiedForTurn,
            let completion,
            completion.kind == .interrupted,
            !completion.hasPendingWork {
            let reason = completion.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return (.interrupted(reason.isEmpty ? "The native turn was interrupted." : reason), nil)
        }
        // Native interruption proof stands independently of Stop hooks (including
        // unaccepted `.submitted` receipts once original input is verified), while
        // native success without a Stop hook never auto-completes a workflow step.
        if allowNativeInterruptionCheck, deliveryVerifiedForTurn, let native = provider as? any AgentNativeReplyVerifying {
            if
                let recovered = try? await native.recoverNativeReply(
                    conversationID: instance.conversationID,
                    nativeTurnID: turn.nativeTurnID,
                    transcriptPath: turn.transcriptPath
                ),
                case .interrupted = recovered {
                return (recovered, nil)
            }
        }
        return nil
    }
}

extension AgentWorkflowRun {
    package func hasNewFailure(since previous: Self) -> Bool {
        let failed = Set(previous.invocations.lazy.filter { $0.status == .failed }.map(\.id))
        return invocations.contains { $0.status == .failed && !failed.contains($0.id) }
    }

    package func hasNewInterruption(since previous: Self) -> Bool {
        let priorInterrupted: [UUID: String] = Dictionary(uniqueKeysWithValues: previous.invocations.compactMap { call in
            guard let turnID = call.interruptedTurnID, call.interruptionContinued != true else { return nil }
            return (call.id, turnID)
        })
        return invocations.contains { call in
            guard let turnID = call.interruptedTurnID, call.interruptionContinued != true else { return false }
            return priorInterrupted[call.id] != turnID
        }
    }
}

private extension AgentWorkflowArchive {
    func runAfterReceiptConfirmation(_ expected: AgentWorkflowRun) throws -> AgentWorkflowRun {
        let changed = AgentWorkflowError("The workflow run changed. Reload before applying this action.")
        guard
            let current = runs.first(where: { $0.id == expected.id }),
            current.controlRevision == expected.controlRevision else { throw changed }
        if current.revision == expected.revision {
            return current
        }
        var confirmed = try AgentWorkflowExecution(validating: expected)
        guard current.invocations.count == expected.invocations.count else { throw changed }
        var confirmedFailures = Set<String>()
        for (old, new) in zip(expected.invocations, current.invocations) where old != new {
            guard old.id == new.id, let writer = current.instance(for: new) else { throw changed }
            let receipt = pendingReceipts?[old.id]
            // Settling a failure removes its pending receipt. The failed call
            // already carries the verified writer, result turn and reason.
            let failure = new.status == .failed && old.status != .failed && new.round == expected.round ? new.issue : nil
            let result = new.status == .succeeded && old.status != .succeeded && new.round == expected.round ? new.result : nil
            guard new.status == .running || failure != nil || result != nil else { throw changed }
            if [.awaitingAcceptance, .uncertain].contains(old.status), old.nativeTurnID == nil || new.status == .running {
                guard let nativeTurnID = new.nativeTurnID, let path = new.nativeTranscriptPath else { throw changed }
                if old.nativeTurnID == nil, failure == nil, result == nil {
                    guard
                        let receipt,
                        receipt.conversationID == writer.conversationID,
                        receipt.turn == PluginWorkflowTurn(nativeTurnID: nativeTurnID, transcriptPath: path) else { throw changed }
                }
                let firstConversation = old.nativeTurnID == nil && expected.instance(for: old)?.conversationID != writer.conversationID
                if old.nativeTurnID == nil, expected.instance(for: old)?.matchesProcess(writer) != true {
                    try confirmed.recoverAcceptance(
                        invocationID: old.id, instance: writer,
                        turn: .init(nativeTurnID: nativeTurnID, transcriptPath: path),
                        allowFirstConversationBinding: firstConversation
                    )
                } else {
                    try confirmed.accept(
                        invocationID: old.id, instance: writer, nativeTurnID: nativeTurnID,
                        transcriptPath: path, bindFirstConversation: firstConversation
                    )
                }
            }
            let recorded = confirmed.run.invocations.first { $0.id == new.id }?.stepTurn
            if let failure, let turn = new.stepTurn, recorded?.id != turn.id {
                try confirmed.failContinuation(invocationID: new.id, instance: writer, turn: .init(
                    id: turn.id, transcriptPath: turn.transcriptPath, prompt: turn.prompt
                ), reason: failure)
                confirmedFailures.insert(failure)
                continue
            }
            if let turn = new.stepTurn {
                let reopened = recorded?.stopped == true && (!turn.stopped || (receipt?.resumedHookStartedAt != nil
                        && receipt?.stopBoundary?.nativeRecord == true && recorded?.id == turn.id))
                let acceptedReminder = old.continuationInstance != nil && new.continuationInstance == nil && old.continuationTurnID == turn.id
                if reopened || acceptedReminder, recorded?.id == turn.id {
                    guard
                        receipt?.stopBoundary?.nativeRecord == true,
                        receipt?.completion == nil || turn.stopped else { throw changed }
                }
                if recorded?.id != turn.id || reopened || acceptedReminder {
                    try confirmed.observeStepTurn(invocationID: new.id, instance: writer, turn: .init(
                        id: turn.id, transcriptPath: turn.transcriptPath, prompt: turn.prompt
                    ), confirmsContinuation: acceptedReminder)
                }
                if turn.stopped, recorded?.id != turn.id || recorded?.stopped != true || reopened {
                    if failure == nil, result == nil {
                        let stopTurn = PluginWorkflowTurn(nativeTurnID: turn.id, transcriptPath: turn.transcriptPath)
                        let hasHookStop = receipt?.resolvedCompletion(for: stopTurn).map { !$0.hasPendingWork } == true
                        let hasRecoveredNativeStop = receipt?.stopBoundary?.nativeRecord == true
                            && receipt?.resumedHookStartedAt == nil
                            && receipt?.backgroundTurn != stopTurn
                            && (receipt?.turn == stopTurn || old.resultTurnID == turn.id)
                        guard hasHookStop || hasRecoveredNativeStop else { throw changed }
                    }
                    try confirmed.stopStepTurn(invocationID: new.id, turnID: turn.id)
                }
            }
            if let failure, let turnID = new.resultTurnID {
                try confirmed.fail(
                    invocationID: new.id,
                    instance: writer,
                    nativeTurnID: turnID,
                    reason: failure,
                    suppressAutomaticRetry: current.automaticRetrySuppressed == true
                )
                confirmedFailures.insert(failure)
            }
            if let result {
                guard try confirmed.succeed(result, instance: writer, now: result.completedAt) else { throw changed }
            }
        }
        var comparable = confirmed.run
        if let issue = current.issue, confirmedFailures.contains(issue) {
            comparable.issue = issue
        }
        for (index, instance) in current.instances.enumerated() where comparable.instances.indices.contains(index) {
            comparable.instances[index].readiness = instance.readiness
        }
        comparable.revision = expected.revision
        if comparable == expected {
            guard
                current.invocations.contains(where: { call in
                    guard let receipt = pendingReceipts?[call.id] else { return false }
                    return receipt.resumedHookStartedAt != nil && receipt.stopBoundary?.nativeRecord == true
                        && receipt.completion?.kind == .stopCandidate && call.stepTurn?.stopped == true
                }) else { throw changed }
        }
        comparable.revision = current.revision
        guard comparable == current else { throw changed }
        return current
    }
}

extension AgentWorkflowStore {
    /// Check the revision and background status at the same write that settles the turn.
    package func recoverResult(
        invocation: AgentWorkflowInvocation, in expected: AgentWorkflowRun, turn: PluginWorkflowTurn,
        instance: AgentWorkflowInstance, catalogConversation: String?,
        completion: PluginWorkflowEvent?, outcome: AgentWorkflowTranscriptOutcome?,
        nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd?, now: Date,
        discoveredSubmission: AgentWorkflowTranscriptFile.VerifiedSubmission? = nil,
        candidateVerified: Bool = false,
        clearSupersededBackgroundReceipt: AgentWorkflowPendingReceipt? = nil
    ) throws -> AgentWorkflowRun {
        var archive = try load()
        let changed = AgentWorkflowError("The workflow run changed. Reload before applying this action.")
        guard
            let runIndex = archive.runs.firstIndex(where: { $0.id == expected.id }),
            let index = expected.invocations.firstIndex(where: { $0.id == invocation.id }) else { throw changed }
        let current: AgentWorkflowRun
        do {
            current = try archive.runAfterReceiptConfirmation(expected)
        } catch {
            let stored = archive.runs[runIndex]
            // An identical completion of this call by the live monitor is benign.
            guard
                stored.controlRevision == expected.controlRevision,
                stored.invocations.indices.contains(index),
                case let .succeeded(text)? = outcome else { throw changed }
            let completed = stored.invocations[index]
            guard
                completed.id == invocation.id, completed.status == .succeeded, completed.result?.text == text,
                completed.resultTurnID == turn.nativeTurnID, completed.resultTranscriptPath == turn.transcriptPath,
                stored.instance(for: completed)?.matchesBinding(instance) == true else { throw changed }
            var comparable = stored
            comparable.revision = expected.revision
            comparable.invocations[index] = invocation
            guard comparable == expected else { throw changed }
            return stored
        }
        if current.hasNewFailure(since: expected) || current.hasNewInterruption(since: expected) {
            return current
        }
        let invocation = current.invocations[index]
        if invocation.status == .succeeded {
            return current
        }
        if
            invocation.nativeTurnID != nil,
            invocation.resultTurnID != turn.nativeTurnID || invocation.resultTranscriptPath != turn.transcriptPath {
            return current
        }
        var receipt = archive.pendingReceipts?[invocation.id]
        if discoveredSubmission != nil, receipt != nil {
            return current
        }
        if receipt?.continuationFailure != nil || receipt?.continuations?.contains(where: { $0.isRetired != true }) == true {
            return current
        }
        try nativeEnd?.validate()
        guard receipt?.resolvedCompletion(for: turn) == completion else { throw changed }
        let hasActiveBackgroundTurn = receipt?.hasUnresolvedBackgroundTurn(for: turn) == true
        if hasActiveBackgroundTurn {
            guard let expectedReceipt = clearSupersededBackgroundReceipt else {
                throw AgentWorkflowError("The Agent still has background work. Wait for it to finish before continuing.")
            }
            guard receipt == expectedReceipt else { throw changed }
        }
        let supersededByFinalCompletion = !hasActiveBackgroundTurn
            && receipt?.backgroundTurn == turn
            && completion.map { !$0.hasPendingWork || $0.kind == .failed } == true
        if hasActiveBackgroundTurn || supersededByFinalCompletion, var updatedReceipt = receipt {
            updatedReceipt.backgroundTurn = nil
            if hasActiveBackgroundTurn {
                updatedReceipt.completion = nil
                updatedReceipt.completionHookStartedAt = nil
            } else if let completion {
                updatedReceipt.completion = completion
            }
            updatedReceipt.continuationCompletions?.removeAll {
                $0.event.hasPendingWork
                    && AgentReplyEvidence.turn($0.event, id: turn.nativeTurnID, path: turn.transcriptPath)
            }
            if updatedReceipt.continuationCompletions?.isEmpty == true {
                updatedReceipt.continuationCompletions = nil
            }
            archive.pendingReceipts?[invocation.id] = updatedReceipt
            receipt = updatedReceipt
        }
        if let previous = receipt?.stopBoundary, previous.nativeRecord == true {
            if let nativeEnd, !nativeEnd.follows(previous) {
                return current
            }
            if case .succeeded? = outcome, completion?.kind != .stopCandidate {
                return current
            }
        }
        var execution = try AgentWorkflowExecution(validating: current)
        if invocation.nativeTurnID == nil {
            if receipt == nil, let proof = discoveredSubmission {
                guard
                    proof.isCurrent, proof.turn == turn, proof.nativeStart != nil,
                    proof.submittedAt.map({ $0 >= invocation.createdAt }) == true,
                    archive.earlyCompletions?[invocation.id]?.isEmpty != false,
                    archive.instances.contains(where: { $0.matchesBinding(instance) }) else { return current }
                try execution.recoverAcceptance(invocationID: invocation.id, instance: instance, turn: turn)
                var recovered = AgentWorkflowPendingReceipt(conversationID: instance.conversationID, turn: turn)
                recovered.selectedSubmission = .init(writer: instance, submission: .init(kind: .submitted, nativeTurnID: turn.nativeTurnID, transcriptPath: turn.transcriptPath, text: invocation.submissionText(pluginID: instance.pluginID)), submittedAt: nil, nativeStart: proof.nativeStart)
                var receipts = archive.pendingReceipts ?? [:]
                receipts[invocation.id] = recovered
                archive.pendingReceipts = receipts
                receipt = recovered
            }
            guard receipt?.conversationID == instance.conversationID, receipt?.turn == turn else { throw changed }
            if let issue = instance.capabilityIssue {
                throw AgentWorkflowError(issue)
            }
            let catalog = archive.instances.firstIndex(where: { $0.workspacePane.isSamePane(as: instance.workspacePane) })
            if let catalog {
                let currentWriter = archive.instances[catalog]
                guard
                    currentWriter.matchesProcess(instance),
                    currentWriter.conversationID == catalogConversation || currentWriter.conversationID == instance.conversationID else { throw changed }
            }
            let bindFirstConversation = current.instance(for: invocation)?.conversationID != instance.conversationID
            if discoveredSubmission == nil {
                if current.instance(for: invocation)?.matchesProcess(instance) != true {
                    try execution.recoverAcceptance(
                        invocationID: invocation.id, instance: instance, turn: turn,
                        allowFirstConversationBinding: bindFirstConversation
                    )
                } else {
                    try execution.accept(
                        invocationID: invocation.id, instance: instance, nativeTurnID: turn.nativeTurnID,
                        transcriptPath: turn.transcriptPath, bindFirstConversation: bindFirstConversation
                    )
                }
            }
            if bindFirstConversation, let catalog {
                archive.instances[catalog].conversationID = instance.conversationID
            }
        }
        switch outcome {
        case let .succeeded(text)?:
            try execution.succeed(
                .init(invocationID: invocation.id, nativeTurnID: turn.nativeTurnID, text: text, completedAt: now, candidateVerified: candidateVerified ? true : nil),
                instance: instance, now: now
            )
        case let .failed(reason)?:
            let superseded = isConversationSuperseded(
                for: instance,
                expectedTurnID: turn.nativeTurnID,
                expectedPath: turn.transcriptPath
            )
            try execution.fail(
                invocationID: invocation.id,
                instance: instance,
                nativeTurnID: turn.nativeTurnID,
                reason: reason,
                suppressAutomaticRetry: superseded
            )
        case let .interrupted(reason)?:
            try execution.interrupt(invocationID: invocation.id, instance: instance, nativeTurnID: turn.nativeTurnID, reason: reason)
        case nil:
            try execution.stopStepTurn(invocationID: invocation.id, turnID: turn.nativeTurnID)
            if let boundary = nativeEnd?.stopBoundary, execution.run.invocations[index].stepTurn?.id == turn.nativeTurnID {
                var receipts = archive.pendingReceipts ?? [:]
                var saved = receipt ?? .init(conversationID: instance.conversationID, turn: turn)
                saved.stopBoundary = boundary
                receipts[invocation.id] = saved
                archive.pendingReceipts = receipts
            }
        }
        archive.runs[runIndex] = execution.run
        try commit(archive)
        return execution.run
    }
}
