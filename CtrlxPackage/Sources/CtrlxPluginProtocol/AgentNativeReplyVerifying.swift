import Foundation

/// Native final-state evidence used alongside the shared transcript revision and
/// live process checks. Success recovery is restricted to ordinary messages.
public protocol AgentNativeReplyVerifying: AgentWorkflowProviding {
    func recoverNativeReply(conversationID: String, nativeTurnID: String, transcriptPath: String) async throws -> AgentWorkflowTranscriptOutcome?
}
