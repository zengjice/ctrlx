import CryptoKit
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

struct AgentWorkflowLatestReplyProof: Sendable {
    let run: AgentWorkflowRun
    let invocation: AgentWorkflowInvocation
    let receipt: AgentWorkflowPendingReceipt?
    let earlyCompletions: [AgentWorkflowContinuationCompletion]?
    let original: AgentWorkflowInstance
    let live: AgentWorkflowInstance
    let transcriptPath: String
    let reply: AgentNativeLatestReply

    var descriptor: AgentWorkflowLatestReply {
        .init(
            invocationID: invocation.id,
            revision: run.revision,
            turnID: reply.turnID,
            isFollowUpTurn: reply.isFollowUpTurn,
            sha256: SHA256.hash(data: Data(reply.text.utf8)).map { String(format: "%02x", $0) }.joined()
        )
    }
}

extension AgentWorkflowResultRecovery {
    func matchingConversationInstance(
        for original: AgentWorkflowInstance,
        in archive: AgentWorkflowArchive
    ) -> AgentWorkflowInstance? {
        if let exact = archive.instances.first(where: { $0.matchesBinding(original) }) {
            return exact
        }
        guard originalProcessHasExited(original) else { return nil }
        return archive.instances.first(where: { $0.matchesConversation(original) && !$0.matchesProcess(original) })
    }

    private func verifyOriginalDeliveryForLatestReply(
        original: AgentWorkflowInstance,
        live: AgentWorkflowInstance,
        turn: PluginWorkflowTurn,
        prompt: String,
        plugin: any AgentWorkflowProviding,
        receipt: AgentWorkflowPendingReceipt?
    ) async throws -> Bool {
        if let receipt {
            guard receipt.conversationID == original.conversationID else { return false }
            if let selected = receipt.selectedSubmission, selected.submission.nativeTurnID == turn.nativeTurnID {
                guard
                    selected.writer.matchesBinding(original),
                    AgentReplyEvidence.turn(selected.submission, id: turn.nativeTurnID, path: turn.transcriptPath),
                    selected.submission.text == prompt else { return false }
            }
        }
        let parser = plugin.workflowTranscript(
            conversationID: live.conversationID,
            nativeTurnID: turn.nativeTurnID,
            prompt: prompt,
            candidate: ""
        )
        guard !parser.startMarkers.isEmpty else { return true }
        let anchor = receipt?.originalSubmissionStart.map {
            AgentWorkflowTranscriptFile.SubmissionAnchor(
                turnID: turn.nativeTurnID,
                boundary: $0,
                hookStartedAt: receipt?.submittedHookStartedAt
            )
        }
        let reader = try await readers.reader(
            turn: turn,
            instance: live,
            prompt: prompt,
            provider: plugin,
            anchor: anchor,
            forDelivery: true
        )
        return try await reader.verifyDelivery(turn, input: prompt) != nil
    }

    func recoverableUncertainInvocationIDs(
        in run: AgentWorkflowRun,
        archive: AgentWorkflowArchive,
        verifiableBackgroundIDs: Set<UUID>
    ) -> [UUID] {
        guard run.status == .paused, run.pendingApproval == nil else { return [] }
        return run.invocations.compactMap { call in
            let receipt = archive.pendingReceipts?[call.id]
            guard
                call.round == run.round,
                let node = run.definition.nodes.first(where: { $0.id == call.nodeID }),
                node.kind == .agent,
                !run.definition.requiresApproval(node.id),
                run.invocations.last(where: { $0.nodeID == call.nodeID && $0.round == run.round })?.id == call.id,
                call.status == .uncertain || (call.status == .running && call.interruptedTurnID != nil),
                !verifiableBackgroundIDs.contains(call.id),
                !((call.nativeTurnID == nil || call.status != .uncertain) && archive.hasUnresolvedBackgroundCompletion(for: call)),
                !archive.hasPendingFinalCompletion(for: call),
                receipt?.continuationFailure == nil,
                receipt?.continuations?.contains(where: { $0.isRetired != true }) != true,
                !archive.hasActiveApproval(for: call, in: run) else { return nil }
            return call.id
        }
    }

