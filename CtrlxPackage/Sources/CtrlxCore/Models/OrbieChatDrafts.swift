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
    public let followUpParentID: UUID?

    public init(id: UUID, text: String, hostID: UUID, creationID: UUID?, botRevision: Int? = nil, instance: AgentWorkflowInstance, followUpParentID: UUID? = nil) {
        self.id = id
        self.text = text
        self.hostID = hostID
        self.creationID = creationID
        self.botRevision = botRevision
        self.instance = instance
        self.followUpParentID = followUpParentID
    }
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

    public var hasUnsentInput: Bool {
        !text.isEmpty || !attachments.isEmpty || attempt != nil
    }

    /// Agent Chat frees its editor immediately. Keep the submitted input with its
    /// receipt so a later edit (even identical text) is a separate draft.
    fileprivate struct SubmittedInput: Codable, Equatable, Sendable {
        package let text: String
        package let attachments: [ChatDraftAttachment]
    }

    /// Tracks which attempt currently owns the unedited editor contents so late
    /// receipts never clear retyped identical text or legacy unattributed drafts.
    fileprivate struct EditorAttempt: Codable, Equatable, Sendable {
        package let id: UUID
        package let editVersion: Int
    }

    fileprivate var submitted: SubmittedInput?
    fileprivate var editVersion = 0
    fileprivate var editorAttempt: EditorAttempt?
    fileprivate var migratedMarkers: [String]?

    fileprivate mutating func restoreSubmittedInput() {
        guard let submitted else { return }
        text = [submitted.text, text].filter { !$0.isEmpty }.joined(separator: "\n\n")
        attachments = submitted.attachments + attachments
        self.submitted = nil
    }

    private enum CodingKeys: CodingKey { case text, attachments, attempt, submitted, editVersion, editorAttempt, migratedMarkers }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try values.decode(String.self, forKey: .text)
        self.attachments = try values.decodeIfPresent([ChatDraftAttachment].self, forKey: .attachments) ?? []
        self.attempt = try values.decodeIfPresent(OrbieChatSendAttempt.self, forKey: .attempt)
        self.submitted = try values.decodeIfPresent(SubmittedInput.self, forKey: .submitted)
        self.editVersion = try values.decodeIfPresent(Int.self, forKey: .editVersion) ?? 0
        self.editorAttempt = try values.decodeIfPresent(EditorAttempt.self, forKey: .editorAttempt)
        self.migratedMarkers = try values.decodeIfPresent([String].self, forKey: .migratedMarkers)
    }
}

/// Device-local drafts are independent of the Host's unsent composer text.
@MainActor @Observable
final public class ChatDrafts {
    private var entries: [String: OrbieChatDraft] = [:]
    @ObservationIgnored package let preferences: PreferencesService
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

