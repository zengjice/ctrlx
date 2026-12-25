import Foundation

/// A recognized native menu. The Host decides which actions the caller allows.
public enum AgentPromptAction: Hashable, Sendable {
    case skipUpdate
    case skipFeedback
    case skipHookReview
    case trustFolder
}

/// Recognition only. The Host owns process checks, authorization and terminal I/O.
public protocol AgentPromptProviding: Actor {
    nonisolated func promptAction(in lines: [String], directory: String) -> AgentPromptAction?
}
