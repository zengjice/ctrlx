import Foundation

/// A verified idle completed reply from a native conversation transcript,
/// used only for explicit operator review when no Stop hook settled the turn.
public struct AgentNativeLatestReply: Equatable, Sendable {
    public let turnID: String
    public let text: String
    public let isFollowUpTurn: Bool

    public init(turnID: String, text: String, isFollowUpTurn: Bool) {
        self.turnID = turnID
        self.text = text
        self.isFollowUpTurn = isFollowUpTurn
    }
}

/// Native status of a saved interim background reply after the original process exited.
public enum AgentNativeBackgroundReplyStatus: Equatable, Sendable {
    /// Native metadata or transcript is unavailable, incomplete, or still active (fail-closed).
    case unknown
    /// The saved interim reply still matches the turn's latest completed response.
    case intact
    /// Positive native evidence proves later records superseded or interrupted the interim reply.
    case superseded(interruptedReason: String?)
}

/// Native final-state evidence used alongside the shared transcript revision and
/// live process checks. Success recovery is restricted to ordinary messages.
public protocol AgentNativeReplyVerifying: AgentWorkflowProviding {
    func recoverNativeReply(conversationID: String, nativeTurnID: String, transcriptPath: String) async throws -> AgentWorkflowTranscriptOutcome?
    func latestCompletedReply(conversationID: String, afterNativeTurnID: String, transcriptPath: String) async throws -> AgentNativeLatestReply?
    func backgroundReplyStatus(conversationID: String, nativeTurnID: String, transcriptPath: String, savedReplyText: String) async throws -> AgentNativeBackgroundReplyStatus
}

public extension AgentNativeReplyVerifying {
    func latestCompletedReply(conversationID _: String, afterNativeTurnID _: String, transcriptPath _: String) async throws -> AgentNativeLatestReply? {
        nil
    }

    func backgroundReplyStatus(conversationID _: String, nativeTurnID _: String, transcriptPath _: String, savedReplyText _: String) async throws -> AgentNativeBackgroundReplyStatus {
        .unknown
    }
}
