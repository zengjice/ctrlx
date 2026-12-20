import CtrlxNetworking
import Dependencies
import Foundation
import Observation

public struct OrbieChatSendAttempt: Codable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let hostID: UUID
    public let creationID: UUID?
    public let botRevision: Int?
    public let instance: AgentWorkflowInstance
}

public struct ChatDraftAttachment: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let path: String

    public init(id: UUID = UUID(), name: String, path: String) {
        self.id = id
        self.name = name
        self.path = path
    }
}

public struct OrbieChatDraft: Codable, Equatable, Sendable {
    public var text = ""
    public var attachments: [ChatDraftAttachment] = []
    public var attempt: OrbieChatSendAttempt?
    public init() { }

    public var messageText: String {
        let references = attachments.map { "<\($0.path)>" }.joined(separator: " ")
        return text + (text.isEmpty || references.isEmpty ? "" : "\n\n") + references
    }

    /// Agent Chat frees its editor immediately. Keep the submitted input with its
    /// receipt so a later edit (even identical text) is a separate draft.
    fileprivate struct SubmittedInput: Codable, Equatable, Sendable {
        let text: String
        let attachments: [ChatDraftAttachment]
    }

    fileprivate var submitted: SubmittedInput?

    fileprivate mutating func restoreSubmittedInput() {
        guard let submitted else { return }
        text = [submitted.text, text].filter { !$0.isEmpty }.joined(separator: "\n\n")
        attachments = submitted.attachments + attachments
        self.submitted = nil
    }

    private enum CodingKeys: CodingKey { case text, attachments, attempt, submitted }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try values.decode(String.self, forKey: .text)
        self.attachments = try values.decodeIfPresent([ChatDraftAttachment].self, forKey: .attachments) ?? []
        self.attempt = try values.decodeIfPresent(OrbieChatSendAttempt.self, forKey: .attempt)
        self.submitted = try values.decodeIfPresent(SubmittedInput.self, forKey: .submitted)
    }
}

/// Device-local drafts are independent of the Host's unsent composer text.
@MainActor @Observable
final public class ChatDrafts {
    private var entries: [String: OrbieChatDraft] = [:]
    @ObservationIgnored private let preferences: PreferencesService
    @ObservationIgnored private let namespace: String

    public init(preferences: PreferencesService? = nil, namespace: String = "orbie.chat.draft.") {
        @Dependency(PreferencesService.self) var defaults
        self.preferences = preferences ?? defaults
        self.namespace = namespace
    }

    public func draft(host: String, conversation: String) -> OrbieChatDraft {
        let key = key(host, conversation)
        if let saved = entries[key] {
            return saved
        }
        return preferences.data(forKey: key).flatMap { try? JSONDecoder().decode(OrbieChatDraft.self, from: $0) } ?? .init()
    }

    public func setText(_ text: String, host: String, conversation: String) {
        var draft = draft(host: host, conversation: conversation)
        draft.text = text
        save(draft, host: host, conversation: conversation)
    }

    public func setAttachments(_ attachments: [ChatDraftAttachment], host: String, conversation: String) {
        var draft = draft(host: host, conversation: conversation)
        draft.attachments = attachments
        save(draft, host: host, conversation: conversation)
    }

    public func beginSend(host: String, snapshot: OrbieChatSnapshot) throws -> OrbieChatSendAttempt {
        guard let instance = snapshot.instance else { throw AgentWorkflowError("Wait for the Agent to be ready.") }
        return try beginSend(host: host, conversation: snapshot.conversationID, hostID: snapshot.hostID, instance: instance, creationID: snapshot.creationID, botRevision: snapshot.botRevision)
    }