    func latestReplyInvocationIDs(
        in run: AgentWorkflowRun,
        archive: AgentWorkflowArchive,
        verifiableBackgroundIDs: Set<UUID>
    ) async -> [UUID] {
        guard run.status == .paused, run.pendingApproval == nil else { return [] }
        var eligible: [UUID] = []
        for call in run.invocations where call.round == run.round {
            let receipt = archive.pendingReceipts?[call.id]
            guard
                let node = run.definition.nodes.first(where: { $0.id == call.nodeID }),
                node.kind == .agent,
                run.invocations.last(where: { $0.nodeID == call.nodeID && $0.round == run.round })?.id == call.id,
                call.status == .uncertain || (call.status == .running && call.interruptedTurnID != nil),
                !verifiableBackgroundIDs.contains(call.id),
                !archive.hasPendingFinalCompletion(for: call),
                receipt?.continuationFailure == nil,
                receipt?.continuations?.contains(where: { $0.isRetired != true }) != true,
                let anchorTurnID = call.nativeTurnID, !anchorTurnID.isEmpty,
                let transcriptPath = call.nativeTranscriptPath, !transcriptPath.isEmpty,
                let original = run.instance(for: call),
                !archive.hasActiveApproval(for: call.id, agentID: original.agentID, in: run),
                let candidate = matchingConversationInstance(for: original, in: archive),
                candidate.capabilityIssue == nil,
                Self.isIdleForOperatorAction(candidate.readiness),
                let plugin = await provider(original.pluginID),
                let native = plugin as? any AgentNativeReplyVerifying else { continue }
            let originalTurn = PluginWorkflowTurn(nativeTurnID: anchorTurnID, transcriptPath: transcriptPath)
            let originalPrompt = call.submissionText(pluginID: original.pluginID)
            guard
                (try? await verifyOriginalDeliveryForLatestReply(
                    original: original,
                    live: candidate,
                    turn: originalTurn,
                    prompt: originalPrompt,
                    plugin: plugin,
                    receipt: receipt
                )) == true else { continue }
            guard
                let reply = try? await native.latestCompletedReply(
                    conversationID: original.conversationID,
                    afterNativeTurnID: anchorTurnID,
                    transcriptPath: transcriptPath
                ),
                !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !AgentAuthenticationFailure.matches(pluginID: original.pluginID, text: reply.text) else { continue }
            if run.definition.requiresApproval(node.id), reply.isFollowUpTurn {
                continue
            }
            eligible.append(call.id)
        }
        return eligible
    }

