import CtrlxNetworking
import Foundation

/// Groups pane states that belong to the same tmux window.
///
/// Used on iOS to group remote pane states by window, and available on macOS
/// for remote host display. For local tmux windows on macOS, see `LocalTmuxWindow`.
public struct TmuxWindow: Identifiable, Sendable {
    /// Unique identifier: "sessionName:windowIndex"
    public let id: String
    /// The session name
    public let sessionName: String
    /// The window index within the session
    public let windowIndex: Int
    /// The tmux window name
    public let windowName: String
    /// The tmux window layout string
    public let windowLayout: String
    /// Whether this is the active window in its session
    public let isWindowActive: Bool
    /// Pane states in this window, sorted by pane index
    public let panes: [PaneState]

    /// Identity used by tab/split state. Falls back for snapshots produced by
    /// an older host that did not transmit tmux's stable window id.
    public var stableId: String {
        panes.first?.stableWindowId ?? id
    }

    /// Whether this window has only a single pane
    public var isSinglePane: Bool {
        panes.count == 1
    }

    /// The active pane in this window, or the first pane if none is active
    public var activePane: PaneState? {
        panes.first(where: \.isActive) ?? panes.first
    }

    /// Whether any pane in this window has an agent session
    public var hasClaude: Bool {
        panes.contains { $0.agentSession != nil }
    }

    public var attention: AgentAttention? {
        AgentAttention(panes: panes)
    }

    public var needsAttention: Bool {
        attention != nil
    }

    /// The custom description for this window.
    ///
    /// Although persisted at session scope (via `@ctrlx-description`),
    /// tmux's option-resolution chain makes every pane in the session report
    /// the same value, so any pane is a valid source. We scan rather than
    /// pick a fixed pane to tolerate partial refreshes.
    public var customDescription: String? {
        panes.compactMap(\.customDescription).first
    }

    /// The custom color for this window.
    ///
    /// See `customDescription` — same session-scoped option, same any-pane
    /// fallback.
    public var customColor: RoomColor? {
        panes.compactMap(\.customColor).first
    }

    /// The custom emoji icon for this window.
    ///
    /// See `customDescription` — same session-scoped option, same any-pane
    /// fallback.
    public var customEmoji: String? {
        panes.compactMap(\.customEmoji).first
    }

    public var isPinned: Bool {
        panes.contains { $0.isPinned == true }
    }

    public var lastUserInteractionAt: Date? {
        panes.compactMap(\.lastUserInteractionAt).max()
    }

    /// Returns a pane-isolated slice containing only `paneID` so multi-pane tmux
    /// windows whose panes belong to different unified Rooms never render sibling
    /// panes from another Room.
    public func scopedToPane(paneID: String) -> TmuxWindow? {
        guard let target = panes.first(where: { $0.paneId == paneID }) else { return nil }
        guard panes.count > 1 else { return self }
        return TmuxWindow(
            id: id,
            sessionName: sessionName,
            windowIndex: windowIndex,
            windowName: windowName,
            windowLayout: "",
            isWindowActive: isWindowActive,
            panes: [target]
        )
    }

    /// Returns a copy excluding any pane whose durable `AgentID(hostID, paneID)` is
    /// already claimed by a unified `WorkspaceRoom`, or `nil` if no unclaimed panes remain.
    public func excludingClaimedPanes(hostID: UUID?, claimedAgentIDs: Set<AgentID>) -> TmuxWindow? {
        guard let hostID, !claimedAgentIDs.isEmpty else { return self }
        let remaining = panes.filter { pane in
            guard let paneUUID = pane.workspaceIdentity?.paneID else { return true }
            return !claimedAgentIDs.contains(AgentID(hostID: hostID, paneID: paneUUID))
        }
        guard !remaining.isEmpty else { return nil }
        guard remaining.count != panes.count else { return self }
        return TmuxWindow(
            id: id,
            sessionName: sessionName,
            windowIndex: windowIndex,
            windowName: windowName,
            windowLayout: remaining.count == 1 ? "" : windowLayout,
            isWindowActive: isWindowActive,
            panes: remaining
        )
    }

    /// Groups pane states by window and returns sorted windows
    public static func groupPanes(_ paneStates: [PaneState]) -> [TmuxWindow] {
        // Status can arrive before tmux metadata; it does not establish a window.
        let grouped = Dictionary(grouping: paneStates.filter { !$0.sessionName.isEmpty }) { $0.windowId }

        return grouped.compactMap { windowId, windowPanes -> TmuxWindow? in
            guard let first = windowPanes.first else { return nil }
            let sortedPanes = windowPanes.sorted { $0.paneIndex < $1.paneIndex }
            return TmuxWindow(
                id: windowId,
                sessionName: first.sessionName,
                windowIndex: first.windowIndex,
                windowName: first.windowName,
                windowLayout: first.windowLayout,
                isWindowActive: first.isWindowActive,
                panes: sortedPanes
            )
        }
        .sorted { lhs, rhs in
            if lhs.sessionName != rhs.sessionName {
                return lhs.sessionName < rhs.sessionName
            }
            return lhs.windowIndex < rhs.windowIndex
        }
    }
}
