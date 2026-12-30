import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Workspace Project routing, mixed-Host split workbench & iOS tab visibility")
@MainActor
struct WorkspaceProjectRouteTests {
    private func makeRoute(
        host: RoomHostKey,
        pairID: String? = nil,
        hostID: UUID,
        paneUUID: UUID = UUID(),
        hostName: String,
        tmuxPaneID: String = "%1",
        title: String,
        isOnline: Bool = true,
        isWorking: Bool = false,
        needsAttention: Bool = false,
        hasPendingQuestions: Bool = false
    ) -> ProjectPaneRoute {
        ProjectPaneRoute(
            agentID: AgentID(hostID: hostID, paneID: paneUUID),
            host: host,
            pairID: pairID,
            hostID: hostID,
            hostDisplayName: hostName,
            sessionName: "main",
            roomID: UUID(),
            windowStableID: "@1",
            tmuxPaneID: tmuxPaneID,
            title: title,
            subtitle: "main",
            pluginID: "codex",
            isOnline: isOnline,
            isWorking: isWorking,
            needsAttention: needsAttention,
            hasPendingQuestions: hasPendingQuestions
        )
    }

    @Test("Independent per-pane identity keeps identical tmux pane IDs across Hosts distinct")
    func independentRoutingAcrossHostsSharingTmuxPaneID() {
        let hostA = UUID()
        let hostB = UUID()
        let localRoute = makeRoute(
            host: .local,
            pairID: nil,
            hostID: hostA,
            hostName: "This Mac",
            tmuxPaneID: "%1",
            title: "Developer"
        )
        let remoteRoute = makeRoute(
            host: .remote(hostID: "pair-b"),
            pairID: "pair-b",
            hostID: hostB,
            hostName: "Mac Studio",
            tmuxPaneID: "%1",
            title: "Reviewer",
            isWorking: true
        )

        #expect(localRoute.tmuxPaneID == remoteRoute.tmuxPaneID)
        #expect(localRoute.id != remoteRoute.id)
        #expect(localRoute.viewIdentity != remoteRoute.viewIdentity)

        let summary = ProjectLiveSummary(routes: [localRoute, remoteRoute])
        #expect(summary.totalMembers == 2)
        #expect(summary.onlineCount == 2)
        #expect(summary.workingCount == 1)
        #expect(summary.attentionCount == 0)
        #expect(summary.hostCount == 2)
        #expect(!summary.hasOfflineMembers)
    }

    @Test("Mixed-Host ProjectWorkbenchState manages left/right split, focus, and removal reconciliation")
    func mixedHostSplitAndReconciliation() {
        let hostA = UUID()
        let hostB = UUID()
        let hostC = UUID()
        let routeA = makeRoute(host: .local, hostID: hostA, hostName: "This Mac", title: "Dev A")
        let routeB = makeRoute(host: .remote(hostID: "pair-b"), pairID: "pair-b", hostID: hostB, hostName: "Mac B", title: "Rev B")
        let routeC = makeRoute(host: .remote(hostID: "pair-c"), pairID: "pair-c", hostID: hostC, hostName: "Mac C", title: "QA C", isOnline: false, needsAttention: true)

        let routes = [routeA, routeB, routeC]
        let state = ProjectWorkbenchState()
        state.reconcile(routes: routes)
        #expect(state.resolvedLeft(in: routes)?.agentID == routeA.agentID)
        #expect(!state.isSplit)
        #expect(state.activeRoute(in: routes)?.agentID == routeA.agentID)

        // Open Remote B in split right alongside Local A
        state.toggleSplit(for: routeB.agentID, in: routes)
        #expect(state.isSplit)
        #expect(state.resolvedLeft(in: routes)?.agentID == routeA.agentID)
        #expect(state.resolvedRight(in: routes)?.agentID == routeB.agentID)
        #expect(state.focusedSide == .right)
        #expect(state.activeRoute(in: routes)?.agentID == routeB.agentID)

        // Selecting Left A shifts focus back to left without disturbing Right B
        state.select(routeA.agentID)
        #expect(state.focusedSide == .left)
        #expect(state.resolvedRight(in: routes)?.agentID == routeB.agentID)

        // Removing Right B falls back right split to remaining member C; removing C collapses split cleanly
        state.reconcile(routes: [routeA, routeC])
        #expect(state.isSplit)
        #expect(state.resolvedRight(in: [routeA, routeC])?.agentID == routeC.agentID)

        state.reconcile(routes: [routeA])
        #expect(!state.isSplit)
        #expect(state.resolvedRight(in: [routeA]) == nil)
        #expect(state.focusedSide == .left)
        #expect(state.resolvedLeft(in: [routeA])?.agentID == routeA.agentID)

        // Offline route does not count as online or attention in live summary
        let offlineSummary = ProjectLiveSummary(routes: [routeA, routeC])
        #expect(offlineSummary.totalMembers == 2)
        #expect(offlineSummary.onlineCount == 1)
        #expect(offlineSummary.attentionCount == 0)
        #expect(offlineSummary.hasOfflineMembers)
    }

