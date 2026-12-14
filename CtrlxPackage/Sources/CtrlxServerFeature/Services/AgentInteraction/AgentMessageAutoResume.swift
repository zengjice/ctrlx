import CtrlxNetworking
import Foundation

/// One restart per native conversation until a later verified reply succeeds.
/// Persist before exit: an interrupted launch is never replayed after Host restart.
actor AgentMessageAutoResume {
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
        skipStartupUpdate: @Sendable () async throws -> Bool = { false },
        snapshot: @Sendable () async throws -> [AgentWorkflowInstance],
        inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    ) async throws -> AgentWorkflowInstance {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var skippedStartupUpdate = false
        while true {
            try Task.checkCancellation()
            try await validate()
            do {
                if !skippedStartupUpdate {
                    skippedStartupUpdate = try await skipStartupUpdate()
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
                throw AgentRestartError("The resumed Agent did not become ready. Check its terminal; nothing was retried.")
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
        return orbiters.agents.contains { $0.messageIDs.last == message.id && matches($0.binding) }
    }

    private struct Attempt: Codable, Sendable {
        let agentID: AgentID
        let pluginID: String
        let conversationID: String
        let messageID: UUID
        var notStarted: Bool?
    }

    private let file: URL
    private let store: AgentMessageStore
    private let eligible: @Sendable (AgentMessage) async throws -> Bool
    private let restart: @Sendable (AgentMessage, UUID, @escaping @Sendable () async throws -> Void) async throws -> Void
    private let onFailure: @Sendable (String) -> Void
    private var busy = Set<AgentID>()

    init(
        file: URL, store: AgentMessageStore,
        eligible: @escaping @Sendable (AgentMessage) async throws -> Bool,
        restart: @escaping @Sendable (AgentMessage, UUID, @escaping @Sendable () async throws -> Void) async throws -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.file = file
        self.store = store
        self.eligible = eligible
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
            guard busy.insert(message.agentID).inserted else { return }
            defer { busy.remove(message.agentID) }
            guard
                !attempts.contains(where: {
                    $0.messageID == message.id || (sameConversation($0) && $0.notStarted != true)
                }) else { return }
            attempts.removeAll { $0.agentID == message.agentID }
            attempts.append(.init(agentID: message.agentID, pluginID: message.instance.pluginID, conversationID: message.instance.conversationID, messageID: message.id))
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
