import CtrlxNetworking
import Foundation

/// Room-row workflow status selector for iOS `RoomListView`.
/// Emits one status per unfinished run while prioritizing panes that need attention
/// (`Waiting for reply` -> `May be stuck` -> `Needs attention` -> `Waiting on background` -> regular state)
/// regardless of pane ordering.
enum RoomWorkflowPresentation {
    static func displayedStatuses(for panes: [PaneState], roomName: String? = nil) -> [AgentWorkflowPaneStatus] {
        let active = panes.compactMap(\.workflow).filter { !$0.status.isTerminal }
        let grouped = Dictionary(grouping: active, by: \.runID)
        return grouped.values.compactMap { selectPreferred(in: $0) }
            .sorted { lhs, rhs in
                let lhsKey = sortKey(for: lhs, roomName: roomName)
                let rhsKey = sortKey(for: rhs, roomName: roomName)
                if lhsKey != rhsKey {
                    return lhsKey < rhsKey
                }
                return lhs.runID.uuidString < rhs.runID.uuidString
            }
    }

    private static func sortKey(for status: AgentWorkflowPaneStatus, roomName: String?) -> String {
        if let activeAgents = status.activeAgentNames {
            let trimmedRoom = roomName.flatMap { $0.isEmpty ? nil : "\($0) · " }
            let formatted = activeAgents.compactMap { raw -> String? in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                if let prefix = trimmedRoom, trimmed.hasPrefix(prefix) {
                    let stripped = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !stripped.isEmpty {
                        return stripped
                    }
                }
                return trimmed
            }
            if !formatted.isEmpty {
                return formatted.joined(separator: ", ")
            }
            return status.nodeName ?? status.name
        }
        return status.name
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
