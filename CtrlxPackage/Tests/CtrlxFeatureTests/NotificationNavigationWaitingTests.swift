import Clocks
import ConcurrencyExtras
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxFeature

@MainActor
struct NotificationNavigationWaitingTests {
    #if os(iOS)
        @Test("A Workflow completion tap supersedes an Agent tap waiting for the Host")
        func workflowCompletionCancelsPendingAgentTap() {
            let service = PushNotificationService()
            let agent = AgentID(hostID: UUID(), paneID: UUID())
            var agentTap: [AnyHashable: Any] = ["eventType": "cli.notify", "pairId": "pair", "paneId": "%7"]
            for (key, value) in agent.notificationUserInfo {
                agentTap[key] = value
            }
            service.handleNotificationTap(userInfo: agentTap)
            #expect(service.pendingDeepLink?.agentID == agent)
            service.handleNotificationTap(userInfo: ["eventType": NotificationDelivery.workflowCompletionEventType, "pairId": "pair"])
            #expect(service.pendingDeepLink == nil)
        }

        @Test(arguments: [NotificationDelivery.workflowCompletionEventType, NotificationDelivery.workflowAttentionEventType])
        func workflowTapSelectsRunAndCancelsOlderRoutes(type: String) {
            let service = PushNotificationService()
            service.pendingDashboard = true
            let target = AgentWorkflowNotificationTarget(hostID: UUID(), runID: UUID(), eventID: UUID())
            var userInfo: [AnyHashable: Any] = ["eventType": type, "pairId": "office"]
            for (key, value) in target.userInfo {
                userInfo[key] = value
            }
            service.handleNotificationTap(userInfo: userInfo)
            #expect(service.pendingWorkflow?.target == target)
            #expect(service.pendingWorkflow?.pairID == "office")
            #expect(!service.pendingDashboard && service.pendingDeepLink == nil)
            service.pendingDashboard = true
            service.handleNotificationTap(userInfo: ["eventType": "cli.notify", "pairId": "home"])
            #expect(service.pendingWorkflow == nil)
            #expect(!service.pendingDashboard)
            #expect(service.pendingDeepLink?.hostId == "home")
        }

        @Test("Awaiting workflow step reply push routes straight to its Agent tab")
        func awaitingWorkflowReplyPushOpensAgentTab() {
            let service = PushNotificationService()
            let hostID = UUID()
            let agent = AgentID(hostID: hostID, paneID: UUID())
            let target = AgentWorkflowNotificationTarget(hostID: hostID, runID: UUID(), eventID: UUID())
            var userInfo: [AnyHashable: Any] = ["eventType": "agent.question", "pairId": "office", "paneId": "%2"]
            for (key, value) in target.userInfo {
                userInfo[key] = value
            }
            for (key, value) in agent.notificationUserInfo {
                userInfo[key] = value
            }
            service.handleNotificationTap(userInfo: userInfo)
            #expect(service.pendingWorkflow == nil)
            #expect(service.pendingDeepLink?.agentID == agent)
            #expect(service.pendingDeepLink?.paneId == "%2")
            #expect(service.pendingDeepLink?.hostId == "office")
        }
    #endif

