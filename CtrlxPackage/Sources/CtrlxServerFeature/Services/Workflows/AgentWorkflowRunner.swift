import Clocks
import CtrlxNetworking
import Foundation

/// Only a writer which has not submitted any bytes (or received an explicit
/// tmux rejection before paste) may use this proof to keep an input retryable.
struct AgentWorkflowInputNotWritten: LocalizedError, Sendable {
    let reason: String
    var errorDescription: String? {
        reason
    }
}

/// Agent-specific preparation may register a hook correlation, but must not
/// write terminal input. The writer must recheck process identity and the input
/// generation in the same ordered path used by human terminal input.
struct AgentWorkflowTransport: Sendable {
    var inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    var prepare: @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance) async throws -> Void
    var write: @Sendable (AgentWorkflowInvocation, AgentWorkflowInstance) async throws -> Void
    var discard: @Sendable (UUID) async -> Void = { _ in }
}

actor AgentWorkflowRunner {
    private let store: AgentWorkflowStore
    private let transport: AgentWorkflowTransport
    private let now: @Sendable () -> Date
    private let acceptanceTimeout: Duration
    private let clock: AnyClock<Duration>
    private let onFailure: @Sendable (String) -> Void
    private var pumps: [UUID: Task<Void, Never>] = [:]
    private var deliveries: [UUID: Task<Void, Never>] = [:]
    private var acknowledgements: [UUID: Task<Void, Never>] = [:]
    private var requestedPumps: Set<UUID> = []
    private var halted = false

    init(
        store: AgentWorkflowStore,
        transport: AgentWorkflowTransport,
        // Native context compaction can precede the submission receipt.
        acceptanceTimeout: Duration = .seconds(5 * 60),
        clock: AnyClock<Duration> = AnyClock(ContinuousClock()),
        now: @escaping @Sendable () -> Date = { Date() },
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.transport = transport
        self.acceptanceTimeout = acceptanceTimeout
        self.clock = clock
        self.now = now
        self.onFailure = onFailure
    }

    /// Safe to repeat, including when two completed branches request a join.
    func schedule(runID: UUID) {
        guard !halted else { return }
        requestedPumps.insert(runID)
        guard pumps[runID] == nil else { return }
        pumps[runID] = Task { await self.pump(runID: runID) }
    }

    func accepted(runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String, transcriptPath: String? = nil, bindFirstConversation: Bool = false) async throws {
        try await store.accept(runID: runID, invocationID: invocationID, instance: instance, nativeTurnID: nativeTurnID, transcriptPath: transcriptPath, bindFirstConversation: bindFirstConversation)
        acknowledgements.removeValue(forKey: invocationID)?.cancel()
    }

    func succeeded(
        runID: UUID, result: AgentWorkflowResult, instance: AgentWorkflowInstance,
        nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd? = nil
    ) async throws {
        var verifiedResult = result
        if
            !AgentAuthenticationFailure.matches(pluginID: instance.pluginID, text: result.text),
            let run = try await store.snapshot().runs.first(where: { $0.id == runID }),
            let call = run.invocations.first(where: { $0.id == result.invocationID }) {
            do {
                if try await run.verifyCandidateResult(result.text, fromNode: call.nodeID, invocationID: call.id) {
                    verifiedResult.candidateVerified = true
                }
            } catch {
                guard let turnID = result.nativeTurnID, !turnID.isEmpty else { throw error }
                try await failed(
                    runID: runID,
                    invocationID: call.id,
                    instance: instance,
                    nativeTurnID: turnID,
                    reason: error.localizedDescription,
                    nativeEnd: nativeEnd
                )
                return
            }
        }
        try await store.recordVerifiedAnswer(runID: runID, result: verifiedResult, instance: instance, nativeEnd: nativeEnd, now: now())
        acknowledgements.removeValue(forKey: result.invocationID)?.cancel()
        schedule(runID: runID)
    }

    func failed(
        runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String, reason: String,
        nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd? = nil
    ) async throws {
        try await store.update(runID: runID) {
            try nativeEnd?.validate()
            try $0.fail(invocationID: invocationID, instance: instance, nativeTurnID: nativeTurnID, reason: reason)
        }
        acknowledgements.removeValue(forKey: invocationID)?.cancel()
    }

    func interrupted(runID: UUID, invocationID: UUID, instance: AgentWorkflowInstance, nativeTurnID: String, reason: String, nativeEnd: AgentWorkflowTranscriptFile.VerifiedRecoveryEnd?) async throws {
        try await store.update(runID: runID) {
            try nativeEnd?.validate()
            try $0.interrupt(invocationID: invocationID, instance: instance, nativeTurnID: nativeTurnID, reason: reason)
        }
        acknowledgements.removeValue(forKey: invocationID)?.cancel()
    }

    /// Only queued work is cancelled. Already-written inputs remain recorded
    /// and are reconciled, never automatically replayed, after Host restart.
    func shutdown() async {
        let tasks = Array(pumps.values) + Array(deliveries.values) + Array(acknowledgements.values)
        cancelScheduling()
        for task in tasks {
            await task.value
        }
    }

    private func cancelScheduling() {
        halted = true
        requestedPumps.removeAll()
        for task in pumps.values {
            task.cancel()
        }
        for task in deliveries.values {
            task.cancel()
        }
        for task in acknowledgements.values {
            task.cancel()
        }
    }

    private func pump(runID: UUID) async {
        defer { pumps.removeValue(forKey: runID) }
        while !halted, !Task.isCancelled, requestedPumps.remove(runID) != nil {
            do {
                guard let current = try await store.snapshot().runs.first(where: { $0.id == runID }), current.status == .running else { continue }
                let timestamp = now()
                let prepared: AgentWorkflowRun
                do {
                    prepared = try await store.update(runID: runID) { execution in
                        for nodeID in execution.readyNodeIDs {
                            _ = try execution.prepareInvocation(nodeID: nodeID, now: timestamp)
                        }
                    }
                } catch let error as AgentWorkflowError {
                    try await pause(runID: runID, reason: error.localizedDescription)
                    continue
                }
                guard !halted, !Task.isCancelled else { return }
                // Content outputs are committed with their invocation. Pump
                // newly ready downstream nodes only after that durable commit.
                if try !AgentWorkflowExecution(validating: prepared).readyNodeIDs.isEmpty {
                    requestedPumps.insert(runID)
                }
                for invocation in prepared.invocations where invocation.status == .pending {
                    guard
                        let binding = prepared.instance(for: invocation),
                        prepared.instances.contains(where: { $0.agentID == binding.agentID && $0.readiness != .unavailable }) else { continue }
                    guard deliveries[invocation.id] == nil else { continue }
                    deliveries[invocation.id] = Task { await self.deliver(runID: runID, invocationID: invocation.id) }
                }
            } catch {
                haltAfterStorageFailure(error)
            }
        }
    }

    private func deliver(runID: UUID, invocationID: UUID) async {
        defer {
            deliveries.removeValue(forKey: invocationID)
            // Resume can arrive while discard awaits I/O. Recheck after releasing
            // this delivery, otherwise that earlier pump can miss a pending input.
            schedule(runID: runID)
        }
        await deliverAttempt(runID: runID, invocationID: invocationID)
        await transport.discard(invocationID)
    }

    private func deliverAttempt(runID: UUID, invocationID: UUID) async {
        do {
            guard
                !halted, !Task.isCancelled,
                let run = try await store.snapshot().runs.first(where: { $0.id == runID }), run.status == .running,
                let invocation = run.invocations.first(where: { $0.id == invocationID }), invocation.status == .pending,
                let binding = run.instance(for: invocation) else { return }
            let live: AgentWorkflowInstance
            do {
                live = try await transport.inspect(binding)
                guard binding.matchesBinding(live) else {
                    throw AgentWorkflowError("\(binding.displayName): the Agent identity changed. Nothing was sent.")
                }
            } catch {
                try await store.update(runID: runID) { $0.waitForAgent(binding, reason: error.localizedDescription) }
                return
            }
            if live.readiness == .unavailable {
                try await store.update(runID: runID) { $0.waitForAgent(binding, reason: live.capabilityIssue ?? live.inputIssue ?? "Its input is not available yet.") }
                return
            }
            do {
                guard live.readiness == .ready else {
                    let reason = switch live.readiness {
                    case .busy: "The Agent is still working."
                    case .draft: "The Agent has an unsent draft."
                    case .awaitingHuman: "A question or permission request needs a response."
                    case .unavailable: live.capabilityIssue ?? live.inputIssue ?? "The terminal's empty input could not be verified after refresh."
                    case .ready: "The Agent is ready."
                    }
                    throw AgentWorkflowError("\(binding.displayName): \(reason) Nothing was sent.")
                }
                try Task.checkCancellation()
                try await transport.prepare(invocation, live)
                if let request = run.approvalRequest(for: invocation.nodeID) {
                    do {
                        try run.validateApprovedAction(invocation, instance: live, now: now())
                        try await run.verifyCandidate(for: request)
                    } catch {
                        guard !halted, !Task.isCancelled else { return }
                        let reason = error.localizedDescription
                        try await store.update(runID: runID) {
                            try $0.invalidateProtectedAction(invocationID: invocationID, reason: reason)
                        }
                        return
                    }
                }
                try Task.checkCancellation()
            } catch {
                if !halted {
                    try await pause(runID: runID, reason: error.localizedDescription)
                }
                return
            }
            guard !halted else { return }
            let timestamp = now()
            do {
                try await store.update(runID: runID) {
                    try $0.beginWriting(invocationID: invocationID, instance: live, now: timestamp)
                }
            } catch let error as AgentWorkflowError {
                try await pause(runID: runID, reason: error.localizedDescription)
                return
            }
            // From this durable point onwards, cancellation/errors can no longer
            // prove that the terminal did not receive part of the input.
            do {
                if Task.isCancelled {
                    throw AgentWorkflowInputNotWritten(reason: "Submission was cancelled before writing terminal input.")
                }
                try await transport.write(invocation, live)
            } catch let error as AgentWorkflowInputNotWritten {
                try await store.update(runID: runID) { try $0.didNotWrite(invocationID: invocationID, reason: error.reason) }
                return
            } catch {
                let reason = "Terminal submission could not be confirmed: \(error.localizedDescription)"
                try await store.update(runID: runID) { try $0.writeUncertain(invocationID: invocationID, reason: reason) }
                return
            }
            let afterWrite = try await store.update(runID: runID) { try $0.didWrite(invocationID: invocationID) }
            if !halted, afterWrite.invocations.first(where: { $0.id == invocationID })?.status == .awaitingAcceptance {
                acknowledgements[invocationID] = Task {
                    do {
                        try await clock.sleep(for: acceptanceTimeout)
                        try await store.update(runID: runID) {
                            try $0.writeUncertain(invocationID: invocationID, reason: "The Agent did not confirm task acceptance. Verify it before continuing; do not resend.")
                        }
                    } catch is CancellationError {
                        // A verified acceptance or Host shutdown cancels this wait.
                    } catch {
                        haltAfterStorageFailure(error)
                    }
                    acknowledgements.removeValue(forKey: invocationID)
                }
            }
        } catch {
            haltAfterStorageFailure(error)
        }
    }

    private func pause(runID: UUID, reason: String) async throws {
        try await store.update(runID: runID) { $0.pause(reason: reason) }
    }

    private func haltAfterStorageFailure(_ error: any Error) {
        cancelScheduling()
        onFailure("Workflow scheduling stopped because its state could not be saved: \(error.localizedDescription)")
    }
}
