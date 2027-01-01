import CtrlxNetworking
import Foundation
import Observation

/// Independent per-pane routing identity for an Agent tab inside a unified mixed-Host
/// Room workbench. Never keys multiple Hosts by tmux pane ID alone, and keeps physical
/// tmux `directorySessionID` strictly distinct from the logical `WorkspaceRoom.id`.
public struct WorkspaceRoomPaneRoute: Equatable, Hashable, Identifiable, Sendable {
    public let agentID: AgentID
    public let host: RoomHostKey
    public let pairID: String?
    public let hostID: UUID
    public let hostDisplayName: String
    /// Physical backing Directory tmux session name on `host`.
    public let sessionName: String?
    /// Physical backing Directory tmux `@ctrlx-recovery-session` / `ResourceRoom.id` UUID.
    public let directorySessionID: UUID?
    /// Physical canonical working directory reported by the pane (when available).
    public let workingDirectory: String?
    public let windowStableID: String?
    public let tmuxPaneID: String?
    public let title: String
    public let subtitle: String?
    public let pluginID: String?
    public let isOnline: Bool
    public let isWorking: Bool
    public let needsAttention: Bool
    public let hasPendingQuestions: Bool
    public let hasActiveWorkflow: Bool

    public var id: AgentID {
        agentID
    }

    /// Unique SwiftUI view identity combining Host identity and durable pane UUID so
    /// two panes with the same tmux pane ID (e.g. `%1` on Host A and `%1` on Host B)
    /// never collide in mixed-Host split views.
    public var viewIdentity: String {
        "\(host.storageKey):\(hostID.uuidString):\(agentID.paneID.uuidString)"
    }

    public init(
        agentID: AgentID,
        host: RoomHostKey,
        pairID: String? = nil,
        hostID: UUID,
        hostDisplayName: String,
        sessionName: String? = nil,
        directorySessionID: UUID? = nil,
        workingDirectory: String? = nil,
        windowStableID: String? = nil,
        tmuxPaneID: String? = nil,
        title: String,
        subtitle: String? = nil,
        pluginID: String? = nil,
        isOnline: Bool,
        isWorking: Bool = false,
        needsAttention: Bool = false,
        hasPendingQuestions: Bool = false,
        hasActiveWorkflow: Bool = false
    ) {
        self.agentID = agentID
        self.host = host
        self.pairID = pairID
        self.hostID = hostID
        self.hostDisplayName = hostDisplayName
        self.sessionName = sessionName
        self.directorySessionID = directorySessionID
        self.workingDirectory = workingDirectory
        self.windowStableID = windowStableID
        self.tmuxPaneID = tmuxPaneID
        self.title = title
        self.subtitle = subtitle
        self.pluginID = pluginID
        self.isOnline = isOnline
        self.isWorking = isWorking
        self.needsAttention = needsAttention
        self.hasPendingQuestions = hasPendingQuestions
        self.hasActiveWorkflow = hasActiveWorkflow
    }
}

/// Live cross-Host aggregate status displayed on unified Room rows and headers.
public struct WorkspaceRoomLiveSummary: Equatable, Sendable {
    public let totalMembers: Int
    public let onlineCount: Int
    public let workingCount: Int
    public let attentionCount: Int
    public let hostCount: Int
    public let hasOfflineMembers: Bool

    public init(routes: [WorkspaceRoomPaneRoute]) {
        self.totalMembers = routes.count
        self.onlineCount = routes.filter(\.isOnline).count
        self.workingCount = routes.filter { $0.isOnline && $0.isWorking }.count
        self.attentionCount = routes.filter { $0.isOnline && ($0.needsAttention || $0.hasPendingQuestions) }.count
        self.hostCount = Set(routes.map(\.hostID)).count
        self.hasOfflineMembers = onlineCount < totalMembers
    }
}

/// Per-Room workbench selection and mixed-Host split state.
/// Each split side resolves its own independent `WorkspaceRoomPaneRoute` so Local + Remote
/// or Remote A + Remote B panes operate side-by-side without sharing tmux session state.
@MainActor
@Observable
final public class WorkspaceRoomWorkbenchState {
    public enum SplitSide: Equatable, Hashable, Sendable {
        case left
        case right
    }

    public var selectedLeftAgentID: AgentID?
    public var selectedRightAgentID: AgentID?
    public var isSplit = false
    public var splitRatio: CGFloat = 0.5
    public var focusedSide: SplitSide = .left

    public init() { }

