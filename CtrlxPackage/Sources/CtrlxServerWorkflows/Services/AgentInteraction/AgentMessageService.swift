import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import os.lock

/// Ordinary Agent messages share the workflow writer and native reply verifier.
/// No graph, node, run, step-completion command or automatic replay lives here.
package actor AgentMessageService {
    package nonisolated let store: AgentMessageStore
    package nonisolated let catalog: AgentRuntimeCatalog
    private let writer: AgentInputWriter
    private let files: AgentInputFiles
    private let inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    private let occupied: @Sendable (AgentID) async throws -> String?
    private let provider: @Sendable (String) async -> (any AgentWorkflowProviding)?
    private let synchronizeEvents: @Sendable () async throws -> Void
    private let onFailure: @Sendable (String) -> Void
    private let onCompleted: @Sendable (AgentMessage) async -> Void
    private let onCancelRecovery: @Sendable (UUID) async -> Void
    private let onHumanTakeover: (@Sendable (String, String?) async -> Void)?
    private let verificationTimeout: Duration
    private var monitor: AgentReplyMonitor?
    private var nextCatalogRefresh = ContinuousClock.now
    private var events: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    private var acknowledgements: [UUID: Task<Void, Never>] = [:]
    private var completions: [UUID: Task<Void, Never>] = [:]
    private var completedRecoveryChecks: Set<UUID> = []
    private var preRestartMessageIDs: Set<UUID> = []
    private var failureInputClaims: [UUID: AgentWorkflowInputGate.Claim] = [:]
    private var activityRecoveries: Set<UUID> = []
    private var reportedActivityRecoveryErrors: Set<UUID> = []
    private var stopped = false
    private nonisolated let stoppedFlag = OSAllocatedUnfairLock(initialState: false)

    package nonisolated var isShuttingDown: Bool {
        stoppedFlag.withLock { $0 }
    }

    package init(
        store: AgentMessageStore,
        catalog: AgentRuntimeCatalog,
        writer: AgentInputWriter,
        temporaryDirectory: URL,
        files: AgentInputFiles? = nil,
        inspect: @escaping @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance,
        occupied: @escaping @Sendable (AgentID) async throws -> String?,
        provider: @escaping @Sendable (String) async -> (any AgentWorkflowProviding)?,
        synchronizeEvents: @escaping @Sendable () async throws -> Void = { },
        verificationTimeout: Duration = .seconds(60),
        onCompleted: @escaping @Sendable (AgentMessage) async -> Void = { _ in },
        onCancelRecovery: @escaping @Sendable (UUID) async -> Void = { _ in },
        onHumanTakeover: (@Sendable (String, String?) async -> Void)? = nil,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.catalog = catalog
        self.writer = writer
        self.files = files ?? AgentInputFiles(directory: temporaryDirectory)
        self.inspect = inspect
        self.occupied = occupied
        self.provider = provider
        self.synchronizeEvents = synchronizeEvents
        self.verificationTimeout = verificationTimeout
        self.onFailure = onFailure
        self.onCompleted = onCompleted
        self.onCancelRecovery = onCancelRecovery
        self.onHumanTakeover = onHumanTakeover
    }

    package func inspectBinding(_ expected: AgentWorkflowInstance) async throws -> AgentWorkflowInstance {
        guard let observed = try await catalog.snapshot(refresh: true).first(where: { $0.matchesBinding(expected) }) else {
            throw AgentWorkflowError("The Agent process or conversation changed. Refresh before associating it.")
        }
        let current = try await inspect(observed)
        guard expected.matchesBinding(current) else {
            throw AgentWorkflowError("The Agent process or conversation changed. Refresh before associating it.")
        }
        return current
    }

    private func submissionReader(_ message: AgentMessage) async throws -> (AgentWorkflowTranscriptFile, PluginWorkflowTurn)? {
        guard let event = message.nativeEvent, let provider = await provider(message.instance.pluginID) else { return nil }
        let parser = provider.workflowTranscript(
            conversationID: message.instance.conversationID, nativeTurnID: event.nativeTurnID, prompt: message.prompt,
            candidate: event.kind == .stopCandidate ? event.text : ""
        )
        let turn = PluginWorkflowTurn(nativeTurnID: event.nativeTurnID, transcriptPath: event.transcriptPath)
        return try (AgentWorkflowTranscriptFile(path: turn.transcriptPath, parser: parser), turn)
    }

    package func currentSubmission(of message: AgentMessage) async throws -> AgentWorkflowTranscriptFile.VerifiedSubmission? {
        guard let (file, turn) = try await submissionReader(message) else { return nil }
        return try await file.verifyCurrentSubmission(turn)
    }

    /// Stop Waiting ends local observation only. A cancelled review stays
    /// read-only until its native end or a subsequent submission is verified.
    package func reviewBlocksWrites(_ message: AgentMessage) async throws -> Bool {
        guard message.summaryOf != nil else { return false }
        if message.isPending {
            return true
        }
        guard message.status == .cancelled, !(await store.hasNewerChatTurn(than: message)) else { return false }
        guard let (file, turn) = try await submissionReader(message) else { return true }
        if try await file.hasNewerSubmission(than: turn, requiringReceipt: true) == true {
            return false
        }
        // The submission scan ends at EOF. Read the turn on a fresh cursor pinned to the verified revision.
        guard
            message.nativeEvent?.hasPendingWork == false,
            let proof = try await file.verifyCurrentSubmission(turn),
            let (reader, _) = try await submissionReader(message),
            let (outcome, end) = try await reader.verifiedOutcome(for: proof, hasStop: message.nativeEvent?.kind == .stopCandidate),
            end.isCurrent, outcome != nil else { return true }
        return false
    }

    package func start() async throws {
        try await store.interruptAutomaticResumes()
        monitor = AgentReplyMonitor(state: { [weak self] context in
            guard let self else { throw CancellationError() }
            return try await self.replyState(context)
        }, completed: { [weak self, store] context, live, outcome, activity, _ in
            try await store.update(context.id) { message in
                guard
                    message.isPending, message.instance.matchesConversation(live),
                    message.nativeEvent == context.candidate else { return }
                switch outcome {
                case let .succeeded(text): message.status = .succeeded
                    message.terminalFailureKind = nil
                    message.answer = text
                    message.issue = nil
                case let .failed(reason): message.status = .failed
                    message.terminalFailureKind = .failed
                    message.issue = reason
                case let .interrupted(reason): message.status = .failed
                    message.terminalFailureKind = .interrupted
                    message.issue = reason
                }
                message.mergeActivity(activity, finalizing: true)
                message.completedAt = Date()
            }
            if case .failed = outcome {
                await self?.captureFailureInputClaim(for: context.id, paneID: live.paneID)
            }
            let isPreRestart = await self?.isPreRestartMessage(context.id) ?? true
            await self?.notifyCompletion(context.id, allowAutomaticRecovery: !isPreRestart)
        }, waiting: { [store] context, reason, temporary in
            try await store.update(context.id) { message in
                guard
                    message.isPending, message.instance.matchesConversation(context.instance),
                    message.nativeEvent == context.candidate else { return }
                if temporary {
                    guard
                        message.status == .running,
                        message.issue == nil || AgentWorkflowInspectionUnavailable.isMessageWaitReason(message.issue) else { return }
                    message.issue = AgentWorkflowInspectionUnavailable.messageWaitReason
                } else {
                    message.issue = reason
                    message.status = .uncertain
                }
            }
        }, inspect: inspect, verificationTimeout: verificationTimeout, missingRuntimeTimeout: verificationTimeout, synchronizeRecovery: { [weak self] id in
            guard let self else { throw CancellationError() }
            try await self.synchronizeReplyEvents(id)
        }, activityChanged: { [store] context, activity in
            try await store.updateActivity(activity, for: context)
        }, verificationRecovered: { [store] context, live in
            try await store.clearInspectionIssue(for: context, instance: live)
        }, onFailure: onFailure)
        for message in try await store.recoverableReplies() {
            preRestartMessageIDs.insert(message.id)
            // A process restart is never evidence that a saved write was unsent.
            if message.status == .pending || message.status == .writing || message.status == .awaitingAcceptance {
                try await store.update(message.id) {
                    $0.status = .uncertain
                    $0.issue = "Submission was interrupted. Check the Agent terminal; this message was not sent again."
                }
            }
            if let event = message.nativeEvent {
                await verify(message, event: event, allowAutomaticRecovery: false)
            }
        }
    }

    /// Refreshing a role may retry verification, never terminal submission.
    package func resumePendingReplies() async throws {
        guard !stopped else { return }
        for message in try await store.recoverableReplies() {
            if let event = message.nativeEvent {
                await verify(message, event: event, allowAutomaticRecovery: !preRestartMessageIDs.contains(message.id))
            }
        }
    }

    package func isPreRestartMessage(_ id: UUID) -> Bool {
        preRestartMessageIDs.contains(id)
    }

    package func failureInputClaim(for id: UUID) -> AgentWorkflowInputGate.Claim? {
        failureInputClaims[id]
    }

    private func captureFailureInputClaim(for id: UUID, paneID: String) {
        guard failureInputClaims[id] == nil else { return }
        let claim = writer.gate.claim(paneID: paneID)
        if failureInputClaims[id] == nil {
            failureInputClaims[id] = claim
        }
    }

    private func synchronizeReplyEvents(_ id: UUID) async throws {
        try await synchronizeEvents()
        // Ingress dispatch only enqueues receipt validation. Its candidate must
        // also reach the monitor before recovery can commit an older outcome.
        while let event = events[id] {
            try Task.checkCancellation()
            await event.task.value
        }
        try Task.checkCancellation()
    }

    private func replyState(_ context: AgentReplyContext) async throws -> AgentReplyState {
        let message = try await store.message(context.id)
        guard message?.isPending == true, message?.nativeEvent?.nativeTurnID == context.candidate.nativeTurnID else {
            return AgentReplyState(
                isPending: false, instance: nil,
                needsFailureActivity: message?.needsFailureActivity == true
                    && message?.nativeEvent?.nativeTurnID == context.candidate.nativeTurnID
                    && message?.nativeEvent?.transcriptPath == context.candidate.transcriptPath
            )
        }
        // Pending replies must not depend on a visible panel or an active
        // workflow to populate the directory after startup or Agent restart.
        let refresh = ContinuousClock.now >= nextCatalogRefresh
        let instances = try await catalog.snapshot(refresh: refresh)
        if refresh {
            // Failed scans remain due so the verifier's bounded retry cannot
            // accidentally accept an old directory as a recovered inspection.
            nextCatalogRefresh = .now.advanced(by: .seconds(10))
        }
        return AgentReplyState(isPending: true, instance: instances.first {
            $0.matchesBinding(context.instance) || $0.matchesConversation(context.instance)
        })
    }

    /// Read the reason and the recovery target from the same ledger entry.
    package func chatInputStatus(
        for agentID: AgentID,
        following instance: AgentWorkflowInstance? = nil,
        supportsRoleFollowUp: Bool = false,
        ignoring ignoredID: UUID? = nil
    ) async throws -> (issue: String?, pending: AgentChatPendingMessage?, followUpParentID: UUID?) {
        guard !stopped else { return ("Agent messaging is shutting down.", nil, nil) }
        if let pending = try await store.blockingMessage(for: agentID, following: instance, supportsRoleFollowUp: supportsRoleFollowUp, ignoring: ignoredID) {
            return (pending.issue, .init(id: pending.id, instance: pending.instance), nil)
        }
        if let issue = try await occupied(agentID) {
            return (issue, nil, nil)
        }
        let parentID: UUID? = if let instance, supportsRoleFollowUp {
            try await store.followUpParent(for: agentID, following: instance, ignoring: ignoredID)?.id
        } else {
            nil
        }
        return (nil, nil, parentID)
    }

    package func availability(
        _ agentID: AgentID,
        following instance: AgentWorkflowInstance? = nil,
        supportsRoleFollowUp: Bool = false,
        ignoring ignoredID: UUID? = nil
    ) async throws -> String? {
        let status = try await chatInputStatus(for: agentID, following: instance, supportsRoleFollowUp: supportsRoleFollowUp, ignoring: ignoredID)
        guard status.pending != nil else { return status.issue }
        return status.issue ?? "This Agent has an unfinished message. Open its terminal for questions or approvals."
    }

    /// Checks messaging shutdown and (for TUI switches) pending ordinary messages,
    /// without blocking model switches solely because a Workflow is using the Agent.
    package func modelSwitchAvailability(_ agentID: AgentID, supportsWorkingSwitch: Bool) async throws -> String? {
        guard !stopped else { return "Agent messaging is shutting down." }
        if !supportsWorkingSwitch, let pending = try await store.blockingMessage(for: agentID) {
            return pending.issue ?? "This Agent has an unfinished message. Open its terminal for questions or approvals."
        }
        return nil
    }

    package func sendChat(id: UUID, instance: AgentWorkflowInstance, text: String, followUp: Bool, expectedParentMessageID: UUID? = nil, validate: (@Sendable () async throws -> Void)? = nil) async throws {
        var message = AgentMessage(id: id, instance: instance, text: text)
        message.chatDelivery = followUp ? .followUp : .turn
        message.followUpTo = followUp ? expectedParentMessageID : nil
        // A CLI may steer the running turn or queue the text. It need not
        // produce a new submission hook, so leave reply ownership unchanged.
        if followUp {
            message.prompt = text
        }
        try await send(message, useNativeChat: true, validate: validate)
    }

    package func send(
        _ message: AgentMessage,
        inputClaim: AgentWorkflowInputGate.Claim? = nil,
        useNativeChat: Bool = false,
        validate: (@Sendable () async throws -> Void)? = nil,
        beforeLaunch: (@MainActor @Sendable () throws -> Void)? = nil,
        onPreWriteBusy: (@Sendable (String) -> Void)? = nil
    ) async throws {
        guard !stopped else { throw AgentWorkflowError("Agent messaging is shutting down.") }
        if let issue = try await occupied(message.agentID) {
            onPreWriteBusy?(issue)
            throw AgentWorkflowError(issue)
        }
        try await AgentInputWriter.validate(message.prompt, instance: message.instance)
        let claim = if let inputClaim {
            inputClaim
        } else {
            writer.gate.claim(paneID: message.instance.paneID)
        }
        guard claim.paneID == message.instance.paneID else { throw AgentWorkflowError("The original terminal changed. Nothing was sent.") }
        let messageClaimID = UUID()
        writer.gate.beginMessageClaim(agentID: message.agentID, claimID: messageClaimID)
        defer { writer.gate.endMessageClaim(claimID: messageClaimID) }
        try await store.insert(message)
        let file: URL
        do { file = try await files.create(message.prompt) }
        catch {
            try await store.update(message.id) {
                guard $0.status == .pending || $0.status == .writing else { return }
                $0.status = .failed
                $0.issue = error.localizedDescription
            }
            throw error
        }
        do {
            guard try await store.beginWriting(message.id) else {
                throw AgentMessageStore.WriteRevokedError()
            }
            do {
                let authorize: @MainActor @Sendable () async throws -> AgentWorkflowWriteAuthorization = { [occupied, store, stoppedFlag] in
                    guard !stoppedFlag.withLock({ $0 }) else {
                        throw AgentWorkflowError("Agent messaging is shutting down.")
                    }
                    if let issue = try await occupied(message.agentID) {
                        onPreWriteBusy?(issue)
                        throw AgentWorkflowError(issue)
                    }
                    return try await store.authorize(message.id)
                }
                let guardedBeforeLaunch: @MainActor @Sendable () throws -> Void = { [stoppedFlag] in
                    guard !stoppedFlag.withLock({ $0 }) else {
                        throw AgentWorkflowError("Agent messaging is shutting down.")
                    }
                    try beforeLaunch?()
                }
                let combinedValidate: (@Sendable () async throws -> Void)?
                if let expectedParent = message.followUpTo {
                    let store = self.store
                    let agentID = message.agentID
                    let instance = message.instance
                    let prior = validate
                    combinedValidate = {
                        try await prior?()
                        guard try await store.followUpParent(for: agentID, following: instance, ignoring: message.id)?.id == expectedParent else {
                            throw AgentWorkflowError("The previous message finished or changed. Nothing was sent.")
                        }
                    }
                } else {
                    combinedValidate = validate
                }
                let native = useNativeChat ? try await writer.writeNativeChat(
                    instance: message.instance,
                    id: message.id,
                    file: file,
                    chatFollowUp: message.chatDelivery == .followUp,
                    inputClaim: inputClaim,
                    checkingWorkflowAgent: message.agentID,
                    authorize: authorize,
                    validate: combinedValidate,
                    beforeLaunch: guardedBeforeLaunch
                ) : false
                if !native {
                    try await writer.write(
                        instance: message.instance,
                        file: file,
                        images: [],
                        claim: claim,
                        chatFollowUp: message.chatDelivery == .followUp,
                        checkingWorkflowAgent: message.agentID,
                        authorize: authorize,
                        validate: combinedValidate,
                        beforeLaunch: guardedBeforeLaunch
                    )
                }
                writer.gate.recordHumanInteraction(paneID: message.instance.paneID, notifyHandler: onHumanTakeover == nil)
                await onHumanTakeover?(message.instance.paneID, message.instance.workspacePane.serverID)
                try await store.update(message.id) {
                    guard $0.status == .writing else { return }
                    if $0.chatDelivery == .followUp {
                        // This is input acceptance, never a verified Agent answer.
                        $0.status = .succeeded
                        $0.completedAt = Date()
                    } else {
                        $0.status = .awaitingAcceptance
                    }
                }
                if try await store.message(message.id)?.status == .awaitingAcceptance {
                    acknowledgements[message.id] = Task {
                        do {
                            try await Task.sleep(for: .seconds(30))
                            try await store.update(message.id) {
                                if $0.status == .awaitingAcceptance {
                                    $0.status = .uncertain
                                    $0.issue = "The Agent did not confirm this message. Check its terminal before sending again."
                                }
                            }
                        } catch is CancellationError {
                            // A receipt or shutdown owns the next decision.
                        } catch { onFailure(error.localizedDescription) }
                        acknowledgements.removeValue(forKey: message.id)
                    }
                }
            } catch let error as AgentWorkflowInputNotWritten {
                if !stoppedFlag.withLock({ $0 }),
                   error.isTransientBusy
                    || error.localizedDescription == AgentWorkflowInputGate.workflowReservedMessage
                    || writer.gate.isWorkflowReserved(message.agentID) {
                    onPreWriteBusy?(error.localizedDescription)
                }
                try await store.update(message.id) {
                    guard $0.status == .writing || $0.status == .pending else { return }
                    $0.status = .failed
                    $0.issue = error.localizedDescription
                }
            } catch {
                writer.gate.recordHumanInteraction(paneID: message.instance.paneID, notifyHandler: onHumanTakeover == nil)
                await onHumanTakeover?(message.instance.paneID, message.instance.workspacePane.serverID)
                try await store.update(message.id) {
                    if $0.status == .writing {
                        $0.status = .uncertain
                        $0.issue = error.localizedDescription
                    }
                }
            }
        } catch {
            do { try await files.remove(file) } catch { onFailure(error.localizedDescription) }
            throw error
        }
        do { try await files.remove(file) } catch { onFailure(error.localizedDescription) }
    }

    /// Stops watching or cancels a queued/backoff automatic retry; it cannot
    /// retract terminal bytes already written or terminate the Agent.
    package func stopWaiting(_ id: UUID, expectedInstance: AgentWorkflowInstance? = nil) async throws {
        guard let initial = try await store.message(id) else {
            throw AgentWorkflowError("The message was not found.")
        }
        if let expectedInstance {
            let matchesExpected: Bool
            if initial.isPending {
                matchesExpected = expectedInstance.matchesBinding(initial.instance)
                    && expectedInstance.workingDirectory == initial.instance.workingDirectory
            } else if [.failed, .succeeded].contains(initial.status), let recovery = initial.recovery, recovery.phase == .resending {
                if expectedInstance.matchesBinding(initial.instance) {
                    matchesExpected = expectedInstance.workingDirectory == initial.instance.workingDirectory
                } else if
                    expectedInstance.matchesConversation(initial.instance),
                    expectedInstance.workingDirectory == initial.instance.workingDirectory {
                    if let retry = try await store.message(recovery.retryMessageID) {
                        matchesExpected = retry.retryOf == initial.id
                            && expectedInstance.matchesBinding(retry.instance)
                            && expectedInstance.workingDirectory == retry.instance.workingDirectory
                    } else {
                        matchesExpected = true
                    }
                } else {
                    matchesExpected = false
                }
            } else {
                matchesExpected = expectedInstance.matchesBinding(initial.instance)
                    && expectedInstance.workingDirectory == initial.instance.workingDirectory
            }
            guard matchesExpected else {
                throw AgentWorkflowError("The saved message changed. Refresh before stopping its wait.")
            }
        }
        if initial.isPending {
            await store.revokeWriteAuthorization(for: id)
            try await store.update(id) {
                if let expectedInstance {
                    guard expectedInstance.matchesBinding($0.instance), expectedInstance.workingDirectory == $0.instance.workingDirectory else {
                        throw AgentWorkflowError("The saved message changed. Refresh before stopping its wait.")
                    }
                }
                guard $0.isPending, $0.nativeEvent?.kind != .failed, $0.nativeEvent?.kind != .interrupted else { return }
                $0.status = .cancelled
                $0.issue = "Stopped waiting here. The Agent may still be running; continue in its terminal."
            }
            acknowledgements.removeValue(forKey: id)?.cancel()
            return
        }
        guard [.failed, .succeeded].contains(initial.status), let recovery = initial.recovery, recovery.phase == .resending else { return }
        let retryID = recovery.retryMessageID
        let writeDispatched = await store.revokeWriteAuthorization(for: retryID)
        await onCancelRecovery(id)
        if let retry = try await store.message(retryID) {
            let alreadySubmitted = retry.nativeEvent != nil || [.awaitingAcceptance, .running, .succeeded].contains(retry.status)
            let submissionUncertain = !alreadySubmitted && (writeDispatched || retry.status == .uncertain)
            if retry.isPending {
                try await stopWaiting(retry.id)
            }
            try await store.update(id) {
                guard [.failed, .succeeded].contains($0.status), $0.recovery?.retryMessageID == retryID, $0.recovery?.phase == .resending else { return }
                if alreadySubmitted {
                    $0.recovery?.phase = .completed
                    $0.recovery?.detail = "Automatic retry was already submitted before stopping wait."
                } else if submissionUncertain {
                    $0.recovery?.phase = .failed
                    $0.recovery?.detail = "Stopped waiting while the retry submission was already in flight. Check the Agent terminal before sending again."
                } else {
                    $0.recovery?.phase = .failed
                    $0.recovery?.detail = "Stopped waiting. Automatic retry cancelled."
                }
            }
        } else {
            try await store.update(id) {
                guard [.failed, .succeeded].contains($0.status), $0.recovery?.retryMessageID == retryID, $0.recovery?.phase == .resending else { return }
                $0.recovery?.phase = .failed
                $0.recovery?.detail = writeDispatched
                    ? "Stopped waiting while the retry submission was already in flight. Check the Agent terminal before sending again."
                    : "Stopped waiting. Automatic retry cancelled."
            }
        }
    }

    package func stopWaiting(_ pending: AgentChatPendingMessage, for current: AgentWorkflowInstance) async throws {
        guard
            current.hostID == catalog.hostID, pending.instance.agentID == current.agentID,
            pending.instance.workspacePane.isSamePane(as: current.workspacePane) else {
            throw AgentWorkflowError("This saved message belongs to another Host or Agent pane.")
        }
        // Validate the saved source, not its liveness: that process may be gone.
        try await stopWaiting(pending.id, expectedInstance: pending.instance)
    }

    package func receive(_ event: PluginEvent, peer: PluginIngressPeer) async throws {
        guard !stopped, let native = event.workflow else { return }
        for message in try await store.receiptCandidates(for: native) where message.chatDelivery != .followUp && AgentReplyEvidence.owns(event, instance: message.instance, peer: peer) {
            if native.kind == .submitted {
                guard
                    AgentReplyEvidence.submission(native, prompt: message.prompt, acceptedTurnID: message.nativeEvent?.nativeTurnID),
                    message.instance.conversationID.isEmpty || message.instance.conversationID == event.sessionID else { continue }
                if message.isPending {
                    try await catalog.recordBridge(event, processID: message.instance.processID, runtimeID: message.instance.processRuntimeID, peer: peer)
                }
            } else {
                guard
                    AgentReplyEvidence.turn(native, id: message.nativeEvent?.nativeTurnID, path: message.nativeEvent?.transcriptPath),
                    message.instance.conversationID == event.sessionID else { continue }
            }
            if native.kind == .submitted, message.nativeEvent == nil {
                try await store.update(message.id) {
                    guard $0.nativeEvent == nil, $0.isPending || $0.awaitsReviewReceipt else { return }
                    $0.nativeEvent = native
                    $0.instance.conversationID = event.sessionID
                }
                guard message.isPending else { continue }
            }
            if native.kind == .failed, message.isPending {
                captureFailureInputClaim(for: message.id, paneID: message.instance.paneID)
            }
            let previous = events[message.id]?.task
            let token = UUID()
            events[message.id] = (token, Task {
                await previous?.value
                await accept(message.id, event: event, native: native)
                if events[message.id]?.token == token {
                    events.removeValue(forKey: message.id)
                }
            })
        }
    }

    private func accept(_ id: UUID, event: PluginEvent, native: PluginWorkflowEvent) async {
        do {
            guard let message = try await store.message(id), message.isPending else { return }
            var observed = message.instance
            observed.conversationID = event.sessionID
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(60))
            while true {
                do {
                    let live = try await inspect(observed)
                    guard live.matchesBinding(observed), live.capabilityIssue == nil else { return }
                    observed = live
                    break
                } catch is AgentWorkflowInspectionUnavailable where clock.now < deadline {
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            let verified = observed
            try await store.update(id) { saved in
                guard saved.isPending else { return }
                if native.kind == .submitted {
                    guard saved.nativeEvent == nil || saved.nativeEvent?.nativeTurnID == native.nativeTurnID else { return }
                    saved.instance = verified
                    if saved.nativeEvent?.kind != .stopCandidate {
                        saved.nativeEvent = native
                    }
                    saved.status = .running
                    saved.issue = nil
                } else if AgentReplyEvidence.turn(native, id: saved.nativeEvent?.nativeTurnID, path: saved.nativeEvent?.transcriptPath) {
                    if native.kind == .failed || native.kind == .interrupted {
                        saved.recordNativeFailure(native)
                    } else {
                        saved.nativeEvent = native
                    }
                }
            }
            acknowledgements.removeValue(forKey: id)?.cancel()
            await catalog.confirm(verified)
            guard
                let current = try await store.message(id), let evidence = current.nativeEvent,
                current.isPending || (current.needsFailureActivity == true && evidence == native) else { return }
            await verify(current, event: evidence)
        } catch is CancellationError {
            // The saved request remains available for reconciliation after restart.
        } catch {
            do { try await store.update(id) {
                if $0.isPending {
                    $0.status = .uncertain
                    $0.issue = error.localizedDescription
                }
            } } catch { onFailure(error.localizedDescription) }
        }
    }

    private func verify(_ message: AgentMessage, event: PluginWorkflowEvent, allowAutomaticRecovery: Bool = true) async {
        guard !stopped else { return }
        let context = AgentReplyContext(
            id: message.id, instance: message.instance, prompt: message.prompt, candidate: event,
            savedActivity: message.activity ?? [], savedActivitySource: message.activitySource
        )
        if event.kind == .failed || event.kind == .interrupted {
            guard activityRecoveries.insert(message.id).inserted else { return }
            let canAutoRecover = allowAutomaticRecovery && !preRestartMessageIDs.contains(message.id)
            defer {
                activityRecoveries.remove(message.id)
                // Always run completion/recovery check AFTER failure activity finishes draining
                // (or exits on error), so side-effect evidence is persisted before retry evaluation
                // and `checkingRecovery` is never left wedged.
                notifyCompletion(message.id, allowAutomaticRecovery: canAutoRecover)
            }
            do {
                if message.isPending {
                    // Earlier versions could persist the receipt before settling the message.
                    try await store.update(message.id) {
                        guard $0.isPending, $0.nativeEvent == event else { return }
                        $0.recordNativeFailure(event)
                    }
                }
                guard
                    let monitor,
                    let saved = try await store.message(message.id),
                    saved.needsFailureActivity == true, saved.nativeEvent == event else { return }
                acknowledgements.removeValue(forKey: message.id)?.cancel()
                if let cached = await monitor.cachedActivity(for: context) {
                    try Task.checkCancellation()
                    try await store.saveRecoveredActivity(cached, for: context, finalizing: false)
                }
                let provider = await provider(message.instance.pluginID)
                let recovered: AgentActivitySnapshot?
                do {
                    recovered = try await monitor.finishActivity(context, provider: provider)
                } catch {
                    if let cached = await monitor.cachedActivity(for: context), !stopped {
                        try Task.checkCancellation()
                        try await store.saveRecoveredActivity(cached, for: context, finalizing: false)
                    }
                    throw error
                }
                guard let result = recovered, !stopped else { return }
                try Task.checkCancellation()
                try await store.saveRecoveredActivity(result, for: context)
                await monitor.didSaveActivity(context)
                reportedActivityRecoveryErrors.remove(message.id)
            } catch is CancellationError {
                // The saved failure receipt will be reconciled after restart.
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // The Agent can create the transcript after sending its receipt.
            } catch {
                if reportedActivityRecoveryErrors.insert(message.id).inserted {
                    onFailure("Could not recover Agent activity: \(error.localizedDescription)")
                }
            }
            return
        }
        guard let provider = await provider(message.instance.pluginID) else { return }
        await monitor?.verify(context, provider: provider)
    }

    package func observationCounts() async -> (receipts: Int, acknowledgements: Int, transcripts: Int) {
        (events.count, acknowledgements.count, await monitor?.activeCount ?? 0)
    }

    private func notifyCompletion(_ id: UUID, allowAutomaticRecovery: Bool = true) {
        guard !stopped, completions[id] == nil, completedRecoveryChecks.insert(id).inserted else { return }
        completions[id] = Task {
            do {
                let message = try await store.message(id)
                try Task.checkCancellation()
                if allowAutomaticRecovery, let message, !message.isPending {
                    await onCompleted(message)
                }
            } catch is CancellationError {
                // A saved result remains available; interrupted recovery is not replayed.
            } catch { onFailure(error.localizedDescription) }
            failureInputClaims.removeValue(forKey: id)
            await store.finishedRecoveryCheck(id)
            completions.removeValue(forKey: id)
        }
    }

    package func shutdown() async {
        stopped = true
        stoppedFlag.withLock { $0 = true }
        let work = events.values.map(\.task) + Array(acknowledgements.values) + Array(completions.values)
        events.removeAll()
        acknowledgements.removeAll()
        completions.removeAll()
        failureInputClaims.removeAll()
        for task in work {
            task.cancel()
        }
        for task in work {
            await task.value
        }
        await monitor?.shutdown()
    }
}