    @Test("iOS root tab bar hides when Projects or Rooms has pushed navigation depth")
    func iosRootTabBarVisibilityForProjects() {
        #expect(!IOSRootTab.hidesTabBar(selectedTab: .projects, roomsNavigationDepth: 0, projectsNavigationDepth: 0))
        #expect(IOSRootTab.hidesTabBar(selectedTab: .projects, roomsNavigationDepth: 0, projectsNavigationDepth: 1))
        #expect(!IOSRootTab.hidesTabBar(selectedTab: .rooms, roomsNavigationDepth: 0, projectsNavigationDepth: 1))
        #expect(IOSRootTab.hidesTabBar(selectedTab: .rooms, roomsNavigationDepth: 1, projectsNavigationDepth: 0))
        #expect(!IOSRootTab.hidesTabBar(selectedTab: .workflows, roomsNavigationDepth: 2, projectsNavigationDepth: 2))
    }

    @Test("WorkspaceProjectStore exposes clear offline read-only cache banner text per source")
    func offlineBannerTextPerSource() {
        let store = WorkspaceProjectStore()
        #expect(store.offlineReadOnlyBannerText == nil)

        store.configureSource(.relayAccount(accountID: "acct-1", auth: RelayProjectsAuthContext(server: "https://relay.example.com")))
        #expect(store.isReadOnlyCache)
        #expect(store.offlineReadOnlyBannerText?.contains("Offline cache") == true)

        store.configureSource(.primaryRemoteHost(pairID: "pair-1", hostID: UUID(), hostName: "Studio Mac"))
        #expect(store.isReadOnlyCache)
        #expect(store.offlineReadOnlyBannerText?.contains("Studio Mac") == true)

        store.configureSource(.localHost(hostID: UUID()))
        #expect(!store.isReadOnlyCache)
        #expect(store.offlineReadOnlyBannerText == nil)
    }

    @Test("RoomStore.panes(for:) retains remote panes after agentSession attaches while keeping host isolation")
    func roomStorePanesForHostIncludesAgentSessions() {
        let store = RoomStore()
        let officeHostID = UUID()
        let officeIdentity = WorkspacePaneIdentity(
            serverID: "srv-office",
            sessionID: UUID(),
            windowID: UUID(),
            paneID: UUID()
        )
        let plainIdentity = WorkspacePaneIdentity(
            serverID: "srv-office",
            sessionID: officeIdentity.sessionID,
            windowID: UUID(),
            paneID: UUID()
        )
        let otherHostIdentity = WorkspacePaneIdentity(
            serverID: "srv-other",
            sessionID: UUID(),
            windowID: UUID(),
            paneID: UUID()
        )

        // Initially pane %1 has no agentSession yet (freshly launched terminal before plugin attaches).
        let initialPane = PaneState(
            paneId: "%1",
            target: "office-room:0.0",
            sessionName: "office-room",
            command: "zsh",
            currentPath: "/Users/office/repo",
            isActive: true,
            windowName: "office-agent",
            isWindowActive: true,
            workspaceIdentity: officeIdentity
        )
        let plainPane = PaneState(
            paneId: "%2",
            target: "office-room:1.0",
            sessionName: "office-room",
            command: "zsh",
            currentPath: "/Users/office/repo",
            isActive: false,
            windowName: "shell",
            isWindowActive: false,
            workspaceIdentity: plainIdentity
        )
        let otherHostPane = PaneState(
            paneId: "%1",
            target: "other:0.0",
            sessionName: "other",
            command: "codex",
            currentPath: "/Users/other/repo",
            isActive: true,
            windowName: "other-agent",
            isWindowActive: true,
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle),
            workspaceIdentity: otherHostIdentity
        )

        store.handleStateUpdate(SessionStateMessage(
            pairId: "pair-office",
            paneStates: ["%1": initialPane, "%2": plainPane],
            workspaceIdentity: WorkspaceIdentityScope(hostID: officeHostID, serverID: "srv-office")
        ))
        store.handleStateUpdate(SessionStateMessage(
            pairId: "pair-other",
            paneStates: ["%1": otherHostPane],
            workspaceIdentity: WorkspaceIdentityScope(hostID: UUID(), serverID: "srv-other")
        ))

        #expect(store.panes(for: "pair-office").contains { $0.workspaceIdentity?.paneID == officeIdentity.paneID })
        #expect(store.panes(for: "pair-office").count == 2)
        #expect(store.plainTerminalPanes.count == 2)

        // Once the Agent plugin attaches agentSession on Office, panes(for:) must STILL return %1
        // so Project routes (Mac/iOS) and remote CLI lookups do not flip the live Agent to offline.
        var attachedPane = initialPane
        attachedPane.command = "codex"
        attachedPane.agentSession = AgentSession(paneId: "%1", pluginID: "codex", state: .working)
        store.handleStateUpdate(SessionStateMessage(
            pairId: "pair-office",
            paneStates: ["%1": attachedPane, "%2": plainPane],
            workspaceIdentity: WorkspaceIdentityScope(hostID: officeHostID, serverID: "srv-office")
        ))

        let officePanes = store.panes(for: "pair-office")
        let matched = officePanes.first { $0.workspaceIdentity?.paneID == officeIdentity.paneID }
        #expect(officePanes.count == 2)
        #expect(matched?.agentSession?.pluginID == "codex")
        #expect(matched?.agentSession?.state == .working)
        #expect(!officePanes.contains { $0.workspaceIdentity?.paneID == otherHostIdentity.paneID })
        // plainTerminalPanes continues to return only non-agent panes.
        #expect(store.plainTerminalPanes.map(\.paneId) == ["%2"])
    }
}
