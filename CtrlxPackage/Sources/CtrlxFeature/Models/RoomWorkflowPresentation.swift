import CtrlxNetworking
import Foundation

/// Room-row workflow status selector for iOS `RoomListView`.
/// Emits one status per unfinished run while prioritizing panes that need attention
/// (`Waiting for reply` -> `May be stuck` -> `Needs attention` -> `Waiting on background` -> regular state)
/// regardless of pane ordering.
enum RoomWorkflowPresentation {
    static func displayedStatuses(for panes: [PaneState]) -> [AgentWorkflowPaneStatus] {
        let active = panes.compactMap(\.workflow).filter { !$0.status.isTerminal }
        let grouped = Dictionary(grouping: active, by: \.runID)
        return grouped.values.compactMap { selectPreferred(in: $0) }
            .sorted { lhs, rhs in
                if lhs.name != rhs.name {
                    return lhs.name < rhs.name
                }
                return lhs.runID.uuidString < rhs.runID.uuidString
            }
    }

    private static func selectPreferred(in statuses: [AgentWorkflowPaneStatus]) -> AgentWorkflowPaneStatus? {
        statuses.min { priorityRank(for: $0) < priorityRank(for: $1) }
    }

    private static func priorityRank(for status: AgentWorkflowPaneStatus) -> Int {
        if status.awaitingStepCompletion == true {
            return 0
        }
        if status.stalled == true {
            return 1
        }
        if status.needsAttention {
            return 2
        }
        if [.running, .finishing].contains(status.status), status.waitingForBackgroundWork == true {
            return 3
        }
        return 4
    }
}
