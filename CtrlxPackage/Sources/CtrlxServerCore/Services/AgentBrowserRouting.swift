import CtrlxNetworking
import Foundation

package struct AgentPaneRoute: Sendable {
    package let pane: PaneInfo
    /// Complete structure snapshot, including stopped panes, for resource lifecycles.
    package let panes: [PaneInfo]
}

package enum AgentBrowserRoutingError: Error, LocalizedError {
    case processNotInPane
    case ambiguousPane
    package var errorDescription: String? {
        switch self {
        case .processNotInPane:
            "This agent is not inside a local CtrlX tmux pane. For Codex, start or resume with --no-daemon in the intended pane; an already-running daemon cannot be reattached by updating CtrlX. No browser tab was opened."
        case .ambiguousPane: "This agent belongs to multiple linked tmux sessions. Unlink the duplicate before opening a browser tab."
        }
    }
}

package enum AgentBrowserRouting {
    package static func resolve(panes: [PaneInfo], matchingPaneIDs: Set<String>) throws -> PaneInfo {
        let matches = panes.filter { matchingPaneIDs.contains($0.paneId) }
        guard !matches.isEmpty else { throw AgentBrowserRoutingError.processNotInPane }
        guard matches.count == 1 else { throw AgentBrowserRoutingError.ambiguousPane }
        return matches[0]
    }
}