    public func reconcile(routes: [WorkspaceRoomPaneRoute]) {
        let validIDs = Set(routes.map(\.agentID))

        if let left = selectedLeftAgentID, !validIDs.contains(left) {
            selectedLeftAgentID = nil
        }
        if let right = selectedRightAgentID, !validIDs.contains(right) {
            selectedRightAgentID = nil
        }

        if selectedLeftAgentID == nil {
            selectedLeftAgentID = routes.first(where: { $0.isOnline && $0.agentID != selectedRightAgentID })?.agentID
                ?? routes.first(where: { $0.agentID != selectedRightAgentID })?.agentID
                ?? selectedRightAgentID
        }

        if selectedRightAgentID == selectedLeftAgentID {
            selectedRightAgentID = nil
        }

        if isSplit {
            if selectedRightAgentID == nil {
                selectedRightAgentID = routes.first(where: { $0.isOnline && $0.agentID != selectedLeftAgentID })?.agentID
                    ?? routes.first(where: { $0.agentID != selectedLeftAgentID })?.agentID
            }
            if selectedRightAgentID == nil {
                isSplit = false
                focusedSide = .left
            }
        } else {
            selectedRightAgentID = nil
            focusedSide = .left
        }
    }

    public func select(_ agentID: AgentID, on explicitSide: SplitSide? = nil) {
        if let explicitSide {
            switch explicitSide {
            case .left:
                if isSplit, selectedRightAgentID == agentID {
                    selectedRightAgentID = selectedLeftAgentID
                }
                selectedLeftAgentID = agentID
                focusedSide = .left
            case .right:
                if selectedLeftAgentID == agentID {
                    focusedSide = .left
                    return
                }
                isSplit = true
                selectedRightAgentID = agentID
                focusedSide = .right
            }
            return
        }

        if isSplit {
            if selectedRightAgentID == agentID {
                focusedSide = .right
                return
            }
            if selectedLeftAgentID == agentID {
                focusedSide = .left
                return
            }
            switch focusedSide {
            case .left:
                selectedLeftAgentID = agentID
            case .right:
                selectedRightAgentID = agentID
            }
        } else {
            selectedLeftAgentID = agentID
            focusedSide = .left
        }
    }

    public func toggleSplit(for agentID: AgentID, in routes: [WorkspaceRoomPaneRoute]) {
        if isSplit {
            if selectedRightAgentID == agentID {
                closeSplit()
                return
            }
            if selectedLeftAgentID == agentID {
                if let right = selectedRightAgentID {
                    selectedLeftAgentID = right
                    selectedRightAgentID = agentID
                    focusedSide = .right
                } else {
                    closeSplit()
                }
                return
            }
            selectedRightAgentID = agentID
            focusedSide = .right
            return
        }

        guard routes.count >= 2 else { return }
        if selectedLeftAgentID == nil {
            selectedLeftAgentID = routes.first(where: { $0.agentID != agentID })?.agentID
        }
        if selectedLeftAgentID == agentID {
            let other = routes.first(where: { $0.isOnline && $0.agentID != agentID })?.agentID
                ?? routes.first(where: { $0.agentID != agentID })?.agentID
            guard let other else { return }
            selectedRightAgentID = other
            isSplit = true
            focusedSide = .right
        } else {
            selectedRightAgentID = agentID
            isSplit = true
            focusedSide = .right
        }
    }

    public func closeSplit() {
        isSplit = false
        selectedRightAgentID = nil
        focusedSide = .left
    }

    public func resolvedLeft(in routes: [WorkspaceRoomPaneRoute]) -> WorkspaceRoomPaneRoute? {
        if let selectedLeftAgentID, let exact = routes.first(where: { $0.agentID == selectedLeftAgentID }) {
            return exact
        }
        return routes.first(where: \.isOnline) ?? routes.first
    }

    public func resolvedRight(in routes: [WorkspaceRoomPaneRoute]) -> WorkspaceRoomPaneRoute? {
        guard isSplit, let selectedRightAgentID else { return nil }
        return routes.first(where: { $0.agentID == selectedRightAgentID })
    }

    public func activeRoute(in routes: [WorkspaceRoomPaneRoute]) -> WorkspaceRoomPaneRoute? {
        if isSplit, focusedSide == .right, let right = resolvedRight(in: routes) {
            return right
        }
        return resolvedLeft(in: routes)
    }
}

