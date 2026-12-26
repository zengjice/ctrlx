import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Antigravity's assistant rows are not durable execution-end evidence. A real
/// Stop is required, including after Host restart; its text must match the log.
public struct AntigravityWorkflowTranscript: AgentWorkflowTranscriptParser {
    private let nativeTurnID: String
    private var candidate: String
    private var reading = false
    private var expectedStepIndex: Int?
    private var turnCorrupted = false
    private var answer: String?
    private var activityLog: AgentTurnActivityLog?
    private var hasNativeExecution = false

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
        guard !turnCorrupted, !candidate.isEmpty, answer == candidate else { return nil }
        return .succeeded(candidate)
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
                guard reading else { return nil }
                guard let step = entry.step_index, step == expectedStepIndex else {
                    invalidateTurn()
                    return nil
                }
                expectedStepIndex = step + 1
                answer = nil
                return nil
            }
            if let matched = try input(line), matched.id == nativeTurnID {
                reading = true
                turnCorrupted = false
                answer = nil
                if let step = entry.step_index {
                    expectedStepIndex = step + 1
                } else {
                    invalidateTurn()
                }
                return nil
            }
            if reading {
                if let step = entry.step_index, step == expectedStepIndex {
                    reading = false
                    expectedStepIndex = nil
                } else {
                    invalidateTurn()
                }
            }
            return nil
        }
        guard reading else { return nil }
        let truncated = entry.truncated_fields ?? []
        if entry.type == "PLANNER_RESPONSE", truncated.contains("tool_calls") {
            hasNativeExecution = true
            activityLog?.recordExecution()
        }
        for (index, tool) in (entry.tool_calls ?? []).enumerated() {
            hasNativeExecution = true
            activityLog?.recordExecution()
            let kind: AgentTurnActivity.Kind = switch tool.name {
            case "run_command": .command
            case "read_file",
                 "write_file",
                 "edit_file": .file
            case "search_web": .search
            default: .tool
            }
            if let step = entry.step_index {
                activityLog?.record(id: "step-\(step)-tool-\(index)", kind: kind, text: tool.summary, timestamp: AgentTurnActivity.parseTimestamp(entry.created_at))
            }
        }
        guard
            let step = entry.step_index,
            step == expectedStepIndex,
            AntigravityNativeReplyReader.knownNonInputRecordTypes.contains(entry.type),
            entry.source.map({ !$0.isEmpty && !$0.hasPrefix("USER_") }) ?? true else {
            invalidateTurn()
            return nil
        }
        expectedStepIndex = step + 1
        if entry.type == "PLANNER_RESPONSE" {
            let isComplete = entry.status == "DONE"
                && (entry.tool_calls?.isEmpty ?? true)
                && !truncated.contains("content")
                && !truncated.contains("tool_calls")
            answer = isComplete ? entry.content : nil
        }
        return recoveredCompletion
    }

    private mutating func invalidateTurn() {
        turnCorrupted = true
        answer = nil
        reading = false
        expectedStepIndex = nil
    }

    private struct Entry: Decodable {
        let step_index: Int?
        let type: String
        let source: String?
        let status: String?
        let created_at: String?
        let content: String?
        let tool_calls: [Tool]?
        let truncated_fields: [String]?
    }

    private struct Tool: Decodable {
        let name: String
        let args: JSONValue?

        var summary: String {
            let fields = args?.objectValue ?? [:]
            switch name {
            case "run_command":
                let command = fields["CommandLine"]?.stringValue?.split(whereSeparator: \.isWhitespace).first.map(String.init)
                let safe = command.flatMap { value in
                    value.count > 64 || value.count > 256 || value.wholeMatch(of: /[a-zA-Z0-9_\/.+-]+/) == nil ? nil : String(URL(fileURLWithPath: value).lastPathComponent.prefix(64))
                }
                return safe.map { "Ran \($0)" } ?? "Ran a command"
            case "read_file",
                 "write_file",
                 "edit_file":
                let path = fields["Path"]?.stringValue ?? fields["file_path"]?.stringValue ?? fields["FilePath"]?.stringValue ?? fields["TargetFile"]?.stringValue
                let action = name == "read_file" ? "Read" : "Edited"
                return path.map { "\(action) \(URL(fileURLWithPath: $0).lastPathComponent)" } ?? "\(action) a file"
            case "search_web": return "Searched the web"
            default: return "Called \(name)"
            }
        }
    }
}
