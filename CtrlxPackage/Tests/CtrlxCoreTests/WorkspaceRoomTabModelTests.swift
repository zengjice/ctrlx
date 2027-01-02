@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing

@MainActor
struct WorkspaceRoomTabModelTests {
    @Test("Cross-Host aggregator isolates Rooms by durable Agent identity and sourceRoomID without colliding on same session or %1 pane ID")
    func crossHostAttributionAndDeduplication() {
        let hostA = UUID(), hostB = UUID()
        let sharedFolderSessionA = UUID(), sharedFolderSessionB = UUID()
        let paneA1 = UUID(), paneA2 = UUID(), paneB1 = UUID()
        let roomA = WorkspaceRoom(
            id: UUID(),
            name: "Room A",
            members: [
                WorkspaceRoomMember(hostID: hostA, paneID: paneA1),
                WorkspaceRoomMember(hostID: hostB, paneID: paneB1),
            ]
        )
        let roomB = WorkspaceRoom(
            id: UUID(),
            name: "Room B",
            members: [
                WorkspaceRoomMember(hostID: hostA, paneID: paneA2),
            ]
        )

        let routesA = [
            WorkspaceRoomPaneRoute(
                agentID: AgentID(hostID: hostA, paneID: paneA1),
                host: .local,
                pairID: nil,
                hostID: hostA,
                hostDisplayName: "Mac A",
                sessionName: "main",
                directorySessionID: sharedFolderSessionA,
                tmuxPaneID: "%1",
                title: "Dev A",
                isOnline: true
            ),
            WorkspaceRoomPaneRoute(
                agentID: AgentID(hostID: hostB, paneID: paneB1),
                host: .remote(hostID: "pair-b"),
                pairID: "pair-b",
                hostID: hostB,
                hostDisplayName: "Mac B",
                sessionName: "main",
                directorySessionID: sharedFolderSessionB,
                tmuxPaneID: "%1",
                title: "Review B",
                isOnline: true
            ),
        ]
        let routesB = [
            WorkspaceRoomPaneRoute(
                agentID: AgentID(hostID: hostA, paneID: paneA2),
                host: .local,
                pairID: nil,
                hostID: hostA,
                hostDisplayName: "Mac A",
                sessionName: "main",
                directorySessionID: sharedFolderSessionA,
                tmuxPaneID: "%2",
                title: "Other A",
                isOnline: true
            ),
        ]

        let agentBrowserA = UUID(), dupFileA = UUID(), agentSimB = UUID(), otherAgentBrowserA = UUID()
        let manualRoomA = UUID(), manualRoomB = UUID(), manualFolder = UUID()
        let candidates: [WorkspaceRoomTabAggregator.Candidate] = [
            // Agent-owned on Host A paneA1 (Room A)
            .init(
                id: .init(hostID: hostA, sessionID: sharedFolderSessionA, kind: .browser, tabID: agentBrowserA),
                pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Preview A",
                sourcePaneID: "%1", sourcePaneUUID: paneA1
            ),
            // Duplicate Files entry (directoryTab + openFileTab sharing same ID)
            .init(
                id: .init(hostID: hostA, sessionID: sharedFolderSessionA, kind: .files, tabID: dupFileA),
                pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Repo (Host)",
                sourcePaneID: "%1", sourcePaneUUID: paneA1
            ),
            .init(
                id: .init(hostID: hostA, sessionID: sharedFolderSessionA, kind: .files, tabID: dupFileA),
                pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Repo (Dup)",
                sourcePaneID: "%1", sourcePaneUUID: paneA1
            ),
            // Agent-owned on Host B paneB1 (same session "main" & same "%1"!) -> Room A
            .init(
                id: .init(hostID: hostB, sessionID: sharedFolderSessionB, kind: .simulator, tabID: agentSimB),
                pairID: "pair-b", hostDisplayName: "Mac B", sessionName: "main", title: "iPhone 16",
                sourcePaneID: "%1", sourcePaneUUID: paneB1
            ),
            // Agent-owned on Host A paneA2 -> Room B ONLY
            .init(
                id: .init(hostID: hostA, sessionID: sharedFolderSessionA, kind: .browser, tabID: otherAgentBrowserA),
                pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Room B Agent Browser",
                sourcePaneID: "%2", sourcePaneUUID: paneA2
            ),
            // Manual opened from Room A -> Room A ONLY
            .init(
                id: .init(hostID: hostA, sessionID: sharedFolderSessionA, kind: .browser, tabID: manualRoomA),
                pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Docs",
                sourcePaneID: nil, sourceRoomID: roomA.id
            ),
            // Manual opened from Room B -> Room B ONLY (must not leak into Room A sharing the same Folder)
            .init(
                id: .init(hostID: hostA, sessionID: sharedFolderSessionA, kind: .browser, tabID: manualRoomB),
                pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Room B Manual",
                sourcePaneID: nil, sourceRoomID: roomB.id
            ),
            // Manual opened from Folder (sourceRoomID == nil) -> excluded from ALL unified Rooms
            .init(
                id: .init(hostID: hostA, sessionID: sharedFolderSessionA, kind: .files, tabID: manualFolder),
                pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Folder Only",
                sourcePaneID: nil, sourceRoomID: nil
            ),
        ]

        let aggA = WorkspaceRoomTabAggregator.aggregate(room: roomA, routes: routesA, candidates: candidates)
        #expect(aggA.map(\.tabID) == [agentBrowserA, dupFileA, agentSimB, manualRoomA])
        #expect(aggA.first(where: { $0.tabID == dupFileA })?.title == "Repo (Host)")
        #expect(aggA.first(where: { $0.tabID == agentSimB })?.pairID == "pair-b")
        #expect(aggA.first(where: { $0.tabID == agentSimB })?.sourceAgentTitle == "Review B")

        let aggB = WorkspaceRoomTabAggregator.aggregate(room: roomB, routes: routesB, candidates: candidates)
        #expect(aggB.map(\.tabID) == [otherAgentBrowserA, manualRoomB])
    }