/// Aggregated live activity metrics across a unified `WorkspaceRoom`'s member panes,
/// feeding `CrossHostRoomGrouping` (`Pinned / Active / Recent`) consistently across Mac and iOS.
public struct WorkspaceRoomActivityAggregate: Equatable, Sendable {
    public let hostDisplayName: String
    public let isHostOnline: Bool
    public let displayedState: CLIRoomState?
    public let hasPendingQuestions: Bool
    public let hasProgress: Bool
    public let hasActiveWorkflow: Bool
    public let hasWorkflowAttention: Bool
    public let lastAgentActivityAt: Date?
    public let lastUserInteractionAt: Date?
    public let searchableTexts: [String]

    /// Stable synthetic `CrossHostRoomKey` namespace used for unified Rooms in `CrossHostRoomGrouping`
    /// and local visit-history tracking without colliding with real Host pair IDs.
    public static let visitHostKey = RoomHostKey.remote(hostID: "__workspace_room__")

    public static func crossHostKey(for roomID: UUID) -> CrossHostRoomKey {
        CrossHostRoomKey(host: visitHostKey, sessionName: roomID.uuidString)
    }

    public static func aggregate(
        room: WorkspaceRoom,
        routes: [WorkspaceRoomPaneRoute],
        panes: [PaneState]
    ) -> Self {
        let summary = WorkspaceRoomLiveSummary(routes: routes)
        let hostDisplayName: String = if summary.hostCount > 1 {
            "\(summary.hostCount) Hosts"
        } else if let first = routes.first?.hostDisplayName, !first.isEmpty {
            first
        } else {
            "Room"
        }
        let isOnline = routes.contains(where: \.isOnline)
        let hasPendingQuestions = panes.contains { $0.agentSession?.hasPendingQuestions == true }
        let displayedStates: [CLIRoomState] = panes.compactMap { pane in
            if pane.cliSessionState == nil, pane.agentSession?.hasPendingQuestions == true {
                return .waiting
            }
            return CLIRoomState.displayed(override: pane.cliSessionState, agentState: pane.agentSession?.state)
        }
        let displayedState: CLIRoomState? = if displayedStates.contains(.waiting) || hasPendingQuestions {
            .waiting
        } else if displayedStates.contains(.working) {
            .working
        } else if displayedStates.contains(.idle) {
            .idle
        } else {
            nil
        }
        let workflows = panes.activeWorkflowStatuses
        let hasProgress = panes.effectiveProgress != nil
        let lastAgentActivityAt = panes.compactMap(\.lastAgentActivityAt).max()
        let lastUserInteractionAt = panes.compactMap(\.lastUserInteractionAt).max()

        var searchable: [String] = [room.name]
        if let description = room.description, !description.isEmpty {
            searchable.append(description)
        }
        for route in routes {
            if !route.title.isEmpty {
                searchable.append(route.title)
            }
            if !route.hostDisplayName.isEmpty {
                searchable.append(route.hostDisplayName)
            }
        }
        for pane in panes {
            if let agentName = pane.agentSession?.displayName, !agentName.isEmpty {
                searchable.append(agentName)
            }
        }
        return Self(
            hostDisplayName: hostDisplayName,
            isHostOnline: isOnline,
            displayedState: displayedState,
            hasPendingQuestions: hasPendingQuestions,
            hasProgress: hasProgress,
            hasActiveWorkflow: !workflows.isEmpty,
            hasWorkflowAttention: workflows.contains(where: \.needsAttention),
            lastAgentActivityAt: lastAgentActivityAt,
            lastUserInteractionAt: lastUserInteractionAt,
            searchableTexts: searchable
        )
    }
}

public extension WorkspaceRoomStore {
    var offlineReadOnlyBannerText: String? {
        guard isReadOnlyCache else { return nil }
        switch source {
        case .relayAccount:
            return "Offline cache (read-only). Connected Agents still work; reconnect to edit Rooms or start cross-Host workflows."
        case let .primaryRemoteHost(_, _, hostName):
            return "Primary Host “\(hostName)” is offline (read-only cache). Reconnect or choose another Primary Host to edit Rooms."
        case .localHost,
             .unconfigured:
            return nil
        }
    }
}

/// Pure ownership & rename-safe close validation shared by iOS and cross-platform tests (#2/#3).
public enum WorkspaceRoomCloseGuard {
    /// Ensures the active unified Room storage source did not drift between when the user
    /// initiated a close action (including opening `Archive with Note…` or confirmation) and
    /// when close execution proceeds (#2/#3).
    public static func validateSourceToken(
        expected: WorkspaceRoomSourceToken?,
        current: WorkspaceRoomSourceToken?
    ) -> String? {
        guard let expected else { return nil }
        guard current == expected else {
            return "Active Room storage changed while closing. Verify Room membership and try again."
        }
        return nil
    }

