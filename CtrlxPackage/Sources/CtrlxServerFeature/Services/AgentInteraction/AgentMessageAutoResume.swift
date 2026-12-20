import CodexPluginCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// One restart per native conversation until a later verified reply succeeds.
/// Persist before exit: an interrupted launch is never replayed after Host restart.
actor AgentMessageAutoResume {
    private static let startupTimeout = "The resumed Agent did not become ready. Check its terminal; nothing was retried."

    /// Only a verified rejection before exit may release the conversation's budget.
    struct PreflightFailure: LocalizedError {
        let reason: String
        var errorDescription: String? {
            reason
        }
    }

    @MainActor
    static func validateBeforeRestart(
        _ original: AgentWorkflowInstance, timeout: Duration = .seconds(5),
        validate: @MainActor @Sendable () async throws -> Void,
        inspect: @MainActor @Sendable () async throws -> AgentWorkflowInstance
    ) async throws {
        do {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while true {
                try Task.checkCancellation()
                try await validate()
                var issue = "The Agent's current process or input could not be verified. Check its terminal before trying again."
                do {
                    let live = try await inspect()
                    guard live.matchesBinding(original), live.capabilityIssue == nil else {
                        throw AgentRestartError(live.capabilityIssue ?? "The Agent process or conversation changed. Nothing was restarted.")
                    }
                    switch live.readiness {
                    case .ready:
                        try await validate()
                        return
                    case .draft:
                        throw AgentRestartError("The Agent has unsent terminal input. Its draft was kept.")
                    case .awaitingHuman:
                        throw AgentRestartError("The Agent needs an answer or approval. Continue in its terminal.")
                    case .busy:
                        issue = "The Agent is still working. Its current work was kept."
                    case .unavailable:
                        issue = live.inputIssue ?? issue
                    }
                } catch is AgentWorkflowInspectionUnavailable {
                    // A native failure can precede the terminal's idle prompt.
                }
                guard ContinuousClock.now < deadline else { throw AgentRestartError(issue) }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            throw PreflightFailure(reason: error.localizedDescription)
        }
    }

    static func waitForReady(
        _ original: AgentWorkflowInstance, timeout: Duration = .seconds(60),
        validate: @Sendable () async throws -> Void,
        startupPrompts: Set<AgentPromptAction> = [.skipUpdate],
        handleStartup: @Sendable (Set<AgentPromptAction>) async throws -> AgentPromptAction? = { _ in nil },
        snapshot: @Sendable () async throws -> [AgentWorkflowInstance],
        inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    ) async throws -> AgentWorkflowInstance {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var pending = startupPrompts
        while true {
            try Task.checkCancellation()
            try await validate()
            do {
                if !pending.isEmpty, let handled = try await handleStartup(pending) {
                    pending.remove(handled)
                }
                if let current = try await snapshot().first(where: { $0.agentID == original.agentID }), !current.conversationID.isEmpty {
                    guard current.matchesConversation(original), current.workingDirectory == original.workingDirectory else {
                        throw AgentRestartError("The resumed Agent conversation changed. Nothing was retried.")
                    }
                    if current.processRuntimeID != original.processRuntimeID {
                        let live = try await inspect(current)
                        guard live.matchesBinding(current) else {
                            throw AgentRestartError("The resumed Agent changed. Nothing was retried.")
                        }
                        if live.capabilityIssue == nil, live.readiness == .ready {
                            try await validate()
                            return live
                        }
                        guard live.capabilityIssue != nil || [.busy, .unavailable].contains(live.readiness) else {
                            throw AgentRestartError("The resumed Agent needs input or has a terminal draft. Nothing was retried.")
                        }
                    }
                }
            } catch is AgentWorkflowInspectionUnavailable {
                // The native process and composer may not be verifiable during startup.
            }
            guard ContinuousClock.now < deadline else {
                throw AgentRestartError(startupTimeout)
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    static func belongsToLatestRoleMessage(_ message: AgentMessage, orbie: OrbieRecord, orbiters: OrbiterIndex, afterResume: Bool = false) -> Bool {
        guard orbie.enabled else { return false }
        let matches: (AgentWorkflowInstance?) -> Bool = { binding in
            guard let binding else { return false }
            if
                afterResume,
                binding.hostID == message.instance.hostID, binding.pluginID == message.instance.pluginID,
                binding.workspacePane.isSamePane(as: message.instance.workspacePane),
                binding.workingDirectory == message.instance.workingDirectory {
                // Role refresh can see the new process before its native conversation.
                // This permits waiting; waitForReady still verifies the original conversation.
                return binding.conversationID.isEmpty || binding.matchesConversation(message.instance)
            }
            return binding.matchesBinding(message.instance)
                || (binding.conversationID.isEmpty && binding.matchesProcess(message.instance))
        }
        if orbie.messageIDs.last == message.id, matches(orbie.binding) {
            return true
        }
        return orbiters.agents.contains {
            $0.messageIDs.last == message.id && $0.bot?.revision == message.botRevision && matches($0.binding)
        }
    }

    private struct Attempt: Codable, Equatable, Sendable {
        let agentID: AgentID
        let pluginID: String
        let conversationID: String
        let messageID: UUID
        var notStarted: Bool?
        var folderTrustClaimed: Bool?
    }

    private let file: URL
    private let store: AgentMessageStore
    private let eligible: @Sendable (AgentMessage) async throws -> Bool
    private let verifyLegacyProcess: @Sendable (AgentWorkflowInstance) async throws -> Bool
    private let restart: @Sendable (AgentMessage, UUID, @escaping @Sendable () async throws -> Void) async throws -> Void
    private let onFailure: @Sendable (String) -> Void
    private var busy = Set<AgentID>()
    private var startupFolderTrust: StartupFolderTrust?

    init(
        file: URL, store: AgentMessageStore,
        eligible: @escaping @Sendable (AgentMessage) async throws -> Bool,
        verifyLegacyProcess: @escaping @Sendable (AgentWorkflowInstance) async throws -> Bool = { _ in false },
        restart: @escaping @Sendable (AgentMessage, UUID, @escaping @Sendable () async throws -> Void) async throws -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.file = file
        self.store = store
        self.eligible = eligible
        self.verifyLegacyProcess = verifyLegacyProcess
        self.restart = restart
        self.onFailure = onFailure
    }

    func completed(_ message: AgentMessage) async {
        guard
            [.failed, .succeeded].contains(message.status), message.completedAt != nil,
            message.nativeEvent != nil, message.nativeEvent?.kind != .interrupted, !message.instance.conversationID.isEmpty else { return }
        do {
            guard try await eligible(message) else { return }
            var attempts = try load()
            let sameConversation: (Attempt) -> Bool = {
                $0.agentID == message.agentID && $0.pluginID == message.instance.pluginID
                    && $0.conversationID == message.instance.conversationID
            }
            let failure = AgentAuthenticationFailure.matches(pluginID: message.instance.pluginID, text: message.answer ?? message.issue ?? "")
            guard failure else {
                if message.status == .succeeded, attempts.contains(where: sameConversation) {
                    attempts.removeAll(where: sameConversation)
                    try save(attempts)
                }
                return
            }
            guard try await store.message(message.id)?.recovery == nil else { return }
            // Another Agent can update the shared ledger during the actor hop.
            attempts = try load()
            guard busy.insert(message.agentID).inserted else {
                try await explainSkip(message, reason: "Another automatic recovery is still in progress. Check the Agent terminal before trying again.")
                return
            }
            defer { busy.remove(message.agentID) }
            if let prior = attempts.first(where: { $0.messageID == message.id || (sameConversation($0) && $0.notStarted != true) }) {
                var released = false
                var reason = "A previous recovery attempt already used this conversation's automatic recovery. Open the Agent terminal to use Exit and Resume or sign in again."
                if prior.messageID != message.id, prior.notStarted == nil {
                    reason = "A previous recovery attempt cannot be confirmed as never started. Open the Agent terminal to use Exit and Resume or sign in again."
                    do { released = try await legacyAttemptDidNotStart(prior, for: message) }
                    catch { reason = "The previous recovery could not be checked: \(error.localizedDescription) Open the Agent terminal before trying again." }
                    guard try await eligible(message) else { return }
                    attempts = try load()
                    guard attempts.contains(prior) else {
                        try await explainSkip(message, reason: "The previous recovery record changed while it was being checked. Open the Agent terminal before trying again.")
                        return
                    }
                }
                guard released else {
                    try await explainSkip(message, reason: reason)
                    return
                }
            }
            attempts.removeAll { $0.agentID == message.agentID }
            attempts.append(.init(agentID: message.agentID, pluginID: message.instance.pluginID, conversationID: message.instance.conversationID, messageID: message.id, notStarted: false))
            try save(attempts)
            let retryID = UUID()
            do {
                try await update(.init(retryMessageID: retryID, phase: .restarting), for: message)
                try Task.checkCancellation()
                try await restart(message, retryID) { [self] in
                    try await update(.init(retryMessageID: retryID, phase: .resending), for: message)
                }
                let retry = try await store.message(retryID)
                guard
                    let retry, retry.retryOf == message.id,
                    retry.nativeEvent != nil || [.awaitingAcceptance, .running, .succeeded].contains(retry.status) else {
                    throw AgentRestartError(retry?.issue ?? "The retry was not confirmed as submitted. Check the Agent terminal before sending again.")
                }
                try await update(.init(retryMessageID: retryID, phase: .completed), for: message)
            } catch {
                try await update(.init(retryMessageID: retryID, phase: .failed, detail: error.localizedDescription), for: message)
                if error is PreflightFailure {
                    // Reload after suspension: a newer successful reply may have cleared the budget.
                    var current = try load()
                    if let index = current.firstIndex(where: { $0.messageID == message.id && sameConversation($0) }) {
                        current[index].notStarted = true
                        try save(current)
                    }
                }
            }
        } catch { onFailure("Could not automatically resume Agent: \(error.localizedDescription)") }
    }

    private func legacyAttemptDidNotStart(_ attempt: Attempt, for message: AgentMessage) async throws -> Bool {
        guard
            message.retryOf == nil,
            let original = try await store.message(attempt.messageID), original.retryOf == nil,
            [.failed, .succeeded].contains(original.status), let completed = original.completedAt, completed <= message.createdAt,
            original.nativeEvent != nil, original.nativeEvent?.kind != .interrupted,
            original.agentID == attempt.agentID, original.instance.pluginID == attempt.pluginID,
            original.instance.conversationID == attempt.conversationID,
            original.instance.matchesBinding(message.instance), !original.instance.processRuntimeID.isEmpty,
            original.instance.workingDirectory == message.instance.workingDirectory,
            AgentAuthenticationFailure.matches(pluginID: original.instance.pluginID, text: original.answer ?? original.issue ?? ""),
            let recovery = original.recovery, recovery.phase == .failed,
            // This historical rejection was thrown only by the pre-exit validator.
            recovery.detail == "The Agent is not idle or has unsent input. Its current work and draft were kept.",
            try await store.message(recovery.retryMessageID) == nil else { return false }
        guard try await verifyLegacyProcess(original.instance) else { return false }
        guard try await store.message(original.id) == original else { return false }
        return try await store.message(recovery.retryMessageID) == nil
    }

    private func explainSkip(_ original: AgentMessage, reason: String) async throws {
        let recovery = RichChatMessage.Recovery(retryMessageID: UUID(), phase: .failed, detail: reason)
        try await store.update(original.id) { message in
            guard message.nativeEvent == original.nativeEvent, !message.isPending, message.recovery == nil else { return }
            message.recovery = recovery
        }
    }

    private func update(_ recovery: RichChatMessage.Recovery, for original: AgentMessage) async throws {
        try await store.update(original.id) { message in
            guard message.nativeEvent == original.nativeEvent, !message.isPending else { return }
            message.recovery = recovery
        }
    }

    private func load() throws -> [Attempt] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([Attempt].self, from: Data(contentsOf: file))
    }

    private func save(_ attempts: [Attempt]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(attempts).write(to: file, options: .atomic)
    }
}

extension AgentMessageAutoResume {
    private func folderTrustIndex(for message: AgentMessage, in attempts: [Attempt]) -> Int? {
        let matches = attempts.indices.filter { attempts[$0].agentID == message.agentID || attempts[$0].messageID == message.id }
        guard matches.count == 1, let index = matches.first else { return nil }
        let attempt = attempts[index]
        guard
            attempt.notStarted == false, attempt.folderTrustClaimed != true,
            attempt.agentID == message.agentID, attempt.messageID == message.id,
            attempt.pluginID == message.instance.pluginID, attempt.conversationID == message.instance.conversationID else { return nil }
        return index
    }

    struct StartupFolderTrust: Sendable {
        let message: AgentMessage
        let resumed: AgentWorkflowInstance

        func validate(gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim, messages: AgentMessageService) async throws {
            // The new Host has no pre-restart human input claim. Any edit since
            // the input gate was installed gives the user exclusive control.
            guard claim.generation == 0, try await messages.availability(message.agentID) == nil else { throw CancellationError() }
            try gate.validate(claim)
        }
    }

    /// Pin the persisted process before role refresh can adopt a replacement, and
    /// before message startup collapses both restarting and resending into interrupted.
    func prepareStartupFolderTrust(orbie: OrbieStore) async {
        do {
            let role = try await orbie.load()
            guard
                role.enabled, role.pendingMessageID == nil, let id = role.messageIDs.last,
                let resumed = role.binding, resumed.pluginID == "codex", resumed.workingDirectory == orbie.paths.orbieDirectory.path,
                let message = try await store.message(id), let recovery = message.recovery,
                recovery.phase == .restarting || (recovery.phase == .failed && recovery.detail == Self.startupTimeout),
                message.retryOf == nil, message.chatDelivery == nil, [.succeeded, .failed].contains(message.status),
                let completed = message.completedAt, let event = message.nativeEvent, event.kind != .interrupted,
                AgentAuthenticationFailure.matches(pluginID: message.instance.pluginID, text: message.answer ?? message.issue ?? ""),
                resumed.pluginID == message.instance.pluginID, resumed.agentID == message.agentID,
                resumed.workspacePane.isSamePane(as: message.instance.workspacePane),
                resumed.paneID == message.instance.paneID, resumed.processRuntimeID != message.instance.processRuntimeID,
                resumed.conversationID.isEmpty || resumed.matchesConversation(message.instance),
                let started = AgentSessionIdentityClient.startDate(runtimeID: resumed.processRuntimeID, processID: resumed.processID),
                // A later manual resume of the same conversation must not inherit a timed-out attempt.
                started >= completed, started <= completed.addingTimeInterval(60),
                try await store.message(recovery.retryMessageID) == nil,
                try folderTrustIndex(for: message, in: load()) != nil else { return }
            startupFolderTrust = StartupFolderTrust(message: message, resumed: resumed)
        } catch {
            onFailure("Could not check Orbie's previous folder prompt: \(error.localizedDescription)")
        }
    }

    func takeStartupFolderTrust() -> StartupFolderTrust? {
        defer { startupFolderTrust = nil }
        return startupFolderTrust
    }

    /// Consume the one Enter before dispatch. Even a lost tmux acknowledgement
    /// or a Host crash must never authorize the same key a second time.
    func claimFolderTrust(
        for message: AgentMessage, process: AgentProcessBinding, orbie: OrbieStore,
        startup: StartupFolderTrust? = nil
    ) async throws -> Bool {
        if let startup {
            @Dependency(CodexNativeChatClient.self) var native
            guard
                startup.message.id == message.id, process.matches(startup.resumed),
                let tui = await native.binding(startup.resumed.processID, startup.resumed.processRuntimeID),
                tui.runtimeID == process.runtimeID, tui.resumingWithHookBypass == true, tui.conversationID == nil else { return false }
        }
        guard
            let saved = try await store.message(message.id), !saved.isPending,
            saved.instance.matchesBinding(message.instance), saved.nativeEvent == message.nativeEvent,
            saved.instance.workingDirectory == message.instance.workingDirectory, saved.instance.paneID == message.instance.paneID,
            let recovery = saved.recovery, try await store.message(recovery.retryMessageID) == nil else { return false }
        if let startup {
            guard
                let previous = startup.message.recovery,
                recovery.retryMessageID == previous.retryMessageID,
                previous.phase == .restarting ? recovery.phase == .interrupted : recovery == previous,
                saved.completedAt == message.completedAt, saved.retryOf == nil, saved.chatDelivery == nil,
                saved.status == message.status, saved.answer == message.answer, saved.issue == message.issue else { return false }
        } else {
            guard recovery.phase == .restarting else { return false }
        }
        guard try await orbie.authorizesFolderTrust(messageID: message.id, original: message.instance, process: process, atStartup: startup != nil) else { return false }
        var attempts = try load()
        guard let index = folderTrustIndex(for: message, in: attempts) else { return false }
        attempts[index].folderTrustClaimed = true
        try save(attempts)
        return true
    }
}