    func latestReply(runID: UUID, invocationID: UUID) async throws -> AgentWorkflowLatestReplyProof {
        try await synchronizeIngress()
        let archive = try await store.snapshot()
        guard
            let run = archive.runs.first(where: { $0.id == runID }), run.status == .paused,
            let call = run.invocations.first(where: { $0.id == invocationID }),
            call.round == run.round,
            let node = run.definition.nodes.first(where: { $0.id == call.nodeID }), node.kind == .agent,
            run.invocations.last(where: { $0.nodeID == call.nodeID && $0.round == run.round })?.id == call.id,
            call.status == .uncertain || (call.status == .running && call.interruptedTurnID != nil),
            let anchorTurnID = call.nativeTurnID, !anchorTurnID.isEmpty,
            let transcriptPath = call.nativeTranscriptPath, !transcriptPath.isEmpty,
            let original = run.instance(for: call) else {
            throw AgentWorkflowError("This step has no unresolved native turn eligible for latest-reply review. Refresh the run and check its terminal.")
        }
        guard run.pendingApproval == nil, !archive.hasActiveApproval(for: call.id, agentID: original.agentID, in: run) else {
            throw AgentWorkflowError("Resolve the pending approval before adopting a latest reply.")
        }
        let receipt = archive.pendingReceipts?[call.id]
        let earlyCompletions = archive.earlyCompletions?[call.id]
        let originalTurn = PluginWorkflowTurn(nativeTurnID: anchorTurnID, transcriptPath: transcriptPath)
        let originalPrompt = call.submissionText(pluginID: original.pluginID)
        if let receipt {
            guard receipt.conversationID == original.conversationID else {
                throw AgentWorkflowError("The saved receipt does not match the original conversation.")
            }
            if let selected = receipt.selectedSubmission, selected.submission.nativeTurnID == anchorTurnID {
                guard
                    selected.writer.matchesBinding(original),
                    AgentReplyEvidence.turn(selected.submission, id: anchorTurnID, path: transcriptPath),
                    selected.submission.text == originalPrompt else {
                    throw AgentWorkflowError("The saved submission receipt does not match the original task input.")
                }
            }
        }
        if let receipt, let bgTurn = archive.unresolvedBackgroundTurn(for: call) {
            let status = await backgroundReplyStatus(for: call, in: run, receipt: receipt, turn: bgTurn, bound: original, archive: archive)
            guard case .provenSuperseded = status else {
                throw AgentWorkflowError("Review the saved background reply or wait for the original Agent process to exit first.")
            }
        }
        guard
            !archive.hasPendingFinalCompletion(for: call),
            receipt?.continuationFailure == nil,
            receipt?.continuations?.contains(where: { $0.isRetired != true }) != true else {
            throw AgentWorkflowError("This step already has a completion event awaiting verification. Refresh the run before acting.")
        }
        guard
            let plugin = await provider(original.pluginID),
            let native = plugin as? any AgentNativeReplyVerifying else {
            throw AgentWorkflowError("This Agent plugin does not support native latest-reply review.")
        }
        guard let candidate = matchingConversationInstance(for: original, in: archive) else {
            throw AgentWorkflowError("Restore the original conversation in the same Agent tab before reviewing its latest reply. Nothing was resent.")
        }
        let live = try await liveReadiness(candidate)
        guard
            live.matchesBinding(candidate),
            live.matchesConversation(original),
            live.matchesBinding(original) || originalProcessHasExited(original),
            live.capabilityIssue == nil else {
            throw AgentWorkflowError("The Agent conversation or binding changed while reviewing its latest reply. Refresh and review again.")
        }
        guard Self.isIdleForOperatorAction(live.readiness) else {
            throw AgentWorkflowError("\(live.displayName) is currently busy or awaiting input. Wait for it to become idle before reviewing its latest reply.")
        }
        guard
            try await verifyOriginalDeliveryForLatestReply(
                original: original,
                live: live,
                turn: originalTurn,
                prompt: originalPrompt,
                plugin: plugin,
                receipt: receipt
            ) else {
            throw AgentWorkflowError("The original task input could not be verified in the native transcript. Nothing was resent.")
        }
        guard
            let reply = try await native.latestCompletedReply(
                conversationID: original.conversationID,
                afterNativeTurnID: anchorTurnID,
                transcriptPath: transcriptPath
            ),
            !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentWorkflowError("No verified idle completed reply is available in this conversation yet. Check the Agent tab.")
        }
        guard !AgentAuthenticationFailure.matches(pluginID: original.pluginID, text: reply.text) else {
            throw AgentWorkflowError("The latest native reply is an Agent sign-in failure and cannot be adopted as a completed result.")
        }
        if run.definition.requiresApproval(node.id), reply.isFollowUpTurn {
            throw AgentWorkflowError("Protected approval actions can only verify the original task's original turn. Cross-turn replies cannot be adopted.")
        }
        try await synchronizeIngress()
        let verified = try await liveReadiness(live)
        guard
            verified.matchesBinding(live),
            verified.matchesConversation(original),
            verified.matchesBinding(original) || originalProcessHasExited(original),
            verified.capabilityIssue == nil,
            Self.isIdleForOperatorAction(verified.readiness) else {
            throw AgentWorkflowError("The Agent became busy, requested approval, or changed while reviewing its latest reply. Wait for it to finish and review again.")
        }
        let latestArchive = try await store.snapshot()
        let latestReplyAgain = try await native.latestCompletedReply(
            conversationID: original.conversationID,
            afterNativeTurnID: anchorTurnID,
            transcriptPath: transcriptPath
        )
        guard
            latestArchive.runs.first(where: { $0.id == runID }) == run,
            latestArchive.pendingReceipts?[call.id] == receipt,
            latestArchive.earlyCompletions?[call.id] == earlyCompletions,
            latestArchive.instances.contains(where: { $0.matchesBinding(verified) }),
            !latestArchive.hasActiveApproval(for: call.id, agentID: original.agentID, in: run),
            latestReplyAgain == reply else {
            throw AgentWorkflowError("The workflow or native reply changed while reviewing. Refresh and review again.")
        }
        return .init(
            run: run,
            invocation: call,
            receipt: receipt,
            earlyCompletions: earlyCompletions,
            original: original,
            live: verified,
            transcriptPath: transcriptPath,
            reply: reply
        )
    }

    func acceptLatestReply(
        runID: UUID,
        invocationID: UUID,
        expectedRevision: Int,
        turnID: String,
        sha256: String
    ) async throws -> AgentWorkflowRun {
        let proof = try await latestReply(runID: runID, invocationID: invocationID)
        guard
            proof.descriptor.revision == expectedRevision,
            proof.descriptor.turnID == turnID,
            proof.descriptor.sha256 == sha256 else {
            throw AgentWorkflowError("The latest reply or workflow changed. Review the reply again before confirming it.")
        }
        try Task.checkCancellation()
        var tentative = try AgentWorkflowExecution(validating: proof.run)
        try tentative.prepareOperatorLatestReplyVerification(
            invocationID: proof.invocation.id,
            turnID: proof.reply.turnID,
            transcriptPath: proof.transcriptPath,
            isFollowUpTurn: proof.reply.isFollowUpTurn
        )
        let candidateVerified: Bool
        let manifestFailure: String?
        do {
            candidateVerified = try await tentative.run.verifyCandidateResult(
                proof.reply.text,
                fromNode: proof.invocation.nodeID,
                invocationID: proof.invocation.id
            )
            manifestFailure = nil
        } catch {
            candidateVerified = false
            manifestFailure = error.localizedDescription
        }
        try Task.checkCancellation()
        try await synchronizeIngress()
        let rechecked = try await liveReadiness(proof.live)
        guard
            rechecked.matchesBinding(proof.live),
            rechecked.matchesConversation(proof.original),
            rechecked.matchesBinding(proof.original) || originalProcessHasExited(proof.original),
            rechecked.capabilityIssue == nil,
            Self.isIdleForOperatorAction(rechecked.readiness) else {
            throw AgentWorkflowError("The Agent changed or became busy while validating the reply. Review the latest reply again.")
        }
        guard
            let anchorTurnID = proof.invocation.nativeTurnID,
            let native = await provider(proof.original.pluginID) as? any AgentNativeReplyVerifying,
            try await native.latestCompletedReply(
                conversationID: proof.original.conversationID,
                afterNativeTurnID: anchorTurnID,
                transcriptPath: proof.transcriptPath
            ) == proof.reply else {
            throw AgentWorkflowError("The native reply changed while validating the result. Review the latest reply again.")
        }
        return try await store.acceptLatestReply(
            proof,
            originalProcessHasExited: originalProcessHasExited,
            now: Date(),
            candidateVerified: candidateVerified,
            manifestFailure: manifestFailure
        )
    }

    func verifyIdleForRetry(
        original: AgentWorkflowInstance,
        in archive: AgentWorkflowArchive
    ) async throws -> AgentWorkflowInstance? {
        let matching = archive.instances.first(where: { $0.matchesBinding(original) })
            ?? archive.instances.first(where: { $0.matchesConversation(original) })
            ?? archive.instances.first(where: { $0.agentID == original.agentID && $0.pluginID == original.pluginID })
        if let candidate = matching {
            let live = try await liveReadiness(candidate)
            guard live.matchesBinding(candidate) else {
                throw AgentWorkflowError("The Agent changed while verifying its current state. Refresh and try again.")
            }
            guard live.capabilityIssue == nil, Self.isIdleForOperatorAction(live.readiness) else {
                throw AgentWorkflowError("\(live.displayName) is currently working, awaiting approval, or unavailable. Wait for it to finish before applying this action.")
            }
            if !live.matchesBinding(original), !originalProcessHasExited(original) {
                throw AgentWorkflowError("\(original.displayName)'s original process is still running. Wait for it to finish before marking this step for retry.")
            }
            return live
        }
        if !originalProcessHasExited(original) {
            throw AgentWorkflowError("\(original.displayName) is still running or could not be verified as idle. Open its Agent tab before applying this action.")
        }
        return nil
    }
}

