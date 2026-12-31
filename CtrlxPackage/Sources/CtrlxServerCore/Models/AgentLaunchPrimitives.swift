import Foundation

package enum AgentLaunchTokens {
    package static let autoResumeEnvKey = "CTRLX_AUTO_RESUME_ATTEMPT_ID"
    package static let roleResumeOption = "@ctrlx-role-resume-id"
}

package struct AgentRoleNotLaunchedError: Error, Sendable {
    package let reason: String

    package init(reason: String) {
        self.reason = reason
    }
}