    private func catalog(_ id: AgentID, paneID: String = "%1") throws -> ViewerWorkspaceCatalog {
        try #require(ViewerWorkspaceCatalog(state: .init(pairId: "pair", paneStates: [paneID: .init(
            paneId: paneID, sessionName: "work", tmuxWindowId: "@1",
            workspaceIdentity: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: id.paneID)
        )], workspaceIdentity: .init(hostID: id.hostID, serverID: "server"))))
    }

    @Test("A cold start can take longer than 2.5 seconds; only a fresh target-Host snapshot resolves")
    func delayedSnapshot() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            try await withDependencies { $0.continuousClock = clock } operation: {
                let id = AgentID(hostID: UUID(), paneID: UUID())
                var snapshot = try NotificationNavigation.Snapshot(isConnected: false, id: UUID(), catalog: catalog(id))
                var requests = 0
                var completed = false
                let task = Task {
                    let result = try await NotificationNavigation.resolve(agentID: id, hostID: "pair", snapshot: { snapshot }) {
                        requests += 1
                        return true
                    }
                    completed = true
                    return result
                }
                defer { task.cancel() }
                await Task.yield()
                await clock.advance(by: .seconds(4))
                #expect(!completed && requests == 0)
                snapshot.isConnected = true
                await clock.advance(by: .seconds(1))
                #expect(!completed && requests == 1) // Cached catalog is not fresh, even though it matches.
                snapshot.catalog = try catalog(id, paneID: "%42")
                snapshot.id = UUID()
                await clock.advance(by: .milliseconds(200))
                let destination = try await task.value.get()
                #expect(destination.paneSelection?.paneID == "%42")
                #expect(requests == 1)
            }
        }
    }

    @Test("Missing identity is distinct from an absent target in a fresh catalog")
    func missingTargets() async throws {
        let id = AgentID(hostID: UUID(), paneID: UUID())
        var snapshot = try NotificationNavigation.Snapshot(isConnected: true, id: UUID(), catalog: catalog(id))
        let missing = try await NotificationNavigation.resolve(agentID: nil, hostID: "pair", snapshot: { snapshot }) {
            Issue.record("An identity-less notification must not request or guess a target")
            return false
        }
        #expect(missing == .failure(.missingIdentity))
        let replaced = AgentID(hostID: id.hostID, paneID: UUID())
        let unavailable = try await withDependencies { $0.continuousClock = TestClock() } operation: {
            try await NotificationNavigation.resolve(agentID: replaced, hostID: "pair", snapshot: { snapshot }) {
                snapshot.id = UUID()
                return true
            }
        }
        #expect(unavailable == .failure(.targetUnavailable))
    }

    @Test("Connection and directory timeouts are not reported as a closed Agent", arguments: [false, true])
    func unavailableSnapshot(connected: Bool) async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            try await withDependencies { $0.continuousClock = clock } operation: {
                let id = AgentID(hostID: UUID(), paneID: UUID())
                var snapshot = NotificationNavigation.Snapshot(isConnected: connected, id: nil, catalog: nil)
                let task = Task {
                    try await NotificationNavigation.resolve(agentID: id, hostID: "pair", snapshot: { snapshot }) {
                        snapshot.id = UUID() // A snapshot without a usable catalog is still not ready.
                        return true
                    }
                }
                defer { task.cancel() }
                await Task.yield()
                await clock.advance(by: .seconds(15))
                let result = try await task.value
                #expect(result == .failure(connected ? .directoryNotReady : .hostNotConnected))
            }
        }
    }

    @Test("Reconnect requests a new snapshot; cancellation prevents a late navigation")
    func reconnectAndCancel() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            try await withDependencies { $0.continuousClock = clock } operation: {
                let id = AgentID(hostID: UUID(), paneID: UUID())
                var snapshot = NotificationNavigation.Snapshot(isConnected: true, id: UUID(), catalog: nil)
                var requests = 0
                let task = Task {
                    try await NotificationNavigation.resolve(agentID: id, hostID: "pair", snapshot: { snapshot }) {
                        requests += 1
                        return true
                    }
                }
                defer { task.cancel() }
                await Task.yield()
                await clock.advance(by: .seconds(1))
                #expect(requests == 1)
                snapshot.isConnected = false
                await clock.advance(by: .seconds(1))
                snapshot.isConnected = true
                await clock.advance(by: .seconds(1))
                #expect(requests == 2)
                task.cancel()
                snapshot.catalog = try catalog(id)
                snapshot.id = UUID()
                do {
                    _ = try await task.value
                    Issue.record("Cancelled notification navigated")
                } catch {
                    #expect(error is CancellationError)
                }
            }
        }
    }

    @Test("Delayed Room ownership waits after Host snapshot and routes directly into the owning WorkspaceRoom")
    func delayedRoomOwnershipResolvesToWorkspaceRoom() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            try await withDependencies { $0.continuousClock = clock } operation: {
                let agentID = AgentID(hostID: UUID(), paneID: UUID())
                let room = WorkspaceRoom(id: UUID(), name: "ctrlx", members: [.init(hostID: agentID.hostID, paneID: agentID.paneID)])
                let hostCatalog = try catalog(agentID, paneID: "%2")
                var snapshot = NotificationNavigation.Snapshot(isConnected: true, id: UUID(), catalog: hostCatalog)
                var ownership = NotificationNavigation.RoomOwnership(rooms: [], allowsWorkspaceRoom: true, isAuthoritative: false, isRefreshing: false)
                var refreshRequests = 0
                var completed = false

                let task = Task {
                    let result = try await NotificationNavigation.resolveTarget(
                        agentID: agentID,
                        hostID: "pair",
                        snapshot: { snapshot },
                        requestSnapshot: {
                            snapshot.id = UUID()
                            return true
                        },
                        roomOwnership: { ownership },
                        refreshRoomOwnership: {
                            refreshRequests += 1
                            ownership.isRefreshing = true
                            try? await clock.sleep(for: .milliseconds(300))
                            ownership = .init(rooms: [room], allowsWorkspaceRoom: true, isAuthoritative: true, isRefreshing: false)
                        }
                    )
                    completed = true
                    return result
                }
                defer { task.cancel() }

                // Host snapshot resolves immediately, but Room ownership is still refreshing.
                await Task.yield()
                await clock.advance(by: .milliseconds(150))
                #expect(refreshRequests == 1)
                #expect(!completed, "Must not fall back to Folder while Room ownership refresh is still in flight")

                // Release delayed Room snapshot containing %2.
                await clock.advance(by: .milliseconds(250))
                let target = try await task.value.get()
                guard case let .workspaceRoom(roomNav) = target else {
                    Issue.record("Expected WorkspaceRoom destination once delayed Room snapshot arrives, got \(target)")
                    return
                }
                #expect(roomNav.roomID == room.id)
                #expect(roomNav.initialSelectedAgentID == agentID)
                #expect(roomNav.selectionNonce != nil)
            }
        }
    }

    @Test("Room ownership wait respects cancellation, offline fallback, bounded timeout, and cross-account isolation")
    func roomOwnershipWaitGuards() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            try await withDependencies { $0.continuousClock = clock } operation: {
                let agentID = AgentID(hostID: UUID(), paneID: UUID())
                let room = WorkspaceRoom(id: UUID(), name: "ctrlx", members: [.init(hostID: agentID.hostID, paneID: agentID.paneID)])
                let hostCatalog = try catalog(agentID, paneID: "%2")

                // 1. Offline Room store fails refresh quickly -> exits without hanging 5s and falls back to Folder.
                var snapshot1 = NotificationNavigation.Snapshot(isConnected: true, id: UUID(), catalog: hostCatalog)
                var offlineOwnership = NotificationNavigation.RoomOwnership(rooms: [], allowsWorkspaceRoom: true, isAuthoritative: false, isRefreshing: false)
                let offlineTask = Task {
                    try await NotificationNavigation.resolveTarget(
                        agentID: agentID,
                        hostID: "pair",
                        snapshot: { snapshot1 },
                        requestSnapshot: {
                            snapshot1.id = UUID()
                            return true
                        },
                        roomOwnership: { offlineOwnership },
                        refreshRoomOwnership: {
                            offlineOwnership.isAuthoritative = false
                            offlineOwnership.isRefreshing = false
                        }
                    )
                }
                await Task.yield()
                await clock.advance(by: .milliseconds(100))
                let offlineResult = try await offlineTask.value.get()
                guard case let .folder(folderNav) = offlineResult else {
                    Issue.record("Expected offline Room store fallback to Folder, got \(offlineResult)")
                    return
                }
                #expect(folderNav.paneSelection?.paneID == "%2")

                // 2. Hung Room refresh stops at the 5s cap and uses cached Room membership if present.
                var snapshot2 = NotificationNavigation.Snapshot(isConnected: true, id: UUID(), catalog: hostCatalog)
                let hungOwnership = NotificationNavigation.RoomOwnership(rooms: [room], allowsWorkspaceRoom: true, isAuthoritative: false, isRefreshing: true)
                let hungTask = Task {
                    try await NotificationNavigation.resolveTarget(
                        agentID: agentID,
                        hostID: "pair",
                        snapshot: { snapshot2 },
                        requestSnapshot: {
                            snapshot2.id = UUID()
                            return true
                        },
                        roomOwnership: { hungOwnership },
                        refreshRoomOwnership: { }
                    )
                }
                await Task.yield()
                await clock.advance(by: .seconds(5))
                let hungResult = try await hungTask.value.get()
                guard case let .workspaceRoom(cachedRoomNav) = hungResult else {
                    Issue.record("Expected bounded timeout fallback to use cached Room, got \(hungResult)")
                    return
                }
                #expect(cachedRoomNav.roomID == room.id)

                // 3. Cancellation aborts mid-wait without navigating.
                var snapshot3 = NotificationNavigation.Snapshot(isConnected: true, id: UUID(), catalog: hostCatalog)
                let cancelOwnership = NotificationNavigation.RoomOwnership(rooms: [], allowsWorkspaceRoom: true, isAuthoritative: false, isRefreshing: true)
                let cancelTask = Task {
                    try await NotificationNavigation.resolveTarget(
                        agentID: agentID,
                        hostID: "pair",
                        snapshot: { snapshot3 },
                        requestSnapshot: {
                            snapshot3.id = UUID()
                            return true
                        },
                        roomOwnership: { cancelOwnership },
                        refreshRoomOwnership: { }
                    )
                }
                await Task.yield()
                await clock.advance(by: .milliseconds(100))
                cancelTask.cancel()
                do {
                    _ = try await cancelTask.value
                    Issue.record("Cancelled Room ownership wait must not navigate")
                } catch {
                    #expect(error is CancellationError)
                }

                // 4. Cross-account Host stays isolated on Folder even if another account's Room lists the same ID,
                //    and account-scoped Folder filtering keeps the target pane selectable rather than blank.
                var snapshot4 = NotificationNavigation.Snapshot(isConnected: true, id: UUID(), catalog: hostCatalog)
                let isolatedOwnership = NotificationNavigation.RoomOwnership(rooms: [room], allowsWorkspaceRoom: false, isAuthoritative: true, isRefreshing: false)
                let isolatedResult = try await NotificationNavigation.resolveTarget(
                    agentID: agentID,
                    hostID: "pair",
                    snapshot: { snapshot4 },
                    requestSnapshot: {
                        snapshot4.id = UUID()
                        return true
                    },
                    roomOwnership: { isolatedOwnership },
                    refreshRoomOwnership: {
                        Issue.record("Authoritative disallowed Host must not trigger refresh")
                    }
                ).get()
                guard case let .folder(isolatedFolder) = isolatedResult else {
                    Issue.record("Disallowed cross-account Host must stay on Folder, got \(isolatedResult)")
                    return
                }
                let isolatedHostID = agentID.hostID
                let isolatedStore = WorkspaceRoomStore(cacheDirectory: nil)
                isolatedStore.configureSource(
                    .primaryRemoteHost(pairID: "allowed-pair", hostID: isolatedHostID, hostName: "Allowed Mac"),
                    hostScope: WorkspaceRoomHostScope(allowsLocalHost: false, allowedRemotePairIDs: ["allowed-pair"])
                )
                isolatedStore.configureTransports(
                    localHost: nil,
                    remoteHostProvider: { pairID in
                        guard pairID == "allowed-pair" else { return nil }
                        return WorkspaceRoomHostTransport { _ in
                            WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: [room]))
                        }
                    }
                )
                _ = await isolatedStore.refresh()
                #expect(isolatedStore.claimedAgentIDs.contains(agentID))
                #expect(!isolatedStore.allowsRemoteHost(pairID: "pair"))
                #expect(isolatedStore.claimedAgentIDs(forRemotePairID: "pair").isEmpty)
                #expect(isolatedStore.promotedRoomIDs(forRemotePairID: "pair").isEmpty)
                #expect(isolatedStore.claimedAgentIDs(forRemotePairID: "allowed-pair").contains(agentID))
                #expect(isolatedStore.promotedRoomIDs(forRemotePairID: "allowed-pair").contains(room.id))

                var isolatedPane = PaneState(paneId: "%2", sessionName: "ctrlx", tmuxWindowId: "@2")
                isolatedPane.workspaceIdentity = hostCatalog.routes[agentID.paneID]?.identity
                let allWindows = TmuxWindow.groupPanes([isolatedPane])
                let disallowedFolderWindows = allWindows.compactMap {
                    $0.excludingClaimedPanes(hostID: isolatedHostID, claimedAgentIDs: isolatedStore.claimedAgentIDs(forRemotePairID: "pair"))
                }
                #expect(disallowedFolderWindows.count == 1)
                let remoteRoom = try #require(RemoteRoom.groupWindows(allWindows).first)
                #expect(remoteRoom.excludingClaimedPanes(
                    hostID: isolatedHostID,
                    claimedAgentIDs: isolatedStore.claimedAgentIDs(forRemotePairID: "pair"),
                    promotedRoomIDs: isolatedStore.promotedRoomIDs(forRemotePairID: "pair")
                ) != nil)
                let candidates = disallowedFolderWindows.map {
                    WindowSelectionCandidate(
                        windowId: $0.id,
                        paneId: $0.panes.first?.paneId,
                        isActive: $0.isWindowActive,
                        paneIDs: $0.panes.map(\.paneId)
                    )
                }
                var isolatedSelection = InitialPaneSelection(paneID: isolatedFolder.paneSelection?.paneID)
                #expect(isolatedSelection.resolve(candidates: candidates) == .select(windowId: disallowedFolderWindows[0].id, paneId: "%2"))

                // Preserved same-account Host still excludes claimed panes from its unassigned Folder view.
                let allowedFolderWindows = allWindows.compactMap {
                    $0.excludingClaimedPanes(hostID: isolatedHostID, claimedAgentIDs: isolatedStore.claimedAgentIDs(forRemotePairID: "allowed-pair"))
                }
                #expect(allowedFolderWindows.isEmpty)
                #expect(remoteRoom.excludingClaimedPanes(
                    hostID: isolatedHostID,
                    claimedAgentIDs: isolatedStore.claimedAgentIDs(forRemotePairID: "allowed-pair"),
                    promotedRoomIDs: isolatedStore.promotedRoomIDs(forRemotePairID: "allowed-pair")
                ) == nil)
            }
        }
    }

    @Test("Empty-cache timeout fallback redirects after auto-select when late Room ownership arrives, unless user manually switches tabs")
    func emptyCacheTimeoutFallbackRedirectsAfterAutoSelectUnlessUserNavigatesAway() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            try await withDependencies { $0.continuousClock = clock } operation: {
                let hostID = UUID()
                let paneUUID = UUID()
                let agentID = AgentID(hostID: hostID, paneID: paneUUID)
                let room = WorkspaceRoom(id: UUID(), name: "ctrlx", members: [.init(hostID: hostID, paneID: paneUUID)])

                let sessionID = UUID()
                var pane = PaneState(paneId: "%2", sessionName: "ctrlx", tmuxWindowId: "@2")
                pane.workspaceIdentity = .init(serverID: "s", sessionID: sessionID, windowID: UUID(), paneID: paneUUID)
                var siblingPane = PaneState(paneId: "%3", sessionName: "ctrlx", tmuxWindowId: "@3")
                siblingPane.workspaceIdentity = .init(serverID: "s", sessionID: sessionID, windowID: UUID(), paneID: UUID())
                let hostCatalog = try #require(ViewerWorkspaceCatalog(state: .init(
                    pairId: "pair",
                    paneStates: ["%2": pane, "%3": siblingPane],
                    workspaceIdentity: .init(hostID: hostID, serverID: "s")
                )))

                // 1. Empty-cache Room refresh times out after 5s -> degrades to Folder with targetAgentID.
                var snapshot = NotificationNavigation.Snapshot(isConnected: true, id: UUID(), catalog: hostCatalog)
                var ownership = NotificationNavigation.RoomOwnership(rooms: [], allowsWorkspaceRoom: true, isAuthoritative: false, isRefreshing: false)
                let task = Task {
                    try await NotificationNavigation.resolveTarget(
                        agentID: agentID,
                        hostID: "pair",
                        snapshot: { snapshot },
                        requestSnapshot: {
                            snapshot.id = UUID()
                            return true
                        },
                        roomOwnership: { ownership },
                        refreshRoomOwnership: {
                            ownership.isRefreshing = true
                            try? await clock.sleep(for: .seconds(10))
                            ownership.isRefreshing = false
                        }
                    )
                }
                await Task.yield()
                await clock.advance(by: .seconds(5))
                let fallbackResult = try await task.value.get()
                guard case let .folder(folderNav) = fallbackResult else {
                    Issue.record("Expected empty-cache timeout to degrade to Folder, got \(fallbackResult)")
                    return
                }
                #expect(folderNav.targetAgentID == agentID && folderNav.paneSelection?.paneID == "%2")

                // 2. Folder mounts while claimedAgentIDs is still empty; auto-select clears isPending
                //    but preserves allowsDeferredRoomRedirect.
                let windows = TmuxWindow.groupPanes([pane, siblingPane])
                let candidates = windows.map {
                    WindowSelectionCandidate(
                        windowId: $0.id,
                        paneId: $0.panes.first?.paneId,
                        isActive: $0.isWindowActive,
                        paneIDs: $0.panes.map(\.paneId)
                    )
                }
                var selection = InitialPaneSelection(paneID: folderNav.paneSelection?.paneID)
                let beforeTrigger = DeferredRoomRedirectPolicy.Trigger(
                    claimedAgentIDs: [],
                    allowsWorkspaceRoom: true,
                    targetIsLiveInCatalog: true
                )
                let selected = selection.resolve(candidates: candidates)
                guard case .select(_, "%2") = selected else {
                    Issue.record("Expected auto-selection of %2, got \(selected)")
                    return
                }
                #expect(!selection.isPending)
                #expect(selection.allowsDeferredRoomRedirect)

                // 3. Delayed Room snapshot arrives and claims agentID -> trigger fires and routes to Room.
                let afterTrigger = DeferredRoomRedirectPolicy.Trigger(
                    claimedAgentIDs: [agentID],
                    allowsWorkspaceRoom: true,
                    targetIsLiveInCatalog: true
                )
                #expect(afterTrigger != beforeTrigger)
                #expect(DeferredRoomRedirectPolicy.shouldRedirect(
                    scopedPaneID: nil,
                    allowsDeferredRedirect: selection.allowsDeferredRoomRedirect,
                    targetAgentID: folderNav.targetAgentID,
                    allowsWorkspaceRoom: afterTrigger.allowsWorkspaceRoom,
                    ownsTargetInRoom: true,
                    targetIsLiveInCatalog: afterTrigger.targetIsLiveInCatalog
                ))
                guard
                    case let .workspaceRoom(redirectedRoomNav) = IOSWorkspaceNavigationDestination.resolve(
                        folderNav,
                        catalog: hostCatalog,
                        rooms: [room],
                        allowsWorkspaceRoom: true
                    ) else {
                    Issue.record("Expected late Room claim to redirect into Room")
                    return
                }
                #expect(redirectedRoomNav.roomID == room.id && redirectedRoomNav.initialSelectedAgentID == agentID)

                // 4. Transient Host disconnect clears catalog while Room ownership arrives first ->
                //    redirect defers without cancelling allowsDeferredRoomRedirect, then fires when
                //    Host reconnects and restores catalog.
                var disconnectSelection = InitialPaneSelection(paneID: folderNav.paneSelection?.paneID)
                _ = disconnectSelection.resolve(candidates: candidates)
                let disconnectedClaimTrigger = DeferredRoomRedirectPolicy.Trigger(
                    claimedAgentIDs: [agentID],
                    allowsWorkspaceRoom: true,
                    targetIsLiveInCatalog: false
                )
                #expect(!DeferredRoomRedirectPolicy.shouldRedirect(
                    scopedPaneID: nil,
                    allowsDeferredRedirect: disconnectSelection.allowsDeferredRoomRedirect,
                    targetAgentID: folderNav.targetAgentID,
                    allowsWorkspaceRoom: disconnectedClaimTrigger.allowsWorkspaceRoom,
                    ownsTargetInRoom: true,
                    targetIsLiveInCatalog: disconnectedClaimTrigger.targetIsLiveInCatalog
                ))
                #expect(disconnectSelection.allowsDeferredRoomRedirect)
                let reconnectedTrigger = DeferredRoomRedirectPolicy.Trigger(
                    claimedAgentIDs: [agentID],
                    allowsWorkspaceRoom: true,
                    targetIsLiveInCatalog: true
                )
                #expect(reconnectedTrigger != disconnectedClaimTrigger)
                #expect(DeferredRoomRedirectPolicy.shouldRedirect(
                    scopedPaneID: nil,
                    allowsDeferredRedirect: disconnectSelection.allowsDeferredRoomRedirect,
                    targetAgentID: folderNav.targetAgentID,
                    allowsWorkspaceRoom: reconnectedTrigger.allowsWorkspaceRoom,
                    ownsTargetInRoom: true,
                    targetIsLiveInCatalog: reconnectedTrigger.targetIsLiveInCatalog
                ))
                disconnectSelection.cancel()
                guard
                    case let .workspaceRoom(reconnectedRoomNav) = IOSWorkspaceNavigationDestination.resolve(
                        folderNav,
                        catalog: hostCatalog,
                        rooms: [room],
                        allowsWorkspaceRoom: true
                    ) else {
                    Issue.record("Expected reconnect after late Room claim to redirect into Room")
                    return
                }
                #expect(reconnectedRoomNav.roomID == room.id && reconnectedRoomNav.initialSelectedAgentID == agentID)

                // 5. User manually switches tabs before late Room snapshot or reconnect -> focus is NOT stolen.
                var manualSelection = InitialPaneSelection(paneID: folderNav.paneSelection?.paneID)
                _ = manualSelection.resolve(candidates: candidates)
                #expect(manualSelection.allowsDeferredRoomRedirect)
                manualSelection.cancel()
                #expect(!manualSelection.allowsDeferredRoomRedirect)
                #expect(!DeferredRoomRedirectPolicy.shouldRedirect(
                    scopedPaneID: nil,
                    allowsDeferredRedirect: manualSelection.allowsDeferredRoomRedirect,
                    targetAgentID: folderNav.targetAgentID,
                    allowsWorkspaceRoom: true,
                    ownsTargetInRoom: true,
                    targetIsLiveInCatalog: true
                ))

                // 6. Scope-only recovery (claimedAgentIDs unchanged, only allowsWorkspaceRoom flips false -> true)
                //    also fires the deferred redirect observer cleanly.
                var scopeSelection = InitialPaneSelection(paneID: folderNav.paneSelection?.paneID)
                _ = scopeSelection.resolve(candidates: candidates)
                let unprobedTrigger = DeferredRoomRedirectPolicy.Trigger(
                    claimedAgentIDs: [agentID],
                    allowsWorkspaceRoom: false,
                    targetIsLiveInCatalog: true
                )
                #expect(!DeferredRoomRedirectPolicy.shouldRedirect(
                    scopedPaneID: nil,
                    allowsDeferredRedirect: scopeSelection.allowsDeferredRoomRedirect,
                    targetAgentID: folderNav.targetAgentID,
                    allowsWorkspaceRoom: unprobedTrigger.allowsWorkspaceRoom,
                    ownsTargetInRoom: true,
                    targetIsLiveInCatalog: unprobedTrigger.targetIsLiveInCatalog
                ))
                let probedTrigger = DeferredRoomRedirectPolicy.Trigger(
                    claimedAgentIDs: [agentID],
                    allowsWorkspaceRoom: true,
                    targetIsLiveInCatalog: true
                )
                #expect(probedTrigger != unprobedTrigger)
                #expect(DeferredRoomRedirectPolicy.shouldRedirect(
                    scopedPaneID: nil,
                    allowsDeferredRedirect: scopeSelection.allowsDeferredRoomRedirect,
                    targetAgentID: folderNav.targetAgentID,
                    allowsWorkspaceRoom: probedTrigger.allowsWorkspaceRoom,
                    ownsTargetInRoom: true,
                    targetIsLiveInCatalog: probedTrigger.targetIsLiveInCatalog
                ))
            }
        }
    }

    @Test("Cold-start saved-session recovery defers to pending explicit notifications and still runs when none are pending")
    func coldStartRecoveryDefersToPendingNotification() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            try await withDependencies { $0.continuousClock = clock } operation: {
                let agentB = AgentID(hostID: UUID(), paneID: UUID())
                let roomB = WorkspaceRoom(id: UUID(), name: "ctrlx", members: [.init(hostID: agentB.hostID, paneID: agentB.paneID)])
                var pendingDeepLinkPresent = true
                var attemptedRecovery = false
                var navigationDepth = 0

                // Saved session A catalog arrives first while notification for B is waiting.
                let restoreWhilePending = IOSNavigationRecoveryPolicy.shouldRestoreSavedSession(
                    attemptedRecovery: attemptedRecovery,
                    navigationDepth: navigationDepth,
                    hasPendingExternalNavigation: pendingDeepLinkPresent
                )
                #expect(!restoreWhilePending)
                if pendingDeepLinkPresent {
                    attemptedRecovery = true
                }
                #expect(navigationDepth == 0 && pendingDeepLinkPresent)

                // Notification for B now receives Host snapshot + Room ownership and completes cleanly.
                var snapshotB = NotificationNavigation.Snapshot(isConnected: true, id: UUID(), catalog: nil)
                let taskB = Task {
                    try await NotificationNavigation.resolveTarget(
                        agentID: agentB,
                        hostID: "host-b",
                        snapshot: { snapshotB },
                        requestSnapshot: { true },
                        roomOwnership: { .init(rooms: [roomB], allowsWorkspaceRoom: true, isAuthoritative: true, isRefreshing: false) },
                        refreshRoomOwnership: { }
                    )
                }
                await Task.yield()
                await clock.advance(by: .milliseconds(200))
                let catalogB = try #require(ViewerWorkspaceCatalog(state: .init(
                    pairId: "host-b",
                    paneStates: ["%2": .init(
                        paneId: "%2",
                        sessionName: "ctrlx",
                        tmuxWindowId: "@2",
                        workspaceIdentity: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: agentB.paneID)
                    )],
                    workspaceIdentity: .init(hostID: agentB.hostID, serverID: "s")
                )))
                snapshotB.catalog = catalogB
                snapshotB.id = UUID()
                await clock.advance(by: .milliseconds(200))
                let resolvedB = try await taskB.value.get()
                guard case let .workspaceRoom(roomNavB) = resolvedB else {
                    Issue.record("Expected cold-start notification B to open Room B, got \(resolvedB)")
                    return
                }
                #expect(roomNavB.roomID == roomB.id && roomNavB.initialSelectedAgentID == agentB)
                pendingDeepLinkPresent = false
                navigationDepth = 1

                // After returning to root, saved session A must not hijack navigation because recovery was suppressed.
                navigationDepth = 0
                #expect(!IOSNavigationRecoveryPolicy.shouldRestoreSavedSession(
                    attemptedRecovery: attemptedRecovery,
                    navigationDepth: navigationDepth,
                    hasPendingExternalNavigation: false
                ))

                // Preserved normal cold-start without any pending notification still restores saved session A.
                #expect(IOSNavigationRecoveryPolicy.shouldRestoreSavedSession(
                    attemptedRecovery: false,
                    navigationDepth: 0,
                    hasPendingExternalNavigation: false
                ))
            }
        }
    }

    @Test("WorkspaceRoomStore distinguishes unconfigured, refreshing, lagging-revision, and authoritative ownership states")
    func workspaceRoomStoreAuthoritativeOwnershipCheck() async {
        let store = WorkspaceRoomStore(cacheDirectory: nil)
        #expect(store.needsAuthoritativeRoomOwnershipCheck(forPairID: "office"))

        let hostID = UUID()
        let room = WorkspaceRoom(id: UUID(), name: "ctrlx", members: [.init(hostID: hostID, paneID: UUID())])
        store.configureSource(.primaryRemoteHost(pairID: "office", hostID: hostID, hostName: "Office Mac"))
        #expect(store.needsAuthoritativeRoomOwnershipCheck(forPairID: "office"))

        // Configure remote transport returning revision 1 and refresh -> now authoritative.
        store.configureTransports(
            localHost: nil,
            remoteHostProvider: { pairID in
                guard pairID == "office" else { return nil }
                return WorkspaceRoomHostTransport { _ in
                    WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: [room]))
                }
            }
        )
        _ = await store.refresh()
        #expect(!store.needsAuthoritativeRoomOwnershipCheck(forPairID: "office"))

        // A newer revision hint (2 > 1) marks ownership non-authoritative until refresh catches up.
        store.configureTransports(
            localHost: nil,
            remoteHostProvider: { pairID in
                guard pairID == "office" else { return nil }
                return WorkspaceRoomHostTransport { _ in
                    WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: [room]))
                }
            }
        )
        store.handleRevisionHint(2, fromPairID: "office", isRelayPush: false)
        #expect(store.needsAuthoritativeRoomOwnershipCheck(forPairID: "office"))
    }
}