extension AgentWorkflowStore {
    func clearSupersededBackgroundTurn(
        invocation: AgentWorkflowInvocation,
        in expected: AgentWorkflowRun,
        turn: PluginWorkflowTurn,
        expectedReceipt: AgentWorkflowPendingReceipt,
        reason: String
    ) throws -> AgentWorkflowRun {
        var archive = try load()
        guard
            let index = archive.runs.firstIndex(where: { $0.id == expected.id }),
            archive.runs[index] == expected,
            expected.status == .paused,
            var receipt = archive.pendingReceipts?[invocation.id],
            receipt == expectedReceipt else {
            throw AgentWorkflowError("The workflow run changed. Reload before continuing.")
        }
        let clearedTurn = receipt.backgroundTurn ?? turn
        receipt.backgroundTurn = nil
        receipt.completion = nil
        receipt.completionHookStartedAt = nil
        receipt.continuationCompletions?.removeAll {
            $0.event.hasPendingWork
                && AgentReplyEvidence.turn($0.event, id: clearedTurn.nativeTurnID, path: clearedTurn.transcriptPath)
        }
        if receipt.continuationCompletions?.isEmpty == true {
            receipt.continuationCompletions = nil
        }
        archive.pendingReceipts?[invocation.id] = receipt
        var execution = try AgentWorkflowExecution(validating: expected)
        try execution.clearSupersededBackgroundIssue(invocationID: invocation.id, reason: reason)
        archive.runs[index] = execution.run
        try commit(archive)
        return execution.run
    }

