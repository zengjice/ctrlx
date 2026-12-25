import CtrlxPluginProtocol
import Foundation

/// The installed bridge journals SDK-verified native messages, never model
/// tokens or speculative idle notifications. It does not edit OpenCode's DB.
public struct OpenCodeWorkflowTranscript: AgentWorkflowTranscriptParser {
    private let conversationID: String
    private let nativeTurnID: String
    private var candidate: String
    private var validSession = false
    private var reading = false
    private var outcome: AgentWorkflowTranscriptOutcome?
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
        guard let outcome else { return nil }
        if case let .succeeded(text) = outcome, !candidate.isEmpty, candidate != text {
            return nil
        }
        return outcome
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

    public mutating func trackActivityEvictions(for ids: Set<String>) {
        activityLog?.trackedEvictionIDs = ids
    }

    public mutating func captureActivity(aligningWith saved: [AgentTurnActivity]) {
        activityLog = .init(aligningWith: saved)
    }

    public mutating func beginAppendingActivity() {
        activityLog?.beginAppending()
    }

    private func user(_ line: Data) throws -> Entry? {
        let entry = try JSONDecoder().decode(Entry.self, from: line)
        guard entry.type == "user", entry.sessionID == conversationID, entry.id?.hasPrefix("msg_") == true else { return nil }
        return entry
    }

    public func isTurnStart(_ line: Data) throws -> Bool {
        try user(line)?.id == nativeTurnID
    }

    public mutating func submittedTurnID(in line: Data) throws -> String? {
        try user(line)?.id
    }

    public func submittedInput(in line: Data) throws -> String? {
        try user(line)?.content
    }

    public mutating func updateCandidate(_ candidate: String) -> AgentWorkflowTranscriptOutcome? {
        self.candidate = candidate
        return recoveredCompletion
    }

    public mutating func consume(_ line: Data) throws -> AgentWorkflowTranscriptOutcome? {
        let entry = try JSONDecoder().decode(Entry.self, from: line)
        if entry.type == "session" {
            validSession = entry.id == conversationID && entry.version == 1
            guard validSession else { throw AgentResumeConfigurationError("The OpenCode transcript belongs to another conversation.") }
            return nil
        }
        guard validSession, entry.sessionID == conversationID else { return nil }
        if entry.type == "user" {
            reading = entry.id == nativeTurnID
            if reading {
                outcome = nil
            }
        } else if reading, entry.parentId == nativeTurnID {
            if entry.type == "result", let content = entry.content {
                switch entry.status {
                case "succeeded": outcome = .succeeded(content)
                case "failed": outcome = .failed(content)
                default: outcome = nil
                }
            } else if entry.type == "activity" {
                hasNativeExecution = true
                activityLog?.recordExecution()
                if let id = entry.id, let name = entry.content {
                    let kind: AgentTurnActivity.Kind = switch name {
                    case "bash": .command
                    case "read",
                         "edit",
                         "write": .file
                    case "websearch",
                         "webfetch": .search
                    default: .tool
                    }
                    activityLog?.record(id: id, kind: kind, text: name, timestamp: AgentTurnActivity.parseTimestamp(entry.timestamp))
                }
            }
        }
        return recoveredCompletion
    }

    private struct Entry: Decodable {
        enum CodingKeys: String, CodingKey {
            case type
            case id
            case parentId
            case version
            case content
            case status
            case timestamp
            case sessionID = "sessionId"
        }

        let type: String
        let id: String?
        let sessionID: String?
        let parentId: String?
        let version: Int?
        let content: String?
        let status: String?
        let timestamp: String?
    }
}
