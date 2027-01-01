import CtrlxCore
import CtrlxNetworking
import Foundation

/// Pure adjacent-tab navigation and drag-session validation for unified iOS Rooms.
///
/// Kept platform-agnostic so `CtrlxFeatureTests` can verify cross-Host routing,
/// offline membership, boundaries, single-member fallback, and mid-drag mutations
/// directly on macOS without UIKit.
enum IOSWorkspaceRoomTabNavigation {
    struct SwipeSession: Equatable, Sendable {
        let sourceAgentID: AgentID
        let direction: TerminalWindowSwipePolicy.Direction
        let isMultiMemberMode: Bool
        let expectedTargetAgentID: AgentID?
    }

    enum Resolution: Equatable, Sendable {
        /// Switch to the validated adjacent Room member route.
        case switchTo(WorkspaceRoomPaneRoute)
        /// Multi-member Room boundary (first tab dragging right, or last tab dragging left).
        case boundary
        /// Single-member Room preserves existing Folder-level resource swipe behavior.
        case fallbackToFolderResources
        /// Membership, ordering, source, or single/multi-member mode changed mid-drag.
        case cancelled
    }

    static func adjacentRoute(
        from sourceAgentID: AgentID,
        direction: TerminalWindowSwipePolicy.Direction,
        in routes: [WorkspaceRoomPaneRoute]
    ) -> WorkspaceRoomPaneRoute? {
        guard
            routes.count > 1,
            let index = routes.firstIndex(where: { $0.agentID == sourceAgentID }) else {
            return nil
        }
        let targetIndex = index + (direction == .next ? 1 : -1)
        guard routes.indices.contains(targetIndex) else { return nil }
        return routes[targetIndex]
    }

    static func beginSwipe(
        from sourceAgentID: AgentID?,
        direction: TerminalWindowSwipePolicy.Direction,
        in routes: [WorkspaceRoomPaneRoute]
    ) -> SwipeSession? {
        guard let sourceAgentID, routes.contains(where: { $0.agentID == sourceAgentID }) else {
            return nil
        }
        let isMulti = routes.count > 1
        let target = isMulti ? adjacentRoute(from: sourceAgentID, direction: direction, in: routes) : nil
        return SwipeSession(
            sourceAgentID: sourceAgentID,
            direction: direction,
            isMultiMemberMode: isMulti,
            expectedTargetAgentID: target?.agentID
        )
    }

    static func resolve(
        session: SwipeSession,
        currentSourceAgentID: AgentID?,
        currentRoutes: [WorkspaceRoomPaneRoute]
    ) -> Resolution {
        guard
            currentSourceAgentID == session.sourceAgentID,
            currentRoutes.contains(where: { $0.agentID == session.sourceAgentID }) else {
            return .cancelled
        }
        let currentIsMulti = currentRoutes.count > 1
        guard currentIsMulti == session.isMultiMemberMode else {
            return .cancelled
        }
        guard currentIsMulti else {
            return .fallbackToFolderResources
        }
        let liveTarget = adjacentRoute(
            from: session.sourceAgentID,
            direction: session.direction,
            in: currentRoutes
        )
        guard liveTarget?.agentID == session.expectedTargetAgentID else {
            return .cancelled
        }
        if let liveTarget {
            return .switchTo(liveTarget)
        }
        return .boundary
    }
}

/// Bridges start-of-drag snapshot capture and live release-time Room tab validation
/// from `IOSWorkspaceRoomView` through `RoomWorkspaceDestination` into `WindowLayoutView`.
@MainActor
struct WorkspaceRoomTabSwipeBridge {
    let frozenSourceAgentID: AgentID
    let frozenRoutes: [WorkspaceRoomPaneRoute]
    let resolveLive: @MainActor (IOSWorkspaceRoomTabNavigation.SwipeSession) -> IOSWorkspaceRoomTabNavigation.Resolution
    let commitLive: @MainActor (IOSWorkspaceRoomTabNavigation.SwipeSession) -> IOSWorkspaceRoomTabNavigation.Resolution

    func beginSession(
        direction: TerminalWindowSwipePolicy.Direction
    ) -> IOSWorkspaceRoomTabNavigation.SwipeSession? {
        IOSWorkspaceRoomTabNavigation.beginSwipe(
            from: frozenSourceAgentID,
            direction: direction,
            in: frozenRoutes
        )
    }
}
