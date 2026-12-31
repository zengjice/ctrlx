import CtrlxNetworking
import Foundation

/// Attention shown on a session or tab. A question takes precedence when
/// another pane also needs attention.
public enum AgentAttention: Equatable, Sendable {
    case question
    case other

    public init?(state: AgentState) {
        guard state.needsAttention else { return nil }
        if case .awaitingReplies = state {
            self = .question
        } else {
            self = .other
        }
    }

    public init?(session: AgentSession) {
        if session.hasPendingQuestions {
            self = .question
        } else if let attention = Self(state: session.state) {
            self = attention
        } else {
            return nil
        }
    }

    public init?(pane: PaneState) {
        if let session = pane.agentSession, let attention = Self(session: session) {
            if attention == .question || session.needsHumanResponse {
                self = attention
                return
            }
            if pane.isAwaitingWorkflowStepReply {
                self = .question
                return
            }
            self = attention
        } else if pane.isAwaitingWorkflowStepReply {
            self = .question
        } else if pane.isWorkflowStepStalled {
            self = .other
        } else {
            return nil
        }
    }

    public init?(panes: some Sequence<PaneState>) {
        var hasAttention = false
        for pane in panes {
            guard let attention = Self(pane: pane) else { continue }
            if attention == .question {
                self = .question
                return
            }
            hasAttention = true
        }
        guard hasAttention else { return nil }
        self = .other
    }

    public var accessibilityLabel: String {
        self == .question ? "Questions" : "Needs attention"
    }
}
