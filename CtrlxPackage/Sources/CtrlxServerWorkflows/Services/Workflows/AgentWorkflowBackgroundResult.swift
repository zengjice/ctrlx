import CtrlxServerCore
import CryptoKit
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

package struct AgentWorkflowBackgroundResultProof: Sendable {
    package let run: AgentWorkflowRun
    package let invocation: AgentWorkflowInvocation
    package let receipt: AgentWorkflowPendingReceipt
    package let original: AgentWorkflowInstance
    package let backgroundWriter: AgentWorkflowInstance
    package let live: AgentWorkflowInstance
    package let turn: PluginWorkflowTurn
    package let text: String
    package let nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd
    package let originalProcessStillRunning: Bool
    package let hasLaterConversationTurns: Bool
    package let completionNotRequested: Bool

    package var requiresNewClientConfirmation: Bool {
        originalProcessStillRunning
            || completionNotRequested
            || invocation.status != .uncertain
    }

    package var descriptor: AgentWorkflowBackgroundResult {
        .init(
            invocationID: invocation.id,
            revision: run.revision,
            sha256: SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined(),
            turnID: turn.nativeTurnID,
            originalProcessStillRunning: originalProcessStillRunning ? true : nil,
            hasLaterConversationTurns: hasLaterConversationTurns ? true : nil,
            completionNotRequested: completionNotRequested ? true : nil
        )
    }
}

