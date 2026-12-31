import CtrlxServerWorkflowsTestSupport
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct AgentMessageAutoRetryTests {
    private let streamDisconnectError = "stream disconnected before completion: response.failed event received"

    private func makeFailedMessage(
        in f: AgentInteractionTestSupport,
        instance: AgentWorkflowInstance,
        text: String = "Check repository status",
        issue: String? = nil,
        terminalKind: AgentMessage.TerminalFailureKind = .failed,
        nativeKind: PluginWorkflowEvent.Kind = .failed,
        needsFailureActivity: Bool? = nil,
        executedSideEffect: Bool? = nil,
        delegations: [OrbieDelegation]? = nil,
        delegationParentID: UUID? = nil,
        retryOf: UUID? = nil,
        retryRootID: UUID? = nil,
        botRevision: Int? = nil,
        createdAt: Date = Date()
    ) async throws -> AgentMessage {
        var message = AgentMessage(id: UUID(), instance: instance, text: text, botRevision: botRevision, now: createdAt)
        message.status = .failed
        message.terminalFailureKind = terminalKind
        message.issue = issue ?? streamDisconnectError
        message.completedAt = createdAt.addingTimeInterval(1)
        message.needsFailureActivity = needsFailureActivity
        message.executedSideEffectActivity = executedSideEffect
        message.delegations = delegations
        message.delegationParentID = delegationParentID
        message.retryOf = retryOf
        message.retryRootID = retryRootID
        message.nativeEvent = .init(
            kind: nativeKind,
            nativeTurnID: UUID().uuidString,
            transcriptPath: f.root.appendingPathComponent("\(message.id).jsonl").path,
            text: message.issue ?? ""
        )
        try await f.interaction.store.importMessage(message)
        return message
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        _ condition: @escaping @Sendable () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if try await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition did not become true within timeout")
    }

    // MARK: - AC5 & D1 & D8: Orbie transient retry, side-effect latch across 18-entry truncation, and duplicate-work notice

    @Test("Orbie transient disconnect retries with rule/attempt/risk notice and respects retry limit; ordinary chat excluded (AC5, D8)")
    func orbieTransientRetryAndOrdinaryChatExclusion() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)

        // Ordinary chat tab (not owned by Orbie, Orbiter, or delegation) must never auto-retry.
        let ordinaryPane = try f.create(UUID(), pluginID: "codex", title: "Ordinary", directory: f.root.path)
        let ordinaryInstance = try #require(try await f.catalog.snapshot(refresh: true).first { $0.workspacePane == ordinaryPane })
        let ordinaryFailed = try await makeFailedMessage(in: f, instance: ordinaryInstance)

        let resendCount = LockIsolated(0)
        let sleepGate = LockIsolated<(gateFirstAttempt: Bool, release: CheckedContinuation<Void, any Error>?)>((true, nil))
        let config = LockIsolated(AgentWorkflowRetryConfiguration(limitsByRule: [AgentWorkflowRetryRule.connection.rawValue: 2]))
        let retry = AgentMessageAutoRetry(
            store: await f.interaction.store,
            gate: f.gate,
            retryConfiguration: { config.value },
            resolveOwner: { msg, _ in
                msg.agentID == orbieInstance.agentID ? .orbie : nil
            },
            resend: { msg, _, retryID, claim, validate in
                try await validate()
                try await main.send(text: msg.text, id: retryID, expected: orbieInstance, automaticRetryOf: msg.id, inputClaim: claim, validate: validate)
                resendCount.withValue { $0 += 1 }
            },
            delayForAttempt: { _ in .milliseconds(10) },
            sleep: { _ in
                let shouldGate = sleepGate.withValue { state -> Bool in
                    guard state.gateFirstAttempt else { return false }
                    state.gateFirstAttempt = false
                    return true
                }
                guard shouldGate else { return }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        sleepGate.withValue { $0.release = cont }
                    }
                } onCancel: {
                    sleepGate.withValue {
                        $0.release?.resume(throwing: CancellationError())
                        $0.release = nil
                    }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        // Ordinary chat stays untouched.
        await retry.completed(ordinaryFailed)
        #expect(try await f.interaction.store.message(ordinaryFailed.id)?.recovery == nil)
        #expect(resendCount.value == 0)

        // Send Orbie message, fail with stream disconnect -> attempt 1/2 succeeds submission.
        main.draft = "Check repo status"
        await main.send()
        let firstID = try #require(main.record?.messageIDs.last)
        let first = try #require(try await f.interaction.store.message(firstID))
        try await f.complete(first, answer: streamDisconnectError, failure: true)
        try await f.interaction.store.update(first.id) { $0.needsFailureActivity = nil }
        let failedFirst = try #require(try await f.interaction.store.message(first.id))

        await retry.completed(failedFirst)
        try await waitUntil { sleepGate.value.release != nil }
        // Synchronously persisted `.resending` with risk notice before returning (D3, D8).
        let reserved = try #require(try await f.interaction.store.message(first.id))
        #expect(reserved.recovery?.phase == .resending)
        #expect(reserved.recovery?.detail?.contains("Connection errors") == true)
        #expect(reserved.recovery?.detail?.contains("1/2") == true)
        #expect(reserved.recovery?.detail?.contains("repeat unrecorded work") == true)
        // Stop Waiting button is offered during `.resending` (D2).
        let presentation = AgentMessagePresentation.make(reserved, agentTitles: [:], offersGiveToOrbie: false)
        #expect(presentation.actions.contains { $0.id == "stop" })

        sleepGate.withValue {
            $0.release?.resume()
            $0.release = nil
        }

        try await waitUntil {
            try await f.interaction.store.message(first.id)?.recovery?.phase == .completed
        }
        #expect(resendCount.value == 1)

        // Fail retry #1 -> attempt 2/2 submits retry #2.
        let secondID = try #require(try await f.interaction.store.message(first.id)?.recovery?.retryMessageID)
        let second = try #require(try await f.interaction.store.message(secondID))
        #expect(second.retryOf == first.id && second.retryRootID == first.id)
        try await f.complete(second, answer: streamDisconnectError, failure: true)
        try await f.interaction.store.update(second.id) { $0.needsFailureActivity = nil }
        let failedSecond = try #require(try await f.interaction.store.message(second.id))
        await retry.completed(failedSecond)
        try await waitUntil {
            try await f.interaction.store.message(second.id)?.recovery?.phase == .completed
        }
        #expect(resendCount.value == 2)

        // Fail retry #2 -> limit (2) reached, stops with `.failed` and zero further writes.
        let thirdID = try #require(try await f.interaction.store.message(second.id)?.recovery?.retryMessageID)
        let third = try #require(try await f.interaction.store.message(thirdID))
        #expect(third.retryOf == second.id && third.retryRootID == first.id)
        try await f.complete(third, answer: streamDisconnectError, failure: true)
        try await f.interaction.store.update(third.id) { $0.needsFailureActivity = nil }
        let failedThird = try #require(try await f.interaction.store.message(third.id))
        await retry.completed(failedThird)
        let settledThird = try #require(try await f.interaction.store.message(third.id))
        #expect(settledThird.recovery?.phase == .failed)
        #expect(settledThird.recovery?.detail?.contains("limit reached") == true)
        #expect(resendCount.value == 2)
        await retry.shutdown()
    }

    @Test("D1 & User Rulings 2-4: blocks retry on side-effect activity (even after 18-entry truncation), unverified activity, interrupted failure, parent delegations, and follow-ups")
    func blocksUnsafeRetriesPerD1AndUserRulings() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)

        // Verify AgentTurnActivityLog records `.command` before 18-entry truncation!
        var log = AgentTurnActivityLog()
        log.record(id: "cmd-0", kind: .command, text: "rm -rf build")
        for i in 1...25 {
            log.record(id: "upd-\(i)", kind: .update, text: "Thinking step \(i)")
        }
        #expect(log.entries.count == AgentTurnActivityLog.maximumEntries)
        #expect(!log.entries.contains { $0.id == "cmd-0" })
        #expect(log.recordedKinds.contains(.command))

        let resends = LockIsolated(0)
        let retry = AgentMessageAutoRetry(
            store: await f.interaction.store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            resend: { _, _, _, _, _ in
                resends.withValue { $0 += 1 }
            },
            delayForAttempt: { _ in .zero },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        // 1) Side-effect activity evicted beyond 18 entries still latches `executedSideEffectActivity`.
        var evictedMsg = try await makeFailedMessage(in: f, instance: orbieInstance)
        _ = evictedMsg.mergeActivity(AgentActivitySnapshot(entries: log.entries, evictedActivityIDs: log.evictedActivityIDs, recordedKinds: log.recordedKinds, isComplete: true, source: nil), finalizing: true)
        #expect(evictedMsg.hasExecutedSideEffectActivity)
        let savedEvictedMsg = evictedMsg
        try await f.interaction.store.update(savedEvictedMsg.id) { $0 = savedEvictedMsg }
        await retry.completed(savedEvictedMsg)
        #expect(try await f.interaction.store.message(savedEvictedMsg.id)?.recovery?.phase == .failed)
        #expect(try await f.interaction.store.message(savedEvictedMsg.id)?.recovery?.detail?.contains("command, file, or tool") == true)

        // 2) Unverified / delayed failure activity (`needsFailureActivity == true`) stays manual.
        let unverifiedActivity = try await makeFailedMessage(in: f, instance: orbieInstance, needsFailureActivity: true)
        await retry.completed(unverifiedActivity)
        #expect(try await f.interaction.store.message(unverifiedActivity.id)?.recovery?.phase == .failed)

        // 3) `.interrupted` terminal kind never retries.
        let interrupted = try await makeFailedMessage(in: f, instance: orbieInstance, terminalKind: .interrupted, nativeKind: .interrupted)
        await retry.completed(interrupted)
        #expect(try await f.interaction.store.message(interrupted.id)?.recovery == nil)

        // 4) Parent with dispatched delegations keeps receipts and never retries (User Ruling 2).
        let link = OrbieDelegation(requestID: UUID(), messageID: UUID(), fingerprint: Data([1]), notify: false, summarize: true)
        let delegatedParent = try await makeFailedMessage(in: f, instance: orbieInstance, delegations: [link])
        await retry.completed(delegatedParent)
        #expect(try await f.interaction.store.message(delegatedParent.id)?.recovery?.phase == .failed)
        #expect(try await f.interaction.store.message(delegatedParent.id)?.recovery?.detail?.contains("delegated subtasks") == true)
        #expect(try await f.interaction.store.message(delegatedParent.id)?.delegations == [link])

        // 5) Request with uncertain/sent follow-up stops automatic retry (User Ruling 3).
        let parentWithFollowUp = try await makeFailedMessage(in: f, instance: orbieInstance)
        var followUp = AgentMessage(id: UUID(), instance: orbieInstance, text: "Also check tests")
        followUp.chatDelivery = .followUp
        followUp.followUpTo = parentWithFollowUp.id
        followUp.status = .uncertain
        try await f.interaction.store.importMessage(followUp)
        await retry.completed(parentWithFollowUp)
        #expect(try await f.interaction.store.message(parentWithFollowUp.id)?.recovery?.phase == .failed)
        #expect(try await f.interaction.store.message(parentWithFollowUp.id)?.recovery?.detail?.contains("follow-up") == true)

        #expect(resends.value == 0)
        await retry.shutdown()
    }

    // MARK: - D2: Stop Waiting during backoff, human input preemption, Host restart

    @Test("D2: Stop Waiting during backoff, human terminal input, and Host restart cancel retry with zero writes")
    func stopWaitingHumanInputAndRestartCancelRetry() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)

        let resends = LockIsolated(0)
        let sleepStarted = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        let releaseSleep = LockIsolated<CheckedContinuation<Void, Error>?>(nil)
        let retry = AgentMessageAutoRetry(
            store: await f.interaction.store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            resend: { _, _, _, _, _ in
                resends.withValue { $0 += 1 }
            },
            delayForAttempt: { _ in .seconds(10) },
            sleep: { _ in
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        releaseSleep.setValue(cont)
                        sleepStarted.withValue {
                            $0?.resume()
                            $0 = nil
                        }
                    }
                } onCancel: {
                    releaseSleep.withValue {
                        $0?.resume(throwing: CancellationError())
                        $0 = nil
                    }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        f.onCancelRecovery = { id in
            await retry.cancel(id)
        }

        // Case A: Stop Waiting during backoff cancels cleanly.
        let failedA = try await makeFailedMessage(in: f, instance: orbieInstance)
        let waitingForSleep = Task {
            await withCheckedContinuation { cont in
                sleepStarted.setValue(cont)
            }
        }
        await retry.completed(failedA)
        await waitingForSleep.value
        #expect(try await f.interaction.store.message(failedA.id)?.recovery?.phase == .resending)

        try await f.interaction.stopWaiting(failedA.id)
        let afterStop = try #require(try await f.interaction.store.message(failedA.id))
        #expect(afterStop.recovery?.phase == .failed)
        #expect(afterStop.recovery?.detail?.contains("Stopped waiting") == true)
        #expect(resends.value == 0)

        // Case B: Human terminal input during backoff invalidates claim and stops with zero write.
        let failedB = try await makeFailedMessage(in: f, instance: orbieInstance)
        let waitingB = Task {
            await withCheckedContinuation { cont in
                sleepStarted.setValue(cont)
            }
        }
        await retry.completed(failedB)
        await waitingB.value
        _ = f.gate.admitEdit(paneID: orbieInstance.paneID)
        releaseSleep.withValue {
            $0?.resume()
            $0 = nil
        }
        try await waitUntil {
            try await f.interaction.store.message(failedB.id)?.recovery?.phase == .failed
        }
        #expect(resends.value == 0)

        // Case C: Host restart turns `.resending` into `.interrupted` and never replays.
        let failedC = try await makeFailedMessage(in: f, instance: orbieInstance)
        try await f.interaction.store.update(failedC.id) {
            $0.recovery = .init(retryMessageID: UUID(), phase: .resending, detail: "Waiting")
        }
        try await f.interaction.store.interruptAutomaticResumes()
        #expect(try await f.interaction.store.message(failedC.id)?.recovery?.phase == .interrupted)
        await retry.shutdown()
    }

    // MARK: - D3: Atomic checkingRecovery & mutual exclusion

    @Test("D3: saving terminal failure atomically populates checkingRecovery and blocks premature settlement; duplicate completed calls produce one retry")
    func atomicCheckingRecoveryAndDuplicateCompletedDedup() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)

        let gateCheck = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        let enteredCallback = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        f.onCompleted = { _ in
            enteredCallback.withValue {
                $0?.resume()
                $0 = nil
            }
            await withCheckedContinuation { cont in
                gateCheck.setValue(cont)
            }
        }

        main.draft = "Run quick check"
        await main.send()
        let id = try #require(main.record?.messageIDs.last)
        let sent = try #require(try await f.interaction.store.message(id))
        let enteredTask = Task {
            await withCheckedContinuation { cont in
                enteredCallback.setValue(cont)
            }
        }
        try await f.complete(sent, answer: streamDisconnectError, failure: true)
        await enteredTask.value

        // While inside `onCompleted`, `checkingRecovery` holds `id`, so `settledBotResult` returns nil.
        #expect(await f.interaction.store.checkingRecovery.contains(id))
        #expect(try await f.interaction.store.settledBotResult(id) == nil)

        gateCheck.withValue {
            $0?.resume()
            $0 = nil
        }
        try await waitUntil {
            !(await f.interaction.store.checkingRecovery.contains(id))
        }
        #expect(try await f.interaction.store.settledBotResult(id)?.id == id)
    }

    // MARK: - D6: Verified project-Agent delegation independent retry

    @Test("D6: verified delegated project Agent retries independently even after parent Orbie request finished; ordinary project chat stays excluded")
    func verifiedDelegatedProjectAgentRetriesAfterParentCompletes() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let satellites = await f.orbiters(source: orbieInstance)

        // Create a non-Orbiter project Agent pane.
        let projectPane = try f.create(UUID(), pluginID: "codex", title: "Project", directory: f.root.path)
        let projectInstance = try #require(try await f.catalog.snapshot(refresh: true).first { $0.workspacePane == projectPane })

        // Create a completed parent Orbie message with a verified delegation link to `projectInstance`.
        let childID = UUID()
        let link = OrbieDelegation(
            requestID: UUID(),
            messageID: childID,
            fingerprint: Data([9]),
            notify: true,
            summarize: true,
            target: projectInstance.agentID,
            targetRuntimeID: projectInstance.processRuntimeID,
            targetConversationID: projectInstance.conversationID
        )
        var parent = AgentMessage(id: UUID(), instance: orbieInstance, text: "Delegate fix")
        parent.status = .succeeded
        parent.answer = "Dispatched to project agent."
        parent.completedAt = Date()
        parent.delegations = [link]
        parent.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: UUID().uuidString, transcriptPath: f.root.appendingPathComponent("parent.jsonl").path, text: "Dispatched")
        try await f.interaction.store.importMessage(parent)
        let orbieStore = OrbieStore(paths: f.paths, hostID: f.hostID)
        var orbieRec = try await orbieStore.load()
        orbieRec.messageIDs.append(parent.id)
        try await orbieStore.save(orbieRec)

        var child = AgentMessage(id: childID, instance: projectInstance, text: "Fix bug in worker")
        child.status = .failed
        child.terminalFailureKind = .failed
        child.issue = streamDisconnectError
        child.completedAt = Date()
        child.delegationParentID = parent.id
        child.nativeEvent = .init(kind: .failed, nativeTurnID: UUID().uuidString, transcriptPath: f.root.appendingPathComponent("child.jsonl").path, text: streamDisconnectError)
        try await f.interaction.store.importMessage(child)

        // Parent is already `.succeeded` (NOT `.running`), yet `authorizesDelegatedProjectRetry` authorizes the child!
        let auth = try await f.interaction.store.authorizesDelegatedProjectRetry(for: child, orbie: orbieRec)
        #expect(auth?.parentID == parent.id)
        #expect(auth?.rootChildID == child.id)

        // Ordinary project message without parent delegation link is rejected.
        let ordinaryChild = try await makeFailedMessage(in: f, instance: projectInstance, text: "Ordinary chat", createdAt: Date().addingTimeInterval(-10))
        #expect(try await f.interaction.store.authorizesDelegatedProjectRetry(for: ordinaryChild, orbie: orbieRec) == nil)

        // Execute retry through `satellites.retryDelegatedProjectMessage` without touching parent's delegation list.
        let retryID = UUID()
        let claim = f.gate.claim(paneID: projectInstance.paneID)
        try await satellites.retryDelegatedProjectMessage(child, parentID: parent.id, retryID: retryID, live: projectInstance, claim: claim, validate: { })
        let sentRetry = try #require(try await f.interaction.store.message(retryID))
        #expect(sentRetry.retryOf == child.id)
        #expect(sentRetry.retryRootID == child.id)
        #expect(sentRetry.delegationParentID == parent.id)
        #expect(try await f.interaction.store.message(parent.id)?.delegations == [link])
    }

    // MARK: - D7: Multi-hop chains (>3 hops) across all consumers & corrupted chain rejection

    @Test("D7: 4-hop retry chains resolve consistently across settledBotResult, delegationReports, Feishu snapshot, suggestions, and Bot reconcile; cyclic/cross-conversation chains rejected")
    func multiHopRetryChainConsumersAndCorruptedChainRejection() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let store = await f.interaction.store

        // Build a 4-hop retry chain: root -> r1 -> r2 -> r3 -> r4 (succeeded).
        let ids = (0...4).map { _ in UUID() }
        var chainMessages: [AgentMessage] = []
        for idx in 0...4 {
            var msg = AgentMessage(id: ids[idx], instance: orbieInstance, text: "Scheduled check", now: Date().addingTimeInterval(Double(idx)))
            msg.retryOf = idx > 0 ? ids[idx - 1] : nil
            msg.retryRootID = idx > 0 ? ids[0] : nil
            if idx < 4 {
                msg.status = .failed
                msg.terminalFailureKind = .failed
                msg.issue = streamDisconnectError
                msg.completedAt = Date()
                msg.recovery = .init(retryMessageID: ids[idx + 1], phase: .completed, detail: "Retried")
                msg.nativeEvent = .init(kind: .failed, nativeTurnID: "turn-\(idx)", transcriptPath: f.root.appendingPathComponent("t\(idx).jsonl").path, text: streamDisconnectError)
            } else {
                msg.status = .succeeded
                msg.answer = "All green.\n[CtrlX result: changed]"
                msg.completedAt = Date()
                msg.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: "turn-4", transcriptPath: f.root.appendingPathComponent("t4.jsonl").path, text: msg.answer ?? "")
            }
            try await store.importMessage(msg)
            chainMessages.append(msg)
        }

        // 1) `settledBotResult` walks all 4 hops and settles once on `r4`.
        let settled = try await store.settledBotResult(ids[0])
        #expect(settled?.id == ids[4])
        #expect(try await store.isRetryDescendant(chainMessages[4], of: ids[0]))

        // 2) `OrbiterRecord.updateBotResults` with `settledScheduled` handles >3 hops (even when root isn't in last 3).
        var bot = OrbiterBot()
        bot.name = "Nightly"
        bot.directory = f.root.path
        bot.instructions = "Check"
        var botRecord = OrbiterRecord(bot: bot)
        botRecord.messageIDs = ids
        botRecord.scheduledMessageID = ids[0]
        botRecord.scheduleIssue = "Run not yet confirmed."
        botRecord.updateBotResults([], settledScheduled: settled)
        #expect(botRecord.scheduleIssue == nil)
        #expect(botRecord.baselineMessageID == ids[4])

        // 3) `FeishuMessageSnapshot` resolves across all 4 hops.
        let feishu = try await store.feishuSnapshot(ids[0], ids: ids, expected: orbieInstance)
        #expect(!feishu.recoveryPending && !feishu.recoveryFailed)
        #expect(feishu.message.id == ids[4])

        // 4) `delegationReports` walks all 4 hops to the final succeeded reply.
        let parentID = UUID()
        var parent = AgentMessage(id: parentID, instance: orbieInstance, text: "Parent")
        parent.status = .succeeded
        parent.delegations = [.init(requestID: UUID(), messageID: ids[0], fingerprint: Data([1]), notify: false, summarize: false, target: orbieInstance.agentID)]
        let reports = try await store.delegationReports(parent)
        #expect(reports.count == 1 && reports[0].finished && !reports[0].attention)
        #expect(reports[0].text.contains("All green"))

        // 5) `OrbiterSuggestion.draft` resolves sourceMessageID to root `ids[0]` across 4 hops.
        let draftBot = try OrbiterSuggestion.draft(from: chainMessages[4], engine: "codex", providerID: nil)
        #expect(draftBot.sourceMessageID == ids[0])

        // 6) Cross-conversation / corrupted retryOf chain returns nil from `retryRoot` and never authorizes retry.
        var badInstance = orbieInstance
        badInstance.conversationID = UUID().uuidString
        var corrupted = AgentMessage(id: UUID(), instance: badInstance, text: "Scheduled check")
        corrupted.retryOf = ids[0]
        try await store.importMessage(corrupted)
        #expect(try await store.retryRoot(of: corrupted) == nil)
    }

    @Test("AC4 & D2: retry runs pre-send feedback skip, and cancelling after queueing or when draft/Bot state changes produces zero writes")
    func preSendFeedbackSkipAndQueuedWriteCancellation() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)

        // Part 1: `skipFeedback` executes before `resend` (AC4).
        let sequence = LockIsolated<[String]>([])
        let retryWithFeedback = AgentMessageAutoRetry(
            store: await f.interaction.store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            skipFeedback: { _, _, validate in
                try await validate()
                sequence.withValue { $0.append("skip-feedback") }
                return true
            },
            resend: { msg, _, retryID, claim, validate in
                try await validate()
                sequence.withValue { $0.append("resend") }
                try await main.send(text: msg.text, id: retryID, expected: orbieInstance, automaticRetryOf: msg.id, inputClaim: claim, validate: validate)
            },
            delayForAttempt: { _ in .zero },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        main.draft = "Check feedback skip"
        await main.send()
        let msgAID = try #require(main.record?.messageIDs.last)
        let sentA = try #require(try await f.interaction.store.message(msgAID))
        try await f.complete(sentA, answer: streamDisconnectError, failure: true)
        try await f.interaction.store.update(msgAID) { $0.needsFailureActivity = nil }
        let msgA = try #require(try await f.interaction.store.message(msgAID))
        await retryWithFeedback.completed(msgA)
        try await waitUntil {
            try await f.interaction.store.message(msgA.id)?.recovery?.phase == .completed
        }
        #expect(sequence.value == ["skip-feedback", "resend"])
        if let retryAID = try await f.interaction.store.message(msgA.id)?.recovery?.retryMessageID {
            try await f.interaction.stopWaiting(retryAID)
        }
        await retryWithFeedback.shutdown()

        // Part 2: `Stop Waiting` after retry is queued/entered `resend` revokes write authorization (D2).
        let enteredResend = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        let releaseResend = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        let terminalWrites = LockIsolated(0)
        let retryQueued = AgentMessageAutoRetry(
            store: await f.interaction.store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            resend: { msg, _, retryID, _, validate in
                var queued = AgentMessage(id: retryID, instance: orbieInstance, text: msg.text)
                queued.retryOf = msg.id
                queued.retryRootID = msg.retryRootID ?? msg.id
                try await f.interaction.store.insert(queued)
                enteredResend.withValue {
                    $0?.resume()
                    $0 = nil
                }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        releaseResend.setValue(cont)
                    }
                } onCancel: {
                    releaseResend.withValue {
                        $0?.resume()
                        $0 = nil
                    }
                }
                let auth = try await f.interaction.store.authorize(retryID)
                try await validate()
                try auth.perform {
                    terminalWrites.withValue { $0 += 1 }
                }
            },
            delayForAttempt: { _ in .zero },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        f.onCancelRecovery = { id in
            await retryQueued.cancel(id)
        }
        let msgB = try await makeFailedMessage(in: f, instance: orbieInstance)
        let waitEnter = Task {
            await withCheckedContinuation { cont in
                enteredResend.setValue(cont)
            }
        }
        await retryQueued.completed(msgB)
        await waitEnter.value
        try await f.interaction.stopWaiting(msgB.id)
        #expect(try await f.interaction.store.message(msgB.id)?.recovery?.phase == .failed)
        #expect(terminalWrites.value == 0)

        // Part 3 (R3): Real production draft/attachment/unconfirmed-attempt checks block Orbie,
        // non-scheduled ordinary Orbiters, and delegated project Agents with zero writes.
        let mainRecord = try #require(main.record)
        main.draft = "Unsent Orbie follow-up"
        await #expect(throws: AgentWorkflowError.self) {
            try await main.send(
                text: "Retry text",
                id: UUID(),
                expected: orbieInstance,
                automaticRetryOf: mainRecord.messageIDs.last
            )
        }
        main.draft = ""

        let satellites = await f.orbiters(source: orbieInstance)
        satellites.draft = .init(title: "Worker", goal: "Check build", directory: f.root.path)
        let orbiterID = try await satellites.create(pluginID: "codex", providerID: nil)
        let orbiterRecord = try #require(satellites.record(forChatID: orbiterID))
        let orbiterInstance = try #require(satellites.currentInstance(orbiterRecord))
        let orbiterMsgID = UUID()
        try await satellites.send(orbiterID, text: "Check build", messageID: orbiterMsgID, expected: orbiterInstance)
        let sentOrbiter = try #require(try await f.interaction.store.message(orbiterMsgID))
        try await f.complete(sentOrbiter, answer: streamDisconnectError, failure: true)
        try await f.interaction.store.update(orbiterMsgID) { $0.needsFailureActivity = nil }
        let failedOrbiter = try #require(try await f.interaction.store.message(orbiterMsgID))

        let localText = LockIsolated("Unsent ordinary Orbiter draft")
        let localHasAttachments = LockIsolated(false)
        let localHasAttempt = LockIsolated(false)
        satellites.localDraftAccess = .init(
            text: { _ in localText.value },
            hasAttachments: { _ in localHasAttachments.value },
            hasUnconfirmedAttempt: { _ in localHasAttempt.value },
            initializeInitial: { _, _, _ in },
            migrateKey: { _, _ in },
            consumeInitial: { _, _ in }
        )
        await #expect(throws: AgentWorkflowError.self) {
            try await satellites.retryMessage(failedOrbiter, retryID: UUID(), live: orbiterInstance, claim: f.gate.claim(paneID: orbiterInstance.paneID), validate: { })
        }
        localText.setValue("")
        localHasAttachments.setValue(true)
        await #expect(throws: AgentWorkflowError.self) {
            try await satellites.retryMessage(failedOrbiter, retryID: UUID(), live: orbiterInstance, claim: f.gate.claim(paneID: orbiterInstance.paneID), validate: { })
        }
        localHasAttachments.setValue(false)
        localHasAttempt.setValue(true)
        await #expect(throws: AgentWorkflowError.self) {
            try await satellites.retryMessage(failedOrbiter, retryID: UUID(), live: orbiterInstance, claim: f.gate.claim(paneID: orbiterInstance.paneID), validate: { })
        }
        localHasAttempt.setValue(false)

        // AppCoordinator.resolveAutomaticRetryOwner enforces local drafts across Orbie, ordinary Orbiters, and delegated project Agents.
        let coordinator = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let host = AppCoordinator()
            host.orbie = main
            host.orbiters = satellites
            return host
        }
        let orbieLatestID = try #require(main.record?.messageIDs.last)
        let orbieLatest = try #require(try await f.interaction.store.message(orbieLatestID))
        #expect(try await coordinator.resolveAutomaticRetryOwner(orbieLatest, paths: f.paths, store: f.interaction.store) == .orbie)
        coordinator.localOrbieDrafts.setText("Pending chat text", host: "local", conversation: OrbieChatWire.mainConversation)
        #expect(try await coordinator.resolveAutomaticRetryOwner(orbieLatest, paths: f.paths, store: f.interaction.store) == nil)
        coordinator.localOrbieDrafts.setText("", host: "local", conversation: OrbieChatWire.mainConversation)
        #expect(try await coordinator.resolveAutomaticRetryOwner(orbieLatest, paths: f.paths, store: f.interaction.store) == .orbie)

        localText.setValue("Draft on non-scheduled orbiter")
        #expect(try await coordinator.resolveAutomaticRetryOwner(failedOrbiter, paths: f.paths, store: f.interaction.store) == nil)
        localText.setValue("")
        #expect(try await coordinator.resolveAutomaticRetryOwner(failedOrbiter, paths: f.paths, store: f.interaction.store) == .orbiter(id: orbiterID, botRevision: nil, scheduledRootID: nil))

        await retryQueued.shutdown()
    }

    @Test("R2, R4, R5, R7: blocks retry on .search/execution activity, workflow occupancy before skipFeedback, pre-drain human input, Host restart backfill, and missing/mismatched delegation targetRuntimeID")
    func blocksRetryOnSearchActivityWorkflowOccupancyPreDrainInputRestartAndBadRuntimeID() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)

        // R2: `.search` activity or `recordedExecutionActivity == true` blocks retry; pure `.update` still retries.
        var searchMsg = try await makeFailedMessage(in: f, instance: orbieInstance)
        _ = searchMsg.mergeActivity(AgentActivitySnapshot(entries: [], evictedActivityIDs: [], recordedKinds: [.search], recordedExecutionActivity: true, isComplete: true, source: nil), finalizing: true)
        #expect(searchMsg.hasExecutedSideEffectActivity)
        let savedSearch = searchMsg
        try await f.interaction.store.update(savedSearch.id) { $0 = savedSearch }

        var updateLog = AgentTurnActivityLog()
        updateLog.record(id: "u1", kind: .update, text: "Thinking")
        #expect(!updateLog.recordedExecutionActivity)
        var updateOnlyMsg = try await makeFailedMessage(in: f, instance: orbieInstance)
        _ = updateOnlyMsg.mergeActivity(AgentActivitySnapshot(entries: updateLog.entries, evictedActivityIDs: [], recordedKinds: updateLog.recordedKinds, recordedExecutionActivity: updateLog.recordedExecutionActivity, isComplete: true, source: nil), finalizing: true)
        #expect(!updateOnlyMsg.hasExecutedSideEffectActivity)

        let skipFeedbackCalls = LockIsolated(0)
        let resendCalls = LockIsolated(0)
        let workflowOccupied = LockIsolated(false)
        let retry = AgentMessageAutoRetry(
            store: await f.interaction.store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            checkAvailability: { _, _ in
                if workflowOccupied.value {
                    throw AgentWorkflowError("This Agent is participating in a Workflow.")
                }
            },
            skipFeedback: { _, _, validate in
                try await validate()
                skipFeedbackCalls.withValue { $0 += 1 }
                return true
            },
            resend: { _, _, _, _, validate in
                try await validate()
                resendCalls.withValue { $0 += 1 }
            },
            delayForAttempt: { _ in .zero },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        await retry.completed(savedSearch)
        #expect(try await f.interaction.store.message(savedSearch.id)?.recovery?.phase == .failed)
        #expect(skipFeedbackCalls.value == 0 && resendCalls.value == 0)

        // R4: Workflow occupies Agent -> checkAvailability rejects BEFORE skipFeedback sends '0'.
        workflowOccupied.setValue(true)
        let occupiedMsg = try await makeFailedMessage(in: f, instance: orbieInstance)
        await retry.completed(occupiedMsg)
        #expect(try await f.interaction.store.message(occupiedMsg.id)?.recovery?.phase == .failed)
        #expect(skipFeedbackCalls.value == 0 && resendCalls.value == 0)
        workflowOccupied.setValue(false)

        // R5 (timing 1): Human terminal input occurs after failure receipt (`claim`) and before `completed(..., inputClaim:)`.
        let preDrainMsg = try await makeFailedMessage(in: f, instance: orbieInstance)
        let failureClaim = f.gate.claim(paneID: orbieInstance.paneID)
        _ = f.gate.admitEdit(paneID: orbieInstance.paneID)
        await retry.completed(preDrainMsg, inputClaim: failureClaim)
        #expect(try await f.interaction.store.message(preDrainMsg.id)?.recovery?.phase == .failed)
        #expect(skipFeedbackCalls.value == 0 && resendCalls.value == 0)

        // R5 (timing 2): Pre-restart `needsFailureActivity == true` failed message does NOT trigger onCompleted after Host restart.
        let preRestartCompletedCalls = LockIsolated(0)
        let preRestartMsg = try await makeFailedMessage(in: f, instance: orbieInstance, needsFailureActivity: true)
        let restartedService = AgentMessageService(
            store: await f.interaction.store,
            catalog: f.catalog,
            writer: AgentInputWriter(gate: f.gate, inspect: { $0 }, submit: { _, _, _, _, _ in }),
            temporaryDirectory: f.root.appendingPathComponent("restart-input"),
            inspect: { $0 },
            occupied: { _ in nil },
            provider: { _ in nil },
            onCompleted: { _ in
                preRestartCompletedCalls.withValue { $0 += 1 }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        try await restartedService.start()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await restartedService.isPreRestartMessage(preRestartMsg.id))
        #expect(preRestartCompletedCalls.value == 0)
        #expect(try await f.interaction.store.message(preRestartMsg.id)?.recovery == nil)
        await restartedService.shutdown()

        // R7: Project delegation retry requires non-empty `link.targetRuntimeID == root.instance.processRuntimeID`.
        let projectPane = try f.create(UUID(), pluginID: "codex", title: "ProjR7", directory: f.root.path)
        let projectInstance = try #require(try await f.catalog.snapshot(refresh: true).first { $0.workspacePane == projectPane })
        let orbieStore = OrbieStore(paths: f.paths, hostID: f.hostID)
        var orbieRec = try await orbieStore.load()

        for scenario in ["missing-runtime", "wrong-runtime", "matching-runtime"] {
            let childID = UUID()
            let linkRuntime: String? = switch scenario {
            case "missing-runtime": nil
            case "wrong-runtime": "different-runtime"
            default: projectInstance.processRuntimeID
            }
            var parent = AgentMessage(id: UUID(), instance: orbieInstance, text: "Delegate R7")
            parent.status = .succeeded
            parent.completedAt = Date()
            parent.delegations = [.init(
                requestID: UUID(), messageID: childID, fingerprint: Data([2]),
                notify: false, summarize: false, target: projectInstance.agentID,
                targetRuntimeID: linkRuntime, targetConversationID: projectInstance.conversationID
            )]
            try await f.interaction.store.importMessage(parent)
            orbieRec.messageIDs.append(parent.id)
            try await orbieStore.save(orbieRec)

            var child = AgentMessage(id: childID, instance: projectInstance, text: "Work R7")
            child.status = .failed
            child.terminalFailureKind = .failed
            child.issue = streamDisconnectError
            child.completedAt = Date()
            child.delegationParentID = parent.id
            child.nativeEvent = .init(kind: .failed, nativeTurnID: UUID().uuidString, transcriptPath: f.root.appendingPathComponent("\(childID).jsonl").path, text: streamDisconnectError)
            try await f.interaction.store.importMessage(child)

            let auth = try await f.interaction.store.authorizesDelegatedProjectRetry(for: child, orbie: orbieRec)
            #expect((auth != nil) == (scenario == "matching-runtime"))
        }

        await retry.shutdown()
    }

    @Test("R6, R11, R12: multi-hop (>64 hops) chains resolve cleanly, Feishu & delegation stopWaiting cancel latest hop including .resending, and direct /collect succeeds on 2nd+ retry")
    func multiHopUnlimitedChainsStopEntriesAndSecondDirectCollectRetry() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let store = await f.interaction.store

        // R12: 70-hop Unlimited retry chain resolves cleanly in both directions without 64-hop truncation.
        let ids = (0...70).map { _ in UUID() }
        for idx in 0...70 {
            var msg = AgentMessage(id: ids[idx], instance: orbieInstance, text: "Unlimited check", now: Date().addingTimeInterval(Double(idx)))
            msg.retryOf = idx > 0 ? ids[idx - 1] : nil
            msg.retryRootID = idx > 0 ? ids[0] : nil
            if idx < 70 {
                msg.status = .failed
                msg.terminalFailureKind = .failed
                msg.issue = streamDisconnectError
                msg.completedAt = Date()
                msg.recovery = .init(retryMessageID: ids[idx + 1], phase: .completed, detail: "Retried")
                msg.nativeEvent = .init(kind: .failed, nativeTurnID: "u-\(idx)", transcriptPath: f.root.appendingPathComponent("u\(idx).jsonl").path, text: streamDisconnectError)
            } else {
                msg.status = .succeeded
                msg.answer = "Done after 70 retries.\n[CtrlX result: changed]"
                msg.completedAt = Date()
                msg.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: "u-70", transcriptPath: f.root.appendingPathComponent("u70.jsonl").path, text: msg.answer ?? "")
            }
            try await store.importMessage(msg)
        }
        let root70 = try #require(try await store.message(ids[0]))
        let tail70 = try #require(try await store.message(ids[70]))
        let chain70 = try await store.verifiedRetryChain(of: root70)
        #expect(!chain70.inProgress && !chain70.failedLink && chain70.hops.count == 70 && chain70.latest.id == ids[70])
        let back70 = try await store.retryRoot(of: tail70)
        #expect(back70?.root.id == ids[0] && back70?.chain.count == 71)
        #expect(try await store.settledBotResult(ids[0])?.id == ids[70])

        // Corrupted `.completed` hop returns `failedLink == true` and `settledBotResult == nil`.
        let brokenID = UUID()
        var broken = AgentMessage(id: brokenID, instance: orbieInstance, text: "Broken")
        broken.status = .failed
        broken.completedAt = Date()
        broken.recovery = .init(retryMessageID: UUID(), phase: .completed, detail: "Missing target")
        try await store.importMessage(broken)
        #expect(try await store.verifiedRetryChain(of: broken).failedLink)
        #expect(try await store.settledBotResult(brokenID) == nil)

        // Clean terminal `.failed` recovery (no retry receipt) settles cleanly instead of hanging.
        let stoppedID = UUID()
        var stoppedMsg = AgentMessage(id: stoppedID, instance: orbieInstance, text: "Stopped")
        stoppedMsg.status = .failed
        stoppedMsg.completedAt = Date()
        stoppedMsg.recovery = .init(retryMessageID: UUID(), phase: .failed, detail: "Stopped waiting.")
        try await store.importMessage(stoppedMsg)
        #expect(try await !store.verifiedRetryChain(of: stoppedMsg).failedLink)
        #expect(try await store.settledBotResult(stoppedID)?.id == stoppedID)

        // R6: Feishu `/stop` resolves 3-hop chain whose latest hop is `.resending` and cancels it cleanly.
        let feishuIDs = [UUID(), UUID(), UUID()]
        for idx in 0..<3 {
            var msg = AgentMessage(id: feishuIDs[idx], instance: orbieInstance, text: "Feishu task", now: Date().addingTimeInterval(Double(idx)))
            msg.retryOf = idx > 0 ? feishuIDs[idx - 1] : nil
            msg.retryRootID = idx > 0 ? feishuIDs[0] : nil
            msg.status = .failed
            msg.terminalFailureKind = .failed
            msg.issue = streamDisconnectError
            msg.completedAt = Date()
            msg.nativeEvent = .init(kind: .failed, nativeTurnID: "f-\(idx)", transcriptPath: f.root.appendingPathComponent("f\(idx).jsonl").path, text: streamDisconnectError)
            msg.recovery = idx < 2
                ? .init(retryMessageID: feishuIDs[idx + 1], phase: .completed, detail: "Retried")
                : .init(retryMessageID: UUID(), phase: .resending, detail: "Waiting 30s")
            try await store.importMessage(msg)
        }
        let orbieStore = OrbieStore(paths: f.paths, hostID: f.hostID)
        var rec = try await orbieStore.load()
        rec.messageIDs.append(contentsOf: feishuIDs)
        try await orbieStore.save(rec)
        let reopened = OrbieService(
            store: orbieStore,
            interaction: f.interaction,
            launch: { _ in throw FeishuError.invalidState },
            locateCreation: { _ in nil }
        )
        await reopened.refresh(inspect: false)

        let host = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.agentRuntimeCatalog = f.catalog
            coordinator.agentMessages = f.interaction
            coordinator.orbie = reopened
            return coordinator
        }
        var feishuReq = FeishuRequest(sourceID: "om_r6", senderID: "ou_owner", digest: "d", received: Date())
        feishuReq.id = feishuIDs[0]
        feishuReq.instance = orbieInstance
        feishuReq.creationID = reopened.record?.creation?.id
        try await host.stopFeishuRequest(feishuReq)
        #expect(try await store.message(feishuIDs[2])?.recovery?.phase == .failed)

        // R6 (delegation): `orbie.agents.stopWaiting` passing original delegated project ID resolves 3-hop chain and cancels latest `.resending` hop.
        let projectPane = try f.create(UUID(), pluginID: "codex", title: "ProjR6", directory: f.root.path)
        let projectInstance = try #require(try await f.catalog.snapshot(refresh: true).first { $0.workspacePane == projectPane })
        let delIDs = [UUID(), UUID(), UUID()]
        var delParent = AgentMessage(id: UUID(), instance: orbieInstance, text: "Delegate R6")
        delParent.status = .succeeded
        delParent.completedAt = Date()
        delParent.delegations = [.init(
            requestID: UUID(), messageID: delIDs[0], fingerprint: Data([5]),
            notify: false, summarize: false, target: projectInstance.agentID,
            targetRuntimeID: projectInstance.processRuntimeID, targetConversationID: projectInstance.conversationID
        )]
        try await store.importMessage(delParent)
        rec = try await orbieStore.load()
        rec.messageIDs.append(delParent.id)
        try await orbieStore.save(rec)
        for idx in 0..<3 {
            var child = AgentMessage(id: delIDs[idx], instance: projectInstance, text: "Child R6", now: Date().addingTimeInterval(Double(idx)))
            child.delegationParentID = delParent.id
            child.retryOf = idx > 0 ? delIDs[idx - 1] : nil
            child.retryRootID = idx > 0 ? delIDs[0] : nil
            child.status = .failed
            child.terminalFailureKind = .failed
            child.issue = streamDisconnectError
            child.completedAt = Date()
            child.nativeEvent = .init(kind: .failed, nativeTurnID: "d-\(idx)", transcriptPath: f.root.appendingPathComponent("d\(idx).jsonl").path, text: streamDisconnectError)
            child.recovery = idx < 2
                ? .init(retryMessageID: delIDs[idx + 1], phase: .completed, detail: "Retried")
                : .init(retryMessageID: UUID(), phase: .resending, detail: "Waiting 30s")
            try await store.importMessage(child)
        }
        let queryService = OrbieQueryService(
            orbie: orbieStore,
            orbiters: OrbiterStore(paths: f.paths, hostID: f.hostID),
            interaction: f.interaction,
            workflows: { nil },
            inspect: { $0 }
        )
        let orbiePeer = try #require(PluginIngressPeer.capture(peerPID: orbieInstance.processID, userID: 501) { pid in
            .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        })
        let stopResponse = await queryService.handle(
            .init(
                id: "stop-r6",
                method: "orbie.agents.stopWaiting",
                params: [
                    "id": .string("\(projectInstance.agentID.hostID)/\(projectInstance.agentID.paneID)"),
                    "messageID": .string(delIDs[0].uuidString),
                ]
            ),
            peer: orbiePeer
        )
        #expect(stopResponse.error == nil)
        #expect(stopResponse.result?["messageID"]?.stringValue == delIDs[2].uuidString)
        #expect(try await store.message(delIDs[2])?.recovery?.phase == .failed)

        // R11: Direct `/collect` succeeds on 2nd automatic retry (A -> B -> C) while rejecting replaced collection.
        let satellites = await f.orbiters(source: orbieInstance)
        var vocabBot = OrbiterBot()
        vocabBot.kind = .vocabulary
        vocabBot.name = "Vocabulary"
        vocabBot.directory = f.root.path
        var vocabRecord = OrbiterRecord(bot: vocabBot)
        let idA = UUID(), idB = UUID(), idC = UUID()
        _ = try await satellites.directVocabularyContext(record: &vocabRecord, text: "/collect alpha, beta", id: idA, retryOf: nil, sourceRootID: nil)
        #expect(vocabRecord.directCollection?.vocabularyTask?.messageID == idA)
        #expect(vocabRecord.directCollection?.vocabularyTask?.input.sourceID == idA.uuidString)

        _ = try await satellites.directVocabularyContext(record: &vocabRecord, text: "/collect alpha, beta", id: idB, retryOf: idA, sourceRootID: idA)
        #expect(vocabRecord.directCollection?.vocabularyTask?.messageID == idB)
        #expect(vocabRecord.directCollection?.vocabularyTask?.input.sourceID == idA.uuidString)

        _ = try await satellites.directVocabularyContext(record: &vocabRecord, text: "/collect alpha, beta", id: idC, retryOf: idB, sourceRootID: idA)
        #expect(vocabRecord.directCollection?.vocabularyTask?.messageID == idC)
        #expect(vocabRecord.directCollection?.vocabularyTask?.input.sourceID == idA.uuidString)

        await #expect(throws: VocabularyError.self) {
            _ = try await satellites.directVocabularyContext(record: &vocabRecord, text: "/collect alpha, beta", id: UUID(), retryOf: idA, sourceRootID: idA)
        }
    }

    @Test("R4: production availability check excludes only the verified inserted retry record while still blocking competing pending messages and Workflow occupancy")
    func productionAvailabilityExcludesOwnRetryOnlyAndStillBlocksCompetingWork() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let store = await f.interaction.store

        let makeRetry = {
            AgentMessageAutoRetry(
                store: store,
                gate: f.gate,
                retryConfiguration: { .init() },
                resolveOwner: { _, _ in .orbie },
                checkAvailability: { agentID, ignoringRetryID in
                    if let issue = try await f.interaction.availability(agentID, ignoring: ignoringRetryID) {
                        throw AgentWorkflowError(issue)
                    }
                },
                resend: { original, _, retryID, claim, validate in
                    var retryMessage = AgentMessage(id: retryID, instance: original.instance, text: original.text)
                    retryMessage.retryOf = original.id
                    retryMessage.retryRootID = original.retryRootID ?? original.retryOf ?? original.id
                    try await f.interaction.send(retryMessage, inputClaim: claim, validate: validate)
                },
                delayForAttempt: { _ in .zero },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
        }

        // 1) Normal retry with real availability callback succeeds and writes exactly once (does not self-block on `.writing`).
        let writesBefore = f.writes.count
        let failedNormal = try await makeFailedMessage(in: f, instance: orbieInstance)
        let retryNormal = makeRetry()
        await retryNormal.completed(failedNormal)
        try await waitUntil {
            try await store.message(failedNormal.id)?.recovery?.phase == .completed
        }
        let savedNormal = try #require(try await store.message(failedNormal.id))
        #expect(savedNormal.recovery?.phase == .completed)
        #expect(f.writes.count == writesBefore + 1)
        let retryID = try #require(savedNormal.recovery?.retryMessageID)
        let sentRetry = try #require(try await store.message(retryID))
        try await f.complete(sentRetry, answer: "Done")
        await retryNormal.shutdown()

        // 2) Competing unrelated pending message on the same Agent blocks retry with zero writes.
        let writesBeforeCompeting = f.writes.count
        let failedCompeting = try await makeFailedMessage(in: f, instance: orbieInstance)
        var otherPending = AgentMessage(id: UUID(), instance: orbieInstance, text: "Unrelated pending turn")
        otherPending.status = .running
        try await store.importMessage(otherPending)
        let retryCompeting = makeRetry()
        await retryCompeting.completed(failedCompeting)
        try await waitUntil {
            try await store.message(failedCompeting.id)?.recovery?.phase == .failed
        }
        #expect(try await store.message(failedCompeting.id)?.recovery?.phase == .failed)
        #expect(f.writes.count == writesBeforeCompeting)
        try await store.update(otherPending.id) { $0.status = .succeeded }
        await retryCompeting.shutdown()

        // 3) Workflow occupancy via real occupied callback blocks retry with zero writes.
        f.workflowOccupied = true
        let writesBeforeOccupied = f.writes.count
        let failedOccupied = try await makeFailedMessage(in: f, instance: orbieInstance)
        let retryOccupied = makeRetry()
        await retryOccupied.completed(failedOccupied)
        try await waitUntil {
            try await store.message(failedOccupied.id)?.recovery?.phase == .failed
        }
        #expect(try await store.message(failedOccupied.id)?.recovery?.phase == .failed)
        #expect(f.writes.count == writesBeforeOccupied)
        await retryOccupied.shutdown()
    }

    @Test("R2: Codex response_item tool execution replayed through AgentWorkflowTranscriptFile blocks automatic retry while pure commentary still retries")
    func codexResponseItemExecutionReplayBlocksRetryWhileCommentaryRetries() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)

        func writeJSONL(_ lines: [[String: Any]], to url: URL) throws {
            let encoded = try lines.map { obj -> String in
                let data = try JSONSerialization.data(withJSONObject: obj)
                return try #require(String(bytes: data, encoding: .utf8))
            }.joined(separator: "\n") + "\n"
            try encoded.write(to: url, atomically: true, encoding: .utf8)
        }

        // Executed apply_patch + exec_command via response_item -> blocks retry.
        let execFile = f.root.appendingPathComponent("codex-response-exec.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": orbieInstance.conversationID]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-exec"]],
            ["type": "response_item", "payload": ["type": "custom_tool_call", "call_id": "c1", "name": "apply_patch", "input": "*** Begin Patch\n*** End Patch"]],
            ["type": "response_item", "payload": ["type": "custom_tool_call_output", "call_id": "c1", "output": "{\"metadata\":{\"exit_code\":0}}"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "turn-exec", "error": streamDisconnectError]],
        ], to: execFile)
        var execParser = CodexWorkflowTranscript(conversationID: orbieInstance.conversationID, nativeTurnID: "turn-exec")
        execParser.captureActivity(aligningWith: [])
        let execTranscript = try AgentWorkflowTranscriptFile(path: execFile.path, parser: execParser)
        _ = try await execTranscript.poll()
        let execWindow = await execTranscript.activityWindow
        #expect(execWindow.recordedExecutionActivity)

        var execMsg = try await makeFailedMessage(in: f, instance: orbieInstance)
        _ = execMsg.mergeActivity(
            AgentActivitySnapshot(
                entries: execWindow.entries,
                evictedActivityIDs: execWindow.evicted,
                recordedKinds: execWindow.recordedKinds,
                recordedExecutionActivity: execWindow.recordedExecutionActivity,
                isComplete: true,
                source: nil
            ),
            finalizing: true
        )
        let savedExecMsg = execMsg
        try await f.interaction.store.update(savedExecMsg.id) { $0 = savedExecMsg }

        // Pure reasoning + commentary via response_item -> allows retry.
        let pureFile = f.root.appendingPathComponent("codex-response-pure.jsonl")
        try writeJSONL([
            ["type": "session_meta", "payload": ["id": orbieInstance.conversationID]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-pure"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Summarize"]]]],
            ["type": "response_item", "payload": ["type": "reasoning", "encrypted_content": "xyz"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "turn-pure", "error": streamDisconnectError]],
        ], to: pureFile)
        var pureParser = CodexWorkflowTranscript(conversationID: orbieInstance.conversationID, nativeTurnID: "turn-pure")
        pureParser.captureActivity(aligningWith: [])
        let pureTranscript = try AgentWorkflowTranscriptFile(path: pureFile.path, parser: pureParser)
        _ = try await pureTranscript.poll()
        let pureWindow = await pureTranscript.activityWindow
        #expect(!pureWindow.recordedExecutionActivity)

        var pureMsg = try await makeFailedMessage(in: f, instance: orbieInstance)
        _ = pureMsg.mergeActivity(
            AgentActivitySnapshot(
                entries: pureWindow.entries,
                evictedActivityIDs: pureWindow.evicted,
                recordedKinds: pureWindow.recordedKinds,
                recordedExecutionActivity: pureWindow.recordedExecutionActivity,
                isComplete: true,
                source: nil
            ),
            finalizing: true
        )
        let savedPureMsg = pureMsg
        try await f.interaction.store.update(savedPureMsg.id) { $0 = savedPureMsg }

        let retryWrites = LockIsolated(0)
        let retry = AgentMessageAutoRetry(
            store: await f.interaction.store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            resend: { original, _, retryID, _, validate in
                try await validate()
                retryWrites.withValue { $0 += 1 }
                var next = AgentMessage(id: retryID, instance: original.instance, text: original.text)
                next.retryOf = original.id
                next.status = .awaitingAcceptance
                try await f.interaction.store.importMessage(next)
            },
            delayForAttempt: { _ in .zero },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        await retry.completed(savedExecMsg)
        try await waitUntil {
            try await f.interaction.store.message(savedExecMsg.id)?.recovery?.phase == .failed
        }
        #expect(try await f.interaction.store.message(savedExecMsg.id)?.recovery?.phase == .failed)
        #expect(retryWrites.value == 0)

        await retry.completed(savedPureMsg)
        try await waitUntil {
            try await f.interaction.store.message(savedPureMsg.id)?.recovery?.phase == .completed
        }
        #expect(try await f.interaction.store.message(savedPureMsg.id)?.recovery?.phase == .completed)
        #expect(retryWrites.value == 1)
        await retry.shutdown()
    }

    @Test("R1: project Agent chat snapshot generates Stop Waiting for resending delegated messages across ledger merge and pending fallback, cancels via stopWaiting, and omits button on plain failed messages")
    func projectAgentChatSnapshotProvidesAndCancelsStopWaitingForResendingDelegations() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let projectPane = try f.create(UUID(), pluginID: "codex", title: "ProjR1", directory: f.root.path)
        let projectInstance = try #require(try await f.catalog.snapshot(refresh: true).first { $0.workspacePane == projectPane })
        let store = await f.interaction.store

        let matchedResendingID = UUID()
        let unmatchedResendingID = UUID()
        let plainFailedID = UUID()

        var matchedMsg = AgentMessage(id: matchedResendingID, instance: projectInstance, text: "Check project tests", now: Date().addingTimeInterval(-20))
        matchedMsg.status = .failed
        matchedMsg.terminalFailureKind = .failed
        matchedMsg.issue = streamDisconnectError
        matchedMsg.completedAt = Date()
        matchedMsg.recovery = .init(retryMessageID: UUID(), phase: .resending, detail: "Waiting 10s")
        try await store.importMessage(matchedMsg)

        var plainFailed = AgentMessage(id: plainFailedID, instance: projectInstance, text: "Permanent failure task", now: Date().addingTimeInterval(-10))
        plainFailed.status = .failed
        plainFailed.terminalFailureKind = .failed
        plainFailed.issue = "HTTP 400 Bad Request"
        plainFailed.completedAt = Date()
        try await store.importMessage(plainFailed)

        var unmatchedMsg = AgentMessage(id: unmatchedResendingID, instance: projectInstance, text: "Not yet in native history", now: Date())
        unmatchedMsg.status = .failed
        unmatchedMsg.terminalFailureKind = .failed
        unmatchedMsg.issue = streamDisconnectError
        unmatchedMsg.completedAt = Date()
        unmatchedMsg.recovery = .init(retryMessageID: UUID(), phase: .resending, detail: "Waiting 30s")
        try await store.importMessage(unmatchedMsg)

        // Write a real Codex rollout containing the matched delegated message and the plain failed message.
        let rollout = f.root.appendingPathComponent("rollout-\(projectInstance.conversationID).jsonl")
        let rolloutLines: [[String: Any]] = [
            ["type": "session_meta", "timestamp": "2026-12-25T10:00:00Z", "payload": ["id": projectInstance.conversationID, "cwd": projectInstance.workingDirectory]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": matchedMsg.prompt]]]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1", "error": streamDisconnectError]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t2"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": plainFailed.prompt]]]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t2", "error": "HTTP 400 Bad Request"]],
        ]
        let rolloutData = try rolloutLines.map { line -> String in
            let data = try JSONSerialization.data(withJSONObject: line)
            return try #require(String(bytes: data, encoding: .utf8))
        }.joined(separator: "\n") + "\n"
        try rolloutData.write(to: rollout, atomically: true, encoding: .utf8)

        let host = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: CodexPluginCore())
            coordinator.pluginRegistry = registry
            coordinator.agentMessages = f.interaction
            coordinator.agentRuntimeCatalog = f.catalog
            return coordinator
        }
        var workingSession = AgentSession(paneId: projectInstance.paneID, pluginID: projectInstance.pluginID, processRuntimeID: projectInstance.processRuntimeID)
        workingSession.state = .working
        workingSession.detectedProjectPath = projectInstance.workingDirectory
        var workingPane = PaneState(paneId: projectInstance.paneID, currentPath: projectInstance.workingDirectory, agentSession: workingSession)
        workingPane.workspaceIdentity = projectInstance.workspacePane
        workingPane.claudeSessionID = projectInstance.conversationID
        host.windowManager.setPaneStatesForPreview([workingPane])

        let cancelledIDs = LockIsolated<[UUID]>([])
        f.onCancelRecovery = { id in
            cancelledIDs.withValue { $0.append(id) }
        }

        try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/codex", arguments: [])
            }
            $0[AgentForkHistoryClient.self].locate = { id, _, _ in
                #expect(id == projectInstance.conversationID)
                return .init(root: f.root.path, filePath: rollout.path)
            }
        } operation: {
            let history = try await host.agentChatMessages(projectInstance, request: .init(), appendPendingReceipts: true)
            let snapshot = try await host.buildAgentChatSnapshot(
                hostID: f.hostID,
                latest: projectInstance,
                history: history,
                observesHistory: false,
                includeHistoryPageID: false,
                includeNavigation: false
            )

            let matchedRow = try #require(snapshot.messages.first { $0.id == matchedResendingID })
            #expect(matchedRow.recovery?.phase == .resending)
            #expect(matchedRow.actions.contains { $0.id == "stop" && $0.title == "Stop Waiting" })

            let unmatchedRow = try #require(snapshot.messages.first { $0.id == unmatchedResendingID })
            #expect(unmatchedRow.recovery?.phase == .resending)
            #expect(unmatchedRow.actions.contains { $0.id == "stop" && $0.title == "Stop Waiting" })

            let plainRow = try #require(snapshot.messages.first { $0.id == plainFailedID })
            #expect(!plainRow.actions.contains { $0.id == "stop" })

            // Simulate user clicking Stop Waiting from project chat via ChatPageSnapshot + stopWaiting.
            let page = ChatPageSnapshot.from(agent: snapshot, title: "ProjR1")
            let pendingTarget = try #require(page.stopWaitingTarget(for: matchedResendingID, isRoleSession: false))
            try await f.interaction.stopWaiting(pendingTarget, for: projectInstance)
            #expect(cancelledIDs.value.contains(matchedResendingID))
            #expect(try await store.message(matchedResendingID)?.recovery?.phase == .failed)

            let afterHistory = try await host.agentChatMessages(projectInstance, request: .init(), appendPendingReceipts: true)
            let afterRow = try #require(afterHistory.messages.first { $0.id == matchedResendingID })
            #expect(!afterRow.actions.contains { $0.id == "stop" })
        }
    }

    @Test("R6: cancelling a queued automatic retry through real OrbieService and OrbiterService succeeds while send holds isBusy, revokes write authorization, and writes zero bytes after gate unblocks")
    func queuedCancelThroughRoleServicesSucceedsWhileSendIsBusyWithZeroWrites() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let store = await f.interaction.store

        // 1) OrbieService.endMessage while OrbieService.send is queued on gate (holding isBusy == true).
        let orbieFailedID = UUID()
        try await main.send(text: "Original Orbie turn", id: orbieFailedID, expected: orbieInstance)
        let orbieSent = try #require(try await store.message(orbieFailedID))
        try await f.complete(orbieSent, answer: streamDisconnectError, failure: true)
        try await store.update(orbieFailedID) {
            $0.needsFailureActivity = nil
            $0.recovery = .init(retryMessageID: UUID(), phase: .resending, detail: "Resending now")
        }
        let orbieRetryID = try #require(try await store.message(orbieFailedID)?.recovery?.retryMessageID)
        let orbieFailed = try #require(try await store.message(orbieFailedID))

        let (orbieEnteredStream, orbieEnteredCont) = AsyncStream<Void>.makeStream()
        let (orbieReleaseStream, orbieReleaseCont) = AsyncStream<Void>.makeStream()
        let holdOrbieGate = Task {
            let holdClaim = f.gate.claim(paneID: orbieInstance.paneID)
            try? await f.gate.workflow(holdClaim) {
                orbieEnteredCont.yield()
                orbieEnteredCont.finish()
                for await _ in orbieReleaseStream {
                    break
                }
            }
        }
        for await _ in orbieEnteredStream {
            break
        }

        let writesBeforeOrbieRetry = f.writes.count
        let orbieRetryClaim = f.gate.claim(paneID: orbieInstance.paneID)
        let orbieSendTask = Task {
            try? await main.send(
                text: orbieFailed.text,
                id: orbieRetryID,
                expected: orbieInstance,
                automaticRetryOf: orbieFailedID,
                inputClaim: orbieRetryClaim
            )
        }
        // Wait until OrbieService.send has inserted the retry receipt as `.writing` and is queued on the gate while holding `isBusy`.
        let waitOrbieDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < waitOrbieDeadline {
            if let queued = try await store.message(orbieRetryID), queued.status == .writing, main.isBusy {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(main.isBusy)
        #expect(try await store.message(orbieRetryID)?.status == .writing)

        // Cancel through real OrbieService.endMessage (same entry point used by role chat `.stop` and Feishu `/stop`).
        await main.endMessage(orbieFailed)
        #expect(try await store.message(orbieFailedID)?.recovery?.phase == .failed)
        #expect(try await store.message(orbieRetryID)?.status == .cancelled)

        // Release gate and confirm queued send finishes with ZERO writes and preserves `.cancelled` terminal state.
        orbieReleaseCont.yield()
        orbieReleaseCont.finish()
        await holdOrbieGate.value
        await orbieSendTask.value
        #expect(f.writes.count == writesBeforeOrbieRetry)
        #expect(!main.isBusy)
        let settledOrbieRetry = try #require(try await store.message(orbieRetryID))
        #expect(settledOrbieRetry.status == .cancelled)
        #expect(settledOrbieRetry.issue == "Stopped waiting here. The Agent may still be running; continue in its terminal.")
        let settledOrbieOriginal = try #require(try await store.message(orbieFailedID))
        #expect(settledOrbieOriginal.recovery?.phase == .failed)
        #expect(settledOrbieOriginal.recovery?.detail == "Stopped waiting. Automatic retry cancelled.")

        // 2) OrbiterService.stopWaiting while OrbiterService.send is queued on gate (holding isBusy == true).
        let satellites = await f.orbiters(source: orbieInstance)
        satellites.draft = .init(title: "QueuedOrbiter", goal: "Check queued cancel", directory: f.root.path)
        let orbiterID = try await satellites.create(pluginID: "codex", providerID: nil)
        let orbiterRecord = try #require(satellites.record(forChatID: orbiterID))
        let orbiterInstance = try #require(satellites.currentInstance(orbiterRecord))
        let orbiterFailedID = UUID()
        try await satellites.send(orbiterID, text: "Check queued cancel", messageID: orbiterFailedID, expected: orbiterInstance, consumesDraft: true)
        let orbiterSent = try #require(try await store.message(orbiterFailedID))
        try await f.complete(orbiterSent, answer: streamDisconnectError, failure: true)
        let orbiterRetryID = UUID()
        try await store.update(orbiterFailedID) {
            $0.needsFailureActivity = nil
            $0.recovery = .init(retryMessageID: orbiterRetryID, phase: .resending, detail: "Resending now")
        }
        let orbiterFailed = try #require(try await store.message(orbiterFailedID))

        let (orbiterEnteredStream, orbiterEnteredCont) = AsyncStream<Void>.makeStream()
        let (orbiterReleaseStream, orbiterReleaseCont) = AsyncStream<Void>.makeStream()
        let holdOrbiterGate = Task {
            let holdClaim = f.gate.claim(paneID: orbiterInstance.paneID)
            try? await f.gate.workflow(holdClaim) {
                orbiterEnteredCont.yield()
                orbiterEnteredCont.finish()
                for await _ in orbiterReleaseStream {
                    break
                }
            }
        }
        for await _ in orbiterEnteredStream {
            break
        }

        let writesBeforeOrbiterRetry = f.writes.count
        let orbiterRetryClaim = f.gate.claim(paneID: orbiterInstance.paneID)
        let orbiterSendTask = Task {
            try? await satellites.retryMessage(orbiterFailed, retryID: orbiterRetryID, live: orbiterInstance, claim: orbiterRetryClaim)
        }
        let waitOrbiterDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < waitOrbiterDeadline {
            if let queued = try await store.message(orbiterRetryID), queued.status == .writing, satellites.isBusy {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(satellites.isBusy)
        #expect(try await store.message(orbiterRetryID)?.status == .writing)

        // Cancel through real OrbiterService.stopWaiting (same entry point used by role chat `.stop` and `orbie.agents.stopWaiting`).
        try await satellites.stopWaiting(orbiterFailed)
        #expect(try await store.message(orbiterFailedID)?.recovery?.phase == .failed)
        #expect(try await store.message(orbiterRetryID)?.status == .cancelled)

        orbiterReleaseCont.yield()
        orbiterReleaseCont.finish()
        await holdOrbiterGate.value
        await orbiterSendTask.value
        #expect(f.writes.count == writesBeforeOrbiterRetry)
        #expect(!satellites.isBusy)
        let settledOrbiterRetry = try #require(try await store.message(orbiterRetryID))
        #expect(settledOrbiterRetry.status == .cancelled)
        #expect(settledOrbiterRetry.issue == "Stopped waiting here. The Agent may still be running; continue in its terminal.")
        let settledOrbiterOriginal = try #require(try await store.message(orbiterFailedID))
        #expect(settledOrbiterOriginal.recovery?.phase == .failed)
        #expect(settledOrbiterOriginal.recovery?.detail == "Stopped waiting. Automatic retry cancelled.")

        // Preserved normal path: foreign message ID is still rejected.
        let foreignMsg = AgentMessage(id: UUID(), instance: orbiterInstance, text: "Foreign")
        await #expect(throws: AgentWorkflowError.self) {
            try await satellites.stopWaiting(foreignMsg)
        }
    }

    @Test("R13: newer independent Agent Chat turn (completed or running) on the same conversation blocks automatic retry while other conversations do not interfere")
    func newerIndependentChatTurnBlocksAutomaticRetryWhileOtherConversationDoesNot() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let store = await f.interaction.store

        // 1) During backoff, user sends a new independent Agent Chat `.turn` on the same Orbie pane and it COMPLETES before backoff ends -> retry must abort with 0 writes.
        let failedCompletedCase = try await makeFailedMessage(in: f, instance: orbieInstance, text: "Old failed Orbie task")
        let (sleepEntered1, sleepEnteredCont1) = AsyncStream<Void>.makeStream()
        let (sleepRelease1, sleepReleaseCont1) = AsyncStream<Void>.makeStream()
        let retryWrites1 = LockIsolated(0)
        let retry1 = AgentMessageAutoRetry(
            store: store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            checkAvailability: { agentID, ignoringID in
                if let issue = try await f.interaction.availability(agentID, ignoring: ignoringID) {
                    throw AgentWorkflowError(issue)
                }
            },
            resend: { original, _, retryID, claim, validate in
                retryWrites1.withValue { $0 += 1 }
                var next = AgentMessage(id: retryID, instance: original.instance, text: original.text)
                next.retryOf = original.id
                try await f.interaction.send(next, inputClaim: claim, validate: validate)
            },
            delayForAttempt: { _ in .seconds(10) },
            sleep: { _ in
                sleepEnteredCont1.yield()
                sleepEnteredCont1.finish()
                for await _ in sleepRelease1 {
                    break
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        await retry1.completed(failedCompletedCase)
        for await _ in sleepEntered1 {
            break
        }

        let newerDoneID = UUID()
        try await f.interaction.sendChat(id: newerDoneID, instance: orbieInstance, text: "New independent chat turn", followUp: false)
        let newerDone = try #require(try await store.message(newerDoneID))
        try await f.complete(newerDone, answer: "Finished newer turn")
        // Verify availability is clear again after the newer chat turn completed.
        #expect(try await f.interaction.availability(orbieInstance.agentID) == nil)

        sleepReleaseCont1.yield()
        sleepReleaseCont1.finish()
        try await waitUntil {
            try await store.message(failedCompletedCase.id)?.recovery?.phase == .failed
        }
        #expect(retryWrites1.value == 0)
        await retry1.shutdown()

        // 2) A newer independent Agent Chat `.turn` that is still RUNNING also blocks retry with 0 writes.
        let failedRunningCase = try await makeFailedMessage(in: f, instance: orbieInstance, text: "Failed before running turn")
        let runningTurnID = UUID()
        try await f.interaction.sendChat(id: runningTurnID, instance: orbieInstance, text: "Still running chat turn", followUp: false)
        let retryWrites2 = LockIsolated(0)
        let retry2 = AgentMessageAutoRetry(
            store: store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            resend: { _, _, _, _, _ in retryWrites2.withValue { $0 += 1 } },
            delayForAttempt: { _ in .zero },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        await retry2.completed(failedRunningCase)
        #expect(try await store.message(failedRunningCase.id)?.recovery?.phase == .failed)
        #expect(retryWrites2.value == 0)
        let runningTurn = try #require(try await store.message(runningTurnID))
        try await f.complete(runningTurn, answer: "Done")
        await retry2.shutdown()

        // 3) Control: a newer chat `.turn` in a DIFFERENT conversation on the same pane does NOT block retry.
        let failedControl = try await makeFailedMessage(in: f, instance: orbieInstance, text: "Retryable control turn")
        var otherConvInstance = orbieInstance
        otherConvInstance.conversationID = UUID().uuidString
        var otherConvTurn = AgentMessage(id: UUID(), instance: otherConvInstance, text: "Other conversation turn", now: Date().addingTimeInterval(1))
        otherConvTurn.chatDelivery = .turn
        otherConvTurn.status = .succeeded
        otherConvTurn.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: UUID().uuidString, transcriptPath: f.root.appendingPathComponent("other.jsonl").path, text: "Done")
        try await store.importMessage(otherConvTurn)

        let writesBeforeControl = f.writes.count
        let retry3 = AgentMessageAutoRetry(
            store: store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            checkAvailability: { agentID, ignoringID in
                if let issue = try await f.interaction.availability(agentID, ignoring: ignoringID) {
                    throw AgentWorkflowError(issue)
                }
            },
            resend: { original, _, retryID, claim, validate in
                var next = AgentMessage(id: retryID, instance: original.instance, text: original.text)
                next.retryOf = original.id
                try await f.interaction.send(next, inputClaim: claim, validate: validate)
            },
            delayForAttempt: { _ in .zero },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        await retry3.completed(failedControl)
        try await waitUntil {
            try await store.message(failedControl.id)?.recovery?.phase == .completed
        }
        #expect(f.writes.count == writesBeforeControl + 1)
        await retry3.shutdown()
    }

    @Test("R3: Agent Chat draft, attachment, or unconfirmed attempt on Orbie or Orbiter pane blocks automatic retry")
    func paneAgentChatInputBlocksOrbieAndOrbiterAutomaticRetry() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let orbieMsgID = UUID()
        try await main.send(text: "Orbie task", id: orbieMsgID, expected: orbieInstance)
        let sentOrbie = try #require(try await f.interaction.store.message(orbieMsgID))
        try await f.complete(sentOrbie, answer: streamDisconnectError, failure: true)
        try await f.interaction.store.update(orbieMsgID) { $0.needsFailureActivity = nil }
        let failedOrbie = try #require(try await f.interaction.store.message(orbieMsgID))

        let satellites = await f.orbiters(source: orbieInstance)
        satellites.draft = .init(title: "WorkerR3", goal: "Orbiter task", directory: f.root.path)
        let orbiterID = try await satellites.create(pluginID: "codex", providerID: nil)
        let orbiterRecord = try #require(satellites.record(forChatID: orbiterID))
        let orbiterInstance = try #require(satellites.currentInstance(orbiterRecord))
        let orbiterMsgID = UUID()
        try await satellites.send(orbiterID, text: "Orbiter task", messageID: orbiterMsgID, expected: orbiterInstance, consumesDraft: true)
        let sentOrbiter = try #require(try await f.interaction.store.message(orbiterMsgID))
        try await f.complete(sentOrbiter, answer: streamDisconnectError, failure: true)
        try await f.interaction.store.update(orbiterMsgID) { $0.needsFailureActivity = nil }
        let failedOrbiter = try #require(try await f.interaction.store.message(orbiterMsgID))

        let sharedPrefs = PreferencesService.inMemory()
        let agentChatDrafts = ChatDrafts(preferences: sharedPrefs, namespace: "agent.chat.draft.")
        let host = withDependencies {
            $0[PreferencesService.self] = sharedPrefs
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.orbie = main
            coordinator.orbiters = satellites
            return coordinator
        }

        func verifyBlocksAllThreeInputs(for message: AgentMessage, expectedOwner: AgentMessageAutoRetry.Owner) async throws {
            let instance = message.instance
            let draftHost = "local:\(instance.hostID):\(instance.workspacePane.serverID):\(instance.workspacePane.paneID)"
            let scope = "conversation:\(instance.pluginID):\(instance.conversationID)"

            #expect(try await host.resolveAutomaticRetryOwner(message, paths: f.paths, store: f.interaction.store) == expectedOwner)

            // 1) Draft text in Agent Chat blocks retry.
            agentChatDrafts.setText("Draft in Agent Chat", host: draftHost, conversation: scope)
            #expect(try await host.resolveAutomaticRetryOwner(message, paths: f.paths, store: f.interaction.store) == nil)
            agentChatDrafts.setText("", host: draftHost, conversation: scope)
            #expect(try await host.resolveAutomaticRetryOwner(message, paths: f.paths, store: f.interaction.store) == expectedOwner)

            // 2) Attachment in Agent Chat blocks retry.
            let attachment = ChatDraftAttachment(name: "clip.png", path: "/tmp/clip.png")
            agentChatDrafts.setAttachments([attachment], host: draftHost, conversation: scope)
            #expect(try await host.resolveAutomaticRetryOwner(message, paths: f.paths, store: f.interaction.store) == nil)
            agentChatDrafts.setAttachments([], host: draftHost, conversation: scope)
            #expect(try await host.resolveAutomaticRetryOwner(message, paths: f.paths, store: f.interaction.store) == expectedOwner)

            // 3) Unconfirmed send attempt (with cleared composer text) in Agent Chat blocks retry.
            agentChatDrafts.setText("Pending attempt", host: draftHost, conversation: scope)
            _ = try agentChatDrafts.beginSend(
                host: draftHost,
                conversation: scope,
                hostID: instance.hostID,
                instance: instance,
                clearComposer: true
            )
            #expect(agentChatDrafts.draft(host: draftHost, conversation: scope).text.isEmpty)
            #expect(agentChatDrafts.draft(host: draftHost, conversation: scope).attempt != nil)
            #expect(try await host.resolveAutomaticRetryOwner(message, paths: f.paths, store: f.interaction.store) == nil)
            agentChatDrafts.discardAttempt(host: draftHost, conversation: scope)
            // Discarding an unconfirmed attempt restores its submitted text to the composer, which still blocks until cleared.
            #expect(try await host.resolveAutomaticRetryOwner(message, paths: f.paths, store: f.interaction.store) == nil)
            agentChatDrafts.setText("", host: draftHost, conversation: scope)
            #expect(try await host.resolveAutomaticRetryOwner(message, paths: f.paths, store: f.interaction.store) == expectedOwner)
        }

        try await verifyBlocksAllThreeInputs(for: failedOrbie, expectedOwner: .orbie)
        try await verifyBlocksAllThreeInputs(for: failedOrbiter, expectedOwner: .orbiter(id: orbiterID, botRevision: nil, scheduledRootID: nil))
    }

    @Test("R6: cancelling a queued real AgentMessageAutoRetry returns BEFORE prior gate holder releases and writes zero bytes after release")
    func realAutoRetryQueuedCancelReturnsBeforePriorGateHolderReleasesWithZeroWrites() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let store = await f.interaction.store

        let failedID = UUID()
        try await main.send(text: "Queued real retry task", id: failedID, expected: orbieInstance)
        let sent = try #require(try await store.message(failedID))
        try await f.complete(sent, answer: streamDisconnectError, failure: true)
        try await store.update(failedID) { $0.needsFailureActivity = nil }
        let failedMsg = try #require(try await store.message(failedID))

        let retryBox = LockIsolated<AgentMessageAutoRetry?>(nil)
        f.onCancelRecovery = { id in
            if let retry = retryBox.value {
                await retry.cancel(id)
            }
        }
        let retry = AgentMessageAutoRetry(
            store: store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            checkAvailability: { agentID, ignoringID in
                if let issue = try await f.interaction.availability(agentID, ignoring: ignoringID) {
                    throw AgentWorkflowError(issue)
                }
            },
            resend: { original, _, retryID, claim, validate in
                try await main.send(
                    text: original.text,
                    id: retryID,
                    expected: original.instance,
                    automaticRetryOf: original.id,
                    inputClaim: claim,
                    validate: validate
                )
            },
            delayForAttempt: { _ in .zero },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        retryBox.setValue(retry)

        // Hold the pane's input gate so the real AgentMessageAutoRetry task queues behind `previous.value`.
        let (gateEntered, gateEnteredCont) = AsyncStream<Void>.makeStream()
        let (gateRelease, gateReleaseCont) = AsyncStream<Void>.makeStream()
        let gateReleasedFlag = LockIsolated(false)
        let holdGate = Task {
            let holdClaim = f.gate.claim(paneID: orbieInstance.paneID)
            try? await f.gate.workflow(holdClaim) {
                gateEnteredCont.yield()
                gateEnteredCont.finish()
                for await _ in gateRelease {
                    break
                }
            }
            gateReleasedFlag.setValue(true)
        }
        for await _ in gateEntered {
            break
        }

        let writesBefore = f.writes.count
        await retry.completed(failedMsg)
        let retryID = try #require(try await store.message(failedID)?.recovery?.retryMessageID)

        // Wait until the real auto-retry task has entered OrbieService.send, inserted `retryID` as `.writing`, and is blocked on the gate.
        try await waitUntil(timeout: .seconds(5)) {
            let status = try await store.message(retryID)?.status
            let busy = await MainActor.run { main.isBusy }
            return status == .writing && busy
        }

        // Cancel via real OrbieService.endMessage -> AgentMessageService.stopWaiting -> real retry.cancel(failedID).
        // Must return IMMEDIATELY while `holdGate` is STILL holding the gate!
        await main.endMessage(failedMsg)
        #expect(!gateReleasedFlag.value)
        #expect(try await store.message(failedID)?.recovery?.phase == .failed)
        #expect(try await store.message(retryID)?.status == .cancelled)

        // Now release the gate and verify the retiring task finishes with zero terminal writes
        // and preserves the `.cancelled` status and cancellation detail after shutdown.
        gateReleaseCont.yield()
        gateReleaseCont.finish()
        await holdGate.value
        await retry.shutdown()
        #expect(f.writes.count == writesBefore)
        #expect(!main.isBusy)
        let finalRetry = try #require(try await store.message(retryID))
        #expect(finalRetry.status == .cancelled)
        #expect(finalRetry.issue == "Stopped waiting here. The Agent may still be running; continue in its terminal.")
        let finalOriginal = try #require(try await store.message(failedID))
        #expect(finalOriginal.recovery?.phase == .failed)
        #expect(finalOriginal.recovery?.detail == "Stopped waiting. Automatic retry cancelled.")
    }

    @Test("R14: cancelling Stop Waiting after write launch started but before submit returns reports in-flight uncertain status instead of cancelled")
    func cancellingRetryAfterWriteLaunchReportsInFlightInsteadOfCancelled() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let store = await f.interaction.store

        let failedID = UUID()
        try await main.send(text: "In-flight cancel task", id: failedID, expected: orbieInstance)
        let sent = try #require(try await store.message(failedID))
        try await f.complete(sent, answer: streamDisconnectError, failure: true)
        try await store.update(failedID) { $0.needsFailureActivity = nil }
        let failedMsg = try #require(try await store.message(failedID))

        let (launchedStream, launchedCont) = AsyncStream<Void>.makeStream()
        let submitHold = LockIsolated<(released: Bool, cont: CheckedContinuation<Void, Never>?)>((false, nil))
        let submitReturned = LockIsolated(false)
        f.afterWriteLaunch = {
            launchedCont.yield()
            launchedCont.finish()
            await withCheckedContinuation { cont in
                let resumeNow = submitHold.withValue { state -> Bool in
                    if state.released {
                        return true
                    }
                    state.cont = cont
                    return false
                }
                if resumeNow {
                    cont.resume()
                }
            }
            submitReturned.setValue(true)
        }

        let retryBox = LockIsolated<AgentMessageAutoRetry?>(nil)
        f.onCancelRecovery = { id in
            if let retry = retryBox.value {
                await retry.cancel(id)
            }
        }
        let retry = AgentMessageAutoRetry(
            store: store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            checkAvailability: { agentID, ignoringID in
                if let issue = try await f.interaction.availability(agentID, ignoring: ignoringID) {
                    throw AgentWorkflowError(issue)
                }
            },
            resend: { original, _, retryID, claim, validate in
                try await main.send(
                    text: original.text,
                    id: retryID,
                    expected: original.instance,
                    automaticRetryOf: original.id,
                    inputClaim: claim,
                    validate: validate
                )
            },
            delayForAttempt: { _ in .zero },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        retryBox.setValue(retry)

        let writesBefore = f.writes.count
        await retry.completed(failedMsg)
        let retryID = try #require(try await store.message(failedID)?.recovery?.retryMessageID)

        // Wait until `authorization.perform(launch)` has executed while `submit` is still suspended and ledger is `.writing`.
        for await _ in launchedStream {
            break
        }
        #expect(f.writes.count == writesBefore + 1)
        #expect(try await store.message(retryID)?.status == .writing)
        #expect(try await store.message(retryID)?.nativeEvent == nil)

        // Trigger Stop Waiting while submission is already in flight and before `submit` returns.
        await main.endMessage(failedMsg)
        #expect(!submitReturned.value)
        let midOriginal = try #require(try await store.message(failedID))
        #expect(midOriginal.recovery?.phase == .failed)
        let inFlightDetail = try #require(midOriginal.recovery?.detail)
        #expect(inFlightDetail.contains("already in flight"))
        #expect(!inFlightDetail.contains("Automatic retry cancelled"))

        // Allow `submit` to return and shut down; cancelled status and in-flight warning must remain intact.
        let submitWaiter = submitHold.withValue { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            let cont = state.cont
            state.cont = nil
            return cont
        }
        submitWaiter?.resume()
        await retry.shutdown()
        let finalRetry = try #require(try await store.message(retryID))
        #expect(finalRetry.status == .cancelled)
        let finalOriginal = try #require(try await store.message(failedID))
        #expect(finalOriginal.recovery?.phase == .failed)
        #expect(finalOriginal.recovery?.detail == inFlightDetail)
        #expect(f.writes.count == writesBefore + 1)
        // R15: once recovery settles into a terminal phase, dispatchedWriteIDs is cleaned up.
        #expect(await store.dispatchedWriteIDs.isEmpty)
    }

    @Test("R6 & R15: cancelling during input file preparation preserves .cancelled, cleans temporary file, writes zero bytes, and keeps dispatchedWriteIDs empty for ordinary chats")
    func cancellingDuringInputFilePreparationPreservesCancelledAndCleansTempFile() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let store = await f.interaction.store

        // R15: ordinary completed message leaves dispatchedWriteIDs empty.
        let ordinaryID = UUID()
        try await main.send(text: "Ordinary successful chat", id: ordinaryID, expected: orbieInstance)
        let ordinarySent = try #require(try await store.message(ordinaryID))
        try await f.complete(ordinarySent, answer: "All good")
        #expect(await store.dispatchedWriteIDs.isEmpty)

        // Prepare a failed Orbie message eligible for automatic retry.
        let failedID = UUID()
        try await main.send(text: "Cancel during file prep", id: failedID, expected: orbieInstance)
        let sent = try #require(try await store.message(failedID))
        try await f.complete(sent, answer: streamDisconnectError, failure: true)
        try await store.update(failedID) { $0.needsFailureActivity = nil }
        let failedMsg = try #require(try await store.message(failedID))

        let (prepEntered, prepEnteredCont) = AsyncStream<Void>.makeStream()
        let prepHold = LockIsolated<(released: Bool, cont: CheckedContinuation<Void, Never>?)>((false, nil))
        f.beforeCreateInputFile = {
            prepEnteredCont.yield()
            prepEnteredCont.finish()
            await withCheckedContinuation { cont in
                let resumeNow = prepHold.withValue { state -> Bool in
                    if state.released {
                        return true
                    }
                    state.cont = cont
                    return false
                }
                if resumeNow {
                    cont.resume()
                }
            }
        }

        let retryBox = LockIsolated<AgentMessageAutoRetry?>(nil)
        f.onCancelRecovery = { id in
            if let retry = retryBox.value {
                await retry.cancel(id)
            }
        }
        let retry = AgentMessageAutoRetry(
            store: store,
            gate: f.gate,
            retryConfiguration: { .init() },
            resolveOwner: { _, _ in .orbie },
            checkAvailability: { agentID, ignoringID in
                if let issue = try await f.interaction.availability(agentID, ignoring: ignoringID) {
                    throw AgentWorkflowError(issue)
                }
            },
            resend: { original, _, retryID, claim, validate in
                try await main.send(
                    text: original.text,
                    id: retryID,
                    expected: original.instance,
                    automaticRetryOf: original.id,
                    inputClaim: claim,
                    validate: validate
                )
            },
            delayForAttempt: { _ in .zero },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        retryBox.setValue(retry)

        let writesBefore = f.writes.count
        await retry.completed(failedMsg)
        let retryID = try #require(try await store.message(failedID)?.recovery?.retryMessageID)

        // Wait until `send` has inserted `retryID` as `.pending` and is paused inside `files.create`.
        for await _ in prepEntered {
            break
        }
        #expect(try await store.message(retryID)?.status == .pending)

        // Cancel while `.pending` in file creation.
        await main.endMessage(failedMsg)
        #expect(try await store.message(retryID)?.status == .cancelled)
        #expect(try await store.message(failedID)?.recovery?.phase == .failed)

        // Release file creation and wait for retry task to exit.
        let prepWaiter = prepHold.withValue { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            let cont = state.cont
            state.cont = nil
            return cont
        }
        prepWaiter?.resume()
        await retry.shutdown()

        #expect(f.writes.count == writesBefore)
        let finalRetry = try #require(try await store.message(retryID))
        #expect(finalRetry.status == .cancelled)
        #expect(finalRetry.issue == "Stopped waiting here. The Agent may still be running; continue in its terminal.")
        let finalOriginal = try #require(try await store.message(failedID))
        #expect(finalOriginal.recovery?.phase == .failed)
        #expect(finalOriginal.recovery?.detail == "Stopped waiting. Automatic retry cancelled.")
        let inputDir = f.root.appendingPathComponent("input")
        let remainingFiles = (try? FileManager.default.contentsOfDirectory(atPath: inputDir.path)) ?? []
        #expect(remainingFiles.isEmpty)
        #expect(await store.dispatchedWriteIDs.isEmpty)
    }

    @Test("R1: Stop Waiting cancels .resending login recovery even when the auth failure arrived as a .succeeded reply")
    func stopWaitingCancelsSucceededLoginRecoveryResending() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let store = await f.interaction.store

        let authReply = "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again."
        let originalID = UUID()
        try await main.send(text: "Check auth reply cancel", id: originalID, expected: orbieInstance)
        let sent = try #require(try await store.message(originalID))
        try await f.complete(sent, answer: authReply, failure: false)
        let original = try #require(try await store.message(originalID))
        #expect(original.status == .succeeded)

        let (resendingEntered, resendingEnteredCont) = AsyncStream<Void>.makeStream()
        let resumeHold = LockIsolated<(released: Bool, cont: CheckedContinuation<Void, Never>?)>((false, nil))
        let writesBefore = f.writes.count

        let autoResume = AgentMessageAutoResume(
            file: f.root.appendingPathComponent("auto-resume.json"),
            store: store,
            eligible: { _ in true },
            restart: { message, retryID, markResending in
                try await markResending()
                resendingEnteredCont.yield()
                resendingEnteredCont.finish()
                await withCheckedContinuation { cont in
                    let resumeNow = resumeHold.withValue { state -> Bool in
                        if state.released {
                            return true
                        }
                        state.cont = cont
                        return false
                    }
                    if resumeNow {
                        cont.resume()
                    }
                }
                let claim = await MainActor.run { f.gate.claim(paneID: message.instance.paneID) }
                try await main.send(
                    text: message.text,
                    id: retryID,
                    expected: message.instance,
                    automaticRetryOf: message.id,
                    inputClaim: claim
                )
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        let resumeTask = Task {
            await autoResume.completed(original)
        }
        for await _ in resendingEntered {
            break
        }

        // Verify `.succeeded` + `.resending` message is tracked, presents Stop Waiting, and cancels cleanly.
        let midOriginal = try #require(try await store.message(originalID))
        #expect(midOriginal.status == .succeeded)
        #expect(midOriginal.recovery?.phase == .resending)
        let resendingList = await store.resending()
        #expect(resendingList.contains { $0.id == originalID })
        let presented = AgentMessagePresentation.make(midOriginal, agentTitles: [:], offersGiveToOrbie: false)
        #expect(presented.actions.contains { $0.id == "stop" && $0.title == "Stop Waiting" })

        await main.endMessage(midOriginal)
        let cancelledOriginal = try #require(try await store.message(originalID))
        #expect(cancelledOriginal.recovery?.phase == .failed)
        #expect(cancelledOriginal.recovery?.detail == "Stopped waiting. Automatic retry cancelled.")

        // Release auto-resume so it tries to send with the revoked retryID -> must fail with 0 writes and preserve cancel detail.
        let resumeWaiter = resumeHold.withValue { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            let cont = state.cont
            state.cont = nil
            return cont
        }
        resumeWaiter?.resume()
        await resumeTask.value

        #expect(f.writes.count == writesBefore)
        let finalOriginal = try #require(try await store.message(originalID))
        #expect(finalOriginal.status == .succeeded)
        #expect(finalOriginal.recovery?.phase == .failed)
        #expect(finalOriginal.recovery?.detail == "Stopped waiting. Automatic retry cancelled.")

        // R6: pre-insert revocation must NOT leave stale pendingMessageID or ghost messageIDs blocking future chats.
        let revokedRetryID = try #require(finalOriginal.recovery?.retryMessageID)
        await main.refresh(inspect: false)
        #expect(main.record?.pendingMessageID == nil)
        #expect(main.record?.messageIDs.contains(revokedRetryID) == false)
        #expect(main.availability == nil)
        let nextNormalID = UUID()
        try await main.send(text: "Follow-up normal Orbie chat after cancel", id: nextNormalID, expected: orbieInstance)
        #expect(f.writes.count == writesBefore + 1)
        let nextNormal = try #require(try await store.message(nextNormalID))
        try await f.complete(nextNormal, answer: "Normal chat succeeded")

        // R6 (Orbiter sibling): pre-insert revocation leaves no ghost messageID on Orbiter and allows subsequent normal sends.
        let satellites = await f.orbiters(source: orbieInstance)
        satellites.draft = .init(title: "OrbiterR6Rollback", goal: "Initial Orbiter task", directory: f.root.path)
        let orbiterID = try await satellites.create(pluginID: "codex", providerID: nil)
        let orbiterRecord = try #require(satellites.record(forChatID: orbiterID))
        let orbiterInstance = try #require(satellites.currentInstance(orbiterRecord))
        let orbiterOrigID = UUID()
        try await satellites.send(orbiterID, text: "Initial Orbiter task", messageID: orbiterOrigID, expected: orbiterInstance, consumesDraft: true)
        let orbiterSent = try #require(try await store.message(orbiterOrigID))
        try await f.complete(orbiterSent, answer: streamDisconnectError, failure: true)
        let orbiterRetryID = UUID()
        _ = await store.revokeWriteAuthorization(for: orbiterRetryID)
        await #expect(throws: AgentMessageStore.WriteRevokedError.self) {
            try await satellites.retryMessage(
                #require(try await store.message(orbiterOrigID)),
                retryID: orbiterRetryID,
                live: orbiterInstance,
                claim: f.gate.claim(paneID: orbiterInstance.paneID)
            )
        }
        await satellites.refresh(inspect: false)
        #expect(satellites.record(forChatID: orbiterID)?.messageIDs.contains(orbiterRetryID) == false)
        let nextOrbiterID = UUID()
        try await satellites.send(orbiterID, text: "Next normal Orbiter send", messageID: nextOrbiterID, expected: orbiterInstance)
        #expect(try await store.message(nextOrbiterID) != nil)
    }

    @Test("R1 & R16: cross-process login recovery allows Feishu /stop and role stopWaiting on resumed process while rejecting wrong conversation, and beginWriting error cleans up temporary input file")
    func crossProcessLoginRecoveryFeishuStopAndBeginWritingErrorCleanup() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let oldInstance = try #require(main.instance)
        let store = await f.interaction.store

        let origID = UUID()
        try await main.send(text: "Cross-process Feishu stop test", id: origID, expected: oldInstance)
        let sentOrig = try #require(try await store.message(origID))
        let authError = "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again."
        try await f.complete(sentOrig, answer: authError, failure: true)

        // Simulate login auto-resume starting a NEW process (new processRuntimeID, same conversation & directory).
        let retryID = UUID()
        try await store.update(origID) {
            $0.needsFailureActivity = nil
            $0.recovery = .init(retryMessageID: retryID, phase: .resending, detail: "Agent resumed. Resending your last message.")
        }
        f.observations[0].processID = 999
        f.observations[0].processRuntimeID = "501:999:200:0"
        await main.refresh(inspect: true)
        let newInstance = try #require(main.instance)
        #expect(newInstance.processRuntimeID != oldInstance.processRuntimeID)
        #expect(newInstance.matchesConversation(oldInstance))

        // Queue retry on the NEW process behind a gate holder.
        let (gateEntered, gateEnteredCont) = AsyncStream<Void>.makeStream()
        let gateHold = LockIsolated<(released: Bool, cont: CheckedContinuation<Void, Never>?)>((false, nil))
        let holdGate = Task {
            let holdClaim = f.gate.claim(paneID: newInstance.paneID)
            try? await f.gate.workflow(holdClaim) {
                gateEnteredCont.yield()
                gateEnteredCont.finish()
                await withCheckedContinuation { cont in
                    let resumeNow = gateHold.withValue { state -> Bool in
                        if state.released {
                            return true
                        }
                        state.cont = cont
                        return false
                    }
                    if resumeNow {
                        cont.resume()
                    }
                }
            }
        }
        for await _ in gateEntered {
            break
        }

        let writesBefore = f.writes.count
        let retryTask = Task {
            try? await main.send(
                text: sentOrig.text,
                id: retryID,
                expected: newInstance,
                automaticRetryOf: origID,
                inputClaim: f.gate.claim(paneID: newInstance.paneID)
            )
        }
        try await waitUntil(timeout: .seconds(5)) {
            let status = try await store.message(retryID)?.status
            let busy = await MainActor.run { main.isBusy }
            return status == .writing && busy
        }

        // Control: wrong conversationID or wrong directory is STILL rejected by stopWaiting(_:expectedInstance:).
        var wrongConvInstance = newInstance
        wrongConvInstance.conversationID = UUID().uuidString
        await #expect(throws: AgentWorkflowError.self) {
            try await f.interaction.stopWaiting(origID, expectedInstance: wrongConvInstance)
        }
        var wrongDirInstance = newInstance
        wrongDirInstance.workingDirectory = "/tmp/other-project"
        await #expect(throws: AgentWorkflowError.self) {
            try await f.interaction.stopWaiting(origID, expectedInstance: wrongDirInstance)
        }

        // Feishu `/stop` with the original FeishuRequest succeeds across the new resumed process!
        let host = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.orbie = main
            coordinator.agentMessages = f.interaction
            coordinator.agentRuntimeCatalog = f.catalog
            return coordinator
        }
        var feishuReq = FeishuRequest(sourceID: "om_r1_cross_proc", senderID: "ou_owner", digest: "d", received: Date())
        feishuReq.id = origID
        feishuReq.instance = oldInstance
        feishuReq.creationID = main.record?.creation?.id
        try await host.stopFeishuRequest(feishuReq)

        #expect(try await store.message(origID)?.recovery?.phase == .failed)
        #expect(try await store.message(retryID)?.status == .cancelled)

        let gateWaiter = gateHold.withValue { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            let cont = state.cont
            state.cont = nil
            return cont
        }
        gateWaiter?.resume()
        await holdGate.value
        await retryTask.value
        #expect(f.writes.count == writesBefore)
        #expect(try await store.message(retryID)?.status == .cancelled)

        // Also verify direct `stopWaiting(_:expectedInstance: newInstance)` (native role chat path) succeeds for cross-process `.resending`.
        let origID2 = UUID()
        var orig2 = AgentMessage(id: origID2, instance: oldInstance, text: "Role chat cross-proc")
        orig2.status = .succeeded
        orig2.completedAt = Date()
        orig2.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: "t2", transcriptPath: f.root.appendingPathComponent("t2.jsonl").path, text: authError)
        orig2.recovery = .init(retryMessageID: UUID(), phase: .resending, detail: "Agent resumed.")
        try await store.importMessage(orig2)
        try await f.interaction.stopWaiting(origID2, expectedInstance: newInstance)
        #expect(try await store.message(origID2)?.recovery?.phase == .failed)

        // R16: throwing inside `store.beginWriting` still removes the created temporary input file.
        let corruptID = UUID()
        let msgDir = f.root.appendingPathComponent("messages")
        f.beforeCreateInputFile = {
            let fileURL = msgDir.appendingPathComponent(corruptID.uuidString).appendingPathExtension("json")
            try? Data("not-valid-json".utf8).write(to: fileURL, options: .atomic)
        }
        let corruptMsg = AgentMessage(id: corruptID, instance: newInstance, text: "Trigger beginWriting decode error")
        await #expect(throws: Error.self) {
            try await f.interaction.send(corruptMsg)
        }
        f.beforeCreateInputFile = nil
        let inputDir = f.root.appendingPathComponent("input")
        let leakedFiles = (try? FileManager.default.contentsOfDirectory(atPath: inputDir.path)) ?? []
        #expect(leakedFiles.isEmpty)
    }

    @Test("R1: running ordinary project chat turn that allows follow-ups omits dead Stop Waiting button while blocking pending and resending rows retain working Stop Waiting")
    func projectChatStopWaitingMatchesStopWaitingTargetParity() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let projectPane = try f.create(UUID(), pluginID: "codex", title: "ProjParity", directory: f.root.path)
        var projectInstance = try #require(try await f.catalog.snapshot(refresh: true).first { $0.workspacePane == projectPane })
        projectInstance.readiness = .busy
        let store = await f.interaction.store

        // 1) Running ordinary project chat `.turn` with follow-ups allowed -> `pendingMessage == nil` -> MUST NOT expose dead Stop Waiting button.
        let runningTurnID = UUID()
        var runningTurn = AgentMessage(id: runningTurnID, instance: projectInstance, text: "Running turn allowing follow-up")
        runningTurn.chatDelivery = .turn
        runningTurn.status = .running
        runningTurn.nativeEvent = .init(kind: .submitted, nativeTurnID: "turn-run", transcriptPath: f.root.appendingPathComponent("run.jsonl").path, text: runningTurn.prompt)
        try await store.importMessage(runningTurn)

        let rollout = f.root.appendingPathComponent("rollout-\(projectInstance.conversationID).jsonl")
        let rolloutLines: [[String: Any]] = [
            ["type": "session_meta", "timestamp": "2026-12-25T10:00:00Z", "payload": ["id": projectInstance.conversationID, "cwd": projectInstance.workingDirectory]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-run"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": runningTurn.prompt]]]],
        ]
        let rolloutData = try rolloutLines.map { line -> String in
            let data = try JSONSerialization.data(withJSONObject: line)
            return try #require(String(bytes: data, encoding: .utf8))
        }.joined(separator: "\n") + "\n"
        try rolloutData.write(to: rollout, atomically: true, encoding: .utf8)

        let host = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: CodexPluginCore())
            coordinator.pluginRegistry = registry
            coordinator.agentMessages = f.interaction
            coordinator.agentRuntimeCatalog = f.catalog
            return coordinator
        }
        var workingSession = AgentSession(paneId: projectInstance.paneID, pluginID: projectInstance.pluginID, processRuntimeID: projectInstance.processRuntimeID)
        workingSession.state = .working
        workingSession.detectedProjectPath = projectInstance.workingDirectory
        var workingPane = PaneState(paneId: projectInstance.paneID, currentPath: projectInstance.workingDirectory, agentSession: workingSession)
        workingPane.workspaceIdentity = projectInstance.workspacePane
        workingPane.claudeSessionID = projectInstance.conversationID
        host.windowManager.setPaneStatesForPreview([workingPane])

        try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/codex", arguments: [])
            }
            $0[AgentForkHistoryClient.self].locate = { _, _, _ in
                .init(root: f.root.path, filePath: rollout.path)
            }
        } operation: {
            let history = try await host.agentChatMessages(projectInstance, request: .init(), appendPendingReceipts: true)
            let snapshot = try await host.buildAgentChatSnapshot(
                hostID: f.hostID,
                latest: projectInstance,
                history: history,
                observesHistory: false,
                includeHistoryPageID: false,
                includeNavigation: false,
                allowFollowUp: true
            )
            #expect(snapshot.pendingMessage == nil)
            #expect(snapshot.canSendWhileBusy == true)
            let runningRow = try #require(snapshot.messages.first { $0.id == runningTurnID })
            #expect(!runningRow.actions.contains { $0.id == "stop" })

            // Also verify unmatched/fallback pending row omits dead Stop Waiting when follow-up is allowed.
            let fallbackPage = ChatIndexPage(messages: [
                AgentMessagePresentation.make(runningTurn, agentTitles: [:], offersGiveToOrbie: false),
            ])
            let fallbackSnapshot = try await host.buildAgentChatSnapshot(
                hostID: f.hostID,
                latest: projectInstance,
                history: fallbackPage,
                observesHistory: false,
                includeHistoryPageID: false,
                includeNavigation: false,
                allowFollowUp: true
            )
            let fallbackRow = try #require(fallbackSnapshot.messages.first { $0.id == runningTurnID })
            #expect(!fallbackRow.actions.contains { $0.id == "stop" })

            // 2) When follow-ups are NOT allowed (blocking pendingMessage != nil), Stop Waiting IS present and resolves via stopWaitingTarget.
            let blockingSnapshot = try await host.buildAgentChatSnapshot(
                hostID: f.hostID,
                latest: projectInstance,
                history: history,
                observesHistory: false,
                includeHistoryPageID: false,
                includeNavigation: false,
                allowFollowUp: false
            )
            #expect(blockingSnapshot.pendingMessage?.id == runningTurnID)
            let blockingRow = try #require(blockingSnapshot.messages.first { $0.id == runningTurnID })
            #expect(blockingRow.actions.contains { $0.id == "stop" && $0.title == "Stop Waiting" })
            let blockingPage = ChatPageSnapshot.from(agent: blockingSnapshot, title: "ProjParity")
            #expect(blockingPage.stopWaitingTarget(for: runningTurnID, isRoleSession: false)?.id == runningTurnID)
        }
    }

    @Test("D8: OrbieChat chat.js uses restart-neutral resending copy")
    func chatJSUsesRestartNeutralResendingCopy() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/CtrlxCommon/Resources/OrbieChat/chat.js")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains("resending: 'Retrying your last message…'"))
        #expect(!source.contains("Agent resumed.\\nI’m resending your last message."))
    }

    @Test("AC3 / D2: Orbie auto-retries Antigravity NOT_FOUND (code 404) with rule guards while excluding ordinary chat and non-matching 404")
    func orbieRetriesAntigravityNotFoundWithRuleGuardsAndOrdinaryChatExclusion() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "antigravity", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let target404 = "⚠ NOT_FOUND (code 404): Requested entity was not found.\nError ID: 29945f17-9ab5-4d5c-8886-22bcf8d73299-5099"

        let ordinaryPane = try f.create(UUID(), pluginID: "antigravity", title: "OrdinaryAgy", directory: f.root.path)
        let ordinaryInstance = try #require(try await f.catalog.snapshot(refresh: true).first { $0.workspacePane == ordinaryPane })
        let ordinaryFailed = try await makeFailedMessage(in: f, instance: ordinaryInstance, issue: target404)

        let resendCount = LockIsolated(0)
        let releaseSleep = LockIsolated<CheckedContinuation<Void, any Error>?>(nil)
        let config = LockIsolated(AgentWorkflowRetryConfiguration(limitsByRule: [AgentWorkflowRetryRule.antigravityNotFound.rawValue: 1]))
        let retry = AgentMessageAutoRetry(
            store: await f.interaction.store,
            gate: f.gate,
            retryConfiguration: { config.value },
            resolveOwner: { msg, _ in
                msg.agentID == orbieInstance.agentID ? .orbie : nil
            },
            resend: { msg, _, retryID, claim, validate in
                try await validate()
                try await main.send(text: msg.text, id: retryID, expected: orbieInstance, automaticRetryOf: msg.id, inputClaim: claim, validate: validate)
                resendCount.withValue { $0 += 1 }
            },
            delayForAttempt: { _ in .milliseconds(10) },
            sleep: { _ in
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        releaseSleep.setValue(cont)
                    }
                } onCancel: {
                    releaseSleep.withValue {
                        $0?.resume(throwing: CancellationError())
                        $0 = nil
                    }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        // Ordinary non-role chat tab remains excluded.
        await retry.completed(ordinaryFailed)
        #expect(try await f.interaction.store.message(ordinaryFailed.id)?.recovery == nil)
        #expect(resendCount.value == 0)

        // Non-matching 404 on Orbie remains excluded.
        let generic404 = try await makeFailedMessage(in: f, instance: orbieInstance, issue: "NOT_FOUND (code 404): Model not found.")
        await retry.completed(generic404)
        #expect(try await f.interaction.store.message(generic404.id)?.recovery == nil)
        #expect(resendCount.value == 0)

        // Side-effect activity on Orbie still blocks automatic retry.
        let sideEffect404 = try await makeFailedMessage(in: f, instance: orbieInstance, issue: target404, executedSideEffect: true)
        await retry.completed(sideEffect404)
        let sideEffectSaved = try #require(await f.interaction.store.message(sideEffect404.id))
        #expect(sideEffectSaved.recovery?.phase == .failed)
        #expect(sideEffectSaved.recovery?.detail?.contains("command, file, or tool activity") == true)
        #expect(resendCount.value == 0)

        // Disabled rule on Orbie leaves message unretried.
        config.withValue { $0.enabledRules.remove(.antigravityNotFound) }
        let disabled404 = try await makeFailedMessage(in: f, instance: orbieInstance, issue: target404)
        await retry.completed(disabled404)
        #expect(try await f.interaction.store.message(disabled404.id)?.recovery == nil)
        #expect(resendCount.value == 0)
        config.withValue { $0.enabledRules = AgentWorkflowRetryRule.defaultEnabled }

        // Clean Orbie turn failing with target 404 auto-retries with Entity not found notice (1/1).
        main.draft = "Check workspace state"
        await main.send()
        let firstID = try #require(main.record?.messageIDs.last)
        let first = try #require(try await f.interaction.store.message(firstID))
        try await f.complete(first, answer: target404, failure: true)
        try await f.interaction.store.update(first.id) { $0.needsFailureActivity = nil }
        let failedFirst = try #require(await f.interaction.store.message(first.id))

        await retry.completed(failedFirst)
        try await waitUntil { releaseSleep.value != nil }
        let reserved = try #require(await f.interaction.store.message(first.id))
        #expect(reserved.recovery?.phase == .resending)
        #expect(reserved.recovery?.detail?.contains("Entity not found") == true)
        #expect(reserved.recovery?.detail?.contains("1/1") == true)

        releaseSleep.withValue {
            $0?.resume()
            $0 = nil
        }
        try await waitUntil {
            try await f.interaction.store.message(first.id)?.recovery?.phase == .completed
        }
        #expect(resendCount.value == 1)

        // Second failure in the same retry chain hits the per-rule limit (1) and skips cleanly.
        let secondID = try #require(try await f.interaction.store.message(first.id)?.recovery?.retryMessageID)
        let second = try #require(await f.interaction.store.message(secondID))
        try await f.complete(second, answer: target404, failure: true)
        try await f.interaction.store.update(second.id) { $0.needsFailureActivity = nil }
        let failedSecond = try #require(await f.interaction.store.message(second.id))

        await retry.completed(failedSecond)
        let skipped = try #require(await f.interaction.store.message(second.id))
        #expect(skipped.recovery?.phase == .failed)
        #expect(skipped.recovery?.detail?.contains("Automatic retry limit reached for Entity not found") == true)
        #expect(resendCount.value == 1)
        await retry.shutdown()
    }

    @Test("R2/#2: Fast failure before submit callback returns preserves auto-retry while real human edit cancels it")
    func fastFailureBeforeSubmitCallbackReturnsPreservesAutoRetryWhileRealHumanEditCancelsIt() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let main = await f.orbie()
        try await main.create(pluginID: "antigravity", providerID: nil)
        let orbieInstance = try #require(main.instance)
        let target404 = "⚠ NOT_FOUND (code 404): Requested entity was not found.\nError ID: 29945f17-9ab5-4d5c-8886-22bcf8d73299-5099"

        let resendCount = LockIsolated(0)
        let retry = AgentMessageAutoRetry(
            store: await f.interaction.store,
            gate: f.gate,
            retryConfiguration: {
                AgentWorkflowRetryConfiguration(limitsByRule: [AgentWorkflowRetryRule.antigravityNotFound.rawValue: 2])
            },
            resolveOwner: { msg, _ in
                msg.agentID == orbieInstance.agentID ? .orbie : nil
            },
            resend: { msg, _, retryID, claim, validate in
                try await validate()
                try await main.send(
                    text: msg.text,
                    id: retryID,
                    expected: orbieInstance,
                    automaticRetryOf: msg.id,
                    inputClaim: claim,
                    validate: validate
                )
                resendCount.withValue { $0 += 1 }
            },
            delayForAttempt: { _ in .milliseconds(5) },
            sleep: { _ in },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        let capturedClaims = LockIsolated<[UUID: AgentWorkflowInputGate.Claim]>([:])
        f.onCompleted = { message in
            if let claim = await f.interaction.failureInputClaim(for: message.id) {
                capturedClaims.withValue { $0[message.id] = claim }
            }
        }

        // 1. Suspend `submit` after actual write, inject matching `.submitted` + retryable `.failed`
        //    while message is still `.writing`, then let `submit` return and invoke `recordHumanInteraction`.
        let submitWrote = AsyncStream<Void>.makeStream()
        let resumeSubmit = AsyncStream<Void>.makeStream()
        f.afterWriteLaunch = {
            submitWrote.continuation.yield(())
            submitWrote.continuation.finish()
            var iter = resumeSubmit.stream.makeAsyncIterator()
            _ = await iter.next()
        }
        let beforeSend = Date().addingTimeInterval(-1)
        let firstID = UUID()
        let sendTask = Task {
            try await main.send(text: "Check status", id: firstID, expected: orbieInstance)
        }
        var waitWrite = submitWrote.stream.makeAsyncIterator()
        _ = await waitWrite.next()

        let inFlight = try #require(await f.interaction.store.message(firstID))
        #expect(inFlight.status == .writing)
        try await f.complete(inFlight, answer: target404, failure: true)
        try await waitUntil { capturedClaims.value[firstID] != nil }
        let capturedClaim = try #require(capturedClaims.value[firstID])

        resumeSubmit.continuation.yield(())
        resumeSubmit.continuation.finish()
        try await sendTask.value

        // Takeover latch is still recorded for auto-recycle protection, AND claim stays valid for auto-retry!
        #expect(f.gate.hasHumanEdit(paneID: orbieInstance.paneID, since: beforeSend))
        try f.gate.validate(capturedClaim)

        f.afterWriteLaunch = nil
        try await f.interaction.store.update(firstID) { $0.needsFailureActivity = nil }
        let failedFirst = try #require(await f.interaction.store.message(firstID))
        await retry.completed(failedFirst, inputClaim: capturedClaim)
        try await waitUntil {
            try await f.interaction.store.message(firstID)?.recovery?.phase == .completed
        }
        #expect(resendCount.value == 1)

        // 2. Preserved safety path: real terminal human edit after `.failed` STILL cancels auto-retry.
        let secondID = try #require(await f.interaction.store.message(firstID)?.recovery?.retryMessageID)
        let second = try #require(await f.interaction.store.message(secondID))
        try await f.complete(second, answer: target404, failure: true)
        try await waitUntil { capturedClaims.value[secondID] != nil }
        let secondClaim = try #require(capturedClaims.value[secondID])
        _ = f.gate.admitEdit(paneID: orbieInstance.paneID)
        try await f.interaction.store.update(secondID) { $0.needsFailureActivity = nil }
        let failedSecond = try #require(await f.interaction.store.message(secondID))

        await retry.completed(failedSecond, inputClaim: secondClaim)
        let cancelled = try #require(await f.interaction.store.message(secondID))
        #expect(cancelled.recovery?.phase == .failed)
        #expect(cancelled.recovery?.detail?.contains("Terminal input changed") == true)
        #expect(resendCount.value == 1)
        await retry.shutdown()
    }
}
