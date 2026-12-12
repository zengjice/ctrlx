import CtrlxCommon
import CtrlxNetworking
import SwiftUI

struct MacAgentPaneControls: View {
    let pane: PaneState
    var hostID: String?
    var showsMode = true
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.agentChatPresentation) private var presentation
    @Environment(\.agentManagementMenu) private var menu

    private var endpoint: AgentChatEndpoint? {
        if let hostID, let connection = coordinator.viewerConnectionManager?.connection(for: hostID) {
            return .remote(pane: pane, connection: connection)
        }
        return hostID == nil ? coordinator.agentChatEndpoint(for: pane) : nil
    }

    var body: some View {
        HStack(spacing: 6) {
            if showsMode, let endpoint, endpoint.isSupported, let presentation {
                AgentChatDisplayModePicker(endpoint: endpoint, presentation: presentation)
            }
            if pane.agentSession != nil, let menu {
                StableContextMenuButton { menu(hostID, pane.paneId) }.frame(width: 28, height: 28)
            }
        }.padding(.horizontal, 8)
    }
}
