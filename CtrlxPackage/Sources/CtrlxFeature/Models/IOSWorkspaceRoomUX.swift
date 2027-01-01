import CtrlxCore
import CtrlxNetworking
import Foundation

/// Cross-platform pure policy for choosing the default Agent when opening a
/// unified `WorkspaceRoom` from the Rooms list, and reconciling one-shot
/// offline→online recovery without stealing focus after manual selection.
enum IOSWorkspaceRoomSelectionPolicy {
    struct Reconciliation: Equatable, Sendable {
        let selectedAgentID: AgentID?
        let hasResolvedOnlineSelection: Bool
        let recordedOnlineAgentID: AgentID?
        let shouldRecordLocalVisit: Bool
    }

    /// Per-Agent recency timestamp combining Host per-pane interaction, Host
    /// per-pane Agent task activity, and iOS device-local visit time.
    /// Explicitly excludes session-level `PaneState.lastUserInteractionAt`
    /// (which is shared across all panes in the same tmux session).
    static func recencyTimestamp(pane: PaneState?, localVisit: Date?) -> Date? {
        [pane?.lastPaneInteractionAt, pane?.lastAgentActivityAt, localVisit]
            .compactMap { $0 }
            .max()
    }

    /// Selects the most recently visited/active Agent among online members
    /// (falling back to all members only when none are online). Ties preserve
    /// the Room's member order.
    static func mostRecentlyVisitedAgentID(
        in routes: [WorkspaceRoomPaneRoute],
        panesByAgentID: [AgentID: PaneState],
        localVisit: (AgentID) -> Date?
    ) -> AgentID? {
        let onlineRoutes = routes.filter(\.isOnline)
        let pool = onlineRoutes.isEmpty ? routes : onlineRoutes
        guard let first = pool.first else { return nil }
        var bestID = first.agentID
        var bestTimestamp = recencyTimestamp(pane: panesByAgentID[first.agentID], localVisit: localVisit(first.agentID))
        for route in pool.dropFirst() {
            guard
                let candidate = recencyTimestamp(
                    pane: panesByAgentID[route.agentID],
                    localVisit: localVisit(route.agentID)
                ) else { continue }
            if let currentBest = bestTimestamp {
                if candidate > currentBest {
                    bestID = route.agentID
                    bestTimestamp = candidate
                }
            } else {
                bestID = route.agentID
                bestTimestamp = candidate
            }
        }
        return bestID
    }

    static func reconcile(
        initialExplicitAgentID: AgentID?,
        currentSelectedAgentID: AgentID?,
        hasUserSelectedAgent: Bool,
        hasResolvedOnlineSelection: Bool,
        recordedOnlineAgentID: AgentID? = nil,
        routes: [WorkspaceRoomPaneRoute],
        panesByAgentID: [AgentID: PaneState],
        localVisit: (AgentID) -> Date?
    ) -> Reconciliation {
        guard !routes.isEmpty else {
            return .init(
                selectedAgentID: nil,
                hasResolvedOnlineSelection: hasResolvedOnlineSelection,
                recordedOnlineAgentID: nil,
                shouldRecordLocalVisit: false
            )
        }
        let routeByID = Dictionary(routes.map { ($0.agentID, $0) }, uniquingKeysWith: { first, _ in first })

        func finalize(selected pickedID: AgentID?, resolvedOnline: Bool) -> Reconciliation {
            let pickedOnline = pickedID.flatMap { routeByID[$0]?.isOnline } == true
            let shouldRecord = pickedOnline && pickedID != recordedOnlineAgentID
            let nextRecorded: AgentID? = if shouldRecord {
                pickedID
            } else if pickedID == recordedOnlineAgentID {
                recordedOnlineAgentID
            } else {
                nil
            }
            return .init(
                selectedAgentID: pickedID,
                hasResolvedOnlineSelection: resolvedOnline || pickedOnline,
                recordedOnlineAgentID: nextRecorded,
                shouldRecordLocalVisit: shouldRecord
            )
        }

        // Explicit jumps (bell/push notification, Workflow, Orbie, Handoff, archived launch)
        // always win over recency until the user manually switches tabs.
        if let explicit = initialExplicitAgentID, !hasUserSelectedAgent, routeByID[explicit] != nil {
            return finalize(selected: explicit, resolvedOnline: hasResolvedOnlineSelection)
        }

        if let current = currentSelectedAgentID, routeByID[current] != nil {
            if !hasUserSelectedAgent, !hasResolvedOnlineSelection, routes.contains(where: \.isOnline) {
                let picked = mostRecentlyVisitedAgentID(
                    in: routes,
                    panesByAgentID: panesByAgentID,
                    localVisit: localVisit
                )
                return finalize(selected: picked, resolvedOnline: false)
            }
            return finalize(selected: current, resolvedOnline: hasResolvedOnlineSelection)
        }

        let picked = mostRecentlyVisitedAgentID(
            in: routes,
            panesByAgentID: panesByAgentID,
            localVisit: localVisit
        )
        return finalize(selected: picked, resolvedOnline: hasResolvedOnlineSelection)
    }
}

