import CtrlxServerCore
import CtrlxCommon
import CtrlxNetworking

/// Only values used by a row and its menus; unrelated pane changes compare equal.
struct RoomSidebarData: Equatable, Sendable {
    let sessionName: String
    let metadata: ActiveWindowMetadata
    let agentPaneID: String?
    let agent: AgentSession?
    let cliState: CLIRoomState?
    let status: RoomStatusPresentation?
    let customDescription: String?
    let customColor: RoomColor?
    let customEmoji: String?
    let isPinned: Bool
    let progress: TerminalProgressState?
    let telemetry: SessionTelemetry?
    let permissionMode: String?

    var displayedState: CLIRoomState? {
        CLIRoomState.displayed(override: cliState, agentState: agent?.state)
    }

    init(session: LocalRoom, paneStates: [String: PaneState], includeTelemetry: Bool) {
        let states = session.windows.flatMap(\.panes).compactMap { paneStates[$0.paneId] }
        let primary = session.activeWindow?.activePane.flatMap { paneStates[$0.paneId] }
        let representative = states.representativeAgentPane
        self.sessionName = session.sessionName
        self.metadata = session.activeWindowMetadata(paneStates: paneStates)
        self.agentPaneID = representative?.paneId
        self.agent = representative?.agentSession
        self.cliState = states.lazy.compactMap(\.cliSessionState).first
        self.status = RoomStatusPresentation(agent: agent, cliState: cliState, panes: states)
        self.customDescription = primary?.customDescription
        self.customColor = primary?.customColor
        self.customEmoji = primary?.customEmoji
        self.isPinned = session.isPinned(paneStates: paneStates)
        self.progress = states.effectiveProgress
        self.telemetry = includeTelemetry ? representative?.telemetry : nil
        self.permissionMode = includeTelemetry ? representative?.permissionMode : nil
    }

    init(session: RemoteRoom) {
        let states = session.windows.flatMap(\.panes)
        let representative = states.representativeAgentPane
        self.sessionName = session.sessionName
        self.metadata = session.activeWindowMetadata
        self.agentPaneID = representative?.paneId
        self.agent = representative?.agentSession
        self.cliState = states.lazy.compactMap(\.cliSessionState).first
        self.status = RoomStatusPresentation(agent: agent, cliState: cliState, panes: states)
        self.customDescription = session.customDescription
        self.customColor = session.customColor
        self.customEmoji = session.customEmoji
        self.isPinned = session.isPinned
        self.progress = states.effectiveProgress
        self.telemetry = nil
        self.permissionMode = nil
    }
}