    public func persistedDraft(host: String, conversation: String, namespace overrideNamespace: String? = nil) -> OrbieChatDraft {
        let storageKey = key(host, conversation, namespace: overrideNamespace)
        return preferences.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(OrbieChatDraft.self, from: $0) } ?? .init()
    }

    public func setText(_ text: String, host: String, conversation: String) {
        var draft = draft(host: host, conversation: conversation)
        guard draft.text != text else { return }
        draft.text = text
        draft.editVersion += 1
        save(draft, host: host, conversation: conversation)
    }

    public func setAttachments(_ attachments: [ChatDraftAttachment], host: String, conversation: String) {
        var draft = draft(host: host, conversation: conversation)
        guard draft.attachments != attachments else { return }
        draft.attachments = attachments
        draft.editVersion += 1
        save(draft, host: host, conversation: conversation)
    }

    public func beginSend(host: String, snapshot: OrbieChatSnapshot, fixedID: UUID? = nil, followUpParentID: UUID? = nil, clearComposer: Bool = false) throws -> OrbieChatSendAttempt {
        guard let instance = snapshot.instance else { throw AgentWorkflowError("Wait for the Agent to be ready.") }
        return try beginSend(
            host: host,
            conversation: snapshot.conversationID,
            hostID: snapshot.hostID,
            instance: instance,
            creationID: snapshot.creationID,
            botRevision: snapshot.botRevision,
            fixedID: fixedID,
            followUpParentID: followUpParentID,
            clearComposer: clearComposer
        )
    }

    public func beginSend(
        host: String,
        conversation: String,
        hostID: UUID,
        instance: AgentWorkflowInstance,
        creationID: UUID? = nil,
        botRevision: Int? = nil,
        fixedID: UUID? = nil,
        followUpParentID: UUID? = nil,
        clearComposer: Bool = false
    ) throws -> OrbieChatSendAttempt {
        var draft = draft(host: host, conversation: conversation)
        guard draft.attempt == nil else { throw AgentWorkflowError("Check or discard the previous message before sending another one.") }
        guard
            !draft.messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            draft.messageText.utf8.count <= OrbieChatWire.maximumInputBytes else {
            throw AgentWorkflowError("Enter a message no larger than 32 KB and wait for the Agent to be ready.")
        }
        let attempt = OrbieChatSendAttempt(id: fixedID ?? UUID(), text: draft.messageText, hostID: hostID, creationID: creationID, botRevision: botRevision, instance: instance, followUpParentID: followUpParentID)
        draft.attempt = attempt
        if clearComposer {
            draft.submitted = .init(text: draft.text, attachments: draft.attachments)
            draft.text = ""
            draft.attachments = []
            draft.editorAttempt = nil
        } else {
            draft.editorAttempt = .init(id: attempt.id, editVersion: draft.editVersion)
        }
        save(draft, host: host, conversation: conversation)
        return attempt
    }

    package func restoreUnconfirmedInput(_ id: UUID, host: String, conversation: String) {
        var draft = draft(host: host, conversation: conversation)
        // A late receipt may still succeed. Keep any newer draft separate.
        guard draft.attempt?.id == id, draft.submitted != nil, draft.text.isEmpty, draft.attachments.isEmpty else { return }
        draft.restoreSubmittedInput()
        draft.editorAttempt = .init(id: id, editVersion: draft.editVersion)
        save(draft, host: host, conversation: conversation)
    }

    public func acknowledge(_ id: UUID, failed: Bool, host: String, conversation: String) {
        var draft = draft(host: host, conversation: conversation)
        guard let attempt = draft.attempt, attempt.id == id else { return }
        if failed {
            draft.restoreSubmittedInput()
        } else if draft.submitted == nil, let owned = draft.editorAttempt, owned.id == id, owned.editVersion == draft.editVersion {
            draft.text = ""
            draft.attachments = []
        }
        draft.submitted = nil
        draft.attempt = nil
        draft.editorAttempt = nil
        save(draft, host: host, conversation: conversation)
    }

    public func discardAttempt(host: String, conversation: String) {
        var draft = draft(host: host, conversation: conversation)
        draft.restoreSubmittedInput()
        draft.attempt = nil
        draft.editorAttempt = nil
        save(draft, host: host, conversation: conversation)
    }

    /// Idempotently migrates a legacy role draft in a single encoded write with its
    /// marker, verifying persistence by reading back from storage before returning true.
    @discardableResult
    public func migrateLegacyText(_ text: String, marker: String, host: String, conversation: String) -> Bool {
        var draft = draft(host: host, conversation: conversation)
        if draft.migratedMarkers?.contains(marker) == true {
            return true
        }
        if !text.isEmpty {
            if draft.text.isEmpty {
                draft.text = text
            } else if draft.text != text {
                draft.text += "\n\n" + text
            }
            draft.editVersion += 1
            draft.editorAttempt = nil
        }
        draft.migratedMarkers = (draft.migratedMarkers ?? []) + [marker]
        save(draft, host: host, conversation: conversation)
        guard
            let data = preferences.data(forKey: key(host, conversation)),
            let verified = try? JSONDecoder().decode(OrbieChatDraft.self, from: data),
            verified.migratedMarkers?.contains(marker) == true else { return false }
        return text.isEmpty || !verified.text.isEmpty
    }

    /// Applies a creation's initial draft at most once per creation ID so clearing it
    /// never refills it on a later refresh.
    public func applyInitialDraftIfNeeded(_ text: String, creationID: UUID, host: String, conversation: String) {
        guard !text.isEmpty else { return }
        let markerKey = initializationKey(host, creationID)
        guard preferences.data(forKey: markerKey) == nil else { return }
        preferences.setData(value: Data([1]), forKey: markerKey)
        var draft = draft(host: host, conversation: conversation)
        guard draft.text.isEmpty, draft.attachments.isEmpty, draft.attempt == nil, draft.editVersion == 0 else { return }
        draft.text = text
        draft.editVersion += 1
        save(draft, host: host, conversation: conversation)
    }

    /// Consumes a local draft only when it has no unconfirmed attempt and matches the
    /// exact delegated initial text (used exclusively by local Mac CLI delegation).
    public func consumeLocalInitialDraft(_ expectedText: String, host: String, conversation: String) {
        let current = draft(host: host, conversation: conversation)
        guard current.attempt == nil, current.attachments.isEmpty, current.text == expectedText else { return }
        setText("", host: host, conversation: conversation)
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
        guard !old.text.isEmpty || !old.attachments.isEmpty || old.attempt != nil || old.migratedMarkers?.isEmpty == false else { return }
        var merged = draft(host: host, conversation: current)
        if let oldAttempt = old.attempt, let newAttempt = merged.attempt, oldAttempt.id != newAttempt.id {
            throw AgentWorkflowError("Both conversations have unconfirmed sends. Check or discard those retries before merging their drafts.")
        }
        let oldHadContent = !old.text.isEmpty || !old.attachments.isEmpty
        let mergedHadContent = !merged.text.isEmpty || !merged.attachments.isEmpty
        if merged.text.isEmpty {
            merged.text = old.text
        } else if !old.text.isEmpty, merged.text != old.text {
            merged.text += "\n\n" + old.text
        }
        for attachment in old.attachments where !merged.attachments.contains(where: { $0.id == attachment.id }) {
            merged.attachments.append(attachment)
        }
        if !mergedHadContent, oldHadContent {
            merged.editVersion = max(merged.editVersion, old.editVersion)
            merged.editorAttempt = (merged.attempt == nil || merged.attempt?.id == old.editorAttempt?.id) ? old.editorAttempt : nil
        } else if mergedHadContent, oldHadContent {
            merged.editVersion = max(merged.editVersion, old.editVersion) + 1
            merged.editorAttempt = nil
        }
        if let markers = old.migratedMarkers {
            var combined = merged.migratedMarkers ?? []
            for marker in markers where !combined.contains(marker) {
                combined.append(marker)
            }
            merged.migratedMarkers = combined
        }
        merged.attempt = merged.attempt ?? old.attempt
        merged.submitted = merged.submitted ?? old.submitted
        save(merged, host: host, conversation: current)
        let oldKey = key(host, previous)
        entries.removeValue(forKey: oldKey)
        preferences.setData(value: nil, forKey: oldKey)
    }

    private func key(_ host: String, _ conversation: String, namespace overrideNamespace: String? = nil) -> String {
        (overrideNamespace ?? namespace) + Data((host + "\0" + conversation).utf8).base64EncodedString()
    }

    private func initializationKey(_ host: String, _ creationID: UUID) -> String {
        namespace + "init." + Data((host + "\0" + creationID.uuidString).utf8).base64EncodedString()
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