/// Cross-platform pure policy for choosing the initial window and pane when
/// entering an unassigned Host Folder from the Rooms list (without explicit
/// `paneSelection`, creation target, or cold-start `restoresSelection`).
enum IOSFolderEntrySelection {
    struct Target: Equatable, Sendable {
        let windowId: String
        let paneId: String?
    }

    static func preferredTarget(
        in windows: [TmuxWindow],
        hostUUID: UUID?,
        restoredWindowID: String?,
        restoredPaneID: String?,
        localVisit: (AgentID) -> Date?
    ) -> Target? {
        guard !windows.isEmpty else { return nil }

        struct ScoredPane {
            let windowId: String
            let paneId: String
            let timestamp: Date
            let tieRank: Int
        }

        var best: ScoredPane?
        for window in windows {
            for pane in window.panes {
                let agentID: AgentID? = if let hostUUID, let paneUUID = pane.workspaceIdentity?.paneID {
                    AgentID(hostID: hostUUID, paneID: paneUUID)
                } else {
                    nil
                }
                guard
                    let timestamp = IOSWorkspaceRoomSelectionPolicy.recencyTimestamp(
                        pane: pane,
                        localVisit: agentID.flatMap(localVisit)
                    ) else { continue }
                let tieRank = if window.id == restoredWindowID && pane.paneId == restoredPaneID {
                    3
                } else if window.id == restoredWindowID {
                    2
                } else if window.isWindowActive && pane.isActive {
                    1
                } else {
                    0
                }
                let candidate = ScoredPane(
                    windowId: window.id,
                    paneId: pane.paneId,
                    timestamp: timestamp,
                    tieRank: tieRank
                )
                if let current = best {
                    if
                        candidate.timestamp > current.timestamp
                        || (candidate.timestamp == current.timestamp && candidate.tieRank > current.tieRank) {
                        best = candidate
                    }
                } else {
                    best = candidate
                }
            }
        }

        if let best {
            return Target(windowId: best.windowId, paneId: best.paneId)
        }

        if let restoredWindowID, let restored = windows.first(where: { $0.id == restoredWindowID }) {
            let paneID: String? = if let restoredPaneID, restored.panes.contains(where: { $0.paneId == restoredPaneID }) {
                restoredPaneID
            } else {
                restored.activePane?.paneId ?? restored.panes.first?.paneId
            }
            return Target(windowId: restored.id, paneId: paneID)
        }

        let fallback = windows.first(where: \.isWindowActive) ?? windows[0]
        return Target(
            windowId: fallback.id,
            paneId: fallback.activePane?.paneId ?? fallback.panes.first?.paneId
        )
    }
}

enum IOSFolderVisitRecordingPolicy {
    static func activeAgentID(
        scopedPaneID: String?,
        terminalIsVisible: Bool,
        hasPendingInitialPaneSelection: Bool,
        activePaneID: String?,
        hostUUID: UUID?,
        windows: [TmuxWindow]
    ) -> AgentID? {
        guard
            scopedPaneID == nil,
            terminalIsVisible,
            !hasPendingInitialPaneSelection,
            let activePaneID,
            let hostUUID,
            let paneUUID = windows.lazy.flatMap(\.panes)
                .first(where: { $0.paneId == activePaneID })?.workspaceIdentity?.paneID else {
            return nil
        }
        return AgentID(hostID: hostUUID, paneID: paneUUID)
    }
}

/// Tracks a user-initiated close of a Host-backed Files tab so catalog updates
/// (`syncHostTabs`) and the close RPC reply (`HostFileTabClient.close`) can
/// arrive in either order without losing or misattributing the revealed unified
/// Room Agent visit, while ignoring failed closes and mid-flight target switches.
struct PendingHostFilesClose: Equatable, Sendable {
    let tabID: UUID
    let scopedAgentID: AgentID?
    let wasSelectedWhenInitiated: Bool
    private(set) var didSelectAnotherTarget = false

