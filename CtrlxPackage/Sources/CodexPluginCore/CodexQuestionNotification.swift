import CtrlxNetworking
import Foundation

/// Codex emits these hooks independently of whether a terminal is being viewed.
struct CodexQuestionNotification {
    let callID: String
    let notification: NotificationSpec
    let form: AgentChatForm
    let isAsync: Bool
    let isSecret: Bool

    static func resolvedIDs(payload: Data) -> [String] {
        guard let hook = try? JSONDecoder().decode(ResolutionHook.self, from: payload) else { return [] }
        if let id = hook.callID, !id.isEmpty {
            let synchronous = ["request_user_input", "functions.request_user_input", "AskUserQuestion"]
            if hook.eventName == "PostToolUseFailure" || (hook.eventName == "PostToolUse" && synchronous.contains(hook.toolName ?? "")) {
                return ["\(hook.sessionID):\(id)"]
            }
        }
        // Async tools return before the answer. Only the correlated reply closes them.
        guard
            hook.eventName == "UserPromptSubmit", let prompt = hook.prompt,
            let start = prompt.range(of: "<send_user_message_question_reply>"),
            let end = prompt.range(of: "</send_user_message_question_reply>", range: start.upperBound..<prompt.endIndex),
            let replies = try? JSONDecoder().decode([Reply].self, from: Data(prompt[start.upperBound..<end.lowerBound].utf8)) else { return [] }
        return replies.compactMap { reply in
            guard
                let item = try? JSONDecoder().decode([JSONValue].self, from: Data(reply.questionItemId.utf8)),
                item.count >= 2, case let .string(tool) = item[0],
                ["request_user_input", "functions.request_user_input", "request_user_input_async", "functions.request_user_input_async"].contains(tool),
                case let .string(callID) = item[1] else { return nil }
            return "\(hook.sessionID):\(callID)"
        }
    }

    private struct ResolutionHook: Decodable {
        let eventName: String
        let sessionID: String
        let toolName: String?
        let callID: String?
        let prompt: String?
        enum CodingKeys: String, CodingKey {
            case eventName = "hook_event_name"
            case sessionID = "session_id"
            case toolName = "tool_name"
            case callID = "tool_use_id"
            case prompt
        }
    }

    private struct Reply: Decodable { let questionItemId: String }

    static func answeredIndices(payload: Data) -> [String: Set<Int>] {
        guard
            let hook = try? JSONDecoder().decode(ResolutionHook.self, from: payload), hook.eventName == "UserPromptSubmit",
            let prompt = hook.prompt, let start = prompt.range(of: "<send_user_message_question_reply>"),
            let end = prompt.range(of: "</send_user_message_question_reply>", range: start.upperBound..<prompt.endIndex),
            let replies = try? JSONDecoder().decode([Reply].self, from: Data(prompt[start.upperBound..<end.lowerBound].utf8)) else { return [:] }
        var indices: [String: Set<Int>] = [:]
        for reply in replies {
            guard
                let item = try? JSONDecoder().decode([JSONValue].self, from: Data(reply.questionItemId.utf8)), item.count == 3,
                case let .string(tool) = item[0], tool.hasSuffix("request_user_input_async"),
                case let .string(callID) = item[1], case let .int(index) = item[2], index >= 0 else { continue }
            indices["\(hook.sessionID):\(callID)", default: []].insert(index)
        }
        return indices
    }

    init?(payload: Data, distribution: CodexDistribution = .codex) {
        guard
            let hook = try? JSONDecoder().decode(Hook.self, from: payload),
            hook.eventName == "PreToolUse", !hook.callID.isEmpty else { return nil }
        let questions: [String]
        switch hook.toolName {
        case "request_user_input",
             "functions.request_user_input":
            questions = hook.input.questions.compactMap(\.question)
        case "request_user_input_async",
             "functions.request_user_input_async":
            questions = hook.input.questions.compactMap(\.title)
        case "AskUserQuestion" where distribution == .traex:
            questions = hook.input.questions.compactMap(\.question)
        default:
            return nil
        }
        guard
            !questions.isEmpty, questions.count == hook.input.questions.count,
            questions.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        self.callID = hook.callID
        self.isAsync = hook.toolName.hasSuffix("request_user_input_async")
        self.isSecret = hook.input.questions.contains { $0.isSecret == true }
        self.form = .init(requestID: "\(hook.sessionID):\(hook.callID)", request: .askUserQuestion(.init(questions: hook.input.questions.enumerated().map { index, value in
            .init(id: "q\(index)", question: questions[index], header: value.header ?? "", options: (value.options ?? []).enumerated().map { offset, option in
                .init(id: "q\(index)-o\(offset)", label: option.label, description: option.description ?? "")
            }, multiSelect: value.multiSelect ?? false)
        })))
        let detail = questions.count == 1 ? questions[0] : "\(questions.count) questions: \(questions.joined(separator: " · "))"
        self.notification = NotificationSpec(
            title: "\(distribution.displayName) wants answers", body: String(detail.prefix(256)), isQuestion: true,
            questionID: "\(hook.sessionID):\(hook.callID)", kind: .question
        )
    }

    private struct Hook: Decodable {
        let eventName: String
        let toolName: String
        let callID: String
        let sessionID: String
        let input: Input

        enum CodingKeys: String, CodingKey {
            case eventName = "hook_event_name"
            case toolName = "tool_name"
            case callID = "tool_use_id"
            case sessionID = "session_id"
            case input = "tool_input"
        }
    }

    private struct Input: Decodable {
        let questions: [Question]
    }

    private struct Question: Decodable {
        let question: String?
        let title: String?
        let header: String?
        let options: [Option]?
        let multiSelect: Bool?
        let isSecret: Bool?

        enum CodingKeys: String, CodingKey {
            case question
            case title
            case header
            case options
            case multiSelect
            case isSecret = "is_secret"
        }
    }

    private struct Option: Decodable {
        let label: String
        let description: String?

        init(from decoder: Decoder) throws {
            if let value = try? decoder.singleValueContainer().decode(String.self) {
                self.label = value
                self.description = nil
            } else {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                self.label = try container.decode(String.self, forKey: .label)
                self.description = try container.decodeIfPresent(String.self, forKey: .description)
            }
        }

        enum CodingKeys: String, CodingKey { case label, description }
    }
}
