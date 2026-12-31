import SwiftUI

public extension ResponseType {
    var feedbackColor: Color {
        switch self {
        case .accepted,
             .acceptedWithSuggestion,
             .allQuestionsAnswered,
             .promptSubmitted:
            .green
        case .rejected:
            .red
        case .customInstructions:
            .blue
        }
    }
}