    /// Returns true if any pane belonging to persistent `sessionID` (or `sessionName` when
    /// `sessionID` is unavailable) is claimed by a unified Room, or if ownership cannot be
    /// verified while claimed Room Agents exist (fail closed).
    public static func sessionHasClaimedPanes(
        windows: [TmuxWindow],
        hostUUID: UUID?,
        sessionID: UUID?,
        sessionName: String,
        claimedAgentIDs: Set<AgentID>
    ) -> Bool {
        guard !claimedAgentIDs.isEmpty else { return false }
        guard let hostUUID else { return true }
        let matchingPanes: [PaneState] = if let sessionID {
            windows.flatMap(\.panes).filter { $0.workspaceIdentity?.sessionID == sessionID }
        } else {
            windows.filter { $0.sessionName == sessionName }.flatMap(\.panes)
        }
        return matchingPanes.contains { pane in
            guard let paneUUID = pane.workspaceIdentity?.paneID else { return true }
            return claimedAgentIDs.contains(AgentID(hostID: hostUUID, paneID: paneUUID))
        }
    }

    /// Validates whether closing `windowPanes` is still authorized for `expectedRoomID`
    /// (unified Room member close) or unassigned fallback close (`expectedRoomID == nil`).
    /// Returns an actionable user error when authorization was lost or cannot be confirmed.
    public static func validateWindowCloseOwnership(
        windowPanes: [PaneState],
        hostUUID: UUID?,
        expectedRoomID: UUID?,
        expectedAgentID: AgentID?,
        rooms: [WorkspaceRoom],
        claimedAgentIDs: Set<AgentID>
    ) -> String? {
        if let expectedRoomID {
            guard
                let hostUUID,
                windowPanes.count == 1,
                let paneUUID = windowPanes.first?.workspaceIdentity?.paneID else {
                return "Cannot verify this Agent's Room ownership yet. Refresh and try again."
            }
            let liveAgentID = AgentID(hostID: hostUUID, paneID: paneUUID)
            if let expectedAgentID, liveAgentID != expectedAgentID {
                return "This Agent changed while closing. Reopen the tab menu and try again."
            }
            guard rooms.first(where: { $0.id == expectedRoomID })?.contains(hostID: hostUUID, paneID: paneUUID) == true else {
                return "This Agent is no longer a member of this Room."
            }
            return nil
        }
        guard !claimedAgentIDs.isEmpty else { return nil }
        guard let hostUUID else {
            return "Cannot verify this Agent's Room ownership yet. Refresh and try again."
        }
        for pane in windowPanes {
            guard let paneUUID = pane.workspaceIdentity?.paneID else {
                return "Cannot verify this Agent's Room ownership yet. Refresh and try again."
            }
            if claimedAgentIDs.contains(AgentID(hostID: hostUUID, paneID: paneUUID)) {
                return "This Agent now belongs to a Room and cannot be closed from this folder."
            }
        }
        return nil
    }
}

/// Destination resolution when continuing an existing Handoff conversation without mutating
/// any Room membership (#12b/#14a).
public enum WorkspaceRoomHandoffReturnTarget: Equatable, Sendable {
    case selectMemberInCurrentRoom(AgentID)
    case openWorkspaceRoom(roomID: UUID, agentID: AgentID)
    case openFallbackSession

    public static func resolve(
        currentRoomID: UUID?,
        targetAgentID: AgentID?,
        rooms: [WorkspaceRoom]
    ) -> Self {
        guard let targetAgentID else { return .openFallbackSession }
        if let owner = rooms.first(where: { $0.contains(hostID: targetAgentID.hostID, paneID: targetAgentID.paneID) }) {
            if owner.id == currentRoomID {
                return .selectMemberInCurrentRoom(targetAgentID)
            }
            return .openWorkspaceRoom(roomID: owner.id, agentID: targetAgentID)
        }
        return .openFallbackSession
    }

    /// True only when a fallback directory view (`scopedPaneID == nil`) returns to an
    /// unassigned pane inside the same physical session. If the returned pane belongs to a
    /// unified Room, returns `false` so the caller navigates into that Room instead of
    /// trapping selection on an empty/filtered fallback tab (#12b/#14a).
    public static func shouldStayInFallbackSession(
        scopedPaneID: String?,
        currentSessionName: String,
        actualSessionName: String,
        targetAgentID: AgentID?,
        rooms: [WorkspaceRoom]
    ) -> Bool {
        guard scopedPaneID == nil, actualSessionName == currentSessionName else {
            return false
        }
        return resolve(currentRoomID: nil, targetAgentID: targetAgentID, rooms: rooms) == .openFallbackSession
    }
}
