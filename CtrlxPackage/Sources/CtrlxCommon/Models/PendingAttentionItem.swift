import CtrlxNetworking

public struct PendingAttentionItem: Identifiable {
    public enum Status: String {
        case reply = "Needs reply"
        case approval = "Needs approval"
        case stalled = "Step may be stuck"
        case waiting = "Waiting"
        case completed = "Completed"
        case workflow = "Workflow needs attention"

        public init(_ state: AgentState?) {
            switch state {
            case .awaitingReplies: self = .reply
            case .awaitingPermission,
                 .awaitingPlanApproval: self = .approval
            case .doneWorking: self = .completed
            default: self = .waiting
            }
        }
    }

    public let id: PaneKey
    public let agentID: AgentID?
    public let hostName: String
    public let sessionName: String
    public let tabName: String
    public let status: Status
    public var workflow: AgentWorkflowNotificationTarget? = nil

    public static func items(
        hosts: [PairedHost], paneStates: [PaneKey: PaneState], catalogs: [String: ViewerWorkspaceCatalog]
    ) -> [Self] {
        let panesByHost = Dictionary(grouping: paneStates, by: \.key.pairId)
        return hosts.flatMap { host in
            let panes = panesByHost[host.id, default: []].map(\.value)
            let catalog = catalogs[host.id]
            return items(pairID: host.id, hostName: host.displayName(showUsername: host.hasDuplicateName(in: hosts)), panes: panes) { pane in
                if
                    let catalog, catalog.pairID == host.id, let identity = pane.workspaceIdentity,
                    let route = catalog.routes[identity.paneID], route.identity == identity, route.paneID == pane.paneId {
                    AgentID(hostID: catalog.scope.hostID, paneID: identity.paneID)
                } else {
                    nil
                }
            }
        }
    }

    public static func items(pairID: String, hostName: String, panes: [PaneState], agentID: (PaneState) -> AgentID?) -> [Self] {
        let windows = TmuxWindow.groupPanes(panes)
        let windowCounts = Dictionary(grouping: windows, by: \.sessionName).mapValues { sessionWindows in
            Dictionary(grouping: sessionWindows, by: \.windowName).mapValues(\.count)
        }
        let splitPaneNumbers = Dictionary(uniqueKeysWithValues: windows.filter { !$0.isSinglePane }.flatMap { window in
            window.panes.enumerated().map { ($0.element.paneId, $0.offset + 1) }
        })
        return panes.pendingAttentionPanes.sorted {
            ($0.sessionName, $0.windowIndex, $0.paneIndex) < ($1.sessionName, $1.windowIndex, $1.paneIndex)
        }.map { pane in
            let tab: String = if pane.windowName.isEmpty {
                "Window \(pane.windowIndex)"
            } else if (windowCounts[pane.sessionName]?[pane.windowName] ?? 0) > 1 {
                "\(pane.windowName) · Window \(pane.windowIndex)"
            } else {
                pane.windowName
            }
            let tabName = splitPaneNumbers[pane.paneId].map { "\(tab) · Pane \($0)" } ?? tab
            let runAttention = pane.showsWorkflowAttention ? pane.workflow : nil
            let status: Status = if runAttention != nil {
                .workflow
            } else if pane.agentSession?.hasPendingQuestions == true {
                .reply
            } else if let agentState = pane.agentSession?.state, agentState.openForm != nil {
                Status(agentState)
            } else if pane.isAwaitingWorkflowStepReply {
                .reply
            } else if pane.isWorkflowStepStalled {
                .stalled
            } else {
                Status(pane.agentSession?.state)
            }
            return Self(
                id: PaneKey(pairId: pairID, paneId: pane.paneId), agentID: agentID(pane), hostName: hostName,
                sessionName: pane.sessionName, tabName: runAttention.map { "\($0.name) · \($0.nodeName ?? $0.title)" } ?? tabName,
                status: status,
                workflow: runAttention.map { .init(hostID: $0.hostID, runID: $0.runID, eventID: $0.runID) }
            )
        }
    }

    public static func directTarget(in items: [Self], connectedHostIDs: Set<String>) -> Self? {
        guard
            items.count == 1, let item = items.first, item.agentID != nil || item.workflow != nil,
            connectedHostIDs.contains(item.id.pairId) else { return nil }
        return item
    }
}