    mutating func observeSelection(
        selectedFileID: UUID?,
        hasOtherResourceOverlay: Bool,
        liveFileTabIDs: Set<UUID>
    ) {
        if hasOtherResourceOverlay {
            didSelectAnotherTarget = true
            return
        }
        if let selectedFileID, selectedFileID != tabID {
            didSelectAnotherTarget = true
            return
        }
        // Selecting the terminal directly while the closing tab is still live means
        // the user navigated away from the closing tab before it closed.
        if selectedFileID == nil, liveFileTabIDs.contains(tabID) {
            didSelectAnotherTarget = true
        }
    }

    func agentIDToRecordOnCloseSucceeded(terminalIsVisible: Bool) -> AgentID? {
        guard !didSelectAnotherTarget else { return nil }
        return IOSScopedAgentResourceReturnPolicy.agentIDToRecordAfterUserResourceClose(
            scopedAgentID: scopedAgentID,
            wasSelectedBeforeClose: wasSelectedWhenInitiated,
            closeSucceeded: true,
            terminalIsVisibleAfterClose: terminalIsVisible
        )
    }
}

enum IOSScopedAgentResourceReturnPolicy {
    /// Returns the scoped unified-Room Agent to record when a user-initiated close
    /// of the currently active resource tab succeeds and reveals the terminal again.
    /// Excludes failed closes, background tab closes, remote passive removals, and
    /// cases where another resource overlay remains visible.
    static func agentIDToRecordAfterUserResourceClose(
        scopedAgentID: AgentID?,
        wasSelectedBeforeClose: Bool,
        closeSucceeded: Bool,
        terminalIsVisibleAfterClose: Bool
    ) -> AgentID? {
        guard
            let scopedAgentID,
            wasSelectedBeforeClose,
            closeSucceeded,
            terminalIsVisibleAfterClose else {
            return nil
        }
        return scopedAgentID
    }
}

/// Pure representation of one Room member row in the iOS Tabs sheet.
/// Keyed by durable `AgentID` so multi-Host Rooms with identical raw `%N`
/// pane IDs never collide, and only the active online Agent exposes `canClose`.
struct UnifiedRoomTabItem: Equatable, Identifiable, Sendable {
    let agentID: AgentID
    let title: String
    let hostDisplayName: String
    let showsHostName: Bool
    let isOnline: Bool
    let isCurrentActiveAgent: Bool
    let isTerminalSelected: Bool
    let isAgent: Bool
    let attention: AgentAttention?
    let progress: TerminalProgressState?
    let subtitle: String?
    let activeWindowStableID: String?

    var id: AgentID {
        agentID
    }

    var canClose: Bool {
        activeWindowStableID != nil
    }
}

enum UnifiedRoomTabsBuilder {
    static func items(
        routes: [WorkspaceRoomPaneRoute],
        activeAgentID: AgentID?,
        activeWindow: TmuxWindow?,
        isTerminalVisible: Bool,
        panesByAgentID: [AgentID: PaneState]
    ) -> [UnifiedRoomTabItem] {
        let showsHostName = Set(routes.map(\.hostID)).count > 1
        return routes.map { route in
            let isActive = route.agentID == activeAgentID
            let pane = panesByAgentID[route.agentID]
            let isAgent = route.pluginID != nil
                || pane?.agentSession != nil
                || (isActive && activeWindow?.hasClaude == true)
            let attention: AgentAttention? = if isActive, let activeWindow {
                activeWindow.attention
            } else if let pane {
                AgentAttention(panes: [pane])
            } else {
                nil
            }
            let progress: TerminalProgressState? = if isActive, let activeWindow {
                activeWindow.panes.effectiveProgress
            } else if let pane {
                [pane].effectiveProgress
            } else {
                nil
            }
            return UnifiedRoomTabItem(
                agentID: route.agentID,
                title: route.title,
                hostDisplayName: route.hostDisplayName,
                showsHostName: showsHostName,
                isOnline: route.isOnline,
                isCurrentActiveAgent: isActive,
                isTerminalSelected: isActive && route.isOnline && isTerminalVisible,
                isAgent: isAgent,
                attention: attention,
                progress: progress,
                subtitle: route.isOnline ? nil : route.subtitle,
                activeWindowStableID: (isActive && route.isOnline) ? activeWindow?.stableId : nil
            )
        }
    }
}
