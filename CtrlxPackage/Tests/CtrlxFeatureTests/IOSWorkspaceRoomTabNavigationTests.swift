import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature
#if os(iOS)
    import UIKit
#endif

@Suite("iOS WorkspaceRoom tab swipe navigation")
struct IOSWorkspaceRoomTabNavigationTests {
    private static func makeRoute(
        hostID: UUID,
        paneID: UUID = UUID(),
        tmuxPaneID: String? = "%1",
        title: String,
        isOnline: Bool = true
    ) -> WorkspaceRoomPaneRoute {
        WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: hostID, paneID: paneID),
            host: .remote(hostID: hostID.uuidString),
            pairID: hostID.uuidString,
            hostID: hostID,
            hostDisplayName: "Mac-\(hostID.uuidString.prefix(4))",
            sessionName: "work",
            windowStableID: "@1",
            tmuxPaneID: tmuxPaneID,
            title: title,
            isOnline: isOnline
        )
    }

    @Test("Multi-Host Room swipes left to next and right to previous even when tmux pane IDs collide")
    func multiHostIdenticalTmuxPaneIDs() throws {
        let hostA = UUID()
        let hostB = UUID()
        let hostC = UUID()
        let routeA = Self.makeRoute(hostID: hostA, tmuxPaneID: "%1", title: "Host A · %1")
        let routeB = Self.makeRoute(hostID: hostB, tmuxPaneID: "%1", title: "Host B · %1")
        let routeC = Self.makeRoute(hostID: hostC, tmuxPaneID: "%1", title: "Host C · %1")
        let routes = [routeA, routeB, routeC]

        let nextFromA = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: routeA.agentID, direction: .next, in: routes))
        #expect(nextFromA.isMultiMemberMode)
        #expect(nextFromA.expectedTargetAgentID == routeB.agentID)
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: nextFromA, currentSourceAgentID: routeA.agentID, currentRoutes: routes)
                == .switchTo(routeB)
        )

        let nextFromB = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: routeB.agentID, direction: .next, in: routes))
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: nextFromB, currentSourceAgentID: routeB.agentID, currentRoutes: routes)
                == .switchTo(routeC)
        )

        let prevFromB = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: routeB.agentID, direction: .previous, in: routes))
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: prevFromB, currentSourceAgentID: routeB.agentID, currentRoutes: routes)
                == .switchTo(routeA)
        )
    }

    @Test("First and last tabs return .boundary without wrapping or falling back to Folder resources")
    func boundaryNoWrap() throws {
        let host = UUID()
        let first = Self.makeRoute(hostID: host, tmuxPaneID: "%1", title: "First")
        let last = Self.makeRoute(hostID: host, tmuxPaneID: "%2", title: "Last")
        let routes = [first, last]

        let prevAtFirst = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: first.agentID, direction: .previous, in: routes))
        #expect(prevAtFirst.isMultiMemberMode)
        #expect(prevAtFirst.expectedTargetAgentID == nil)
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: prevAtFirst, currentSourceAgentID: first.agentID, currentRoutes: routes)
                == .boundary
        )

        let nextAtLast = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: last.agentID, direction: .next, in: routes))
        #expect(nextAtLast.isMultiMemberMode)
        #expect(nextAtLast.expectedTargetAgentID == nil)
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: nextAtLast, currentSourceAgentID: last.agentID, currentRoutes: routes)
                == .boundary
        )
    }

    @Test("Offline members stay in visual strip order and can be swiped into and out of")
    func offlineMemberOrderAndSwipeOut() throws {
        let hostA = UUID()
        let hostB = UUID()
        let onlineBefore = Self.makeRoute(hostID: hostA, tmuxPaneID: "%1", title: "Online A", isOnline: true)
        let offlineMiddle = Self.makeRoute(hostID: hostB, tmuxPaneID: nil, title: "Offline B", isOnline: false)
        let onlineAfter = Self.makeRoute(hostID: hostA, tmuxPaneID: "%2", title: "Online C", isOnline: true)
        let routes = [onlineBefore, offlineMiddle, onlineAfter]

        let intoOffline = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: onlineBefore.agentID, direction: .next, in: routes))
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: intoOffline, currentSourceAgentID: onlineBefore.agentID, currentRoutes: routes)
                == .switchTo(offlineMiddle)
        )

        let outNext = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: offlineMiddle.agentID, direction: .next, in: routes))
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: outNext, currentSourceAgentID: offlineMiddle.agentID, currentRoutes: routes)
                == .switchTo(onlineAfter)
        )

        let outPrev = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: offlineMiddle.agentID, direction: .previous, in: routes))
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: outPrev, currentSourceAgentID: offlineMiddle.agentID, currentRoutes: routes)
                == .switchTo(onlineBefore)
        )
    }

    @Test("Single-member Room preserves existing Folder resource swipe behavior")
    func singleMemberRoomFallsBackToFolderResources() throws {
        let host = UUID()
        let sole = Self.makeRoute(hostID: host, tmuxPaneID: "%1", title: "Sole")
        let routes = [sole]

        #expect(IOSWorkspaceRoomTabNavigation.adjacentRoute(from: sole.agentID, direction: .next, in: routes) == nil)
        let nextSession = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: sole.agentID, direction: .next, in: routes))
        #expect(!nextSession.isMultiMemberMode)
        #expect(nextSession.expectedTargetAgentID == nil)
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: nextSession, currentSourceAgentID: sole.agentID, currentRoutes: routes)
                == .fallbackToFolderResources
        )
    }

    @Test("Empty Room or unknown source cancels safely without crashing")
    func emptyOrUnknownSource() {
        let unknown = AgentID(hostID: UUID(), paneID: UUID())
        let existing = Self.makeRoute(hostID: UUID(), title: "Existing")
        #expect(IOSWorkspaceRoomTabNavigation.beginSwipe(from: nil, direction: .next, in: [existing]) == nil)
        #expect(IOSWorkspaceRoomTabNavigation.beginSwipe(from: unknown, direction: .next, in: []) == nil)
        #expect(IOSWorkspaceRoomTabNavigation.beginSwipe(from: unknown, direction: .next, in: [existing]) == nil)
    }

    @Test("Mid-drag mutations (removal, insertion, reorder, source change, mode transition) cancel the switch")
    func midDragMutationsCancelSwitch() throws {
        let host = UUID()
        let routeA = Self.makeRoute(hostID: host, tmuxPaneID: "%1", title: "A")
        let routeB = Self.makeRoute(hostID: host, tmuxPaneID: "%2", title: "B")
        let routeC = Self.makeRoute(hostID: host, tmuxPaneID: "%3", title: "C")
        let routeX = Self.makeRoute(hostID: host, tmuxPaneID: "%4", title: "X")
        let initial = [routeA, routeB, routeC]

        let session = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: routeA.agentID, direction: .next, in: initial))
        #expect(session.expectedTargetAgentID == routeB.agentID)

        // 1. Expected target B removed -> adjacent is now C != B -> cancel.
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: session, currentSourceAgentID: routeA.agentID, currentRoutes: [routeA, routeC])
                == .cancelled
        )
        // 2. New member X inserted between A and B -> adjacent is now X != B -> cancel.
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: session, currentSourceAgentID: routeA.agentID, currentRoutes: [routeA, routeX, routeB, routeC])
                == .cancelled
        )
        // 3. Reordered [A, C, B] -> adjacent is now C != B -> cancel.
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: session, currentSourceAgentID: routeA.agentID, currentRoutes: [routeA, routeC, routeB])
                == .cancelled
        )
        // 4. Active source changed externally to B while dragging from A -> cancel.
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: session, currentSourceAgentID: routeB.agentID, currentRoutes: initial)
                == .cancelled
        )
        // 5. Source A removed from Room -> cancel.
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: session, currentSourceAgentID: routeA.agentID, currentRoutes: [routeB, routeC])
                == .cancelled
        )
        // 6. Multi-member shrank to single-member [A] mid-drag -> cancel (must NOT fall back to Folder resources).
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: session, currentSourceAgentID: routeA.agentID, currentRoutes: [routeA])
                == .cancelled
        )

        // 7. Boundary drag on first tab A (.previous) becomes non-boundary when X prepends -> cancel.
        let boundarySession = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: routeA.agentID, direction: .previous, in: [routeA, routeB]))
        #expect(boundarySession.expectedTargetAgentID == nil)
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: boundarySession, currentSourceAgentID: routeA.agentID, currentRoutes: [routeX, routeA, routeB])
                == .cancelled
        )
        // 8. Boundary drag on multi-member Room shrank to single-member -> cancel.
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: boundarySession, currentSourceAgentID: routeA.agentID, currentRoutes: [routeA])
                == .cancelled
        )

        // 9. Single-member drag grew into multi-member Room mid-drag -> cancel (must NOT jump to B or Folder resources).
        let singleSession = try #require(IOSWorkspaceRoomTabNavigation.beginSwipe(from: routeA.agentID, direction: .next, in: [routeA]))
        #expect(!singleSession.isMultiMemberMode)
        #expect(
            IOSWorkspaceRoomTabNavigation.resolve(session: singleSession, currentSourceAgentID: routeA.agentID, currentRoutes: [routeA, routeB])
                == .cancelled
        )
    }

    @Test("WorkspaceRoomTabSwipeBridge freezes drag-start snapshot and validates live state on commit")
    @MainActor
    func swipeBridgeFreezesStartAndValidatesLiveCommit() throws {
        let host = UUID()
        let routeA = Self.makeRoute(hostID: host, tmuxPaneID: "%1", title: "A")
        let routeB = Self.makeRoute(hostID: host, tmuxPaneID: "%2", title: "B")
        let routeC = Self.makeRoute(hostID: host, tmuxPaneID: "%3", title: "C")

        var liveRoutes = [routeA, routeB, routeC]
        var liveSelected: AgentID? = routeA.agentID
        var switchCount = 0

        let bridgeAtStart = WorkspaceRoomTabSwipeBridge(
            frozenSourceAgentID: routeA.agentID,
            frozenRoutes: liveRoutes,
            resolveLive: { session in
                IOSWorkspaceRoomTabNavigation.resolve(
                    session: session,
                    currentSourceAgentID: liveSelected,
                    currentRoutes: liveRoutes
                )
            },
            commitLive: { session in
                let resolution = IOSWorkspaceRoomTabNavigation.resolve(
                    session: session,
                    currentSourceAgentID: liveSelected,
                    currentRoutes: liveRoutes
                )
                if case let .switchTo(target) = resolution {
                    liveSelected = target.agentID
                    switchCount += 1
                }
                return resolution
            }
        )

        let session = try #require(bridgeAtStart.beginSession(direction: .next))
        // Simulate B being removed mid-drag before release.
        liveRoutes = [routeA, routeC]
        #expect(bridgeAtStart.resolveLive(session) == .cancelled)
        #expect(bridgeAtStart.commitLive(session) == .cancelled)
        #expect(liveSelected == routeA.agentID)
        #expect(switchCount == 0)

        // Restore [A, B, C] and start a fresh drag -> commits once to B.
        liveRoutes = [routeA, routeB, routeC]
        let fresh = try #require(bridgeAtStart.beginSession(direction: .next))
        #expect(bridgeAtStart.commitLive(fresh) == .switchTo(routeB))
        #expect(liveSelected == routeB.agentID)
        #expect(switchCount == 1)
    }

    #if os(iOS)
        @Test("Offline placeholder swipe protects leading 32pt Back edge and embedded UIControl buttons")
        @MainActor
        func offlineSwipeGuardProtectsBackEdgeAndControls() {
            let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            let button = UIButton(frame: CGRect(x: 100, y: 200, width: 140, height: 44))
            let buttonLabel = UIView(frame: CGRect(x: 10, y: 10, width: 80, height: 20))
            button.addSubview(buttonLabel)
            container.addSubview(button)

            let canStart = WorkspaceRoomContentSwipe.Coordinator.canStart
            #expect(canStart(container, 100))
            #expect(!canStart(container, 32))
            #expect(!canStart(container, 0))
            #expect(!canStart(button, 120))
            #expect(!canStart(buttonLabel, 120))
        }
    #endif
}