    func acceptLatestReply(
        _ proof: AgentWorkflowLatestReplyProof,
        originalProcessHasExited: @Sendable (AgentWorkflowInstance) -> Bool,
        now: Date,
        candidateVerified: Bool = false,
        manifestFailure: String? = nil
    ) throws -> AgentWorkflowRun {
        var archive = try load()
        guard
            let index = archive.runs.firstIndex(where: { $0.id == proof.run.id }),
            archive.runs[index] == proof.run,
            proof.run.status == .paused,
            proof.run.pendingApproval == nil,
            archive.pendingReceipts?[proof.invocation.id] == proof.receipt,
            archive.earlyCompletions?[proof.invocation.id] == proof.earlyCompletions,
            !archive.hasActiveApproval(for: proof.invocation.id, agentID: proof.original.agentID, in: proof.run),
            archive.instances.contains(where: { $0.matchesBinding(proof.live) }),
            proof.live.matchesBinding(proof.original) || originalProcessHasExited(proof.original) else {
            throw AgentWorkflowError("The workflow or Agent changed before confirmation. Review the latest reply again.")
        }
        var execution = try AgentWorkflowExecution(validating: proof.run)
        try execution.operatorAcceptLatestReply(
            invocationID: proof.invocation.id,
            turnID: proof.reply.turnID,
            transcriptPath: proof.transcriptPath,
            isFollowUpTurn: proof.reply.isFollowUpTurn,
            text: proof.reply.text,
            now: now,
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

    func retryUncertainStep(
        runID: UUID,
        invocationID: UUID,
        expectedRevision: Int,
        expectedReceipt: AgentWorkflowPendingReceipt?,
        expectedEarlyCompletions: [AgentWorkflowContinuationCompletion]?,
        allowSupersededBackgroundTurn: Bool = false,
        reason: String
    ) throws -> AgentWorkflowRun {
        var archive = try load()
        guard
            let index = archive.runs.firstIndex(where: { $0.id == runID }),
            archive.runs[index].revision == expectedRevision,
            archive.runs[index].status == .paused,
            archive.runs[index].pendingApproval == nil,
            let call = archive.runs[index].invocations.first(where: { $0.id == invocationID }),
            archive.pendingReceipts?[invocationID] == expectedReceipt,
            archive.earlyCompletions?[invocationID] == expectedEarlyCompletions else {
            throw AgentWorkflowError("The workflow or pending receipt changed. Reload before marking this step for retry.")
        }
        guard
            !archive.hasPendingFinalCompletion(for: call),
            !(archive.hasUnresolvedBackgroundCompletion(for: call) && (!allowSupersededBackgroundTurn || call.nativeTurnID == nil)),
            archive.pendingReceipts?[invocationID]?.continuationFailure == nil,
            archive.pendingReceipts?[invocationID]?.continuations?.contains(where: { $0.isRetired != true }) != true,
            !archive.hasActiveApproval(for: call, in: archive.runs[index]) else {
            throw AgentWorkflowError("This step has pending completion or approval evidence awaiting verification. Reload before marking it for retry.")
        }
        var execution = try AgentWorkflowExecution(validating: archive.runs[index])
        try execution.operatorMarkStepFailedForRetry(invocationID: invocationID, reason: reason)
        archive.runs[index] = execution.run
        archive.pendingReceipts?.removeValue(forKey: invocationID)
        archive.earlyCompletions?.removeValue(forKey: invocationID)
        revokeWrites(in: execution.run)
        try commit(archive)
        return execution.run
    }
}
