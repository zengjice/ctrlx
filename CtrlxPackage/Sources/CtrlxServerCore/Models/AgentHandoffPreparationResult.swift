import CtrlxNetworking
import Foundation

package struct AgentHandoffPreparationResult: Sendable {
    package let targets: [AgentHandoffTargetOption]
    package let preview: AgentHandoffPreview?
    package let unavailableReason: String?
    package var returnTargets: [AgentHandoffReturnTarget]

    package init(
        targets: [AgentHandoffTargetOption],
        preview: AgentHandoffPreview?,
        unavailableReason: String?,
        returnTargets: [AgentHandoffReturnTarget] = []
    ) {
        self.targets = targets
        self.preview = preview
        self.unavailableReason = unavailableReason
        self.returnTargets = returnTargets
    }
}
