import CtrlxPluginProtocol
import Foundation

/// Pi's settled marker is appended by the native extension after retries and
/// queued work finish. Individual assistant messages are not terminal evidence.
public struct PiWorkflowTranscript: AgentWorkflowTranscriptParser {
    private let conversationID: String
    private let nativeTurnID: String
    private var candidate: String
    private var verifiedSession = false
    private var turnEntries: Set<String> = []
    private var outcome: AgentWorkflowTranscriptOutcome?
    private var lastAssistant: (text: String, stopReason: String?)?
    private var activityLog: AgentTurnActivityLog?
    private var hasNativeExecution = false

    public init(conversationID: String, nativeTurnID: String, candidate: String = "") {
        self.conversationID = conversationID
        self.nativeTurnID = nativeTurnID
        self.candidate = candidate
    }

    public var startMarkers: [String] {
        ["\"user\""]
    }

    public var readsSessionHeader: Bool {
        true
    }

    public var tracksCompletionAtEnd: Bool {
        true
    }

    public var recoveredCompletion: AgentWorkflowTranscriptOutcome? {
        matchingOutcome
    }

    public var activity: [AgentTurnActivity] {
        activityLog?.entries ?? []
    }

    public var evictedActivityIDs: Set<String> {
        activityLog?.evictedActivityIDs ?? []
    }

    public var recordedActivityKinds: Set<AgentTurnActivity.Kind> {
        activityLog?.recordedKinds ?? []
    }

    public var recordedExecutionActivity: Bool {
        hasNativeExecution || activityLog?.recordedExecutionActivity == true
    }

    public mutating func captureActivity(aligningWith saved: [AgentTurnActivity]) {
        activityLog = .init(aligningWith: saved)
    }

    public mutating func beginAppendingActivity() {
        activityLog?.beginAppending()
    }

    public mutating func trackActivityEvictions(for ids: Set<String>) {
        activityLog?.trackedEvictionIDs = ids
    }

    public func isTurnStart(_ line: Data) throws -> Bool {
        try user(line)?.id == nativeTurnID
    }

    public mutating func submittedTurnID(in line: Data) throws -> String? {
        try user(line)?.id
    }

    public func submittedInput(in line: Data) throws -> String? {
        try user(line)?.text
    }

    private func user(_ line: Data) throws -> (id: String, text: String)? {
        let entry = try JSONDecoder().decode(Entry.self, from: line)
        guard entry.type == "message", entry.message?.role == "user", let id = entry.id else { return nil }
        return (id, entry.message?.text ?? "")
    }

    public mutating func updateCandidate(_ candidate: String) -> AgentWorkflowTranscriptOutcome? {
        self.candidate = candidate
        return matchingOutcome
    }

    private var matchingOutcome: AgentWorkflowTranscriptOutcome? {
        guard let outcome else { return nil }
        if case let .succeeded(text) = outcome, !candidate.isEmpty, candidate != text {
            return nil
        }
        return outcome
    }

    public mutating func consume(_ line: Data) throws -> AgentWorkflowTranscriptOutcome? {
        let entry = try JSONDecoder().decode(Entry.self, from: line)
        if entry.type == "session" {
            verifiedSession = entry.id == conversationID && entry.version == 3
            return nil
        }
        guard verifiedSession, let id = entry.id else { return nil }
        if entry.type == "message", entry.message?.role == "user" {
            if id == nativeTurnID {
                turnEntries = [id]
                outcome = nil
                lastAssistant = nil
            } else if entry.parentId.map(turnEntries.contains) == true, outcome == nil {
                outcome = .failed("pi was interrupted by a new input before this turn settled.")
            }
            return nil
        }
        guard entry.parentId.map(turnEntries.contains) == true else { return nil }
        turnEntries.insert(id)
        if entry.type == "custom", entry.customType == "ctrlx.turn_end", entry.data?.nativeTurnID == nativeTurnID {
            outcome = nil
            if entry.data?.outcome == "succeeded", let text = entry.data?.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard lastAssistant?.stopReason == "stop", lastAssistant?.text == text else { return nil }
                outcome = .succeeded(text)
            } else {
                outcome = .failed(entry.data?.text ?? "pi ended without a final answer.")
            }
        } else if entry.type == "message", let message = entry.message, message.role == "assistant" {
            // A later message invalidates an earlier settled result in this branch.
            outcome = nil
            lastAssistant = (message.text, message.stopReason)
            for part in message.content?.blocks ?? [] where part.type == "toolCall" {
                hasNativeExecution = true
                activityLog?.recordExecution()
                guard let toolID = part.id else { continue }
                let kind: AgentTurnActivity.Kind = switch part.name {
                case "bash": .command
                case "read",
                     "write",
                     "edit": .file
                case "grep",
                     "find",
                     "ls": .search
                default: .tool
                }
                activityLog?.record(id: toolID, kind: kind, text: part.name ?? "Tool", timestamp: entry.timestamp.flatMap(AgentTurnActivity.parseTimestamp))
            }
        }
        return matchingOutcome
    }

    private struct Entry: Decodable {
        let type: String
        let version: Int?
        let id: String?
        let parentId: String?
        let timestamp: String?
        let message: Message?
        let customType: String?
        let data: End?

        private enum CodingKeys: String, CodingKey { case type, version, id, parentId, timestamp, message, customType, data }
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.type = try values.decode(String.self, forKey: .type)
            self.version = try values.decodeIfPresent(Int.self, forKey: .version)
            self.id = try values.decodeIfPresent(String.self, forKey: .id)
            self.parentId = try values.decodeIfPresent(String.self, forKey: .parentId)
            self.timestamp = try values.decodeIfPresent(String.self, forKey: .timestamp)
            self.message = type == "message" ? try values.decodeIfPresent(Message.self, forKey: .message) : nil
            self.customType = try values.decodeIfPresent(String.self, forKey: .customType)
            self.data = customType == "ctrlx.turn_end" ? try values.decodeIfPresent(End.self, forKey: .data) : nil
        }
    }

    private struct End: Decodable {
        let nativeTurnID: String?
        let outcome: String?
        let text: String?
    }

    private struct Message: Decodable {
        let role: String
        let content: Content?
        let stopReason: String?
        var text: String {
            guard let content else { return "" }
            if let text = content.string {
                return text
            }
            let blocks = content.blocks ?? []
            let images = blocks.filter { $0.type == "image" }.indices.map { "[Image #\($0 + 1)]" }.joined(separator: " ")
            return images + blocks.compactMap { $0.type == "text" ? $0.text : nil }.joined(separator: "\n")
        }
    }

    private struct Content: Decodable {
        let string: String?
        let blocks: [Block]?
        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let text = try? value.decode(String.self) {
                self.string = text
                self.blocks = nil
            } else {
                self.string = nil
                self.blocks = try value.decode([Block].self)
            }
        }
    }

    private struct Block: Decodable {
        let type: String
        let id: String?
        let name: String?
        let text: String?
    }
}
