import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Workflow policy around the shared native reply verifier.
package actor AgentWorkflowCompletionMonitor {
    private let monitor: AgentReplyMonitor
    private let store: AgentWorkflowStore
    private let onFailure: @Sendable (String) -> Void

    package init(
        store: AgentWorkflowStore,
        runner: AgentWorkflowRunner,
        inspect: @escaping @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance,
        verificationTimeout: Duration = .seconds(60),
        synchronizeIngress: @escaping @Sendable () async throws -> Void = { },
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.onFailure = onFailure
        let readers = AgentWorkflowTranscriptReaders()
        self.monitor = AgentReplyMonitor(state: { context in
            let archive = try await store.snapshot()
            let submissionOnly = context.candidate.kind == .submitted || context.candidate.hasPendingWork
            let pending = archive.runs.contains { run in
                (!run.status.isTerminal || !submissionOnly) && run.invocations.contains {
                    $0.id == context.id && $0.resultTurnID == context.candidate.nativeTurnID
                        && !(run.status == .paused && $0.interruptedTurnID != nil && $0.interruptionResumeRequested != true)
                        && ($0.status == .running || (!submissionOnly && $0.status == .uncertain))
                }
            }
            let current = archive.instances.first {
                $0.matchesBinding(context.instance) || $0.matchesConversation(context.instance)
            } ?? archive.instances.first { $0.matchesProcess(context.instance) }.map { _ in context.instance }
            // A stale catalog conversation does not replace the accepted turn.
            // inspect still verifies its live process and native conversation.
            return AgentReplyState(isPending: pending, instance: current)
        }, completed: { context, live, outcome, _, nativeEnd in
            let archive = try await store.snapshot()
            guard let run = archive.runs.first(where: { $0.invocations.contains { $0.id == context.id } }) else { return }
            if let startedAt = context.hookStartedAt, archive.pendingReceipts?[context.id]?.completionHookStartedAt != startedAt {
                return
            }
            switch outcome {
            case let .succeeded(answer):
                try await runner.succeeded(runID: run.id, result: .init(
                    invocationID: context.id, nativeTurnID: context.candidate.nativeTurnID,
                    text: answer, completedAt: Date()
                ), instance: live, nativeEnd: nativeEnd)
            case let .failed(reason):
                let superseded = await store.isConversationSuperseded(
                    for: live,
                    expectedTurnID: context.candidate.nativeTurnID,
                    expectedPath: context.candidate.transcriptPath
                )
                try await runner.failed(
                    runID: run.id,
                    invocationID: context.id,
                    instance: live,
                    nativeTurnID: context.candidate.nativeTurnID,
                    reason: reason,
                    nativeEnd: nativeEnd,
                    suppressAutomaticRetry: superseded
                )
            case let .interrupted(reason):
                try await runner.interrupted(runID: run.id, invocationID: context.id, instance: live, nativeTurnID: context.candidate.nativeTurnID, reason: reason, nativeEnd: nativeEnd)
            }
        }, waiting: { context, reason, temporary in
            guard let run = try await store.snapshot().runs.first(where: { $0.invocations.contains { $0.id == context.id } }) else { return }
            if temporary {
                try await store.update(runID: run.id) {
                    $0.waitForAgent(context.instance, reason: reason)
                }
            } else {
                try await store.pauseForUnverifiedResult(
                    runID: run.id, invocationID: context.id,
                    turn: .init(nativeTurnID: context.candidate.nativeTurnID, transcriptPath: context.candidate.transcriptPath),
                    reason: reason
                )
            }
        }, inspect: inspect, verificationTimeout: verificationTimeout, synchronizeCompletion: synchronizeIngress, verifyFinalTranscript: true, prepareTranscript: { context, provider, transcript in
            let archive = try await store.snapshot()
            guard let invocation = archive.runs.lazy.flatMap(\.invocations).first(where: { $0.id == context.id }) else { throw AgentReplyMonitor.UnconfirmedSubmission() }
            let receipt = archive.pendingReceipts?[context.id]
            let turn = PluginWorkflowTurn(nativeTurnID: context.candidate.nativeTurnID, transcriptPath: context.candidate.transcriptPath)
            guard invocation.isOriginalDelivery(turn, receipt: receipt, pluginID: context.instance.pluginID) else { return }
            guard
                let proof = try await readers.delivery(for: invocation, turn: turn, instance: context.instance, receipt: receipt, provider: provider),
                try await transcript.start(at: proof) else {
                throw AgentReplyMonitor.UnconfirmedSubmission()
            }
            try await store.rememberDelivery(proof, invocationID: context.id)
        }, matchesAnswer: { event, answer in
            event.kind != .stopCandidate || event.hasPendingWork || event.corroboratesAnswer(answer)
        }, onFailure: onFailure)
    }

    package func verify(_ context: AgentWorkflowTurnContext, provider: any AgentWorkflowProviding, restarting: Bool = false) async {
        var context = context
        var shouldRestart = restarting
        if context.candidate.kind == .submitted, let start = context.submissionStart {
            let archive: AgentWorkflowArchive
            do { archive = try await store.snapshot() }
            catch {
                onFailure("Could not verify the workflow monitoring selection: \(error.localizedDescription)")
                return
            }
            guard
                let run = archive.runs.first(where: { $0.id == context.runID }), !run.status.isTerminal,
                let call = run.invocations.first(where: { $0.id == context.invocation.id }), call.round == run.round,
                call.status == .running, call.resultTurnID == context.candidate.nativeTurnID,
                call.resultTranscriptPath == context.candidate.transcriptPath,
                let writer = run.instance(for: call), writer.matchesBinding(context.instance),
                let receipt = archive.pendingReceipts?[call.id], let selected = receipt.selectedSubmission,
                selected.writer.matchesBinding(writer), selected.submission == context.candidate,
                selected.nativeStart?.identifies(start) == true else { return }
            let turn = PluginWorkflowTurn(nativeTurnID: context.candidate.nativeTurnID, transcriptPath: context.candidate.transcriptPath)
            let completion = receipt.completion(for: turn)
            context = .init(
                runID: run.id, invocation: call, instance: writer, candidate: completion ?? context.candidate,
                hookStartedAt: completion == nil ? nil : receipt.completionHookStartedAt,
                previousStop: receipt.resumedHookStartedAt == nil ? nil : receipt.stopBoundary
            )
            shouldRestart = true
        }
        await monitor.verify(.init(
            id: context.invocation.id,
            instance: context.instance,
            prompt: context.invocation.stepTurn?.prompt ?? context.invocation.submissionText(pluginID: context.instance.pluginID),
            candidate: context.candidate,
            hookStartedAt: context.hookStartedAt, previousStop: context.previousStop
        ), provider: provider, restarting: shouldRestart)
    }

    package func resume(_ expected: AgentWorkflowRun, provider: @Sendable (String) async -> (any AgentWorkflowProviding)?) async throws {
        let archive = try await store.snapshot()
        guard
            let run = archive.runs.first(where: { $0.id == expected.id }), [.running, .finishing].contains(run.status),
            run.controlRevision == expected.controlRevision else { return }
        for call in run.invocations where call.round == run.round && call.status == .running {
            guard
                let instance = run.instance(for: call),
                instance.hostID == store.hostID,
                let turnID = call.resultTurnID, !turnID.isEmpty,
                let transcriptPath = call.resultTranscriptPath, !transcriptPath.isEmpty else { continue }
            let isExplicitUnrequested = run.definition.nodes.first(where: { $0.id == call.nodeID })?.completion == .explicit
                && call.stepTurn?.completionRequested != true
            let native = PluginWorkflowTurn(nativeTurnID: turnID, transcriptPath: transcriptPath)
            let receipt = archive.pendingReceipts?[call.id]
            let completion = receipt?.completion(for: native)
            if isExplicitUnrequested, call.stepTurn?.stopped == true, completion == nil, call.interruptionContinued != true {
                continue
            }
            guard let plugin = await provider(instance.pluginID) else {
                throw AgentWorkflowError("The Agent's workflow plugin is no longer available.")
            }
            let latest = try await store.snapshot()
            guard
                let current = latest.runs.first(where: { $0.id == run.id }), [.running, .finishing].contains(current.status),
                current.controlRevision == run.controlRevision,
                let selected = current.invocations.first(where: { $0.id == call.id }),
                selected.round == current.round, selected.status == .running,
                let latestTurnID = selected.resultTurnID, !latestTurnID.isEmpty,
                let latestPath = selected.resultTranscriptPath, !latestPath.isEmpty,
                let writer = current.instance(for: selected),
                writer.hostID == store.hostID,
                writer.pluginID == instance.pluginID else { continue }
            let latestNative = PluginWorkflowTurn(nativeTurnID: latestTurnID, transcriptPath: latestPath)
            let latestReceipt = latest.pendingReceipts?[call.id]
            let latestCompletion = latestReceipt?.completion(for: latestNative)
            let prompt = selected.stepTurn?.prompt ?? selected.submissionText(pluginID: writer.pluginID)
            await verify(.init(
                runID: run.id, invocation: selected, instance: writer,
                candidate: latestCompletion ?? .init(kind: .submitted, nativeTurnID: latestTurnID, transcriptPath: latestPath, text: prompt),
                hookStartedAt: latestCompletion == nil ? nil : latestReceipt?.completionHookStartedAt,
                previousStop: latestReceipt?.resumedHookStartedAt == nil ? nil : latestReceipt?.stopBoundary
            ), provider: plugin, restarting: true)
        }
    }

    package func shutdown() async {
        await monitor.shutdown()
    }

    package var activeCount: Int {
        get async { await monitor.activeCount }
    }
}
