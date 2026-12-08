import CtrlxNetworking
import Foundation

/// One restart per native conversation until a later verified reply succeeds.
/// Persist before exit: an interrupted launch is never replayed after Host restart.
actor AgentMessageAutoResume {
    static func belongsToLatestRoleMessage(_ message: AgentMessage, orbie: OrbieRecord, orbiters: OrbiterIndex) -> Bool {
        guard orbie.enabled else { return false }
        let matches: (AgentWorkflowInstance?) -> Bool = { binding in
            guard let binding else { return false }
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
    }

    private let file: URL
    private let store: AgentMessageStore
    private let eligible: @Sendable (AgentMessage) async throws -> Bool
    private let restart: @Sendable (AgentMessage) async throws -> Void
    private let onFailure: @Sendable (String) -> Void
    private var busy = Set<AgentID>()

    init(
        file: URL, store: AgentMessageStore,
        eligible: @escaping @Sendable (AgentMessage) async throws -> Bool,
        restart: @escaping @Sendable (AgentMessage) async throws -> Void,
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
            guard !attempts.contains(where: sameConversation) else { return }
            attempts.removeAll { $0.agentID == message.agentID }
            attempts.append(.init(agentID: message.agentID, pluginID: message.instance.pluginID, conversationID: message.instance.conversationID, messageID: message.id))
            try save(attempts)
            do {
                try Task.checkCancellation()
                try await restart(message)
                try await notice("Automatically exited and resumed this Agent. The previous message was not sent again. If sign-in is still expired, sign in again in its terminal.", for: message)
            } catch {
                try await notice("Automatic Exit and Resume could not finish: \(error.localizedDescription)", for: message)
            }
        } catch { onFailure("Could not automatically resume Agent: \(error.localizedDescription)") }
    }

    private func notice(_ text: String, for original: AgentMessage) async throws {
        try await store.update(original.id) { message in
            guard message.nativeEvent == original.nativeEvent, !message.isPending else { return }
            message.issue = [original.issue, text].compactMap { $0 }.joined(separator: "\n\n")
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
