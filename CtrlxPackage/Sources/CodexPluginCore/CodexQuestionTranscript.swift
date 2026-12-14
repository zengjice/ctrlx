import CtrlxNetworking
import Foundation

/// Display-only projection. History never grants authority to answer a form.
enum CodexQuestionTranscript {
    static func question(name: String, arguments: Any) -> String? {
        guard ["request_user_input", "functions.request_user_input", "request_user_input_async", "functions.request_user_input_async"].contains(name) else { return nil }
        let input: Any
        if let text = arguments as? String, let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
            input = value
        } else {
            input = arguments
        }
        guard
            JSONSerialization.isValidJSONObject(input),
            let data = try? JSONSerialization.data(withJSONObject: [
                "hook_event_name": "PreToolUse", "tool_name": name, "tool_use_id": "history", "session_id": "history", "tool_input": input,
            ]), let parsed = CodexQuestionNotification(payload: data), case let .askUserQuestion(request) = parsed.form.request else { return nil }
        return request.questions.map { question in
            ([question.question] + question.options.map { "• \($0.label)" + ($0.description.isEmpty ? "" : " — \($0.description)") }).joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    static func reply(_ text: String) -> String? {
        let start = "<send_user_message_question_reply>", end = "</send_user_message_question_reply>"
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            value.hasPrefix(start), value.hasSuffix(end),
            let replies = try? JSONDecoder().decode([Reply].self, from: Data(value.dropFirst(start.count).dropLast(end.count).utf8)),
            !replies.isEmpty, replies.allSatisfy({ reply in
                guard
                    !reply.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    let item = try? JSONDecoder().decode([JSONValue].self, from: Data(reply.questionItemId.utf8)), item.count >= 2,
                    case let .string(tool) = item[0], case let .string(callID) = item[1], !callID.isEmpty else { return false }
                return ["request_user_input", "functions.request_user_input", "request_user_input_async", "functions.request_user_input_async"].contains(tool)
            }) else { return nil }
        return replies.map { "\($0.question)\n\n\($0.answer)" }.joined(separator: "\n\n")
    }

    private struct Reply: Decodable {
        let question: String
        let answer: String
        let questionItemId: String
    }
}
