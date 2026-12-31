import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Transient-error automatic retry for Orbie, Orbiters (including scheduled Bots),
/// and verified Orbie-delegated project Agent tasks. Reuses `AgentWorkflowRetryPolicy`
/// rules, delays (`10s / 30s / 60s`), and Host configuration. Ordinary chat tabs
/// remain excluded. Never replays across a Host restart.
package actor AgentMessageAutoRetry {
    package enum Owner: Equatable, Sendable {
        case orbie
        case orbiter(id: String, botRevision: Int?, scheduledRootID: UUID?)
        case delegatedProject(parentID: UUID, rootChildID: UUID)
    }

    private let store: AgentMessageStore
    private let gate: AgentWorkflowInputGate
    private let retryConfiguration: @Sendable () async -> AgentWorkflowRetryConfiguration
    private let resolveOwner: @Sendable (AgentMessage, UUID?) async throws -> Owner?
    private let checkAvailability: @Sendable (AgentID, UUID?) async throws -> Void
    private let skipFeedback: @Sendable (AgentMessage, AgentWorkflowInputGate.Claim, @escaping @MainActor @Sendable () async throws -> Void) async throws -> Bool
    private let resend: @Sendable (
        AgentMessage,
        Owner,
        UUID,
        AgentWorkflowInputGate.Claim,
        @escaping @Sendable () async throws -> Void
    ) async throws -> Void
    private let delayForAttempt: @Sendable (Int) -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let onFailure: @Sendable (String) -> Void

    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var retiringTasks: [UUID: Task<Void, Never>] = [:]
    private var activeRetryByAgent: [AgentID: UUID] = [:]
    private var activeRetryByMessage: [UUID: (agentID: AgentID, retryID: UUID)] = [:]
    private var cancelledIDs: Set<UUID> = []
    private var pendingAuthorizations: [UUID: AgentWorkflowWriteAuthorization] = [:]
    private var stopped = false

    package init(
        store: AgentMessageStore,
        gate: AgentWorkflowInputGate,
        retryConfiguration: @escaping @Sendable () async -> AgentWorkflowRetryConfiguration,
        resolveOwner: @escaping @Sendable (AgentMessage, UUID?) async throws -> Owner?,
        checkAvailability: @escaping @Sendable (AgentID, UUID?) async throws -> Void = { _, _ in },
        skipFeedback: @escaping @Sendable (AgentMessage, AgentWorkflowInputGate.Claim, @escaping @MainActor @Sendable () async throws -> Void) async throws -> Bool = { _, _, _ in false },
        resend: @escaping @Sendable (
            AgentMessage,
            Owner,
            UUID,
            AgentWorkflowInputGate.Claim,
            @escaping @Sendable () async throws -> Void
        ) async throws -> Void,
        delayForAttempt: @escaping @Sendable (Int) -> Duration = { attempt in
            let seconds = AgentWorkflowRetryPolicy.delays[(max(1, attempt) - 1) % AgentWorkflowRetryPolicy.delays.count]
            return .seconds(seconds)
        },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        },
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.gate = gate
        self.retryConfiguration = retryConfiguration
        self.resolveOwner = resolveOwner
        self.checkAvailability = checkAvailability
        self.skipFeedback = skipFeedback
        self.resend = resend
        self.delayForAttempt = delayForAttempt
        self.sleep = sleep
        self.onFailure = onFailure
    }

    /// Synchronously evaluates eligibility and persists `.resending` with a unique
    /// `retryMessageID` BEFORE returning, so `AgentMessageStore.finishedRecoveryCheck`
    /// never exposes a gap where observers treat a retryable failure as final.
    package func completed(_ message: AgentMessage, inputClaim: AgentWorkflowInputGate.Claim? = nil) async {
        guard !stopped else { return }
        guard
            message.status == .failed,
            message.completedAt != nil,
            message.nativeEvent != nil,
            !message.isInterruptedFailure,
            message.chatDelivery != .followUp,
            !message.instance.conversationID.isEmpty,
            !message.authenticationFailed else { return }
        do {
            guard let saved = try await store.message(message.id) else { return }
            guard
                saved.status == .failed,
                saved.completedAt != nil,
                saved.nativeEvent == message.nativeEvent,
                !saved.isInterruptedFailure,
                saved.chatDelivery != .followUp,
                !saved.instance.conversationID.isEmpty,
                !saved.authenticationFailed,
                saved.recovery == nil else { return }
            guard let owner = try await resolveOwner(saved, nil) else { return }
            guard let reason = saved.issue, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let configuration = await retryConfiguration()
            guard let rule = AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: saved.instance.pluginID, configuration: configuration) else {
                return
            }
            guard let (root, chain) = try await store.retryRoot(of: saved) else {
                try await explainSkip(saved, reason: "The retry history could not be verified. Check the Agent terminal before retrying manually.")
                return
            }
            // User Ruling 2: parent requests that already dispatched subtasks keep their delegations & receipts; never re-send parent.
            if chain.contains(where: { $0.delegations?.isEmpty == false }) {
                try await explainSkip(saved, reason: "This request already dispatched delegated subtasks. Their receipts were kept; review them before retrying manually.")
                return
            }
            // User Ruling 3: follow-ups (pending, completed, failed, or uncertain) stop automatic retry.
            let chainIDs = Set(chain.map(\.id))
            if try await store.hasFollowUp(for: chainIDs, agentID: saved.agentID, createdAtOrAfter: root.createdAt) {
                try await explainSkip(saved, reason: "Additional follow-up instructions were sent for this request. Check the Agent terminal before retrying manually.")
                return
            }
            let hasNewerChat = await store.hasNewerChatTurn(than: root)
            let hasNewerLedger = try await store.hasNewerMessage(after: root, excluding: chainIDs)
            if hasNewerChat || hasNewerLedger {
                try await explainSkip(saved, reason: "A newer chat request was sent on this Agent. Check the Agent terminal before retrying manually.")
                return
            }
            // User Ruling 4 & D1: recorded command/file/tool activity or incomplete failure-activity verification stays manual.
            if saved.hasExecutedSideEffectActivity {
                try await explainSkip(saved, reason: "This turn already recorded command, file, or tool activity. Review the Agent terminal before retrying manually.")
                return
            }
            if saved.needsFailureActivity == true {
                try await explainSkip(saved, reason: "Turn activity could not be fully verified before retrying. Check the Agent terminal before retrying manually.")
                return
            }
            let attempt = Self.matchingAttemptCount(in: chain, rule: rule, configuration: configuration)
            let limit = configuration.retryLimit(for: rule)
            if let limit, attempt > limit {
                try await explainSkip(saved, reason: "Automatic retry limit reached for \(rule.title). Review the Agent terminal before retrying manually.")
                return
            }
            guard tasks[saved.id] == nil, activeRetryByAgent[saved.agentID] == nil else {
                try await explainSkip(saved, reason: "Another automatic retry is already in progress. Check the Agent terminal before trying again.")
                return
            }
            let claim = inputClaim ?? gate.claim(paneID: saved.instance.paneID)
            guard claim.paneID == saved.instance.paneID else {
                try await explainSkip(saved, reason: "The original terminal changed. Check the Agent terminal before retrying manually.")
                return
            }
            do {
                try gate.validate(claim)
            } catch {
                try await explainSkip(saved, reason: error.localizedDescription)
                return
            }
            do {
                try await checkAvailability(saved.agentID, nil)
            } catch {
                try await explainSkip(saved, reason: error.localizedDescription)
                return
            }
            let retryID = UUID()
            let delay = delayForAttempt(attempt)
            let delaySeconds = max(0, Int(delay.components.seconds))
            let limitText = limit.map(String.init) ?? "∞"
            let waitingDetail = "\(rule.title) · Automatic retry \(attempt)/\(limitText) in \(delaySeconds)s. Retrying may repeat unrecorded work."
            try await store.update(saved.id) { current in
                guard
                    current.status == .failed,
                    current.nativeEvent == saved.nativeEvent,
                    !current.isInterruptedFailure,
                    !current.authenticationFailed,
                    current.recovery == nil else { return }
                current.recovery = .init(retryMessageID: retryID, phase: .resending, detail: waitingDetail)
            }
            guard
                let confirmed = try await store.message(saved.id),
                confirmed.recovery?.retryMessageID == retryID,
                confirmed.recovery?.phase == .resending else { return }
            cancelledIDs.remove(saved.id)
            activeRetryByAgent[saved.agentID] = retryID
            activeRetryByMessage[saved.id] = (saved.agentID, retryID)
            let task = Task {
                await self.executeRetry(
                    message: saved,
                    root: root,
                    chainIDs: chainIDs,
                    owner: owner,
                    rule: rule,
                    attempt: attempt,
                    limitText: limitText,
                    delay: delay,
                    retryID: retryID,
                    claim: claim
                )
            }
            tasks[saved.id] = task
        } catch {
            onFailure("Could not schedule automatic retry: \(error.localizedDescription)")
        }
    }

    package func cancel(_ messageID: UUID) async {
        cancelledIDs.insert(messageID)
        pendingAuthorizations.removeValue(forKey: messageID)?.revoke()
        if let entry = activeRetryByMessage.removeValue(forKey: messageID), activeRetryByAgent[entry.agentID] == entry.retryID {
            activeRetryByAgent.removeValue(forKey: entry.agentID)
        }
        if let task = tasks.removeValue(forKey: messageID) {
            let retireID = UUID()
            retiringTasks[retireID] = task
            task.cancel()
            Task {
                await task.value
                self.removeRetiringTask(retireID)
            }
        }
    }

    private func removeRetiringTask(_ retireID: UUID) {
        retiringTasks.removeValue(forKey: retireID)
    }

    package func shutdown() async {
        stopped = true
        for authorization in pendingAuthorizations.values {
            authorization.revoke()
        }
        pendingAuthorizations.removeAll()
        let running = Array(tasks.values) + Array(retiringTasks.values)
        tasks.removeAll()
        retiringTasks.removeAll()
        activeRetryByAgent.removeAll()
        activeRetryByMessage.removeAll()
        for task in running {
            task.cancel()
        }
        for task in running {
            await task.value
        }
    }

    private func isCancelled(_ messageID: UUID) -> Bool {
        stopped || cancelledIDs.contains(messageID) || Task.isCancelled
    }

    private func executeRetry(
        message: AgentMessage,
        root: AgentMessage,
        chainIDs: Set<UUID>,
        owner: Owner,
        rule: AgentWorkflowRetryRule,
        attempt: Int,
        limitText: String,
        delay: Duration,
        retryID: UUID,
        claim: AgentWorkflowInputGate.Claim
    ) async {
        defer {
            if activeRetryByMessage[message.id]?.retryID == retryID {
                tasks.removeValue(forKey: message.id)
                activeRetryByMessage.removeValue(forKey: message.id)
            }
            if activeRetryByAgent[message.agentID] == retryID {
                activeRetryByAgent.removeValue(forKey: message.agentID)
            }
            pendingAuthorizations.removeValue(forKey: message.id)?.revoke()
            cancelledIDs.remove(message.id)
        }
        do {
            if delay > .zero {
                try await sleep(delay)
            }
            try Task.checkCancellation()
            guard !isCancelled(message.id) else {
                try await finishCancelled(message, retryID: retryID)
                return
            }

            let authorizePermit = AgentWorkflowWriteAuthorization(expiresAt: Date().addingTimeInterval(60))
            pendingAuthorizations[message.id] = authorizePermit

            let validateState: @Sendable (_ allowInsertedRetry: Bool) async throws -> Void = { [self] allowInsertedRetry in
                try Task.checkCancellation()
                let cancelled = await self.isCancelled(message.id)
                guard !cancelled, authorizePermit.isUnused else {
                    throw AgentWorkflowError("Stopped waiting. Automatic retry cancelled.")
                }
                try gate.validate(claim)
                guard let latest = try await store.message(message.id) else {
                    throw AgentWorkflowError("The failed message is no longer available.")
                }
                guard
                    latest.status == .failed,
                    latest.nativeEvent == message.nativeEvent,
                    !latest.isInterruptedFailure,
                    latest.recovery?.retryMessageID == retryID,
                    latest.recovery?.phase == .resending else {
                    throw AgentWorkflowError("Automatic retry was cancelled or superseded.")
                }
                var verifiedInsertedRetryID: UUID?
                if allowInsertedRetry {
                    if let inserted = try await store.message(retryID) {
                        guard
                            inserted.retryOf == message.id,
                            inserted.agentID == latest.agentID,
                            inserted.status == .writing || inserted.status == .pending else {
                            throw AgentWorkflowError("The retry receipt changed before submission.")
                        }
                        verifiedInsertedRetryID = retryID
                    }
                } else {
                    guard try await store.message(retryID) == nil else {
                        throw AgentWorkflowError("A retry receipt already exists. Nothing was sent again.")
                    }
                }
                guard !latest.hasExecutedSideEffectActivity, latest.needsFailureActivity != true else {
                    throw AgentWorkflowError("Turn activity indicates executed work or unverified records. Review the Agent terminal before retrying manually.")
                }
                guard let (_, currentChain) = try await store.retryRoot(of: latest) else {
                    throw AgentWorkflowError("The retry history changed. Check the Agent terminal before retrying manually.")
                }
                if currentChain.contains(where: { $0.delegations?.isEmpty == false }) {
                    throw AgentWorkflowError("This request dispatched delegated subtasks. Review them before retrying manually.")
                }
                var allChainIDs = chainIDs.union(currentChain.map(\.id))
                if try await store.hasFollowUp(for: allChainIDs, agentID: latest.agentID, createdAtOrAfter: root.createdAt) {
                    throw AgentWorkflowError("Additional follow-up instructions were sent for this request. Check the Agent terminal before retrying manually.")
                }
                if let verifiedInsertedRetryID {
                    allChainIDs.insert(verifiedInsertedRetryID)
                }
                let hasNewerChat = await store.hasNewerChatTurn(than: root)
                let hasNewerLedger = try await store.hasNewerMessage(after: root, excluding: allChainIDs)
                if hasNewerChat || hasNewerLedger {
                    throw AgentWorkflowError("A newer chat request was sent on this Agent. Check the Agent terminal before retrying manually.")
                }
                let liveConfig = await retryConfiguration()
                guard
                    let reason = latest.issue,
                    let liveRule = AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: latest.instance.pluginID, configuration: liveConfig),
                    liveRule == rule else {
                    throw AgentWorkflowError("The matching automatic retry rule is no longer enabled.")
                }
                let liveCount = Self.matchingAttemptCount(in: currentChain, rule: rule, configuration: liveConfig)
                if let liveLimit = liveConfig.retryLimit(for: rule), liveCount > liveLimit {
                    throw AgentWorkflowError("Automatic retry limit reached for \(rule.title).")
                }
                guard try await resolveOwner(latest, allowInsertedRetry ? retryID : nil) == owner else {
                    throw AgentWorkflowError("The role, Bot, delegation, or latest message changed. Nothing was retried.")
                }
                try await checkAvailability(latest.agentID, verifiedInsertedRetryID)
                try gate.validate(claim)
            }
            let validateBeforeInsert: @Sendable () async throws -> Void = {
                try await validateState(false)
            }
            let validateBeforeWrite: @Sendable () async throws -> Void = {
                try await validateState(true)
            }

            try await validateBeforeInsert()
            _ = try await skipFeedback(message, claim) {
                try await validateBeforeInsert()
            }
            try await validateBeforeInsert()

            let sendingDetail = "\(rule.title) · Automatic retry \(attempt)/\(limitText) · Resending now. Retrying may repeat unrecorded work."
            try await updateRecovery(.init(retryMessageID: retryID, phase: .resending, detail: sendingDetail), for: message, expectedRetryID: retryID)
            try await validateBeforeInsert()

            try await resend(message, owner, retryID, claim, validateBeforeWrite)

            let retry = try await store.message(retryID)
            guard let retry, retry.retryOf == message.id, Self.isSubmittedRetry(retry) else {
                throw AgentRestartError(retry?.issue ?? "The retry was not confirmed as submitted. Check the Agent terminal before sending again.")
            }
            let completedDetail = "\(rule.title) · Automatic retry \(attempt)/\(limitText) submitted."
            try await updateRecovery(.init(retryMessageID: retryID, phase: .completed, detail: completedDetail), for: message, expectedRetryID: retryID)
        } catch is CancellationError {
            try? await finishCancelled(message, retryID: retryID)
        } catch {
            do {
                if let existing = try await store.message(retryID), existing.retryOf == message.id, Self.isSubmittedRetry(existing) {
                    let detail = "\(rule.title) · Automatic retry \(attempt)/\(limitText) submitted."
                    try await updateRecovery(.init(retryMessageID: retryID, phase: .completed, detail: detail), for: message, expectedRetryID: retryID)
                } else {
                    try await updateRecovery(.init(retryMessageID: retryID, phase: .failed, detail: error.localizedDescription), for: message, expectedRetryID: retryID)
                }
            } catch {
                onFailure("Could not record automatic retry failure: \(error.localizedDescription)")
            }
        }
    }

    private func finishCancelled(_ message: AgentMessage, retryID: UUID) async throws {
        let existing = try await store.message(retryID)
        if let existing, existing.retryOf == message.id, Self.isSubmittedRetry(existing) {
            try await updateRecovery(
                .init(retryMessageID: retryID, phase: .completed, detail: "Automatic retry was already submitted before stopping wait."),
                for: message,
                expectedRetryID: retryID
            )
            return
        }
        let wasDispatched = await store.wasWriteDispatched(for: retryID)
        let detail = (wasDispatched || existing?.status == .uncertain)
            ? "Stopped waiting while the retry submission was already in flight. Check the Agent terminal before sending again."
            : "Stopped waiting. Automatic retry cancelled."
        try await updateRecovery(
            .init(retryMessageID: retryID, phase: .failed, detail: detail),
            for: message,
            expectedRetryID: retryID
        )
    }

    private static func isSubmittedRetry(_ message: AgentMessage) -> Bool {
        message.nativeEvent != nil || [.awaitingAcceptance, .running, .succeeded].contains(message.status)
    }

    private func explainSkip(_ original: AgentMessage, reason: String) async throws {
        let recovery = RichChatMessage.Recovery(retryMessageID: UUID(), phase: .failed, detail: reason)
        try await store.update(original.id) { message in
            guard message.nativeEvent == original.nativeEvent, !message.isPending, message.recovery == nil else { return }
            message.recovery = recovery
        }
    }

    private func updateRecovery(_ recovery: RichChatMessage.Recovery, for original: AgentMessage, expectedRetryID: UUID) async throws {
        try await store.update(original.id) { message in
            guard
                message.nativeEvent == original.nativeEvent,
                !message.isPending,
                message.recovery?.retryMessageID == expectedRetryID,
                message.recovery?.phase == .resending else { return }
            message.recovery = recovery
        }
    }

    private static func matchingAttemptCount(
        in chain: [AgentMessage],
        rule: AgentWorkflowRetryRule,
        configuration: AgentWorkflowRetryConfiguration
    ) -> Int {
        chain.filter { entry in
            entry.status == .failed
                && !entry.isInterruptedFailure
                && AgentWorkflowRetryPolicy.matchingRule(entry.issue ?? "", pluginID: entry.instance.pluginID, configuration: configuration) == rule
        }.count
    }
}
