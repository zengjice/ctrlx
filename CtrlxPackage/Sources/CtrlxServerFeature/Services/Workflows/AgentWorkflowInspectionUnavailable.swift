import Foundation

/// A failed process scan is not evidence that the bound Agent was replaced.
struct AgentWorkflowInspectionUnavailable: LocalizedError, Sendable {
    static let messageWaitReason = "Agent process inspection is temporarily unavailable. Waiting for verification to recover. Your message was not sent again."

    static func isMessageWaitReason(_ reason: String?) -> Bool {
        reason == messageWaitReason || reason == Self().localizedDescription
    }

    var errorDescription: String? {
        "Agent process inspection is temporarily unavailable. Handoffs remain paused until verification succeeds and you continue."
    }
}
