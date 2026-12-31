import Foundation

/// Represents the type of response given to a Claude Code event
public enum ResponseType: Equatable, Sendable {
    case accepted
    case acceptedWithSuggestion
    case rejected
    case customInstructions(String)
    /// Used when all questions have been answered
    case allQuestionsAnswered
    /// Used when a prompt message has been submitted
    case promptSubmitted

    public var feedbackMessage: String {
        switch self {
        case .accepted:
            "Permission accepted"
        case .acceptedWithSuggestion:
            "Permission accepted with suggestion"
        case .rejected:
            "Permission rejected"
        case let .customInstructions(text):
            "Sent: \(text)"
        case .allQuestionsAnswered:
            "All questions answered"
        case .promptSubmitted:
            "Prompt submitted"
        }
    }
}