    @Test("WorkspaceRoomTabStrip folds single resources, merges only displayed member onto automatic capsule, and restores on ungroup")
    func roomTabStripSingleMemberMergeAndUngroup() throws {
        let hostA = UUID(), hostB = UUID(), sessionA = UUID(), sessionB = UUID()
        let devRoute = WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: hostA, paneID: UUID()),
            host: .local, hostID: hostA, hostDisplayName: "Mac A", title: "Dev", isOnline: true
        )
        let doc = WorkspaceRoomResourceEntry(
            id: .init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()),
            pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Docs"
        )
        let admin = WorkspaceRoomResourceEntry(
            id: .init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()),
            pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Admin"
        )
        let preview = WorkspaceRoomResourceEntry(
            id: .init(hostID: hostB, sessionID: sessionB, kind: .browser, tabID: UUID()),
            pairID: "pair-b", hostDisplayName: "Mac B", sessionName: "main", title: "Preview"
        )
        let file = WorkspaceRoomResourceEntry(
            id: .init(hostID: hostA, sessionID: sessionA, kind: .files, tabID: UUID()),
            pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Repo"
        )
        let resources = [doc, admin, preview, file]

        let initial = WorkspaceRoomTabStrip(routes: [devRoute], resources: resources, layout: nil)
        #expect(initial.entries.map(\.id) == [.tab(.agent(devRoute.agentID)), .group(.resource(.files)), .group(.resource(.browser))])
        let browserEntry = try #require(initial.entries.first(where: { $0.resourceKind == .browser }))
        #expect(browserEntry.tabs == [doc.tabRef, admin.tabRef, preview.tabRef])

        // Dropping Dev onto Browser while Preview is displayed merges ONLY [preview] + dev
        let targets = initial.mergeTargets(for: browserEntry, selected: .agent(devRoute.agentID), lastSelected: preview.tabRef)
        #expect(targets == [preview.tabRef])
        let mergedLayout = try #require(initial.applying(.group(.agent(devRoute.agentID), with: targets), to: nil))
        let afterMerge = WorkspaceRoomTabStrip(routes: [devRoute], resources: resources, layout: mergedLayout)
        let manual = try #require(afterMerge.entries.first(where: { !$0.isAutomaticGroup && $0.tabs.count == 2 }))
        #expect(manual.tabs == [preview.tabRef, .agent(devRoute.agentID)])
        let remainingBrowser = try #require(afterMerge.entries.first(where: { $0.resourceKind == .browser }))
        #expect(remainingBrowser.tabs == [doc.tabRef, admin.tabRef])

        // Ungroup returns Preview back to automatic Browser capsule
        let ungroupedLayout = try #require(afterMerge.applying(.ungroup(preview.tabRef), to: mergedLayout))
        let afterUngroup = WorkspaceRoomTabStrip(routes: [devRoute], resources: resources, layout: ungroupedLayout)
        #expect(afterUngroup.entries.first(where: { $0.resourceKind == .browser })?.tabs.count == 3)
    }

    @Test("Device-local private resources display locally in automatic capsules but never enter synced WorkspaceRoomTabLayout")
    func privateResourcesStayExcludedFromSyncedLayout() throws {
        let hostA = UUID(), sessionA = UUID()
        let devRoute = WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: hostA, paneID: UUID()),
            host: .local, hostID: hostA, hostDisplayName: "Mac A", title: "Dev", isOnline: true
        )
        let sharedFile = WorkspaceRoomResourceEntry(
            id: .init(hostID: hostA, sessionID: sessionA, kind: .files, tabID: UUID()),
            pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Shared Files", isPrivate: false
        )
        let privateFile = WorkspaceRoomResourceEntry(
            id: .init(hostID: hostA, sessionID: sessionA, kind: .files, tabID: UUID()),
            pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Local OpenFileTab", isPrivate: true
        )
        let sharedBrowser = WorkspaceRoomResourceEntry(
            id: .init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()),
            pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Preview", isPrivate: false
        )

        let strip = WorkspaceRoomTabStrip(routes: [devRoute], resources: [sharedFile, privateFile, sharedBrowser], layout: nil)
        #expect(strip.isPrivate(privateFile.tabRef))
        #expect(!strip.sharedCatalog.contains(privateFile.tabRef))
        let filesEntry = try #require(strip.entries.first(where: { $0.resourceKind == .files }))
        #expect(Set(filesEntry.tabs) == [sharedFile.tabRef, privateFile.tabRef])

        // Moving the mixed automatic Files group strips privateFile and syncs only sharedFile.
        let moved = try strip.applyingOrThrowing(
            .moveGroup(filesEntry.tabs, before: .agent(devRoute.agentID), resourceKind: .files),
            to: nil
        )
        #expect(!moved.order.contains(privateFile.tabRef))
        #expect(moved.order.first == sharedFile.tabRef)

        // Manually grouping a private tab fails before send with .invalidInput.
        do {
            _ = try strip.applyingOrThrowing(.group(.agent(devRoute.agentID), with: [privateFile.tabRef]), to: nil)
            Issue.record("Expected private-tab group merge to fail")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .invalidInput && error.isBeforeSend)
        }

        // Moving a private-only Files group fails before send with .invalidInput.
        let privateOnlyStrip = WorkspaceRoomTabStrip(routes: [devRoute], resources: [privateFile], layout: nil)
        do {
            _ = try privateOnlyStrip.applyingOrThrowing(
                .moveGroup([privateFile.tabRef], before: .agent(devRoute.agentID), resourceKind: .files),
                to: nil
            )
            Issue.record("Expected private-only group move to fail")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .invalidInput && error.isBeforeSend)
        }
    }

    @Test("WorkspaceRoomStore.updateRoomTabLayout syncs, rejects unsupported services, refreshes on conflict, and isolates source switches")
    func storeTabLayoutSyncUnsupportedConflictAndIsolation() async throws {
        actor MockRoomBackend {
            var room: WorkspaceRoom
            var revision: Int
            var supportsTabLayout: Bool?
            var updateCalls = 0
            var forceConflict = false

            init(room: WorkspaceRoom, supportsTabLayout: Bool?) {
                self.room = room
                self.revision = room.revision
                self.supportsTabLayout = supportsTabLayout
            }

            func setRemoteAdvance(layout: WorkspaceRoomTabLayout, revision: Int, forceConflict: Bool) {
                self.room.tabLayout = layout
                self.room.revision = revision
                self.revision = revision
                self.forceConflict = forceConflict
            }

            func handle(_ request: ManageWorkspaceRooms) -> WorkspaceRoomsResponse {
                switch request.operation {
                case .list:
                    return WorkspaceRoomsResponse(
                        snapshot: WorkspaceRoomsSnapshot(revision: revision, rooms: [room], supportsTabLayout: supportsTabLayout)
                    )
                case let .update(id, update):
                    updateCalls += 1
                    guard id == room.id else {
                        return WorkspaceRoomsResponse(
                            snapshot: WorkspaceRoomsSnapshot(revision: revision, rooms: [room], supportsTabLayout: supportsTabLayout),
                            error: WorkspaceRoomError(code: .notFound, message: "missing")
                        )
                    }
                    if forceConflict || update.expectedRevision != room.revision {
                        return WorkspaceRoomsResponse(
                            snapshot: WorkspaceRoomsSnapshot(revision: revision, rooms: [room], supportsTabLayout: supportsTabLayout),
                            error: WorkspaceRoomError(code: .conflict, message: "conflict")
                        )
                    }
                    if update.clearTabLayout == true {
                        room.tabLayout = nil
                    } else if let tabLayout = update.tabLayout {
                        room.tabLayout = tabLayout
                    }
                    room.revision += 1
                    revision += 1
                    return WorkspaceRoomsResponse(
                        snapshot: WorkspaceRoomsSnapshot(revision: revision, rooms: [room], supportsTabLayout: supportsTabLayout),
                        room: room
                    )
                default:
                    return WorkspaceRoomsResponse(
                        snapshot: WorkspaceRoomsSnapshot(revision: revision, rooms: [room], supportsTabLayout: supportsTabLayout),
                        error: WorkspaceRoomError(code: .unsupported, message: "unused")
                    )
                }
            }
        }

        let roomID = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let agent = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        let res = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: UUID(), kind: .browser, tabID: UUID()))

        // 1. Unsupported older remote Room service rejects pre-flight without transmitting
        let legacyBackend = MockRoomBackend(room: WorkspaceRoom(id: roomID, name: "Legacy", revision: 1), supportsTabLayout: nil)
        let unsupportedStore = WorkspaceRoomStore(
            remoteHostTransportProvider: { pairID in
                guard pairID == "pair-legacy" else { return nil }
                return WorkspaceRoomHostTransport { request in
                    await legacyBackend.handle(request)
                }
            }
        )
        unsupportedStore.configureSource(.primaryRemoteHost(pairID: "pair-legacy", hostID: hostA, hostName: "Old Mac"))
        _ = await unsupportedStore.refresh(forceFresh: true)
        #expect(!unsupportedStore.supportsRoomTabLayout)
        do {
            _ = try await unsupportedStore.updateRoomTabLayout(roomID: roomID) { _, _ in
                WorkspaceRoomTabLayout(order: [agent, res], groups: [agent: UUID(), res: UUID()])
            }
            Issue.record("Expected unsupported error on legacy Room service")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .unsupported && error.isBeforeSend)
        }
        #expect(await legacyBackend.updateCalls == 0)

        // 2. Supported service syncs layout, then refreshes authoritatively on .conflict
        let syncBackend = MockRoomBackend(room: WorkspaceRoom(id: roomID, name: "Sync", revision: 1), supportsTabLayout: true)
        let store = WorkspaceRoomStore(
            localHostTransport: WorkspaceRoomHostTransport { request in
                await syncBackend.handle(request)
            }
        )
        store.configureSource(.localHost(hostID: hostA))
        _ = await store.refresh(forceFresh: true)
        #expect(store.supportsRoomTabLayout)
        let desiredGroup = UUID()
        _ = try await store.updateRoomTabLayout(roomID: roomID) { _, _ in
            WorkspaceRoomTabLayout(order: [res, agent], groups: [res: desiredGroup, agent: desiredGroup], ordersGroups: true)
        }
        #expect(store.room(id: roomID)?.tabLayout?.groups[res] == desiredGroup)
        #expect(store.room(id: roomID)?.revision == 2)

        // 2b. Rejected transform (returning nil) throws explicit pre-send .conflict instead of silently succeeding
        let callsBeforeRejected = await syncBackend.updateCalls
        do {
            _ = try await store.updateRoomTabLayout(roomID: roomID) { _, _ in nil }
            Issue.record("Expected conflict when layout transform rejects an edit")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .conflict && error.isBeforeSend)
        }
        #expect(await syncBackend.updateCalls == callsBeforeRejected)

        // 3. Server advances remotely, triggering .conflict + authoritative refresh
        let remoteLayout = WorkspaceRoomTabLayout(order: [agent, res], ordersGroups: true)
        await syncBackend.setRemoteAdvance(layout: remoteLayout, revision: 5, forceConflict: true)
        do {
            _ = try await store.updateRoomTabLayout(roomID: roomID) { _, _ in
                WorkspaceRoomTabLayout(order: [res, agent])
            }
            Issue.record("Expected conflict")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .conflict)
        }
        #expect(store.room(id: roomID)?.revision == 5)
        #expect(store.room(id: roomID)?.tabLayout == remoteLayout)

        // 4. Switching source resets capability/rooms and rejects stale source token
        let token = store.captureSourceToken()
        store.configureSource(.localHost(hostID: hostB))
        do {
            _ = try await store.updateRoom(id: roomID, tabLayout: remoteLayout, expectedRevision: 5, expectedSourceGeneration: token.generation)
            Issue.record("Expected conflict after source switch")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .conflict && error.isBeforeSend)
        }
    }

    @Test("WorkspaceRoomWorkbenchState tracks mixed Agent and cross-Host Resource selection and split reconciliation")
    func workbenchStateMixedAgentAndResourceSplit() {
        let hostA = UUID(), hostB = UUID(), sessionA = UUID()
        let routeA = WorkspaceRoomPaneRoute(agentID: AgentID(hostID: hostA, paneID: UUID()), host: .local, hostID: hostA, hostDisplayName: "Mac A", title: "Dev", isOnline: true)
        let resB = WorkspaceRoomResourceEntry(id: .init(hostID: hostB, sessionID: sessionA, kind: .browser, tabID: UUID()), pairID: "pair-b", hostDisplayName: "Mac B", sessionName: "main", title: "Preview")

        let state = WorkspaceRoomWorkbenchState()
        state.reconcile(routes: [routeA], resources: [resB])
        #expect(state.resolvedLeftTab(in: [routeA], resources: [resB]) == .agent(routeA.agentID))

        state.toggleSplit(for: resB.tabRef, in: [routeA], resources: [resB])
        #expect(state.isSplit)
        #expect(state.resolvedLeftTab(in: [routeA], resources: [resB]) == .agent(routeA.agentID))
        #expect(state.resolvedRightTab(in: [routeA], resources: [resB]) == resB.tabRef)

        // Closing the right resource collapses split back to the Agent cleanly
        state.reconcile(routes: [routeA], resources: [])
        #expect(!state.isSplit)
        #expect(state.resolvedLeftTab(in: [routeA], resources: []) == .agent(routeA.agentID))
    }

    @Test("Explicit manual sourceRoomID pins a resource to its Room even if the origin Agent later moves to another Room")
    func explicitSourceRoomIDDoesNotMigrateWithMovedAgent() {
        let hostA = UUID(), sessionA = UUID(), paneA1 = UUID()
        let agentA1 = AgentID(hostID: hostA, paneID: paneA1)
        let roomA = WorkspaceRoom(id: UUID(), name: "Room A", members: [])
        let roomB = WorkspaceRoom(id: UUID(), name: "Room B", members: [WorkspaceRoomMember(hostID: hostA, paneID: paneA1)])
        let routeInB = WorkspaceRoomPaneRoute(
            agentID: agentA1,
            host: .local, hostID: hostA, hostDisplayName: "Mac A", sessionName: "main",
            directorySessionID: sessionA, tmuxPaneID: "%1", title: "Dev A1", isOnline: true
        )

        let manualRoomAFile = WorkspaceRoomTabAggregator.Candidate(
            id: .init(hostID: hostA, sessionID: sessionA, kind: .files, tabID: UUID()),
            pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "README.md",
            sourcePaneID: "%1", sourcePaneUUID: paneA1, sourceRoomID: roomA.id, isPrivate: true
        )
        let agentOwnedBrowser = WorkspaceRoomTabAggregator.Candidate(
            id: .init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()),
            pairID: nil, hostDisplayName: "Mac A", sessionName: "main", title: "Agent Browser",
            sourcePaneID: "%1", sourcePaneUUID: paneA1, sourceRoomID: nil
        )

        // Manual file opened in Room A stays in Room A (with sourceAgentID cleared) and NEVER leaks into Room B.
        let inRoomA = WorkspaceRoomTabAggregator.aggregate(room: roomA, routes: [], candidates: [manualRoomAFile, agentOwnedBrowser])
        #expect(inRoomA.map(\.tabID) == [manualRoomAFile.id.tabID])
        #expect(inRoomA.first?.sourceAgentID == nil)

        // Agent-owned browser (sourceRoomID == nil) follows the Agent into Room B, while Room A's manual file is excluded.
        let inRoomB = WorkspaceRoomTabAggregator.aggregate(room: roomB, routes: [routeInB], candidates: [manualRoomAFile, agentOwnedBrowser])
        #expect(inRoomB.map(\.tabID) == [agentOwnedBrowser.id.tabID])
        #expect(inRoomB.first?.sourceAgentID == agentA1)
    }

    @Test("WorkspaceRoomTabStrip.adjacentNavigation cycles cross-Host resources in group, returns to live source Agent, and falls back when offline or manual")
    func unifiedRoomAdjacentNavigation() {
        let hostA = UUID(), hostB = UUID(), sessionA = UUID(), sessionB = UUID()
        let devA = WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: hostA, paneID: UUID()),
            host: .remote(hostID: "pair-a"), pairID: "pair-a", hostID: hostA, hostDisplayName: "Mac A", title: "Dev A", isOnline: true
        )
        let reviewB = WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: hostB, paneID: UUID()),
            host: .remote(hostID: "pair-b"), pairID: "pair-b", hostID: hostB, hostDisplayName: "Mac B", title: "Review B", isOnline: true
        )
        let webA = WorkspaceRoomResourceEntry(
            id: .init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()),
            pairID: "pair-a", hostDisplayName: "Mac A", sessionName: "main", title: "Docs",
            sourcePaneID: "%1", sourceAgentID: devA.agentID, sourceAgentTitle: "Dev A"
        )
        let webB = WorkspaceRoomResourceEntry(
            id: .init(hostID: hostB, sessionID: sessionB, kind: .browser, tabID: UUID()),
            pairID: "pair-b", hostDisplayName: "Mac B", sessionName: "main", title: "Preview"
        )
        let simB = WorkspaceRoomResourceEntry(
            id: .init(hostID: hostB, sessionID: sessionB, kind: .simulator, tabID: UUID()),
            pairID: "pair-b", hostDisplayName: "Mac B", sessionName: "main", title: "iPhone",
            sourcePaneID: "%2", sourceAgentID: reviewB.agentID, sourceAgentTitle: "Review B"
        )
        let resources = [webA, webB, simB]
        let byID = Dictionary(uniqueKeysWithValues: resources.map { ($0.id, $0) })
        let strip = WorkspaceRoomTabStrip(routes: [devA, reviewB], resources: resources, layout: nil)
        let allLive = Set([devA.agentID, reviewB.agentID])

        // Cycle within cross-Host Browser group
        #expect(strip.adjacentNavigation(from: webA.tabRef, direction: 1, liveAgentIDs: allLive, resourcesByID: byID) == .tab(webB.tabRef))
        #expect(strip.adjacentNavigation(from: webB.tabRef, direction: -1, liveAgentIDs: allLive, resourcesByID: byID) == .tab(webA.tabRef))
        // Boundary with live sourceAgentID returns .sourceAgent
        #expect(strip.adjacentNavigation(from: webA.tabRef, direction: -1, liveAgentIDs: allLive, resourcesByID: byID) == .sourceAgent(devA.agentID))
        #expect(strip.adjacentNavigation(from: simB.tabRef, direction: -1, liveAgentIDs: allLive, resourcesByID: byID) == .sourceAgent(reviewB.agentID))
        // Boundary with manual resource (sourceAgentID == nil) falls back to adjacent Simulator
        #expect(strip.adjacentNavigation(from: webB.tabRef, direction: 1, liveAgentIDs: allLive, resourcesByID: byID) == .tab(simB.tabRef))
        // Offline sourceAgentID falls back to adjacent displayed entry and stops at strip end when wraps == false
        let onlyDevLive = Set([devA.agentID])
        #expect(strip.adjacentNavigation(from: simB.tabRef, direction: -1, liveAgentIDs: onlyDevLive, resourcesByID: byID) == .tab(webB.tabRef))
        #expect(strip.adjacentNavigation(from: simB.tabRef, direction: 1, liveAgentIDs: onlyDevLive, resourcesByID: byID, wraps: false) == nil)
        #expect(strip.adjacentNavigation(from: simB.tabRef, direction: 1, liveAgentIDs: onlyDevLive, resourcesByID: byID, wraps: true) == .tab(.agent(devA.agentID)))
    }
}
