import CtrlxCore
import CtrlxNetworking
import Foundation

/// Groups local tmux windows (LocalTmuxWindow) that belong to the same session.
///
/// Used by the macOS app for local tmux session management. For the shared
/// cross-platform session grouping (using TmuxWindow), see `RemoteRoom` in CtrlxCommon.
public struct LocalRoom: Identifiable, Sendable, Hashable {
    /// Unique identifier: the session name
    public let sessionName: String

    /// Windows in this session, sorted by window index
    public let windows: [LocalTmuxWindow]
    public var resourceRoom: ResourceRoom? = nil

    package init(sessionName: String, windows: [LocalTmuxWindow], resourceRoom: ResourceRoom? = nil) {
        self.sessionName = sessionName
        self.windows = windows
        self.resourceRoom = resourceRoom
    }

    public var isOrbie: Bool {
        resourceRoom?.orbieHostID != nil || windows.contains { $0.panes.contains { $0.orbieHostID != nil } }
    }

    /// Filters out panes already claimed by a unified `WorkspaceRoom` so the local Host
    /// fallback directory list never duplicates Agents owned by unified Rooms.
    public func excludingClaimedPanes(
        hostID: UUID?,
        claimedAgentIDs: Set<AgentID>,
        promotedRoomIDs: Set<UUID> = []
    ) -> LocalRoom? {
        if isOrbie { return self }
        guard let hostID else { return self }
        if let resourceID = resourceRoom?.id, promotedRoomIDs.contains(resourceID) {
            let remaining = windows.compactMap { $0.excludingClaimedPanes(hostID: hostID, claimedAgentIDs: claimedAgentIDs) }
            guard !remaining.isEmpty else { return nil }
            return LocalRoom(sessionName: sessionName, windows: remaining, resourceRoom: nil)
        }
        guard !claimedAgentIDs.isEmpty else { return self }
        let hadWindows = !windows.isEmpty
        let remaining = windows.compactMap { $0.excludingClaimedPanes(hostID: hostID, claimedAgentIDs: claimedAgentIDs) }
        if hadWindows && remaining.isEmpty {
            return nil
        }
        guard remaining.count != windows.count || zip(remaining, windows).contains(where: { $0.panes.count != $1.panes.count }) else {
            return self
        }
        return LocalRoom(sessionName: sessionName, windows: remaining, resourceRoom: resourceRoom)
    }

    public func isPinned(paneStates: [String: PaneState]) -> Bool {
        if resourceRoom?.isPinned == true {
            return true
        }
        return windows.contains { window in
            window.panes.contains { pane in
                if
                    let state = paneStates[pane.paneId],
                    state.sessionName == pane.sessionName,
                    pane.workspaceIdentity == nil || state.workspaceIdentity == pane.workspaceIdentity {
                    return state.isPinned == true
                }
                return pane.isPinned
            }
        }
    }

    public func lastUserInteractionAt(paneStates: [String: PaneState]) -> Date? {
        let paneTimestamp = windows.flatMap(\.panes).compactMap { pane -> Date? in
            guard
                let state = paneStates[pane.paneId],
                state.sessionName == pane.sessionName,
                pane.workspaceIdentity == nil || state.workspaceIdentity == pane.workspaceIdentity
            else { return nil }
            return state.lastUserInteractionAt
        }.max()
        return [resourceRoom?.lastUserInteractionAt, paneTimestamp].compactMap { $0 }.max()
    }

    public var id: String {
        sessionName
    }

    /// The active window in the tmux session, or the first window
    public var activeWindow: LocalTmuxWindow? {
        windows.first(where: \.isWindowActive) ?? windows.first
    }

    /// The window to show in the left pane, given the window ids currently
    /// parked on the right side of a split.
    ///
    /// Prefers the tmux-active window so an opened session lands on the window
    /// the user last used in tmux — not merely the window that happens to hold
    /// the agent pane (issue #653). Falls back to the first remaining left-side
    /// window, then the session's active window when every window is parked on
    /// the right.
    public func leftPaneWindow(excludingRightSide rightSideIds: Set<String>) -> LocalTmuxWindow? {
        let leftCandidates = windows.filter { !rightSideIds.contains($0.stableId) }
        return leftCandidates.first(where: \.isWindowActive)
            ?? leftCandidates.first
            ?? activeWindow
    }

    /// Groups windows by session and returns sorted sessions
    public static func groupWindows(_ windows: [LocalTmuxWindow], resources: [ResourceRoom] = []) -> [LocalRoom] {
        var grouped = Dictionary(grouping: windows) { $0.sessionName }
        for session in resources where grouped[session.name] == nil {
            grouped[session.name] = []
        }

        return grouped.map { name, sessionWindows in
            LocalRoom(
                sessionName: name,
                windows: sessionWindows.sorted { $0.windowIndex < $1.windowIndex },
                resourceRoom: resources.first { $0.name == name }
            )
        }
        .sorted { $0.sessionName < $1.sessionName }
    }
}

extension LocalRoom {
    /// Window- and pane-scoped values for the active local terminal. Structural
    /// tmux values live on `PaneInfo`; CtrlX's live title and git state live
    /// on the matching `PaneState`.
    package func activeWindowMetadata(paneStates: [String: PaneState]) -> ActiveWindowMetadata {
        let window = activeWindow
        let pane = window?.activePane
        let paneState = pane.flatMap { paneStates[$0.paneId] }
        return ActiveWindowMetadata(
            windowName: window?.windowName,
            terminalTitle: paneState?.terminalTitle,
            command: pane?.command,
            currentPath: pane?.currentPath,
            gitBranch: paneState?.gitBranch
        )
    }
}