extension AgentWorkflowResultRecovery {
    private func verifyBackgroundTurnAndDetectLaterTurns(
        turn: PluginWorkflowTurn,
        instance: AgentWorkflowInstance,
        prompt: String,
        plugin: any AgentWorkflowProviding,
        delivery: AgentWorkflowTranscriptFile.VerifiedSubmission,
        expectedBoundary: AgentWorkflowTranscriptFile.SubmissionBoundary?,
        receipt: AgentWorkflowPendingReceipt
    ) async throws -> Bool {
        let storeSuperseded = await store.isConversationSuperseded(
            for: instance,
            expectedTurnID: turn.nativeTurnID,
            expectedPath: turn.transcriptPath
        )
        let parser = plugin.workflowTranscript(
            conversationID: instance.conversationID,
            nativeTurnID: turn.nativeTurnID,
            prompt: prompt,
            candidate: ""
        )
        guard !parser.startMarkers.isEmpty else { return storeSuperseded }
        let ownershipFile = try AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: parser)
        let hookStartedAt = receipt.selectedSubmission?.submittedAt ?? receipt.submittedHookStartedAt
        switch try await ownershipFile.verifyBackgroundTurnOwnership(
            of: turn,
            hookStartedAt: hookStartedAt,
            nativeStart: expectedBoundary ?? delivery.nativeStart
        ) {
        case let .intact(transcriptHasLaterTurns):
            return storeSuperseded || transcriptHasLaterTurns
        case .reusedTurnID:
            throw AgentWorkflowError("The saved background reply cannot be verified because its native turn ID was reused by a later submission. Check the terminal or end this run; nothing was resent.")
        case .unstable:
            throw AgentWorkflowError("The saved reply's original task turn could not be verified as a single intact submission. Refresh the run and review again; nothing was resent.")
        }
    }

    package func backgroundResult(runID: UUID, invocationID: UUID) async throws -> AgentWorkflowBackgroundResultProof {
        try await synchronizeIngress()
        let archive = try await store.snapshot()
        guard
            let run = archive.runs.first(where: { $0.id == runID }), run.status == .paused,
            run.pendingApproval == nil,
            let call = run.invocations.first(where: { $0.id == invocationID }),
            call.round == run.round,
            run.invocations.last(where: { $0.nodeID == call.nodeID && $0.round == run.round })?.id == call.id,
            [.uncertain, .running].contains(call.status),
            let node = run.definition.nodes.first(where: { $0.id == call.nodeID }),
            node.kind == .agent,
            let original = run.instance(for: call),
            !archive.hasActiveApproval(for: call.id, agentID: original.agentID, in: run),
            let receipt = archive.pendingReceipts?[call.id],
            let turn = archive.unresolvedBackgroundTurn(for: call),
            turn.nativeTurnID == call.resultTurnID, turn.transcriptPath == call.resultTranscriptPath,
            receipt.conversationID == original.conversationID,
            receipt.selectedSubmission.map({
                $0.writer.matchesBinding(original) && AgentReplyEvidence.turn($0.submission, id: turn.nativeTurnID, path: turn.transcriptPath)
                    && $0.submission.text == (call.stepTurn?.prompt ?? call.submissionText(pluginID: original.pluginID))
            }) ?? (call.nativeTurnID == turn.nativeTurnID),
            receipt.continuationFailure == nil,
            receipt.continuations?.contains(where: { $0.isRetired != true }) != true,
            let resolved = receipt.resolvedCompletionEvidence(for: turn),
            resolved.event.kind == .stopCandidate, resolved.event.hasPendingWork else {
            throw AgentWorkflowError("This task has no unresolved background reply to review. Refresh the run and check its terminal; nothing was resent.")
        }
        let completion = resolved.event
        let backgroundWriter = resolved.writer ?? original
        let requiresApproval = run.definition.requiresApproval(call.nodeID)
        let requiresAcceptanceDecision = run.definition.isLoopReentrySource(call.nodeID)
        let completionNotRequested = node.completion == .explicit && call.stepTurn?.completionRequested != true
        if requiresAcceptanceDecision, call.acceptanceDecision == nil || completionNotRequested {
            throw AgentWorkflowError("Acceptance verification requires an explicit pass (complete-step) or failure (return-to-loop) decision from the QA Agent before a saved background reply can be adopted.")
        }
        if requiresApproval, completionNotRequested {
            throw AgentWorkflowError("Protected approval actions require an explicit completion request from the Agent before their saved reply can be adopted.")
        }
        let processesExited = originalProcessHasExited(original) && originalProcessHasExited(backgroundWriter)
        let originalProcessStillRunning = !processesExited
        if requiresApproval, originalProcessStillRunning {
            throw AgentWorkflowError("The original Agent process has not been confirmed exited. Protected approval actions require the original process to exit before reviewing a saved background reply; nothing was resent.")
        }
        let current: AgentWorkflowInstance
        let live: AgentWorkflowInstance
        if processesExited {
            guard
                let replacement = archive.instances.first(where: {
                    $0.matchesConversation(original)
                        && !$0.matchesProcess(original)
                        && !$0.matchesProcess(backgroundWriter)
                }) else {
                throw AgentWorkflowError("Restore the original conversation in the same Agent tab before reviewing its background reply. Nothing was resent.")
            }
            current = replacement
            live = try await inspect(current)
            guard live.matchesBinding(current), live.capabilityIssue == nil else {
                throw AgentWorkflowError("The Agent changed while reviewing its saved reply.")
            }
        } else {
            let liveOwner = !originalProcessHasExited(backgroundWriter) ? backgroundWriter : original
            guard let running = archive.instances.first(where: { $0.matchesBinding(liveOwner) }) else {
                throw AgentWorkflowError("The live Agent process could not be verified. Wait for its background work or check its terminal; nothing was resent.")
            }
            current = running
            live = try await liveReadiness(current)
            guard live.matchesBinding(liveOwner), live.capabilityIssue == nil else {
                throw AgentWorkflowError("The Agent changed while reviewing its saved reply.")
            }
            guard Self.isIdleForOperatorAction(live.readiness) else {
                throw AgentWorkflowError("\(live.displayName) is currently busy or awaiting input. Wait for it to become idle before reviewing its saved reply; nothing was resent.")
            }
        }
        guard let plugin = await provider(original.pluginID) else {
            throw AgentWorkflowError("The workflow Agent plugin is unavailable.")
        }
        let prompt = call.stepTurn?.prompt ?? call.submissionText(pluginID: original.pluginID)
        let boundary = call.isOriginalDelivery(turn, receipt: receipt, pluginID: original.pluginID)
            ? receipt.originalSubmissionStart : receipt.selectedSubmission?.nativeStart
        let hookStartedAt = receipt.selectedSubmission?.submittedAt ?? receipt.submittedHookStartedAt
        let anchor = boundary.map { AgentWorkflowTranscriptFile.SubmissionAnchor(turnID: turn.nativeTurnID, boundary: $0, hookStartedAt: hookStartedAt) }
        let reader = try await readers.reader(turn: turn, instance: live, prompt: prompt, provider: plugin, anchor: anchor, forDelivery: true)
        guard let input = try await reader.verifyDelivery(turn, input: prompt) else {
            throw AgentWorkflowError("The saved reply's original task input could not be verified. Nothing was resent.")
        }
        if let boundary {
            guard let actual = input.nativeStart, boundary.identifies(actual) else {
                throw AgentWorkflowError("The native transcript was replaced or its original task submission boundary changed. Check the terminal or end this run; nothing was resent.")
            }
        }
        let file = try AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: plugin.workflowTranscript(
            conversationID: live.conversationID, nativeTurnID: turn.nativeTurnID,
            prompt: prompt, candidate: completion.text.trimmingCharacters(in: .whitespacesAndNewlines)
        ))
        guard
            let (outcome, end) = try await file.verifiedOutcome(for: input, hasStop: true),
            case let .succeeded(text)? = outcome, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            text.trimmingCharacters(in: .whitespacesAndNewlines) == completion.text.trimmingCharacters(in: .whitespacesAndNewlines),
            !AgentAuthenticationFailure.matches(pluginID: original.pluginID, text: text),
            !end.hasPartialRecord else {
            throw AgentWorkflowError("The original task's saved reply could not be verified against its native transcript. Check the terminal or end this run; nothing was resent.")
        }
        if let native = plugin as? any AgentNativeReplyVerifying {
            let nativeStatus = try await native.backgroundReplyStatus(
                conversationID: live.conversationID,
                nativeTurnID: turn.nativeTurnID,
                transcriptPath: turn.transcriptPath,
                savedReplyText: completion.text
            )
            if case .superseded = nativeStatus {
                throw AgentWorkflowError("The saved background reply was superseded by later native output. Refresh the run to review the latest reply.")
            }
            if case .invalidated = nativeStatus {
                throw AgentWorkflowError("The saved background reply cannot be verified because its native turn ID was reused by a later submission. Check the terminal or end this run; nothing was resent.")
            }
            if originalProcessStillRunning, nativeStatus != .intact {
                throw AgentWorkflowError("The live Agent process's saved reply could not be verified as idle and intact. Wait for it to settle or exit; nothing was resent.")
            }
        }
        let hasLaterTurns = try await verifyBackgroundTurnAndDetectLaterTurns(
            turn: turn,
            instance: live,
            prompt: prompt,
            plugin: plugin,
            delivery: input,
            expectedBoundary: boundary,
            receipt: receipt
        )
        try await synchronizeIngress()
        let verified: AgentWorkflowInstance = if originalProcessStillRunning {
            try await liveReadiness(live)
        } else {
            try await inspect(live)
        }
        let latest = try await store.snapshot()
        let stillExited = originalProcessHasExited(original) && originalProcessHasExited(backgroundWriter)
        guard
            verified.matchesBinding(live),
            verified.capabilityIssue == nil,
            stillExited == processesExited,
            processesExited
            ? !verified.matchesProcess(backgroundWriter)
            : Self.isIdleForOperatorAction(verified.readiness),
            latest.runs.first(where: { $0.id == runID }) == run,
            latest.pendingReceipts?[call.id] == receipt,
            !latest.hasActiveApproval(for: call.id, agentID: original.agentID, in: run),
            latest.instances.contains(where: { $0.matchesBinding(verified) }) else {
            throw AgentWorkflowError("The workflow or Agent changed while reviewing its saved reply. Refresh and review it again.")
        }
        if !hasLaterTurns, await store.isConversationSuperseded(for: verified, expectedTurnID: turn.nativeTurnID, expectedPath: turn.transcriptPath) {
            throw AgentWorkflowError("A later conversation turn appeared while reviewing the saved reply. Refresh and review it again.")
        }
        try end.validate()
        return .init(
            run: run,
            invocation: call,
            receipt: receipt,
            original: original,
            backgroundWriter: backgroundWriter,
            live: verified,
            turn: turn,
            text: text,
            nativeEnd: end,
            originalProcessStillRunning: originalProcessStillRunning,
            hasLaterConversationTurns: hasLaterTurns,
            completionNotRequested: completionNotRequested
        )
    }

    package func acceptBackgroundResult(
        runID: UUID,
        invocationID: UUID,
        expectedRevision: Int,
        sha256: String,
        expectedTurnID: String? = nil,
        confirmedLiveProcess: Bool? = nil,
        confirmedLaterConversation: Bool? = nil,
        confirmedUnrequestedCompletion: Bool? = nil
    ) async throws -> AgentWorkflowRun {
        let proof = try await backgroundResult(runID: runID, invocationID: invocationID)
        guard proof.descriptor.revision == expectedRevision, proof.descriptor.sha256 == sha256 else {
            throw AgentWorkflowError("The saved reply or workflow changed. Review the reply again before confirming it.")
        }
        let suppliedNewConfirmation = expectedTurnID != nil
            || confirmedLiveProcess != nil
            || confirmedLaterConversation != nil
            || confirmedUnrequestedCompletion != nil
        if proof.requiresNewClientConfirmation || suppliedNewConfirmation {
            guard expectedTurnID == proof.turn.nativeTurnID else {
                throw AgentWorkflowError(
                    suppliedNewConfirmation
                        ? "The saved background reply turn changed. Review the reply again before confirming it."
                        : "Update CtrlX or pass explicit risk confirmation flags to adopt this background reply."
                )
            }
            guard
                (confirmedLiveProcess ?? false) == proof.originalProcessStillRunning,
                (confirmedLaterConversation ?? false) == proof.hasLaterConversationTurns,
                (confirmedUnrequestedCompletion ?? false) == proof.completionNotRequested else {
                throw AgentWorkflowError(
                    suppliedNewConfirmation
                        ? "The Agent process state, conversation turns, or step completion state changed since preview. Review the saved reply again before confirming it."
                        : "Update CtrlX or pass the required risk confirmation flags to adopt this background reply."
                )
            }
        }
        try Task.checkCancellation()
        var tentative = try AgentWorkflowExecution(validating: proof.run)
        try tentative.prepareOperatorBackgroundResultVerification(
            invocationID: proof.invocation.id,
            instance: proof.original,
            nativeTurnID: proof.turn.nativeTurnID,
            transcriptPath: proof.turn.transcriptPath,
            allowUnrequestedExplicitCompletion: proof.completionNotRequested
        )
        let candidateVerified: Bool
        let manifestFailure: String?
        do {
            candidateVerified = try await tentative.run.verifyCandidateResult(proof.text, fromNode: proof.invocation.nodeID, invocationID: proof.invocation.id)
            manifestFailure = nil
        } catch {
            candidateVerified = false
            manifestFailure = error.localizedDescription
        }
        try Task.checkCancellation()
        if proof.originalProcessStillRunning {
            try await synchronizeIngress()
            let rechecked = try await liveReadiness(proof.live)
            guard
                rechecked.matchesBinding(proof.live),
                rechecked.capabilityIssue == nil,
                Self.isIdleForOperatorAction(rechecked.readiness) else {
                throw AgentWorkflowError("The Agent changed or became busy while validating the saved reply. Review it again.")
            }
        }
        return try await store.acceptBackgroundResult(
            proof,
            originalProcessHasExited: originalProcessHasExited,
            now: Date(),
            candidateVerified: candidateVerified,
            manifestFailure: manifestFailure
        )
    }
}

