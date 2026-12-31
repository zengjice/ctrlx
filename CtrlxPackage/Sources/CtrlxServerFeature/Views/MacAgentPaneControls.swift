import CtrlxServerRuntime
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

struct MacAgentPaneControls: View {
    let pane: PaneState
    var hostID: String?
    var showsMode = true
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.agentChatPresentation) private var presentation
    @Environment(\.agentChatEnabled) private var isChatEnabled

    private var endpoint: AgentChatEndpoint? {
        if let hostID, let connection = coordinator.viewerConnectionManager?.connection(for: hostID) {
            return .remote(pane: pane, connection: connection)
        }
        return hostID == nil ? coordinator.agentChatEndpoint(for: pane) : nil
    }

    var body: some View {
        if isChatEnabled, showsMode, let endpoint, endpoint.isSupported, let presentation {
            AgentChatDisplayModePicker(endpoint: endpoint, presentation: presentation)
                .padding(.horizontal, 8)
        }
    }
}
