import CtrlxPluginProtocol
import Foundation

/// Antigravity's assistant rows are not durable execution-end evidence. A real
/// Stop is required, including after Host restart; its text must match the log.
public struct AntigravityWorkflowTranscript: AgentWorkflowTranscriptParser {
    private let nativeTurnID: String
    private var candidate: String
    private var reading = false
    private var answer: String?
    private var activityLog: AgentTurnActivityLog?

    public init(nativeTurnID: String, candidate: String = "") {
        self.nativeTurnID = nativeTurnID
        self.candidate = candidate
    }

    public var startMarkers: [String] {
        ["\"USER_INPUT\""]
    }

    public var tracksCompletionAtEnd: Bool {
        true
    }

    public var recoveredCompletion: AgentWorkflowTranscriptOutcome? {
        guard !candidate.isEmpty, answer == candidate else { return nil }
        return .succeeded(candidate)
    }

    public var activity: [AgentTurnActivity] {
        activityLog?.entries ?? []
    }

    public var evictedActivityIDs: Set<String> {
        activityLog?.evictedActivityIDs ?? []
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
        try input(line)?.id == nativeTurnID
    }

    public mutating func submittedTurnID(in line: Data) throws -> String? {
        try input(line)?.id
    }

    public func submittedInput(in line: Data) throws -> String? {
        try input(line)?.text
    }

    private func input(_ line: Data) throws -> (id: String, text: String)? {
        let entry = try JSONDecoder().decode(Entry.self, from: line)
        guard entry.type == "USER_INPUT", entry.source == "USER_EXPLICIT", let index = entry.step_index, index >= 0 else { return nil }
        let content = entry.content ?? ""
        let prefix = "<USER_REQUEST>\n"
        let suffix = "\n</USER_REQUEST>"
        let text: String
        if content.hasPrefix(prefix), let end = content.range(of: suffix, options: .backwards) {
            text = String(content[content.index(content.startIndex, offsetBy: prefix.count)..<end.lowerBound])
        } else {
            text = content
        }
        return ("step-\(index)", text)
    }

    public mutating func updateCandidate(_ candidate: String) -> AgentWorkflowTranscriptOutcome? {
        self.candidate = candidate
        return recoveredCompletion
    }

    public mutating func consume(_ line: Data) throws -> AgentWorkflowTranscriptOutcome? {
        let entry = try JSONDecoder().decode(Entry.self, from: line)
        if entry.type == "USER_INPUT" {
            if entry.source == "SYSTEM_SDK" {
                if reading {
                    answer = nil
                }
                return nil
            }
            reading = try input(line)?.id == nativeTurnID
            if reading {
                answer = nil
            }
            return nil
        }
        guard reading else { return nil }
        if entry.type == "PLANNER_RESPONSE" {
            answer = entry.status == "DONE" && (entry.tool_calls?.isEmpty ?? true) ? entry.content : nil
        }
        for (index, tool) in (entry.tool_calls ?? []).enumerated() {
            let kind: AgentTurnActivity.Kind = switch tool.name {
            case "run_command": .command
            case "read_file",
                 "write_file",
                 "edit_file": .file
            case "search_web": .search
            default: .tool
            }
            if let step = entry.step_index {
                activityLog?.record(id: "step-\(step)-tool-\(index)", kind: kind, text: tool.name, timestamp: AgentTurnActivity.parseTimestamp(entry.created_at))
            }
        }
        return recoveredCompletion
    }

    private struct Entry: Decodable {
        let step_index: Int?
        let type: String
        let source: String?
        let status: String?
        let created_at: String?
        let content: String?
        let tool_calls: [Tool]?
    }

    private struct Tool: Decodable { let name: String }
}