extension AgentWorkflowStore {
    package func acceptBackgroundResult(
        _ proof: AgentWorkflowBackgroundResultProof,
        originalProcessHasExited: @Sendable (AgentWorkflowInstance) -> Bool, now: Date,
        candidateVerified: Bool = false,
        manifestFailure: String? = nil
    ) throws -> AgentWorkflowRun {
        var archive = try load()
        let processesExited = originalProcessHasExited(proof.original) && originalProcessHasExited(proof.backgroundWriter)
        let ownershipMatches: Bool = if proof.originalProcessStillRunning {
            !processesExited
                && (proof.live.matchesProcess(proof.backgroundWriter) || proof.live.matchesProcess(proof.original))
        } else {
            processesExited
                && !proof.live.matchesProcess(proof.backgroundWriter)
                && !proof.live.matchesProcess(proof.original)
        }
        guard
            let index = archive.runs.firstIndex(where: { $0.id == proof.run.id }),
            archive.runs[index] == proof.run, proof.run.status == .paused,
            proof.run.pendingApproval == nil,
            archive.pendingReceipts?[proof.invocation.id] == proof.receipt,
            !archive.hasActiveApproval(for: proof.invocation.id, agentID: proof.original.agentID, in: proof.run),
            archive.instances.contains(where: { $0.matchesBinding(proof.live) }),
            ownershipMatches else {
            throw AgentWorkflowError("The workflow or Agent changed before confirmation. Review the saved reply again.")
        }
        if !proof.hasLaterConversationTurns, isConversationSuperseded(for: proof.live, expectedTurnID: proof.turn.nativeTurnID, expectedPath: proof.turn.transcriptPath) {
            throw AgentWorkflowError("A later conversation turn appeared before confirmation. Review the saved reply again.")
        }
        try proof.nativeEnd.validate()
        var execution = try AgentWorkflowExecution(validating: proof.run)
        try execution.operatorAcceptBackgroundResult(
            invocationID: proof.invocation.id,
            instance: proof.original,
            nativeTurnID: proof.turn.nativeTurnID,
            transcriptPath: proof.turn.transcriptPath,
            text: proof.text,
            now: now,
            allowUnrequestedExplicitCompletion: proof.completionNotRequested,
            candidateVerified: candidateVerified,
            manifestFailure: manifestFailure
        )
        archive.runs[index] = execution.run
        archive.pendingReceipts?.removeValue(forKey: proof.invocation.id)
        archive.earlyCompletions?.removeValue(forKey: proof.invocation.id)
        revokeWrites(in: execution.run)
        try commit(archive)
        return execution.run
    }
}