    public func beginSend(host: String, conversation: String, hostID: UUID, instance: AgentWorkflowInstance, creationID: UUID? = nil, botRevision: Int? = nil, clearComposer: Bool = false) throws -> OrbieChatSendAttempt {
        var draft = draft(host: host, conversation: conversation)
        guard draft.attempt == nil else { throw AgentWorkflowError("Check or retry the previous message before sending another one.") }
        guard
            !draft.messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            draft.messageText.utf8.count <= OrbieChatWire.maximumInputBytes else {
            throw AgentWorkflowError("Enter a message no larger than 32 KB and wait for the Agent to be ready.")
        }
        let attempt = OrbieChatSendAttempt(id: UUID(), text: draft.messageText, hostID: hostID, creationID: creationID, botRevision: botRevision, instance: instance)
        draft.attempt = attempt
        if clearComposer {
            draft.submitted = .init(text: draft.text, attachments: draft.attachments)
            draft.text = ""
            draft.attachments = []
        }
        save(draft, host: host, conversation: conversation)
        return attempt
    }

    func restoreUnconfirmedInput(_ id: UUID, host: String, conversation: String) {
        var draft = draft(host: host, conversation: conversation)
        // A late receipt may still succeed. Keep any newer draft separate.
        guard draft.attempt?.id == id, draft.submitted != nil, draft.text.isEmpty, draft.attachments.isEmpty else { return }
        draft.restoreSubmittedInput()
        save(draft, host: host, conversation: conversation)
    }

    public func acknowledge(_ id: UUID, failed: Bool, host: String, conversation: String) {
        var draft = draft(host: host, conversation: conversation)
        guard let attempt = draft.attempt, attempt.id == id else { return }
        if failed {
            draft.restoreSubmittedInput()
        } else if draft.submitted == nil, draft.messageText == attempt.text {
            draft.text = ""
            draft.attachments = []
        }
        draft.submitted = nil
        draft.attempt = nil
        save(draft, host: host, conversation: conversation)
    }

    public func discardAttempt(host: String, conversation: String) {
        var draft = draft(host: host, conversation: conversation)
        draft.restoreSubmittedInput()
        draft.attempt = nil
        save(draft, host: host, conversation: conversation)
    }

    public func synchronize(host: String, snapshot: OrbieChatSnapshot, requested: String) throws -> String {
        guard snapshot.conversationID == requested || snapshot.redirectedFrom == requested else {
            throw AgentWorkflowError("The Host returned another conversation. Reload before continuing.")
        }
        var previous = snapshot.previousConversationIDs ?? []
        if requested != snapshot.conversationID, !previous.contains(requested) {
            previous.append(requested)
        }
        for id in previous {
            try migrate(host: host, from: id, to: snapshot.conversationID)
        }
        return snapshot.conversationID
    }

    public func migrate(host: String, from previous: String, to current: String) throws {
        guard previous != current else { return }
        let old = draft(host: host, conversation: previous)
        guard !old.text.isEmpty || !old.attachments.isEmpty || old.attempt != nil else { return }
        var merged = draft(host: host, conversation: current)
        if let oldAttempt = old.attempt, let newAttempt = merged.attempt, oldAttempt.id != newAttempt.id {
            throw AgentWorkflowError("Both conversations have unconfirmed sends. Check or discard those retries before merging their drafts.")
        }
        if merged.text.isEmpty {
            merged.text = old.text
        } else if !old.text.isEmpty, merged.text != old.text {
            merged.text += "\n\n" + old.text
        }
        merged.attempt = merged.attempt ?? old.attempt
        merged.submitted = merged.submitted ?? old.submitted
        for attachment in old.attachments where !merged.attachments.contains(where: { $0.id == attachment.id }) {
            merged.attachments.append(attachment)
        }
        save(merged, host: host, conversation: current)
        let oldKey = key(host, previous)
        entries.removeValue(forKey: oldKey)
        preferences.setData(value: nil, forKey: oldKey)
    }

    private func key(_ host: String, _ conversation: String) -> String {
        namespace + Data((host + "\0" + conversation).utf8).base64EncodedString()
    }

    private func save(_ draft: OrbieChatDraft, host: String, conversation: String) {
        let key = key(host, conversation)
        entries[key] = draft
        // These value types contain only synthesized Codable strings and UUIDs.
        guard let data = try? JSONEncoder().encode(draft) else { return }
        preferences.setData(value: data, forKey: key)
    }
}

public typealias OrbieChatDrafts = ChatDrafts
