import CtrlxCommon
import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxFeature

@Suite("iOS Room Tabs restoration and recent Agent selection")
struct IOSWorkspaceRoomUXTests {
    private let hostA = UUID()
    private let hostB = UUID()
    private let paneA1 = UUID()
    private let paneA2 = UUID()
    private let paneB1 = UUID()
    private let sessionA = UUID()
    private let sessionB = UUID()
    private let windowA1 = UUID()
    private let windowA2 = UUID()
    private let windowB1 = UUID()

    private func makeRoute(
        hostID: UUID,
        paneUUID: UUID,
        pairID: String? = "pair-a",
        hostDisplayName: String = "Mac Studio",
        sessionName: String? = "ctrlx",
        tmuxPaneID: String? = "%1",
        windowStableID: String? = "@1",
        title: String,
        subtitle: String? = nil,
        pluginID: String? = "codex",
        isOnline: Bool = true
    ) -> WorkspaceRoomPaneRoute {
        WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: hostID, paneID: paneUUID),
            host: .remote(hostID: pairID ?? hostID.uuidString),
            pairID: pairID,
            hostID: hostID,
            hostDisplayName: hostDisplayName,
            sessionName: sessionName,
            directorySessionID: hostID == hostA ? sessionA : sessionB,
            workingDirectory: "/tmp/work",
            windowStableID: windowStableID,
            tmuxPaneID: tmuxPaneID,
            title: title,
            subtitle: subtitle,
            pluginID: pluginID,
            isOnline: isOnline
        )
    }

    private func makePane(
        rawPaneID: String,
        sessionName: String = "ctrlx",
        windowIndex: Int = 0,
        tmuxWindowId: String = "@1",
        sessionUUID: UUID,
        windowUUID: UUID,
        paneUUID: UUID,
        isActive: Bool = true,
        isWindowActive: Bool = true,
        agentState: AgentState? = .idle,
        progress: TerminalProgressState? = nil,
        lastUserInteractionAt: Date? = nil,
        lastAgentActivityAt: Date? = nil,
        lastPaneInteractionAt: Date? = nil
    ) -> PaneState {
        let session: AgentSession? = agentState.map {
            AgentSession(paneId: rawPaneID, pluginID: "codex", state: $0)
        }
        return PaneState(
            paneId: rawPaneID,
            sessionName: sessionName,
            windowIndex: windowIndex,
            tmuxWindowId: tmuxWindowId,
            isActive: isActive,
            isWindowActive: isWindowActive,
            lastUserInteractionAt: lastUserInteractionAt,
            lastPaneInteractionAt: lastPaneInteractionAt,
            agentSession: session,
            lastAgentActivityAt: lastAgentActivityAt,
            progress: progress,
            workspaceIdentity: .init(
                serverID: "srv",
                sessionID: sessionUUID,
                windowID: windowUUID,
                paneID: paneUUID
            )
        )
    }

    // MARK: - AC1: Unified Room Tabs Builder

    @Test("Multi-Host Room with identical raw %1/@1 builds distinct AgentID rows and exposes close only on active online Agent")
    func multiHostTabsDistinctAndSafeClose() throws {
        let routeA = makeRoute(
            hostID: hostA, paneUUID: paneA1, pairID: "pair-a",
            hostDisplayName: "Office Mac", tmuxPaneID: "%1", windowStableID: "@1",
            title: "relay"
        )
        let routeB = makeRoute(
            hostID: hostB, paneUUID: paneB1, pairID: "pair-b",
            hostDisplayName: "Home Mac", tmuxPaneID: "%1", windowStableID: "@1",
            title: "workflow dev"
        )
        let routeOffline = makeRoute(
            hostID: hostA, paneUUID: paneA2, pairID: "pair-a",
            hostDisplayName: "Office Mac", tmuxPaneID: nil, windowStableID: nil,
            title: "archived-agent", subtitle: "Office Mac offline", isOnline: false
        )

        let paneA = makePane(
            rawPaneID: "%1", sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA1,
            agentState: .idle
        )
        let paneB = makePane(
            rawPaneID: "%1", sessionUUID: sessionB, windowUUID: windowB1, paneUUID: paneB1,
            agentState: .doneWorking(summary: "Finished"),
            progress: .normal(65)
        )
        let activeWindow = try #require(TmuxWindow.groupPanes([paneA]).first)

        let items = UnifiedRoomTabsBuilder.items(
            routes: [routeA, routeB, routeOffline],
            activeAgentID: routeA.agentID,
            activeWindow: activeWindow,
            isTerminalVisible: true,
            panesByAgentID: [routeA.agentID: paneA, routeB.agentID: paneB]
        )

        #expect(items.count == 3)
        #expect(Set(items.map(\.id)).count == 3)
        #expect(items.allSatisfy { $0.showsHostName })

        #expect(items[0].agentID == routeA.agentID)
        #expect(items[0].isCurrentActiveAgent)
        #expect(items[0].isTerminalSelected)
        #expect(items[0].canClose)
        #expect(items[0].subtitle == nil)

        #expect(items[1].agentID == routeB.agentID)
        #expect(!items[1].isCurrentActiveAgent)
        #expect(!items[1].isTerminalSelected)
        #expect(!items[1].canClose)
        #expect(items[1].attention == .other)
        #expect(items[1].progress == .normal(65))

        #expect(items[2].agentID == routeOffline.agentID)
        #expect(!items[2].isOnline)
        #expect(!items[2].canClose)
        #expect(items[2].subtitle == "Office Mac offline")

        // When viewing Files/Browser/Simulator, the active Agent row stays closable
        // without displaying a duplicate terminal selection checkmark.
        let whileViewingFiles = UnifiedRoomTabsBuilder.items(
            routes: [routeA, routeB],
            activeAgentID: routeA.agentID,
            activeWindow: activeWindow,
            isTerminalVisible: false,
            panesByAgentID: [routeA.agentID: paneA, routeB.agentID: paneB]
        )
        #expect(!whileViewingFiles[0].isTerminalSelected)
        #expect(whileViewingFiles[0].canClose)
    }

    @Test("Single-Host Room omits host name suffix and offline active sheet hides close while keeping sibling Agents selectable")
    func singleHostAndOfflineTabs() {
        let offlineActive = makeRoute(
            hostID: hostA, paneUUID: paneA1, hostDisplayName: "Office Mac",
            tmuxPaneID: nil, windowStableID: nil,
            title: "offline-relay", subtitle: "Not running on Office Mac", isOnline: false
        )
        let onlineSibling = makeRoute(
            hostID: hostA, paneUUID: paneA2, hostDisplayName: "Office Mac",
            tmuxPaneID: "%2", windowStableID: "@2",
            title: "ux-dev", isOnline: true
        )
        let items = UnifiedRoomTabsBuilder.items(
            routes: [offlineActive, onlineSibling],
            activeAgentID: offlineActive.agentID,
            activeWindow: nil,
            isTerminalVisible: true,
            panesByAgentID: [:]
        )

        #expect(items.count == 2)
        #expect(items.allSatisfy { !$0.showsHostName })
        #expect(items[0].isCurrentActiveAgent)
        // Offline active Agent never shows the terminal checkmark even if a caller
        // passes `isTerminalVisible: true` (F09).
        #expect(!items[0].isTerminalSelected)
        #expect(!items[0].canClose)
        #expect(items[0].subtitle == "Not running on Office Mac")
        #expect(items[1].isOnline)
        #expect(!items[1].canClose)
        #expect(!items[1].isTerminalSelected)
    }

    @MainActor
    @Test("Unified Room resource drag keeps full group identity and legacy resource reorder preserves window slots (F01)")
    func unifiedRoomResourceDragAndLegacyReorder() throws {
        let pane = makePane(
            rawPaneID: "%1", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1",
            sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA1
        )
        let window = try #require(TmuxWindow.groupPanes([pane]).first)
        let windowTab = try #require(window.roomTabID)
        let file1 = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/a", resourceSessionID: sessionA))
        let file2 = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/b", resourceSessionID: sessionA))
        let file1Tab = RoomTabID.file(file1.id)
        let file2Tab = RoomTabID.file(file2.id)

        let linked = IOSPaneLinkedTabs(
            files: [file1, file2],
            browsers: [],
            simulators: [],
            windows: [window],
            storedOrder: [],
            ordersGroups: true
        )

        // Mixed group [W, F1] dragged before standalone F2: passing full members [W, F1]
        // succeeds whereas filtered [F1] alone would fail with `.cannotReorder`.
        let groupID = UUID()
        let layout = RoomTabLayout(
            order: [file2Tab, windowTab, file1Tab],
            groups: [windowTab: groupID, file1Tab: groupID],
            revision: 3,
            ordersGroups: true,
            supportsGroupReordering: true
        )
        let drop = IOSRoomTabDrop(
            hostID: "host",
            sessionID: sessionA,
            tabs: linked,
            layout: layout,
            topLevelOrder: [],
            isConnected: true,
            destination: .row(file2Tab, members: nil)
        )
        let fullGroupDrag = IOSRoomTabDrag.begin(
            hostID: "host",
            sessionID: sessionA,
            tab: file1Tab,
            group: [windowTab, file1Tab]
        )
        defer { IOSRoomTabDrag.active = nil }
        guard case let .success(.moveGroup(edit?, _)) = drop.plan(fullGroupDrag, position: 4, height: 44) else {
            Issue.record("Expected full mixed group drag [W, F1] to produce an atomic moveGroup edit")
            return
        }
        #expect(edit == .moveGroup([windowTab, file1Tab], before: file2Tab, groupID: groupID))

        // Legacy independent resource reorder keeps the hidden window slot anchored.
        let initialTopOrder: [IOSTopLevelTabID] = [
            IOSTopLevelTabID(window: window),
            .resource(.file(file1.id)),
            .resource(.file(file2.id)),
        ]
        let reordered = linked.movingTopLevelResources(IndexSet(integer: 1), to: 0, stored: initialTopOrder)
        #expect(reordered == [
            IOSTopLevelTabID(window: window),
            .resource(.file(file2.id)),
            .resource(.file(file1.id)),
        ])
    }

    // MARK: - AC3 / F06: AgentVisitHistory

    @Test("AgentVisitHistory isolates hostID::paneID keys, preserves monotonicity, persists, and prunes by age and count")
    func agentVisitHistoryPersistenceAndPruning() throws {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let samePaneHostA = AgentID(hostID: hostA, paneID: paneA1)
        let samePaneHostB = AgentID(hostID: hostB, paneID: paneA1)

        var history = AgentVisitHistory()
        history.record(samePaneHostA, at: base.addingTimeInterval(100))
        history.record(samePaneHostB, at: base.addingTimeInterval(50))
        // Stale write must never roll back a newer visit.
        history.record(samePaneHostA, at: base.addingTimeInterval(20))

        #expect(history.lastVisited(samePaneHostA) == base.addingTimeInterval(100))
        #expect(history.lastVisited(samePaneHostB) == base.addingTimeInterval(50))

        let roundTripped = AgentVisitHistory.decoded(from: history.encoded())
        #expect(roundTripped == history)

        var pruned = history
        pruned.removeHost(hostA)
        #expect(pruned.lastVisited(samePaneHostA) == nil)
        #expect(pruned.lastVisited(samePaneHostB) == base.addingTimeInterval(50))

        // Age pruning (7 days) and 200-entry cap.
        var aged = AgentVisitHistory()
        aged.record(samePaneHostA, at: base)
        aged.record(samePaneHostB, at: base.addingTimeInterval(AgentVisitHistory.retentionInterval + 1))
        #expect(aged.lastVisited(samePaneHostA) == nil)
        #expect(aged.lastVisited(samePaneHostB) != nil)

        var capped = AgentVisitHistory()
        var orderedIDs: [AgentID] = []
        for offset in 0..<(AgentVisitHistory.maximumEntries + 15) {
            let id = AgentID(hostID: hostA, paneID: UUID())
            orderedIDs.append(id)
            capped.record(id, at: base.addingTimeInterval(Double(offset)))
        }
        #expect(capped.timestamps.count == AgentVisitHistory.maximumEntries)
        #expect(capped.lastVisited(orderedIDs[0]) == nil)
        let lastID = try #require(orderedIDs.last)
        #expect(capped.lastVisited(lastID) != nil)
    }

    // MARK: - AC3 / F04: Unified Room Recency & Reconciliation

    @Test("Default Room entry combines cross-device recency, supports old Hosts, ignores session-level interaction, and breaks ties by member order")
    func roomRecencyPolicyAndFallbacks() {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let route1 = makeRoute(hostID: hostA, paneUUID: paneA1, tmuxPaneID: "%1", windowStableID: "@1", title: "first")
        let route2 = makeRoute(hostID: hostA, paneUUID: paneA2, tmuxPaneID: "%2", windowStableID: "@2", title: "second")
        let route3 = makeRoute(hostID: hostB, paneUUID: paneB1, pairID: "pair-b", hostDisplayName: "Home", tmuxPaneID: "%1", windowStableID: "@1", title: "third")

        // 1. Mac per-pane interaction beats older iOS local visit, even when pane 1 carries a
        // newer session-level `lastUserInteractionAt` (shared across all panes in the tmux session).
        let pane1SessionOnly = makePane(
            rawPaneID: "%1", sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA1,
            lastUserInteractionAt: base.addingTimeInterval(999),
            lastAgentActivityAt: base.addingTimeInterval(10),
            lastPaneInteractionAt: base.addingTimeInterval(20)
        )
        let pane2MacRecent = makePane(
            rawPaneID: "%2", sessionUUID: sessionA, windowUUID: windowA2, paneUUID: paneA2,
            lastUserInteractionAt: base.addingTimeInterval(999),
            lastAgentActivityAt: base.addingTimeInterval(15),
            lastPaneInteractionAt: base.addingTimeInterval(200)
        )
        let macPicked = IOSWorkspaceRoomSelectionPolicy.mostRecentlyVisitedAgentID(
            in: [route1, route2],
            panesByAgentID: [route1.agentID: pane1SessionOnly, route2.agentID: pane2MacRecent],
            localVisit: { id in id == route1.agentID ? base.addingTimeInterval(100) : nil }
        )
        #expect(macPicked == route2.agentID)

        // 2. Newer iOS read-only local visit beats older Mac interaction.
        let iosPicked = IOSWorkspaceRoomSelectionPolicy.mostRecentlyVisitedAgentID(
            in: [route1, route2],
            panesByAgentID: [route1.agentID: pane1SessionOnly, route2.agentID: pane2MacRecent],
            localVisit: { id in id == route1.agentID ? base.addingTimeInterval(300) : nil }
        )
        #expect(iosPicked == route1.agentID)

        // 3. Old Host without `lastPaneInteractionAt` falls back to max(lastAgentActivityAt, localVisit).
        let legacyPane1 = makePane(
            rawPaneID: "%1", sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA1,
            lastUserInteractionAt: base.addingTimeInterval(500),
            lastAgentActivityAt: base.addingTimeInterval(40)
        )
        let legacyPane2 = makePane(
            rawPaneID: "%2", sessionUUID: sessionA, windowUUID: windowA2, paneUUID: paneA2,
            lastUserInteractionAt: base.addingTimeInterval(500),
            lastAgentActivityAt: base.addingTimeInterval(80)
        )
        let legacyPicked = IOSWorkspaceRoomSelectionPolicy.mostRecentlyVisitedAgentID(
            in: [route1, route2],
            panesByAgentID: [route1.agentID: legacyPane1, route2.agentID: legacyPane2],
            localVisit: { _ in nil }
        )
        #expect(legacyPicked == route2.agentID)

        // 4. Equal timestamps preserve Room member order; all-nil picks first online member.
        let tied = IOSWorkspaceRoomSelectionPolicy.mostRecentlyVisitedAgentID(
            in: [route3, route2, route1],
            panesByAgentID: [:],
            localVisit: { _ in base.addingTimeInterval(50) }
        )
        #expect(tied == route3.agentID)

        let allNil = IOSWorkspaceRoomSelectionPolicy.mostRecentlyVisitedAgentID(
            in: [route3, route2],
            panesByAgentID: [:],
            localVisit: { _ in nil }
        )
        #expect(allNil == route3.agentID)
    }

    @Test("Explicit jumps win over recency, and offline-to-online performs one-shot re-selection without stealing manual focus")
    func explicitJumpAndOfflineToOnlineReconciliation() {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let offline1 = makeRoute(hostID: hostA, paneUUID: paneA1, tmuxPaneID: nil, windowStableID: nil, title: "a1", isOnline: false)
        let offline2 = makeRoute(hostID: hostA, paneUUID: paneA2, tmuxPaneID: nil, windowStableID: nil, title: "a2", isOnline: false)
        let online1 = makeRoute(hostID: hostA, paneUUID: paneA1, tmuxPaneID: "%1", windowStableID: "@1", title: "a1", isOnline: true)
        let online2 = makeRoute(hostID: hostA, paneUUID: paneA2, tmuxPaneID: "%2", windowStableID: "@2", title: "a2", isOnline: true)
        let pane1 = makePane(rawPaneID: "%1", sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA1, lastPaneInteractionAt: base.addingTimeInterval(10))
        let pane2 = makePane(rawPaneID: "%2", sessionUUID: sessionA, windowUUID: windowA2, paneUUID: paneA2, lastPaneInteractionAt: base.addingTimeInterval(500))

        // Explicit bell/Workflow/Orbie/Handoff jump to a1 always beats newer a2.
        let explicit = IOSWorkspaceRoomSelectionPolicy.reconcile(
            initialExplicitAgentID: online1.agentID,
            currentSelectedAgentID: online1.agentID,
            hasUserSelectedAgent: false,
            hasResolvedOnlineSelection: false,
            routes: [online1, online2],
            panesByAgentID: [online1.agentID: pane1, online2.agentID: pane2],
            localVisit: { _ in nil }
        )
        #expect(explicit.selectedAgentID == online1.agentID)
        #expect(explicit.hasResolvedOnlineSelection)
        #expect(explicit.shouldRecordLocalVisit)

        // All-offline initial entry falls back to first member WITHOUT polluting local visit history.
        let initialOffline = IOSWorkspaceRoomSelectionPolicy.reconcile(
            initialExplicitAgentID: nil,
            currentSelectedAgentID: nil,
            hasUserSelectedAgent: false,
            hasResolvedOnlineSelection: false,
            routes: [offline1, offline2],
            panesByAgentID: [:],
            localVisit: { _ in nil }
        )
        #expect(initialOffline.selectedAgentID == offline1.agentID)
        #expect(!initialOffline.hasResolvedOnlineSelection)
        #expect(!initialOffline.shouldRecordLocalVisit)

        // First online snapshot triggers one-shot re-selection to the truly recent online Agent (a2).
        let firstOnline = IOSWorkspaceRoomSelectionPolicy.reconcile(
            initialExplicitAgentID: nil,
            currentSelectedAgentID: initialOffline.selectedAgentID,
            hasUserSelectedAgent: false,
            hasResolvedOnlineSelection: initialOffline.hasResolvedOnlineSelection,
            routes: [online1, online2],
            panesByAgentID: [online1.agentID: pane1, online2.agentID: pane2],
            localVisit: { _ in nil }
        )
        #expect(firstOnline.selectedAgentID == online2.agentID)
        #expect(firstOnline.hasResolvedOnlineSelection)
        #expect(firstOnline.shouldRecordLocalVisit)

        // Subsequent snapshots with an even newer timestamp on a1 must NOT steal focus once resolved.
        let pane1Newer = makePane(rawPaneID: "%1", sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA1, lastPaneInteractionAt: base.addingTimeInterval(900))
        let stableAfterResolved = IOSWorkspaceRoomSelectionPolicy.reconcile(
            initialExplicitAgentID: nil,
            currentSelectedAgentID: firstOnline.selectedAgentID,
            hasUserSelectedAgent: false,
            hasResolvedOnlineSelection: firstOnline.hasResolvedOnlineSelection,
            recordedOnlineAgentID: firstOnline.recordedOnlineAgentID,
            routes: [online1, online2],
            panesByAgentID: [online1.agentID: pane1Newer, online2.agentID: pane2],
            localVisit: { _ in nil }
        )
        #expect(stableAfterResolved.selectedAgentID == online2.agentID)
        #expect(!stableAfterResolved.shouldRecordLocalVisit)

        // Manual switch to an offline Agent while still offline keeps focus on that Agent
        // (never steals focus to a2) and records its visit once it comes online (F04).
        let manualWhileOffline = IOSWorkspaceRoomSelectionPolicy.reconcile(
            initialExplicitAgentID: nil,
            currentSelectedAgentID: offline1.agentID,
            hasUserSelectedAgent: true,
            hasResolvedOnlineSelection: false,
            recordedOnlineAgentID: nil,
            routes: [online1, online2],
            panesByAgentID: [online1.agentID: pane1, online2.agentID: pane2],
            localVisit: { _ in nil }
        )
        #expect(manualWhileOffline.selectedAgentID == online1.agentID)
        #expect(manualWhileOffline.hasResolvedOnlineSelection)
        #expect(manualWhileOffline.shouldRecordLocalVisit)
        #expect(manualWhileOffline.recordedOnlineAgentID == online1.agentID)

        // Once the manually selected Agent's recovery visit is recorded, later snapshots
        // or a brief disconnect/reconnect while staying on that Agent must NOT re-record
        // and overwrite a newer Mac visit on another Agent.
        let afterRecovery = IOSWorkspaceRoomSelectionPolicy.reconcile(
            initialExplicitAgentID: nil,
            currentSelectedAgentID: manualWhileOffline.selectedAgentID,
            hasUserSelectedAgent: true,
            hasResolvedOnlineSelection: manualWhileOffline.hasResolvedOnlineSelection,
            recordedOnlineAgentID: manualWhileOffline.recordedOnlineAgentID,
            routes: [online1, online2],
            panesByAgentID: [online1.agentID: pane1, online2.agentID: pane2],
            localVisit: { _ in nil }
        )
        #expect(afterRecovery.selectedAgentID == online1.agentID)
        #expect(!afterRecovery.shouldRecordLocalVisit)

        let briefDrop = IOSWorkspaceRoomSelectionPolicy.reconcile(
            initialExplicitAgentID: nil,
            currentSelectedAgentID: online1.agentID,
            hasUserSelectedAgent: true,
            hasResolvedOnlineSelection: true,
            recordedOnlineAgentID: afterRecovery.recordedOnlineAgentID,
            routes: [offline1, online2],
            panesByAgentID: [online2.agentID: pane2],
            localVisit: { _ in nil }
        )
        #expect(briefDrop.selectedAgentID == offline1.agentID)
        #expect(!briefDrop.shouldRecordLocalVisit)
        #expect(briefDrop.recordedOnlineAgentID == online1.agentID)

        let afterBriefReconnect = IOSWorkspaceRoomSelectionPolicy.reconcile(
            initialExplicitAgentID: nil,
            currentSelectedAgentID: offline1.agentID,
            hasUserSelectedAgent: true,
            hasResolvedOnlineSelection: true,
            recordedOnlineAgentID: briefDrop.recordedOnlineAgentID,
            routes: [online1, online2],
            panesByAgentID: [online1.agentID: pane1, online2.agentID: pane2],
            localVisit: { _ in nil }
        )
        #expect(afterBriefReconnect.selectedAgentID == online1.agentID)
        #expect(!afterBriefReconnect.shouldRecordLocalVisit)

        // Switching from online a1 to offline a2 resets recordedOnlineAgentID = nil,
        // so when a2 recovers online its first online presentation records a visit.
        let switchedToOfflineB = IOSWorkspaceRoomSelectionPolicy.reconcile(
            initialExplicitAgentID: nil,
            currentSelectedAgentID: offline2.agentID,
            hasUserSelectedAgent: true,
            hasResolvedOnlineSelection: true,
            recordedOnlineAgentID: nil,
            routes: [online1, offline2],
            panesByAgentID: [online1.agentID: pane1],
            localVisit: { _ in nil }
        )
        #expect(switchedToOfflineB.selectedAgentID == offline2.agentID)
        #expect(!switchedToOfflineB.shouldRecordLocalVisit)
        #expect(switchedToOfflineB.recordedOnlineAgentID == nil)

        let offlineBRecovered = IOSWorkspaceRoomSelectionPolicy.reconcile(
            initialExplicitAgentID: nil,
            currentSelectedAgentID: offline2.agentID,
            hasUserSelectedAgent: true,
            hasResolvedOnlineSelection: true,
            recordedOnlineAgentID: switchedToOfflineB.recordedOnlineAgentID,
            routes: [online1, online2],
            panesByAgentID: [online1.agentID: pane1, online2.agentID: pane2],
            localVisit: { _ in nil }
        )
        #expect(offlineBRecovered.selectedAgentID == online2.agentID)
        #expect(offlineBRecovered.shouldRecordLocalVisit)
        #expect(offlineBRecovered.recordedOnlineAgentID == online2.agentID)
    }

    // MARK: - AC4 / F05: Unassigned Folder Entry & Re-entry

    @Test("Unassigned Folder entry selects the most recently visited split pane and falls back to restored window")
    func folderEntrySelectsRecentSplitPane() throws {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let splitPaneA = makePane(
            rawPaneID: "%1", windowIndex: 0, tmuxWindowId: "@1",
            sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA1,
            isActive: true, isWindowActive: true,
            lastUserInteractionAt: base.addingTimeInterval(999),
            lastPaneInteractionAt: base.addingTimeInterval(100)
        )
        let splitPaneB = makePane(
            rawPaneID: "%2", windowIndex: 0, tmuxWindowId: "@1",
            sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA2,
            isActive: false, isWindowActive: true,
            lastUserInteractionAt: base.addingTimeInterval(999),
            lastPaneInteractionAt: base.addingTimeInterval(250)
        )
        let secondWindowPane = makePane(
            rawPaneID: "%3", windowIndex: 1, tmuxWindowId: "@2",
            sessionUUID: sessionA, windowUUID: windowA2, paneUUID: paneB1,
            isActive: true, isWindowActive: false,
            lastUserInteractionAt: base.addingTimeInterval(999),
            lastPaneInteractionAt: base.addingTimeInterval(150)
        )
        let windows = TmuxWindow.groupPanes([splitPaneA, splitPaneB, secondWindowPane])
        let window0 = try #require(windows.first { $0.windowIndex == 0 })
        let window1 = try #require(windows.first { $0.windowIndex == 1 })

        let targetByHost = IOSFolderEntrySelection.preferredTarget(
            in: windows,
            hostUUID: hostA,
            restoredWindowID: window1.id,
            restoredPaneID: "%3",
            localVisit: { _ in nil }
        )
        #expect(targetByHost == .init(windowId: window0.id, paneId: "%2"))

        // Local iOS visit on window1's pane beats Mac timestamp on splitPaneB.
        let targetByLocal = IOSFolderEntrySelection.preferredTarget(
            in: windows,
            hostUUID: hostA,
            restoredWindowID: window0.id,
            restoredPaneID: "%1",
            localVisit: { id in id == AgentID(hostID: hostA, paneID: paneB1) ? base.addingTimeInterval(400) : nil }
        )
        #expect(targetByLocal == .init(windowId: window1.id, paneId: "%3"))

        // Without any recency timestamps, fall back to the restored window & pane.
        let plainPane1 = makePane(rawPaneID: "%1", windowIndex: 0, tmuxWindowId: "@1", sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA1, isWindowActive: true)
        let plainPane2 = makePane(rawPaneID: "%3", windowIndex: 1, tmuxWindowId: "@2", sessionUUID: sessionA, windowUUID: windowA2, paneUUID: paneB1, isWindowActive: false)
        let plainWindows = TmuxWindow.groupPanes([plainPane1, plainPane2])
        let plainWindow1 = try #require(plainWindows.first { $0.windowIndex == 1 })
        let fallback = IOSFolderEntrySelection.preferredTarget(
            in: plainWindows,
            hostUUID: hostA,
            restoredWindowID: plainWindow1.id,
            restoredPaneID: "%3",
            localVisit: { _ in nil }
        )
        #expect(fallback == .init(windowId: plainWindow1.id, paneId: "%3"))
    }

    @MainActor
    @Test("IOSFileBrowserWorkspaceStore.recordSelection updates in-memory restoredWindowID and restoredPaneID for Folder re-entry")
    func workspaceStoreUpdatesInMemorySelectionOnSwitch() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[IOSWorkspaceRecoveryStore.self] = .inMemory()
        } operation: {
            let store = IOSFileBrowserWorkspaceStore()
            let client = ViewerRelayClient()
            await store.prepareRecovery()
            let pane1 = makePane(rawPaneID: "%1", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1", sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA1)
            let pane2 = makePane(rawPaneID: "%2", sessionName: "work", windowIndex: 1, tmuxWindowId: "@2", sessionUUID: sessionA, windowUUID: windowA2, paneUUID: paneA2)
            let snapshot = SessionStateMessage(
                pairId: "host",
                paneStates: ["%1": pane1, "%2": pane2],
                workspaceIdentity: .init(hostID: hostA, serverID: "srv")
            )
            store.update(snapshot, client: client)
            let workspace = try #require(store.workspace(hostID: "host", sessionName: "work"))
            let windows = TmuxWindow.groupPanes([pane1, pane2])
            let window0 = try #require(windows.first { $0.windowIndex == 0 })
            let window1 = try #require(windows.first { $0.windowIndex == 1 })

            store.recordSelection(workspace: workspace, window: window0, paneID: "%1")
            #expect(workspace.restoredWindowID == window0.id)
            #expect(workspace.restoredPaneID == "%1")

            store.recordSelection(workspace: workspace, window: window1, paneID: "%2")
            #expect(workspace.restoredWindowID == window1.id)
            #expect(workspace.restoredPaneID == "%2")
        }
    }

    @MainActor
    @Test("NewRoomCreation destination preserves created paneID for explicit navigation")
    func newRoomCreationPreservesPaneID() throws {
        let store = RoomStore()
        var creation = NewRoomCreation()
        let revision = creation.begin(hostID: "office", automaticFit: false)
        let accepted = creation.receivePaneID("%9", revision: revision)
        #expect(accepted)
        let pane = PaneState(paneId: "%9", sessionName: "fresh", width: 120, height: 40)
        store.handleStateUpdate(SessionStateMessage(pairId: "office", paneStates: ["%9": pane]))

        let taken = creation.takeDestination(paneStates: store.paneStates, isConnected: true)
        let destination = try #require(taken)
        #expect(destination.paneID == "%9")
        #expect(destination.sessionName == "fresh")
    }

    @Test("AgentVisitHistory filters expired 7-day entries on load and lookup (F06)")
    func agentVisitHistoryExpiresOnLoadAndLookup() {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let staleAgent = AgentID(hostID: hostA, paneID: paneA1)
        let freshAgent = AgentID(hostID: hostA, paneID: paneA2)

        var history = AgentVisitHistory()
        history.record(staleAgent, at: base)
        history.record(freshAgent, at: base.addingTimeInterval(AgentVisitHistory.retentionInterval - 60))

        let checkNow = base.addingTimeInterval(AgentVisitHistory.retentionInterval + 10)
        #expect(history.lastVisited(staleAgent, relativeTo: checkNow) == nil)
        #expect(history.lastVisited(freshAgent, relativeTo: checkNow) != nil)

        let decodedWithExpiry = AgentVisitHistory.decoded(from: history.encoded(), relativeTo: checkNow)
        #expect(decodedWithExpiry.lastVisited(staleAgent) == nil)
        #expect(decodedWithExpiry.lastVisited(freshAgent) != nil)
    }

    @Test("Folder visit recording captures initial entry before Files switch, skips pending targets, and does not require onDisappear (F04/F05)")
    func folderVisitRecordingPolicy() {
        let paneA = makePane(
            rawPaneID: "%1", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1",
            sessionUUID: sessionA, windowUUID: windowA1, paneUUID: paneA1
        )
        let windows = TmuxWindow.groupPanes([paneA])

        // Initial arrival into an unassigned Folder records immediately once pending target resolves.
        let recordedOnEntry = IOSFolderVisitRecordingPolicy.activeAgentID(
            scopedPaneID: nil,
            terminalIsVisible: true,
            hasPendingInitialPaneSelection: false,
            activePaneID: "%1",
            hostUUID: hostA,
            windows: windows
        )
        #expect(recordedOnEntry == AgentID(hostID: hostA, paneID: paneA1))

        // Switching to Files hides terminal -> nil (so exit does not overwrite a newer Mac visit).
        let whileViewingFiles = IOSFolderVisitRecordingPolicy.activeAgentID(
            scopedPaneID: nil,
            terminalIsVisible: false,
            hasPendingInitialPaneSelection: false,
            activePaneID: "%1",
            hostUUID: hostA,
            windows: windows
        )
        #expect(whileViewingFiles == nil)

        // While waiting for a notification's target pane, do not record the temporary fallback pane.
        let whilePending = IOSFolderVisitRecordingPolicy.activeAgentID(
            scopedPaneID: nil,
            terminalIsVisible: true,
            hasPendingInitialPaneSelection: true,
            activePaneID: "%1",
            hostUUID: hostA,
            windows: windows
        )
        #expect(whilePending == nil)

        // Unified Room scoped terminal delegates visit recording to IOSWorkspaceRoomView.
        let insideUnifiedRoom = IOSFolderVisitRecordingPolicy.activeAgentID(
            scopedPaneID: "%1",
            terminalIsVisible: true,
            hasPendingInitialPaneSelection: false,
            activePaneID: "%1",
            hostUUID: hostA,
            windows: windows
        )
        #expect(insideUnifiedRoom == nil)
    }

    @Test("Closing the active Browser, Simulator, or Files tab in a unified Room records the revealed Agent only on user-initiated success (F10)")
    func scopedAgentResourceCloseReturnPolicy() {
        let agentA = AgentID(hostID: hostA, paneID: paneA1)
        let activeTab = UUID()
        let backgroundTab = UUID()

        // 1. User closes the currently selected Browser/Simulator tab -> syncTabs returns true -> records Agent A.
        var selection = IOSHostTabSelection()
        selection.selectedID = activeTab
        selection.beginClosing(activeTab)
        let revealedByUserClose = selection.syncTabs([backgroundTab])
        #expect(revealedByUserClose)
        #expect(
            IOSScopedAgentResourceReturnPolicy.agentIDToRecordAfterUserResourceClose(
                scopedAgentID: agentA,
                wasSelectedBeforeClose: revealedByUserClose,
                closeSucceeded: revealedByUserClose,
                terminalIsVisibleAfterClose: true
            ) == agentA
        )

        // 2. Failed close (cancelClosing) does NOT record.
        var failed = IOSHostTabSelection()
        failed.selectedID = activeTab
        failed.beginClosing(activeTab)
        failed.cancelClosing(activeTab)
        let revealedAfterFailure = failed.syncTabs([activeTab, backgroundTab])
        #expect(!revealedAfterFailure)
        #expect(
            IOSScopedAgentResourceReturnPolicy.agentIDToRecordAfterUserResourceClose(
                scopedAgentID: agentA,
                wasSelectedBeforeClose: revealedAfterFailure,
                closeSucceeded: revealedAfterFailure,
                terminalIsVisibleAfterClose: false
            ) == nil
        )

        // 3. Closing a background (non-selected) resource tab does NOT record.
        var bgClose = IOSHostTabSelection()
        bgClose.selectedID = activeTab
        bgClose.beginClosing(backgroundTab)
        let revealedAfterBgClose = bgClose.syncTabs([activeTab])
        #expect(!revealedAfterBgClose)
        #expect(
            IOSScopedAgentResourceReturnPolicy.agentIDToRecordAfterUserResourceClose(
                scopedAgentID: agentA,
                wasSelectedBeforeClose: revealedAfterBgClose,
                closeSucceeded: revealedAfterBgClose,
                terminalIsVisibleAfterClose: true
            ) == nil
        )

        // 4. Remote passive removal of the active tab (never in closingIDs) does NOT record.
        var remoteRemoval = IOSHostTabSelection()
        remoteRemoval.selectedID = activeTab
        let revealedByRemote = remoteRemoval.syncTabs([backgroundTab])
        #expect(!revealedByRemote)
        #expect(
            IOSScopedAgentResourceReturnPolicy.agentIDToRecordAfterUserResourceClose(
                scopedAgentID: agentA,
                wasSelectedBeforeClose: revealedByRemote,
                closeSucceeded: revealedByRemote,
                terminalIsVisibleAfterClose: true
            ) == nil
        )

        // 5. Independent Files close revealing terminal records Agent A; non-scoped Folder returns nil.
        #expect(
            IOSScopedAgentResourceReturnPolicy.agentIDToRecordAfterUserResourceClose(
                scopedAgentID: agentA,
                wasSelectedBeforeClose: true,
                closeSucceeded: true,
                terminalIsVisibleAfterClose: true
            ) == agentA
        )
        #expect(
            IOSScopedAgentResourceReturnPolicy.agentIDToRecordAfterUserResourceClose(
                scopedAgentID: nil,
                wasSelectedBeforeClose: true,
                closeSucceeded: true,
                terminalIsVisibleAfterClose: true
            ) == nil
        )
        #expect(
            IOSScopedAgentResourceReturnPolicy.agentIDToRecordAfterUserResourceClose(
                scopedAgentID: agentA,
                wasSelectedBeforeClose: true,
                closeSucceeded: true,
                terminalIsVisibleAfterClose: false
            ) == nil
        )
    }

    @MainActor
    @Test("Host Files close handles catalog-first, reply-first, failed close, and mid-flight target switch orderings (F10)")
    func hostFilesCloseAsyncOrdering() {
        let agentA = AgentID(hostID: hostA, paneID: paneA1)
        let tab1 = HostFileTab(sessionName: "work", initialDirectory: "/a", resourceSessionID: sessionA)
        let tab2 = HostFileTab(sessionName: "work", initialDirectory: "/b", resourceSessionID: sessionA)

        // 1. Catalog update (`syncHostTabs`) arrives BEFORE `HostFileTabClient.close` returns:
        // `syncHostTabs` clears `selectedID` to nil, yet `PendingHostFilesClose` preserves
        // the captured close intent and records Agent A once the close reply succeeds.
        let wsCatalogFirst = IOSFileBrowserWorkspace()
        wsCatalogFirst.syncHostTabs([tab1, tab2])
        wsCatalogFirst.selectedID = tab1.id
        var pendingCatalogFirst = PendingHostFilesClose(
            tabID: tab1.id,
            scopedAgentID: agentA,
            wasSelectedWhenInitiated: wsCatalogFirst.selectedID == tab1.id
        )
        wsCatalogFirst.syncHostTabs([tab2])
        #expect(wsCatalogFirst.selectedID == nil)
        pendingCatalogFirst.observeSelection(
            selectedFileID: wsCatalogFirst.selectedID,
            hasOtherResourceOverlay: false,
            liveFileTabIDs: Set(wsCatalogFirst.tabs.map(\.id))
        )
        #expect(!pendingCatalogFirst.didSelectAnotherTarget)
        wsCatalogFirst.close(tab1.id)
        #expect(pendingCatalogFirst.agentIDToRecordOnCloseSucceeded(terminalIsVisible: wsCatalogFirst.selectedID == nil) == agentA)

        // 2. Close reply returns BEFORE `syncHostTabs`: `workspace.close` clears `selectedID`
        // and reveals terminal A, recording Agent A immediately.
        let wsReplyFirst = IOSFileBrowserWorkspace()
        wsReplyFirst.syncHostTabs([tab1, tab2])
        wsReplyFirst.selectedID = tab1.id
        let pendingReplyFirst = PendingHostFilesClose(
            tabID: tab1.id,
            scopedAgentID: agentA,
            wasSelectedWhenInitiated: wsReplyFirst.selectedID == tab1.id
        )
        wsReplyFirst.close(tab1.id)
        #expect(wsReplyFirst.selectedID == nil)
        #expect(pendingReplyFirst.agentIDToRecordOnCloseSucceeded(terminalIsVisible: wsReplyFirst.selectedID == nil) == agentA)

        // 3. Close FAILS (e.g. network/host error): tab stays open, terminal is NOT revealed,
        // and even a pane-linked Host Files tab in a unified Room is never falsely recorded.
        let wsFailed = IOSFileBrowserWorkspace()
        wsFailed.syncHostTabs([tab1])
        wsFailed.selectedID = tab1.id
        let pendingFailed = PendingHostFilesClose(
            tabID: tab1.id,
            scopedAgentID: agentA,
            wasSelectedWhenInitiated: wsFailed.selectedID == tab1.id
        )
        #expect(wsFailed.selectedID == tab1.id)
        #expect(pendingFailed.agentIDToRecordOnCloseSucceeded(terminalIsVisible: wsFailed.selectedID == nil) == nil)

        // 4. User switches to another target (another Files tab or Browser/Simulator)
        // while close is in flight -> never records Agent A even if terminal is later revealed.
        let wsSwitched = IOSFileBrowserWorkspace()
        wsSwitched.syncHostTabs([tab1, tab2])
        wsSwitched.selectedID = tab1.id
        var pendingSwitched = PendingHostFilesClose(
            tabID: tab1.id,
            scopedAgentID: agentA,
            wasSelectedWhenInitiated: wsSwitched.selectedID == tab1.id
        )
        wsSwitched.selectedID = tab2.id
        pendingSwitched.observeSelection(
            selectedFileID: wsSwitched.selectedID,
            hasOtherResourceOverlay: false,
            liveFileTabIDs: Set(wsSwitched.tabs.map(\.id))
        )
        #expect(pendingSwitched.didSelectAnotherTarget)
        wsSwitched.syncHostTabs([tab2])
        #expect(pendingSwitched.agentIDToRecordOnCloseSucceeded(terminalIsVisible: false) == nil)
        // Even if user subsequently cleared overlays before close returned, mid-flight switch still blocks duplicate recording.
        #expect(pendingSwitched.agentIDToRecordOnCloseSucceeded(terminalIsVisible: true) == nil)

        // 4b. User switches to Browser overlay while close is in flight.
        var pendingBrowserSwitch = PendingHostFilesClose(
            tabID: tab1.id,
            scopedAgentID: agentA,
            wasSelectedWhenInitiated: true
        )
        pendingBrowserSwitch.observeSelection(
            selectedFileID: nil,
            hasOtherResourceOverlay: true,
            liveFileTabIDs: [tab1.id]
        )
        #expect(pendingBrowserSwitch.didSelectAnotherTarget)
        #expect(pendingBrowserSwitch.agentIDToRecordOnCloseSucceeded(terminalIsVisible: true) == nil)
    }
}
