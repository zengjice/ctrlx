import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Workspace Room routing, pane isolation, Notes policy, mixed-Host split workbench & iOS tab visibility")
@MainActor
struct WorkspaceRoomRouteTests {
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
    ) -> WorkspaceRoomPaneRoute {
        WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: hostID, paneID: paneUUID),
            host: host,
            pairID: pairID,
            hostID: hostID,
            hostDisplayName: hostName,
            sessionName: "main",
            directorySessionID: UUID(),
            workingDirectory: "/work/repo",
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

        let summary = WorkspaceRoomLiveSummary(routes: [localRoute, remoteRoute])
        #expect(summary.totalMembers == 2)
        #expect(summary.onlineCount == 2)
        #expect(summary.workingCount == 1)
        #expect(summary.attentionCount == 0)
        #expect(summary.hostCount == 2)
        #expect(!summary.hasOfflineMembers)
    }

    @Test("Mixed-Host WorkspaceRoomWorkbenchState manages left/right split, focus, and removal reconciliation")
    func mixedHostSplitAndReconciliation() {
        let hostA = UUID()
        let hostB = UUID()
        let hostC = UUID()
        let routeA = makeRoute(host: .local, hostID: hostA, hostName: "This Mac", title: "Dev A")
        let routeB = makeRoute(host: .remote(hostID: "pair-b"), pairID: "pair-b", hostID: hostB, hostName: "Mac B", title: "Rev B")
        let routeC = makeRoute(host: .remote(hostID: "pair-c"), pairID: "pair-c", hostID: hostC, hostName: "Mac C", title: "QA C", isOnline: false, needsAttention: true)

        let routes = [routeA, routeB, routeC]
        let state = WorkspaceRoomWorkbenchState()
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
        let offlineSummary = WorkspaceRoomLiveSummary(routes: [routeA, routeC])
        #expect(offlineSummary.totalMembers == 2)
        #expect(offlineSummary.onlineCount == 1)
        #expect(offlineSummary.attentionCount == 0)
        #expect(offlineSummary.hasOfflineMembers)
    }

    @Test("Same-window multi-pane isolation scopes Room views to one pane and excludes claimed panes from fallback directories")
    func sameWindowMultiPaneIsolation() throws {
        let hostID = UUID()
        let sessionID = UUID()
        let windowUUID = UUID()
        let paneAUUID = UUID()
        let paneBUUID = UUID()

        let paneA = PaneState(
            paneId: "%1",
            target: "repo:0.0",
            sessionName: "repo",
            windowIndex: 0,
            paneIndex: 0,
            command: "codex",
            currentPath: "/work/repo",
            isActive: true,
            windowName: "shared-win",
            isWindowActive: true,
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle),
            workspaceIdentity: WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: windowUUID, paneID: paneAUUID)
        )
        let paneB = PaneState(
            paneId: "%2",
            target: "repo:0.1",
            sessionName: "repo",
            windowIndex: 0,
            paneIndex: 1,
            command: "claude",
            currentPath: "/work/repo",
            isActive: false,
            windowName: "shared-win",
            isWindowActive: true,
            agentSession: AgentSession(paneId: "%2", pluginID: "claude-code", state: .working),
            workspaceIdentity: WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: windowUUID, paneID: paneBUUID)
        )
        let sharedWindow = TmuxWindow(
            id: "repo:0",
            sessionName: "repo",
            windowIndex: 0,
            windowName: "shared-win",
            windowLayout: "layout-2-panes",
            isWindowActive: true,
            panes: [paneA, paneB]
        )

        // Room A sees ONLY %1; Room B sees ONLY %2
        let scopedA = try #require(sharedWindow.scopedToPane(paneID: "%1"))
        #expect(scopedA.panes.map(\.paneId) == ["%1"])
        #expect(scopedA.windowLayout.isEmpty)
        let scopedB = try #require(sharedWindow.scopedToPane(paneID: "%2"))
        #expect(scopedB.panes.map(\.paneId) == ["%2"])
        #expect(sharedWindow.scopedToPane(paneID: "%99") == nil)

        // Fallback RemoteRoom excludes claimed pane %1 and keeps ONLY unclaimed %2
        let remoteRoom = RemoteRoom(sessionName: "repo", windows: [sharedWindow])
        let claimedA: Set<AgentID> = [AgentID(hostID: hostID, paneID: paneAUUID)]
        let remaining = try #require(remoteRoom.excludingClaimedPanes(hostID: hostID, claimedAgentIDs: claimedA))
        #expect(remaining.windows.count == 1)
        #expect(remaining.windows[0].panes.map(\.paneId) == ["%2"])

        // When both panes are claimed, fallback RemoteRoom disappears completely
        let claimedBoth: Set<AgentID> = [
            AgentID(hostID: hostID, paneID: paneAUUID),
            AgentID(hostID: hostID, paneID: paneBUUID),
        ]
        #expect(remoteRoom.excludingClaimedPanes(hostID: hostID, claimedAgentIDs: claimedBoth) == nil)
    }

    @Test("WorkspaceRoomNotesPolicy resolves fixed Host strictly without silent fallback and chooses on first write")
    func notesHostPolicyAllBranches() {
        let hostA = UUID()
        let hostB = UUID()
        let optionA = WorkspaceRoomNotesHostOption(hostID: hostA, pairID: nil, displayName: "This Mac")
        let optionB = WorkspaceRoomNotesHostOption(hostID: hostB, pairID: "pair-b", displayName: "Office Mac")

        // 1. Fixed notesHostID online -> .ready even if offline/read-only metadata
        let fixedRoom = WorkspaceRoom(name: "Core", notesHostID: hostB)
        #expect(
            WorkspaceRoomNotesPolicy.resolve(
                room: fixedRoom,
                availableHosts: [optionA, optionB],
                knownHostNamesByID: [hostA: "This Mac", hostB: "Office Mac"],
                canMutate: false
            ) == .ready(optionB)
        )

        // 2. Fixed notesHostID offline -> .unavailable (NEVER falls back to optionA!)
        let fixedOffline = WorkspaceRoomNotesPolicy.resolve(
            room: fixedRoom,
            availableHosts: [optionA],
            knownHostNamesByID: [hostA: "This Mac", hostB: "Office Mac"],
            canMutate: true
        )
        if case let .unavailable(msg) = fixedOffline {
            #expect(msg.contains("Office Mac"))
        } else {
            Issue.record("Expected .unavailable when fixed notesHostID is offline, got \(fixedOffline)")
        }

        // 3. Unset notesHostID while offline read-only -> .unavailable
        let freshRoom = WorkspaceRoom(name: "Fresh", notesHostID: nil)
        if case .unavailable = WorkspaceRoomNotesPolicy.resolve(
            room: freshRoom,
            availableHosts: [optionA],
            canMutate: false
        ) {
            // Expected
        } else {
            Issue.record("Expected .unavailable when offline read-only and notesHostID is unset")
        }

        // 4. Unset notesHostID + 0 available Hosts -> .unavailable
        if case .unavailable = WorkspaceRoomNotesPolicy.resolve(
            room: freshRoom,
            availableHosts: [],
            canMutate: true
        ) {
            // Expected
        } else {
            Issue.record("Expected .unavailable when no Mac Host is online")
        }

        // 5. Unset notesHostID + 1 available Host -> .autoClaim
        #expect(
            WorkspaceRoomNotesPolicy.resolve(
                room: freshRoom,
                availableHosts: [optionA],
                canMutate: true
            ) == .autoClaim(optionA)
        )

        // 6. Unset notesHostID + 2+ available Hosts -> .needsHostSelection
        #expect(
            WorkspaceRoomNotesPolicy.resolve(
                room: freshRoom,
                availableHosts: [optionA, optionB],
                canMutate: true
            ) == .needsHostSelection([optionA, optionB])
        )
    }

    @Test("iOS root tab bar keeps only Rooms and Workflows and hides only when Rooms has pushed depth")
    func iosRootTabBarVisibilityForUnifiedRooms() {
        #expect(!IOSRootTab.hidesTabBar(selectedTab: .rooms, roomsNavigationDepth: 0))
        #expect(IOSRootTab.hidesTabBar(selectedTab: .rooms, roomsNavigationDepth: 1))
        #expect(!IOSRootTab.hidesTabBar(selectedTab: .workflows, roomsNavigationDepth: 0))
        #expect(!IOSRootTab.hidesTabBar(selectedTab: .workflows, roomsNavigationDepth: 2))
    }

    @Test("WorkspaceRoomStore exposes clear offline read-only cache banner text per source")
    func offlineBannerTextPerSource() {
        let store = WorkspaceRoomStore()
        #expect(store.offlineReadOnlyBannerText == nil)

        store.configureSource(.relayAccount(accountID: "acct-1", auth: RelayRoomsAuthContext(server: "https://relay.example.com")))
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
        #expect(store.plainTerminalPanes.map(\.paneId) == ["%2"])
    }

    @Test("Viewing unclaimed Room Notes never locks notesHostID; deferredWorkspaceRoom claims only on first write (#11)")
    @MainActor
    func deferredWorkspaceRoomNotesClaimsOnlyOnFirstWrite() async throws {
        let hostA = UUID()
        let hostB = UUID()
        let optionA = WorkspaceRoomNotesHostOption(hostID: hostA, pairID: nil, displayName: "This Mac")
        let optionB = WorkspaceRoomNotesHostOption(hostID: hostB, pairID: "pair-b", displayName: "Office Mac")
        let unclaimedRoom = WorkspaceRoom(name: "Fresh Room", notesHostID: nil)

        // Read-only viewing (`forWrite: false`) returns `.unclaimedEmpty` even when 1 or 2+ Hosts are online or offline.
        #expect(
            WorkspaceRoomNotesPolicy.resolve(
                room: unclaimedRoom,
                availableHosts: [optionA],
                canMutate: true,
                forWrite: false
            ) == .unclaimedEmpty
        )
        #expect(
            WorkspaceRoomNotesPolicy.resolve(
                room: unclaimedRoom,
                availableHosts: [optionA, optionB],
                canMutate: true,
                forWrite: false
            ) == .unclaimedEmpty
        )
        #expect(
            WorkspaceRoomNotesPolicy.resolve(
                room: unclaimedRoom,
                availableHosts: [optionA],
                canMutate: false,
                forWrite: false
            ) == .unclaimedEmpty
        )

        // Deferred access performs read operations with 0 claims, then claims exactly once on first write.
        var claimCount = 0
        var savedTexts: [String] = []
        var fixedAccess: RoomNotesAccess?
        let backingAccess = RoomNotesAccess(
            revision: { UUID() },
            perform: { op in
                if case let .save(_, text, _) = op {
                    savedTexts.append(text)
                }
                return savedTexts.map { RoomNote(id: UUID(), text: $0, createdAt: Date(), updatedAt: Date()) }
            }
        )
        let deferred = RoomNotesAccess.deferredWorkspaceRoom(
            currentFixedAccess: { fixedAccess },
            resolveForFirstWrite: {
                claimCount += 1
                fixedAccess = backingAccess
                return backingAccess
            }
        )

        let readCatalog = try await deferred.load(.list)
        #expect(readCatalog.notes.isEmpty)
        #expect(claimCount == 0)
        #expect(fixedAccess == nil)

        let afterFirstWrite = try await deferred.perform(.save(id: UUID(), text: "First durable note", expectedText: nil))
        #expect(claimCount == 1)
        #expect(afterFirstWrite.map(\.text) == ["First durable note"])

        let afterSecondWrite = try await deferred.perform(.save(id: UUID(), text: "Second note", expectedText: nil))
        #expect(claimCount == 1)
        #expect(afterSecondWrite.map(\.text) == ["First durable note", "Second note"])
    }

    @Test("WorkspaceRoomActivityAggregate feeds Activity First Pinned, Active, Recent, and Quiet tiers (#15)")
    func workspaceRoomActivityFirstAggregation() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let hostA = UUID()
        let hostB = UUID()
        let pPinned = UUID()
        let pActive = UUID()
        let pRecent = UUID()
        let pQuiet = UUID()

        let pinnedRoom = WorkspaceRoom(name: "Pinned Room", isPinned: true, members: [WorkspaceRoomMember(hostID: hostA, paneID: pPinned)])
        let activeRoom = WorkspaceRoom(name: "Active Room", members: [
            WorkspaceRoomMember(hostID: hostA, paneID: pActive),
            WorkspaceRoomMember(hostID: hostB, paneID: UUID()),
        ])
        let recentRoom = WorkspaceRoom(name: "Recent Room", members: [WorkspaceRoomMember(hostID: hostA, paneID: pRecent)])
        let quietRoom = WorkspaceRoom(name: "Quiet Room", members: [WorkspaceRoomMember(hostID: hostA, paneID: pQuiet)])

        func makeInput(
            room: WorkspaceRoom,
            order: Int,
            routes: [WorkspaceRoomPaneRoute],
            panes: [PaneState],
            lastVisited: Date? = nil
        ) -> CrossHostRoomInput<UUID> {
            let agg = WorkspaceRoomActivityAggregate.aggregate(room: room, routes: routes, panes: panes)
            return CrossHostRoomInput(
                key: WorkspaceRoomActivityAggregate.crossHostKey(for: room.id),
                hostDisplayName: agg.hostDisplayName,
                hostOrderIndex: -1,
                roomOrderIndex: order,
                isHostOnline: agg.isHostOnline,
                isOrbie: false,
                isPinned: room.isPinned,
                displayedState: agg.displayedState,
                hasPendingQuestions: agg.hasPendingQuestions,
                hasProgress: agg.hasProgress,
                hasActiveWorkflow: agg.hasActiveWorkflow,
                hasWorkflowAttention: agg.hasWorkflowAttention,
                lastAgentActivityAt: agg.lastAgentActivityAt,
                lastUserInteractionAt: agg.lastUserInteractionAt,
                localLastVisitedAt: lastVisited,
                searchableTexts: agg.searchableTexts,
                payload: room.id
            )
        }

        let onlineRouteA = WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: hostA, paneID: pActive),
            host: .local,
            hostID: hostA,
            hostDisplayName: "This Mac",
            sessionName: "s",
            tmuxPaneID: "%1",
            title: "worker",
            isOnline: true,
            isWorking: true
        )
        let onlineRouteB = WorkspaceRoomPaneRoute(
            agentID: activeRoom.members[1].agentID,
            host: .remote(hostID: "pair-b"),
            pairID: "pair-b",
            hostID: hostB,
            hostDisplayName: "Office",
            sessionName: "s2",
            tmuxPaneID: "%2",
            title: "reviewer",
            isOnline: true
        )
        let recentRoute = WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: hostA, paneID: pRecent),
            host: .local,
            hostID: hostA,
            hostDisplayName: "This Mac",
            sessionName: "s3",
            tmuxPaneID: "%3",
            title: "idle-agent",
            isOnline: true
        )
        let quietRoute = WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: hostA, paneID: pQuiet),
            host: .local,
            hostID: hostA,
            hostDisplayName: "This Mac",
            sessionName: "s4",
            tmuxPaneID: "%4",
            title: "old-agent",
            isOnline: true
        )

        let activePane = PaneState(
            paneId: "%1",
            sessionName: "s",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .working),
            lastAgentActivityAt: now.addingTimeInterval(-10)
        )
        let recentPane = PaneState(
            paneId: "%3",
            sessionName: "s3",
            agentSession: AgentSession(paneId: "%3", pluginID: "codex", state: .idle),
            lastAgentActivityAt: now.addingTimeInterval(-120)
        )
        let quietPane = PaneState(
            paneId: "%4",
            sessionName: "s4",
            agentSession: AgentSession(paneId: "%4", pluginID: "codex", state: .idle),
            lastAgentActivityAt: now.addingTimeInterval(-7200)
        )

        let layout = CrossHostRoomGrouping.layout(
            [
                makeInput(room: pinnedRoom, order: 0, routes: [recentRoute], panes: [quietPane]),
                makeInput(room: activeRoom, order: 1, routes: [onlineRouteA, onlineRouteB], panes: [activePane]),
                makeInput(room: recentRoom, order: 2, routes: [recentRoute], panes: [recentPane]),
                makeInput(room: quietRoom, order: 3, routes: [quietRoute], panes: [quietPane]),
            ],
            now: now,
            recentWindow: 1800
        )

        #expect(layout.pinnedRooms.map(\.payload) == [pinnedRoom.id])
        #expect(layout.activeRooms.map(\.payload) == [activeRoom.id])
        #expect(layout.activeRooms.first?.hostDisplayName == "2 Hosts")
        #expect(layout.recentRooms.map(\.payload) == [recentRoom.id])
        #expect(!layout.pinnedRooms.contains { $0.payload == quietRoom.id })
        #expect(!layout.activeRooms.contains { $0.payload == quietRoom.id })
        #expect(!layout.recentRooms.contains { $0.payload == quietRoom.id })
    }

    @Test("WorkspaceRoomCloseGuard catches renamed sessions by sessionID and rejects in-flight Room moves (#2/#3)")
    func closeGuardHandlesRenameAndInFlightRoomMove() {
        let hostID = UUID()
        let sessionID = UUID()
        let windowID = UUID()
        let paneAID = UUID()
        let paneBID = UUID()
        let roomR = WorkspaceRoom(
            id: UUID(),
            name: "Room R",
            members: [.init(hostID: hostID, paneID: paneAID)]
        )
        let roomS = WorkspaceRoom(
            id: UUID(),
            name: "Room S",
            members: [.init(hostID: hostID, paneID: paneBID)]
        )
        let renamedPane = PaneState(
            paneId: "%1",
            sessionName: "renamed-dir",
            workspaceIdentity: WorkspacePaneIdentity(serverID: "s1", sessionID: sessionID, windowID: windowID, paneID: paneAID)
        )
        let renamedWindow = TmuxWindow(
            id: "renamed-dir:0",
            sessionName: "renamed-dir",
            windowIndex: 0,
            windowName: "agent",
            windowLayout: "",
            isWindowActive: true,
            panes: [renamedPane]
        )
        let claimed: Set<AgentID> = [AgentID(hostID: hostID, paneID: paneAID), AgentID(hostID: hostID, paneID: paneBID)]

        // Renamed session: stale name "old-dir" would miss, persistent sessionID catches claimed member!
        #expect(
            WorkspaceRoomCloseGuard.sessionHasClaimedPanes(
                windows: [renamedWindow],
                hostUUID: hostID,
                sessionID: sessionID,
                sessionName: "old-dir",
                claimedAgentIDs: claimed
            )
        )
        // Missing hostUUID fails closed whenever claimed Room Agents exist.
        #expect(
            WorkspaceRoomCloseGuard.sessionHasClaimedPanes(
                windows: [renamedWindow],
                hostUUID: nil,
                sessionID: sessionID,
                sessionName: "old-dir",
                claimedAgentIDs: claimed
            )
        )
        // Unassigned renamed session passes cleanly.
        let unassignedPane = PaneState(
            paneId: "%2",
            sessionName: "renamed-free",
            workspaceIdentity: WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        )
        let unassignedWindow = TmuxWindow(
            id: "renamed-free:0",
            sessionName: "renamed-free",
            windowIndex: 0,
            windowName: "shell",
            windowLayout: "",
            isWindowActive: true,
            panes: [unassignedPane]
        )
        #expect(
            !WorkspaceRoomCloseGuard.sessionHasClaimedPanes(
                windows: [unassignedWindow],
                hostUUID: hostID,
                sessionID: unassignedPane.workspaceIdentity?.sessionID,
                sessionName: "old-free",
                claimedAgentIDs: claimed
            )
        )

        // Unified Room in-flight close: still member of Room R -> allowed.
        #expect(
            WorkspaceRoomCloseGuard.validateWindowCloseOwnership(
                windowPanes: [renamedPane],
                hostUUID: hostID,
                expectedRoomID: roomR.id,
                expectedAgentID: AgentID(hostID: hostID, paneID: paneAID),
                rooms: [roomR, roomS],
                claimedAgentIDs: claimed
            ) == nil
        )
        // Moved in-flight from Room R to Room S -> rejected even though physical pane/window set is unchanged!
        let movedRoomR = WorkspaceRoom(id: roomR.id, name: "Room R", members: [])
        let movedRoomS = WorkspaceRoom(
            id: roomS.id,
            name: "Room S",
            members: [.init(hostID: hostID, paneID: paneBID), .init(hostID: hostID, paneID: paneAID)]
        )
        #expect(
            WorkspaceRoomCloseGuard.validateWindowCloseOwnership(
                windowPanes: [renamedPane],
                hostUUID: hostID,
                expectedRoomID: roomR.id,
                expectedAgentID: AgentID(hostID: hostID, paneID: paneAID),
                rooms: [movedRoomR, movedRoomS],
                claimedAgentIDs: claimed
            ) != nil
        )
        // Fallback view close rejected once pane is claimed by any Room.
        #expect(
            WorkspaceRoomCloseGuard.validateWindowCloseOwnership(
                windowPanes: [renamedPane],
                hostUUID: hostID,
                expectedRoomID: nil,
                expectedAgentID: nil,
                rooms: [roomR, roomS],
                claimedAgentIDs: claimed
            ) != nil
        )
    }

    @Test("WorkspaceRoomHandoffReturnTarget navigates to same-Room member, other Room, or fallback without mutating membership (#12b/#14a)")
    func handoffReturnTargetResolution() {
        let hostID = UUID()
        let agentA = AgentID(hostID: hostID, paneID: UUID())
        let agentB = AgentID(hostID: hostID, paneID: UUID())
        let agentC = AgentID(hostID: hostID, paneID: UUID())
        let unassignedAgent = AgentID(hostID: hostID, paneID: UUID())
        let roomR = WorkspaceRoom(
            id: UUID(),
            name: "Room R",
            members: [.init(hostID: hostID, paneID: agentA.paneID), .init(hostID: hostID, paneID: agentB.paneID)]
        )
        let roomS = WorkspaceRoom(
            id: UUID(),
            name: "Room S",
            members: [.init(hostID: hostID, paneID: agentC.paneID)]
        )
        let rooms = [roomR, roomS]

        // Same Room (even same physical tmux session), different member -> switch tab in Room R.
        #expect(
            WorkspaceRoomHandoffReturnTarget.resolve(currentRoomID: roomR.id, targetAgentID: agentB, rooms: rooms)
                == .selectMemberInCurrentRoom(agentB)
        )
        // Cross-session member in Room S -> open Room S selecting agentC.
        #expect(
            WorkspaceRoomHandoffReturnTarget.resolve(currentRoomID: roomR.id, targetAgentID: agentC, rooms: rooms)
                == .openWorkspaceRoom(roomID: roomS.id, agentID: agentC)
        )
        // Unassigned Agent -> open its fallback session.
        #expect(
            WorkspaceRoomHandoffReturnTarget.resolve(currentRoomID: roomR.id, targetAgentID: unassignedAgent, rooms: rooms)
                == .openFallbackSession
        )

        // Fallback view returning to a Room-R member inside the SAME physical session MUST leave
        // fallback and open Room R instead of staying on a filtered fallback view (#12b/#14a).
        #expect(
            !WorkspaceRoomHandoffReturnTarget.shouldStayInFallbackSession(
                scopedPaneID: nil,
                currentSessionName: "shared-dir",
                actualSessionName: "shared-dir",
                targetAgentID: agentA,
                rooms: rooms
            )
        )
        #expect(
            WorkspaceRoomHandoffReturnTarget.resolve(currentRoomID: nil, targetAgentID: agentA, rooms: rooms)
                == .openWorkspaceRoom(roomID: roomR.id, agentID: agentA)
        )

        // Preserved path: fallback view returning to an unassigned sibling in the same physical
        // session stays in the fallback view.
        #expect(
            WorkspaceRoomHandoffReturnTarget.shouldStayInFallbackSession(
                scopedPaneID: nil,
                currentSessionName: "shared-dir",
                actualSessionName: "shared-dir",
                targetAgentID: unassignedAgent,
                rooms: rooms
            )
        )
        // Scoped Room view never stays in fallback even when returning inside the same session.
        #expect(
            !WorkspaceRoomHandoffReturnTarget.shouldStayInFallbackSession(
                scopedPaneID: "%1",
                currentSessionName: "shared-dir",
                actualSessionName: "shared-dir",
                targetAgentID: unassignedAgent,
                rooms: rooms
            )
        )
    }

    @Test("WorkspaceRoomCloseGuard rejects drifted sourceToken after Archive with Note sheet opens while preserving unchanged source (#2/#3)")
    @MainActor
    func closeGuardRejectsDriftedSourceTokenAcrossArchiveWithNoteSheet() {
        let hostA = UUID()
        let hostC = UUID()
        let store = WorkspaceRoomStore()
        store.configureSource(.localHost(hostID: hostA))

        // Freeze source token before presenting Archive with Note…
        let frozenToken = store.captureSourceToken()
        #expect(
            WorkspaceRoomCloseGuard.validateSourceToken(
                expected: frozenToken,
                current: store.captureSourceToken()
            ) == nil
        )
        #expect(
            WorkspaceRoomCloseGuard.validateSourceToken(
                expected: nil,
                current: store.captureSourceToken()
            ) == nil
        )

        // Switching to empty Primary Host C while the sheet stays open MUST be rejected before close!
        store.configureSource(.localHost(hostID: hostC))
        let switchedToCError = WorkspaceRoomCloseGuard.validateSourceToken(
            expected: frozenToken,
            current: store.captureSourceToken()
        )
        #expect(switchedToCError != nil)

        // Switching to .unconfigured while the sheet stays open MUST also be rejected!
        store.configureSource(.unconfigured)
        let unconfiguredError = WorkspaceRoomCloseGuard.validateSourceToken(
            expected: frozenToken,
            current: store.captureSourceToken()
        )
        #expect(unconfiguredError != nil)
    }
}
