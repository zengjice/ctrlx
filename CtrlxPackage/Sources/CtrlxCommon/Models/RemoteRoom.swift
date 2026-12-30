import CtrlxNetworking
import Foundation

/// Groups tmux windows that belong to the same session.
///
/// Used on iOS to group remote windows by session, and available on macOS
/// for remote host display. For local tmux sessions on macOS, see `LocalRoom`.
public struct RemoteRoom: Identifiable, Sendable {
    /// Unique identifier: the session name
    public let sessionName: String

    /// Windows in this session, sorted by window index
    public let windows: [TmuxWindow]
    public var resourceRoom: ResourceRoom? = nil

    public var isOrbie: Bool {
        resourceRoom?.orbieHostID != nil || windows.contains { $0.panes.contains { $0.orbieHostID != nil } }
    }

    public var id: String {
        sessionName
    }

    /// The active window in the tmux session, or the first window
    public var activeWindow: TmuxWindow? {
        windows.first(where: \.isWindowActive) ?? windows.first
    }

    /// Whether any window in this session has a Claude session
    public var hasClaude: Bool {
        windows.contains(where: \.hasClaude)
    }

    /// The manual state override propagated from the host, if any pane in the
    /// session has one set (issue #695). See `customDescription` for the same
    /// any-pane scan rationale.
    public var cliSessionState: CLIRoomState? {
        windows.lazy.flatMap(\.panes).compactMap(\.cliSessionState).first
    }

    /// The highest-priority agent across all windows and panes, if any.
    public var agentPane: PaneState? {
        windows.flatMap(\.panes).representativeAgentPane
    }

    public var agentSession: AgentSession? {
        agentPane?.agentSession
    }

    /// The state bucket currently shown on the sidebar (manual override, else
    /// agent-derived), used to check the current item in the "Set State" menu.
    /// `nil` when the session shows the plain terminal glyph (issue #695).
    public var displayedState: CLIRoomState? {
        if cliSessionState == nil, agentSession?.hasPendingQuestions == true {
            return .waiting
        }
        return CLIRoomState.displayed(override: cliSessionState, agentState: agentSession?.state)
    }

    /// The custom description for this session.
    ///
    /// Persisted at session scope via the `@ctrlx-description` tmux user
    /// option, so every pane in the session reports the same value. We scan
    /// any pane in any window so a partial refresh on the active window
    /// doesn't briefly flip the value to nil.
    public var customDescription: String? {
        windows.compactMap(\.customDescription).first
    }

    /// The custom color for this session.
    ///
    /// Persisted at session scope via the `@ctrlx-color` tmux user option;
    /// see `customDescription` for the same any-pane fallback rationale.
    public var customColor: RoomColor? {
        windows.compactMap(\.customColor).first
    }

    /// The custom emoji icon for this session.
    ///
    /// Persisted at session scope via the `@ctrlx-emoji` tmux user option;
    /// see `customDescription` for the same any-pane fallback rationale.
    public var customEmoji: String? {
        windows.compactMap(\.customEmoji).first
    }

    /// Whether this room is pinned across devices (`@ctrlx-pinned` or resource-only pin).
    public var isPinned: Bool {
        resourceRoom?.isPinned == true || windows.contains(where: \.isPinned)
    }

    /// Filters out panes already claimed by a unified `WorkspaceRoom` so the Host fallback
    /// directory list never duplicates Agents owned by unified Rooms.
    public func excludingClaimedPanes(
        hostID: UUID?,
        claimedAgentIDs: Set<AgentID>,
        promotedRoomIDs: Set<UUID> = []
    ) -> RemoteRoom? {
        if isOrbie { return self }
        guard let hostID else { return self }
        if let resourceID = resourceRoom?.id, promotedRoomIDs.contains(resourceID) {
            let remaining = windows.compactMap { $0.excludingClaimedPanes(hostID: hostID, claimedAgentIDs: claimedAgentIDs) }
            guard !remaining.isEmpty else { return nil }
            return RemoteRoom(sessionName: sessionName, windows: remaining, resourceRoom: nil)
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
        return RemoteRoom(sessionName: sessionName, windows: remaining, resourceRoom: resourceRoom)
    }

    /// Latest Host-side user interaction timestamp for this room, if supplied by the Host.
    public var lastUserInteractionAt: Date? {
        let paneInteraction = windows.compactMap(\.lastUserInteractionAt).max()
        return [resourceRoom?.lastUserInteractionAt, paneInteraction].compactMap { $0 }.max()
    }

    /// Latest known Host-side activity across agent task events and user interactions.
    public var latestHostActivityAt: Date? {
        let agent = windows.flatMap(\.panes).compactMap(\.lastAgentActivityAt).max()
        return [agent, lastUserInteractionAt].compactMap { $0 }.max()
    }

    /// Groups windows by session and returns sorted sessions
    public static func groupWindows(_ windows: [TmuxWindow], resources: [ResourceRoom] = []) -> [RemoteRoom] {
        var grouped = Dictionary(grouping: windows) { $0.sessionName }
        for session in resources where grouped[session.name] == nil {
            grouped[session.name] = []
        }

        return grouped.map { name, sessionWindows in
            RemoteRoom(
                sessionName: name,
                windows: sessionWindows.sorted { $0.windowIndex < $1.windowIndex },
                resourceRoom: resources.first { $0.name == name }
            )
        }
        .sorted { $0.sessionName < $1.sessionName }
    }
}

/// Captures a remote room's exact identity when the user initiates a pin/unpin
/// action so delayed execution (e.g. dismissing the iOS More sheet) cannot
/// retarget a newly created room that reused the same name.
public struct RemoteRoomPinTarget: Equatable, Sendable {
    public let sessionName: String
    public let inputBinding: ViewerWorkspaceInputBinding?
    public let resourceSessionID: UUID?

    public init(
        sessionName: String,
        inputBinding: ViewerWorkspaceInputBinding?,
        resourceSessionID: UUID?
    ) {
        self.sessionName = sessionName
        self.inputBinding = inputBinding
        self.resourceSessionID = resourceSessionID
    }

    public static func capture(
        session: RemoteRoom,
        inputState: ViewerWorkspaceInputState?
    ) -> Self {
        if session.windows.isEmpty {
            if let resourceID = session.resourceRoom?.id {
                return .init(sessionName: session.sessionName, inputBinding: nil, resourceSessionID: resourceID)
            }
            return .init(sessionName: session.sessionName, inputBinding: .unavailable, resourceSessionID: nil)
        }
        let binding = inputState?.sessionBinding(name: session.sessionName) ?? .unavailable
        return .init(sessionName: session.sessionName, inputBinding: binding, resourceSessionID: nil)
    }

    public func command(pinned: Bool) -> SetSessionPinned {
        SetSessionPinned(
            sessionName: sessionName,
            pinned: pinned,
            resourceSessionID: resourceSessionID
        )
    }
}
