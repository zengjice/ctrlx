import CryptoKit
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

struct AgentWorkflowBackgroundResultProof: Sendable {
    let run: AgentWorkflowRun
    let invocation: AgentWorkflowInvocation
    let receipt: AgentWorkflowPendingReceipt
    let original: AgentWorkflowInstance
    let backgroundWriter: AgentWorkflowInstance
    let live: AgentWorkflowInstance
    let turn: PluginWorkflowTurn
    let text: String
    let nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd

    var descriptor: AgentWorkflowBackgroundResult {
        .init(invocationID: invocation.id, revision: run.revision, sha256: SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
    }
}

extension AgentWorkflowResultRecovery {
    func backgroundResult(runID: UUID, invocationID: UUID) async throws -> AgentWorkflowBackgroundResultProof {
        try await synchronizeIngress()
        let archive = try await store.snapshot()
        guard
            let run = archive.runs.first(where: { $0.id == runID }), run.status == .paused,
            let call = run.invocations.first(where: { $0.id == invocationID }),
            call.round == run.round, call.status == .uncertain,
            let original = run.instance(for: call),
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
        guard originalProcessHasExited(original), originalProcessHasExited(backgroundWriter) else {
            throw AgentWorkflowError("The original Agent process has not been confirmed exited. Wait for its background work or check its terminal; nothing was resent.")
        }
        guard
            run.definition.nodes.first(where: { $0.id == call.nodeID })?.completion != .explicit
            || call.stepTurn?.completionRequested == true else {
            throw AgentWorkflowError("This step has not requested completion. Its saved reply cannot be adopted as a completed result.")
        }
        guard
            let current = archive.instances.first(where: {
                $0.matchesConversation(original)
                    && !$0.matchesProcess(original)
                    && !$0.matchesProcess(backgroundWriter)
            }) else {
            throw AgentWorkflowError("Restore the original conversation in the same Agent tab before reviewing its background reply. Nothing was resent.")
        }
        let live = try await inspect(current)
        guard live.matchesBinding(current) else { throw AgentWorkflowError("The Agent changed while reviewing its saved reply.") }
        guard let plugin = await provider(original.pluginID) else { throw AgentWorkflowError("The workflow Agent plugin is unavailable.") }
        let prompt = call.stepTurn?.prompt ?? call.submissionText(pluginID: original.pluginID)
        let boundary = call.isOriginalDelivery(turn, receipt: receipt, pluginID: original.pluginID)
            ? receipt.originalSubmissionStart : receipt.selectedSubmission?.nativeStart
        let anchor = boundary.map { AgentWorkflowTranscriptFile.SubmissionAnchor(turnID: turn.nativeTurnID, boundary: $0, hookStartedAt: receipt.selectedSubmission?.submittedAt) }
        let reader = try await readers.reader(turn: turn, instance: live, prompt: prompt, provider: plugin, anchor: anchor, forDelivery: true)
        guard let input = try await reader.verifyDelivery(turn, input: prompt) else {
            throw AgentWorkflowError("The saved reply's original task input could not be verified. Nothing was resent.")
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
        try await synchronizeIngress()
        let verified = try await inspect(live)
        let latest = try await store.snapshot()
        guard
            verified.matchesBinding(live),
            originalProcessHasExited(original),
            originalProcessHasExited(backgroundWriter),
            !verified.matchesProcess(backgroundWriter),
            latest.runs.first(where: { $0.id == runID }) == run,
            latest.pendingReceipts?[call.id] == receipt,
            latest.instances.contains(where: { $0.matchesBinding(verified) }) else {
            throw AgentWorkflowError("The workflow or Agent changed while reviewing its saved reply. Refresh and review it again.")
        }
        try end.validate()
        return .init(
            run: run, invocation: call, receipt: receipt, original: original,
            backgroundWriter: backgroundWriter, live: verified, turn: turn, text: text, nativeEnd: end
        )
    }

    func acceptBackgroundResult(runID: UUID, invocationID: UUID, expectedRevision: Int, sha256: String) async throws -> AgentWorkflowRun {
        let proof = try await backgroundResult(runID: runID, invocationID: invocationID)
        guard proof.descriptor.revision == expectedRevision, proof.descriptor.sha256 == sha256 else {
            throw AgentWorkflowError("The saved reply or workflow changed. Review the reply again before confirming it.")
        }
        try Task.checkCancellation()
        let candidateVerified: Bool
        let manifestFailure: String?
        do {
            candidateVerified = try await proof.run.verifyCandidateResult(proof.text, fromNode: proof.invocation.nodeID, invocationID: proof.invocation.id)
            manifestFailure = nil
        } catch {
            candidateVerified = false
            manifestFailure = error.localizedDescription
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
    func acceptBackgroundResult(
        _ proof: AgentWorkflowBackgroundResultProof,
        originalProcessHasExited: @Sendable (AgentWorkflowInstance) -> Bool, now: Date,
        candidateVerified: Bool = false,
        manifestFailure: String? = nil
    ) throws -> AgentWorkflowRun {
        var archive = try load()
        guard
            let index = archive.runs.firstIndex(where: { $0.id == proof.run.id }),
            archive.runs[index] == proof.run, proof.run.status == .paused,
            archive.pendingReceipts?[proof.invocation.id] == proof.receipt,
            archive.instances.contains(where: { $0.matchesBinding(proof.live) }),
            originalProcessHasExited(proof.original),
            originalProcessHasExited(proof.backgroundWriter),
            !proof.live.matchesProcess(proof.backgroundWriter) else {
            throw AgentWorkflowError("The workflow or Agent changed before confirmation. Review the saved reply again.")
        }
        try proof.nativeEnd.validate()
        var execution = try AgentWorkflowExecution(validating: proof.run)
        if let manifestFailure {
            try execution.fail(invocationID: proof.invocation.id, instance: proof.original, nativeTurnID: proof.turn.nativeTurnID, reason: manifestFailure)
        } else {
            let accepted = try execution.succeed(.init(
                invocationID: proof.invocation.id, nativeTurnID: proof.turn.nativeTurnID, text: proof.text,
                completedAt: now, operatorConfirmedAt: now, candidateVerified: candidateVerified ? true : nil
            ), instance: proof.original, now: now)
            guard accepted else { throw AgentWorkflowError("This step cannot accept the saved reply.") }
            execution.pause(reason: "Saved background reply confirmed by operator. Continue when ready.", operatorInitiated: true)
        }
        archive.runs[index] = execution.run
        archive.pendingReceipts?.removeValue(forKey: proof.invocation.id)
        try commit(archive)
        return execution.run
    }
}
