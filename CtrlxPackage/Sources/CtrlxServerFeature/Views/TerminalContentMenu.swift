import CtrlxCommon
import CtrlxNetworking
import SwiftUI

struct TerminalContentMenuTarget: Equatable, Sendable {
    let hostID: String?
    let paneID: String
    let sessionName: String
    let windowID: String
    let directory: String?
    let workspacePane: WorkspacePaneIdentity?

    init?(hostID: String?, pane: PaneState) {
        guard !pane.sessionName.isEmpty else { return nil }
        self.hostID = hostID
        self.paneID = pane.paneId
        self.sessionName = pane.sessionName
        self.windowID = pane.stableWindowId
        self.directory = pane.currentPath
        self.workspacePane = pane.workspaceIdentity
    }

    @MainActor
    static func focused(hostID: String?, sessionName: String, windowID: String, panes: [PaneState], endpoint: TerminalQuickActionEndpoint?) -> Self? {
        let candidates = panes.filter { $0.sessionName == sessionName && $0.stableWindowId == windowID }
            .sorted { $0.paneIndex < $1.paneIndex }
        let focused = endpoint.flatMap { endpoint in
            endpoint.hostID == hostID && endpoint.isAvailable ? candidates.first { $0.paneId == endpoint.paneID } : nil
        }
        guard let pane = focused ?? candidates.first(where: \.isActive) ?? candidates.first else { return nil }
        return Self(hostID: hostID, pane: pane)
    }

    func matches(hostID: String?, pane: PaneState?) -> Bool {
        self.hostID == hostID && pane?.paneId == paneID && pane?.sessionName == sessionName
            && pane?.stableWindowId == windowID && pane?.workspaceIdentity == workspacePane
    }

    func matchesWindow(pane: PaneState) -> Bool {
        pane.sessionName == sessionName && pane.stableWindowId == windowID
            && workspacePane?.isSameWindow(as: pane.workspaceIdentity) == true
    }
}

private struct AgentManagementMenuKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String?, String) -> [ContextMenuItem])? = nil
}

private struct TerminalContentMenuKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String?, String) -> [ContextMenuItem])? = nil
}

extension EnvironmentValues {
    var agentManagementMenu: (@MainActor (String?, String) -> [ContextMenuItem])? {
        get { self[AgentManagementMenuKey.self] }
        set { self[AgentManagementMenuKey.self] = newValue }
    }

    var terminalContentMenu: (@MainActor (String?, String) -> [ContextMenuItem])? {
        get { self[TerminalContentMenuKey.self] }
        set { self[TerminalContentMenuKey.self] = newValue }
    }
}
