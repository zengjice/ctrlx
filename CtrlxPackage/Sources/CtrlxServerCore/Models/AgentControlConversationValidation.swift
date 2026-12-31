import CtrlxNetworking
import Foundation

package enum AgentControlConversationValidation {
    /// Rejects synthetic pane placeholders (such as OpenCode's `%1` launch frame)
    /// so unverified startup placeholders are never published or treated as writable.
    package static func isVerifiedConversationID(_ conversationID: String?, pluginID: String, paneID: String) -> Bool {
        guard let id = conversationID, !id.isEmpty else { return false }
        if pluginID == "opencode" {
            return AgentForkSource.isValidSessionID(id, pluginID: "opencode")
        }
        if id == paneID || id.hasPrefix("%") {
            return false
        }
        return true
    }
}
