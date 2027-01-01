import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

@Suite("iOS notification navigation")
struct NotificationNavigationTests {
    @Test("Orbie and Orbiter notifications carry their chat while ordinary Agents keep their tab", arguments: [false, true])
    func chatDestination(orbiter: Bool) throws {
        let (agent, ordinary) = try fixture()
        let conversation = orbiter ? "\(agent.hostID.uuidString)/\(agent.paneID.uuidString)" : OrbieChatWire.mainConversation
        let pane = PaneState(paneId: "%2", sessionName: "work", tmuxWindowId: "@2", workspaceIdentity: ordinary.routes[agent.paneID]?.identity)
        let chat = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: ["%2": pane],
            orbieChatVersion: OrbieChatWire.version,
            orbieChatTargets: [.init(agentID: agent, conversationID: conversation)],
            workspaceIdentity: ordinary.scope
        )))
        let destination = try #require(RoomNavigation.notification(agentID: agent, hostID: "office", catalog: chat))
        #expect(destination.orbieConversationID == conversation)
        #expect(destination.hostId == "office" && destination.paneSelection == nil)
        #expect(RoomNavigation.notification(agentID: agent, hostID: "office", catalog: ordinary)?.orbieConversationID == nil)
        #expect(RoomNavigation.notification(agentID: agent, hostID: "home", catalog: chat) == nil)
        let closed = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: [:],
            orbieChatVersion: OrbieChatWire.version,
            orbieChatTargets: [.init(agentID: agent, conversationID: conversation)],
            workspaceIdentity: ordinary.scope
        )))
        #expect(RoomNavigation.notification(agentID: agent, hostID: "office", catalog: closed)?.orbieConversationID == conversation)
    }

    @Test
    func botStartupNotificationRequiresTheOriginalHostButNoTab() throws {
        let (agent, ordinary) = try fixture()
        let target = OrbiterNotificationTarget(hostID: agent.hostID, botID: UUID())
        let catalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office", paneStates: [:], orbieChatVersion: OrbieChatWire.version, workspaceIdentity: ordinary.scope
        )))
        let destination = RoomNavigation.notification(agentID: nil, hostID: "office", catalog: catalog, orbiter: target)
        #expect(destination?.orbieConversationID == target.conversationID)
        #expect(RoomNavigation.notification(agentID: nil, hostID: "home", catalog: catalog, orbiter: target) == nil)
        #expect(RoomNavigation.notification(agentID: nil, hostID: "office", catalog: catalog, orbiter: .init(hostID: UUID(), botID: target.botID)) == nil)
        #expect(RoomNavigation.notification(agentID: nil, hostID: "office", catalog: ordinary, orbiter: target) == nil)
    }

    private func fixture(paneID: String = "%2", pairID: String = "office", session: String = "work", agentID: AgentID = .init(hostID: UUID(), paneID: UUID())) throws -> (AgentID, ViewerWorkspaceCatalog) {
        var pane = PaneState(paneId: paneID, sessionName: session)
        pane.tmuxWindowId = "@2"
        pane.workspaceIdentity = .init(serverID: "current", sessionID: UUID(), windowID: UUID(), paneID: agentID.paneID)
        let message = SessionStateMessage(pairId: pairID, paneStates: [paneID: pane], workspaceIdentity: .init(hostID: agentID.hostID, serverID: "current"))
        return try (agentID, #require(ViewerWorkspaceCatalog(state: message)))
    }

    @Test("The notified tab wins over the first, active and saved tab", arguments: [0, 1, 2])
    func targetTab(index: Int) throws {
        let paneID = "%\(index + 1)"
        let (agent, catalog) = try fixture(paneID: paneID)
        let route = try #require(RoomNavigation.notification(agentID: agent, hostID: "office", catalog: catalog))
        let candidates = (0..<3).map {
            WindowSelectionCandidate(windowId: "work:\($0)", paneId: "%\($0 + 1)", isActive: $0 == 0)
        }
        #expect(route.sessionName == "work" && route.hostId == "office")
        #expect(WindowSelectionReconciliation.resolve(
            selectedWindowId: "work:0", candidates: candidates,
            requestedPaneId: route.paneSelection?.paneID, createdPaneId: "%1", selectedPaneId: "%1"
        ) == .select(windowId: "work:\(index)", paneId: paneID))
    }

    @Test("A notification targets a non-active split pane in its owning tab")
    func splitPane() {
        #expect(WindowSelectionReconciliation.resolve(
            selectedWindowId: "work:0",
            candidates: [.init(windowId: "work:0", paneId: "%1", isActive: true, paneIDs: ["%1", "%9"])],
            requestedPaneId: "%9", selectedPaneId: "%1"
        ) == .select(windowId: "work:0", paneId: "%9"))
    }

    @Test("Reused raw IDs and other Hosts cannot redirect a notification")
    func hostIdentity() throws {
        let (agent, office) = try fixture(paneID: "%1")
        let (_, home) = try fixture(paneID: "%1", pairID: "home")
        #expect(RoomNavigation.notification(agentID: agent, hostID: "home", catalog: home) == nil)
        #expect(RoomNavigation.notification(agentID: agent, hostID: "home", catalog: office) == nil)
        let (_, replacement) = try fixture(paneID: "%1", agentID: .init(hostID: agent.hostID, paneID: UUID()))
        #expect(RoomNavigation.notification(agentID: agent, hostID: "office", catalog: replacement) == nil)
        #expect(RoomNavigation.notification(agentID: nil, hostID: "office", catalog: office) == nil)
        let (_, moved) = try fixture(paneID: "%42", session: "moved", agentID: agent)
        let route = try #require(RoomNavigation.notification(agentID: agent, hostID: "office", catalog: moved))
        #expect(route.sessionName == "moved" && route.paneSelection?.paneID == "%42")
    }

    @Test("Repeated taps recreate the destination so manual tab changes cannot suppress selection")
    func repeatedNotification() throws {
        let (agent, catalog) = try fixture()
        let first = try #require(RoomNavigation.notification(agentID: agent, hostID: "office", catalog: catalog))
        let next = try #require(RoomNavigation.notification(agentID: agent, hostID: "office", catalog: catalog))
        #expect(first.paneSelection?.paneID == next.paneSelection?.paneID)
        #expect(Set([first, next]).count == 2)
    }

    @Test("A late snapshot never substitutes the first tab, and selection is not pinned after opening")
    func lateSnapshot() throws {
        let (agent, catalog) = try fixture()
        #expect(RoomNavigation.notification(agentID: agent, hostID: "office", catalog: nil) == nil)
        let route = try #require(RoomNavigation.notification(agentID: agent, hostID: "office", catalog: catalog))
        let first = WindowSelectionCandidate(windowId: "work:0", paneId: "%1", isActive: true)
        let target = WindowSelectionCandidate(windowId: "work:1", paneId: "%2", isActive: false)
        var selection = InitialPaneSelection(paneID: route.paneSelection?.paneID)
        for candidates in [[], [first]] {
            #expect(selection.resolve(candidates: candidates) == .unchanged)
            #expect(selection.isPending)
        }
        #expect(selection.resolve(candidates: [first, target]) == .select(windowId: "work:1", paneId: "%2"))
        #expect(!selection.isPending)
        #expect(selection.resolve(candidates: [first, target]) == .unchanged)
    }

    @Test("Manual selection recovers from a vanished target and a late snapshot cannot steal it back")
    func manuallySelectAfterTargetDisappears() {
        let first = WindowSelectionCandidate(windowId: "work:0", paneId: "%1", isActive: true)
        let vanished = WindowSelectionCandidate(windowId: "work:1", paneId: "%2", isActive: false)
        let chosen = WindowSelectionCandidate(windowId: "work:2", paneId: "%3", isActive: false)
        var selection = InitialPaneSelection(paneID: "%2")
        #expect(selection.resolve(candidates: [first, chosen]) == .unchanged)
        #expect(selection.isPending)

        selection.cancel()
        #expect(!selection.isPending)
        for candidates in [[first, chosen], [first, vanished, chosen]] {
            #expect(selection.resolve(candidates: candidates) == .unchanged)
            #expect(WindowSelectionReconciliation.resolve(
                selectedWindowId: chosen.windowId, candidates: candidates,
                requestedPaneId: selection.paneID, selectedPaneId: chosen.paneId
            ) == .unchanged)
        }
    }

    @Test("Bell notification for an Agent claimed by a unified WorkspaceRoom routes into the Room and selects its pane")
    func bellNotificationClaimedByWorkspaceRoomRepro() throws {
        let hostID = UUID()
        let paneUUID = UUID()
        let agentID = AgentID(hostID: hostID, paneID: paneUUID)
        let (resolvedAgent, catalog) = try fixture(paneID: "%2", pairID: "office", session: "ctrlx", agentID: agentID)
        let room = WorkspaceRoom(
            id: UUID(),
            name: "ctrlx",
            members: [.init(hostID: hostID, paneID: paneUUID)]
        )
        let host = PairedHost(id: "office", hostName: "ZengJice Office PC", username: "user", partnerPublicKey: "k", partnerPublicKeyId: "kid")
        var pane = PaneState(paneId: "%2", sessionName: "ctrlx", tmuxWindowId: "@2")
        pane.workspaceIdentity = catalog.routes[paneUUID]?.identity
        pane.agentSession = .init(paneId: "%2", pluginID: "codex", state: .doneWorking(summary: nil))

        // 1. Bell directTarget selects the pending Agent item.
        let items = IOSPendingAttention.items(
            hosts: [host],
            paneStates: [.init(pairId: "office", paneId: "%2"): pane],
            catalogs: ["office": catalog]
        )
        let direct = try #require(IOSPendingAttention.directTarget(in: items, connectedHostIDs: ["office"]))
        #expect(direct.agentID == resolvedAgent)

        // 2. Notification resolution produces the Host route, and destination resolution
        //    routes the claimed Agent into its owning unified WorkspaceRoom.
        let destination = try #require(RoomNavigation.notification(agentID: direct.agentID, hostID: direct.id.pairId, catalog: catalog))
        let resolved = IOSWorkspaceNavigationDestination.resolve(
            destination,
            targetAgentID: direct.agentID,
            catalog: catalog,
            rooms: [room]
        )
        guard case let .workspaceRoom(roomNav) = resolved else {
            Issue.record("Expected unified WorkspaceRoom destination for claimed Agent, got \(resolved)")
            return
        }
        #expect(roomNav.roomID == room.id)
        #expect(roomNav.initialSelectedAgentID == agentID)
        #expect(roomNav.selectionNonce != nil)

        // 3. Repeated taps to the same Room + Agent produce distinct identities so SwiftUI
        //    reselects the target Agent even after manual tab switching inside the Room.
        let repeated = IOSWorkspaceNavigationDestination.resolve(
            destination,
            targetAgentID: direct.agentID,
            catalog: catalog,
            rooms: [room]
        )
        guard case let .workspaceRoom(secondRoomNav) = repeated else {
            Issue.record("Expected unified WorkspaceRoom destination on repeated tap")
            return
        }
        #expect(secondRoomNav.roomID == room.id)
        #expect(secondRoomNav.initialSelectedAgentID == agentID)
        #expect(Set([roomNav, secondRoomNav]).count == 2)

        // 4. Inside IOSWorkspaceRoomView, WindowLayoutView receives scopedPaneID == "%2",
        //    bypassing claimed-pane exclusion so the target pane is selected instead of Folder Notes.
        let allWindows = TmuxWindow.groupPanes([pane])
        let unscopedWindows = allWindows.compactMap { $0.excludingClaimedPanes(hostID: hostID, claimedAgentIDs: [agentID]) }
        #expect(unscopedWindows.isEmpty)
        let scopedWindows = allWindows.compactMap { $0.scopedToPane(paneID: "%2") }
        let candidates = scopedWindows.map {
            WindowSelectionCandidate(windowId: $0.id, paneId: $0.panes.first?.paneId, isActive: $0.isWindowActive, paneIDs: $0.panes.map(\.paneId))
        }
        var selection = InitialPaneSelection(paneID: destination.paneSelection?.paneID)
        let outcome = selection.resolve(candidates: candidates)
        #expect(outcome == .select(windowId: allWindows[0].id, paneId: "%2"))
        #expect(!selection.isPending)
    }

    @Test("Unassigned Folder notifications stay on Folder navigation, while Workflow and Orbie jumps follow Room ownership")
    func workspaceRoomRoutingPreservesUnassignedFoldersAndCoversSiblings() throws {
        let hostID = UUID()
        let claimedPaneUUID = UUID()
        let unclaimedPaneUUID = UUID()
        let claimedAgent = AgentID(hostID: hostID, paneID: claimedPaneUUID)
        let unclaimedAgent = AgentID(hostID: hostID, paneID: unclaimedPaneUUID)
        let room = WorkspaceRoom(
            id: UUID(),
            name: "ctrlx",
            members: [.init(hostID: hostID, paneID: claimedPaneUUID)]
        )

        var claimedPane = PaneState(paneId: "%2", sessionName: "ctrlx", tmuxWindowId: "@2")
        claimedPane.workspaceIdentity = .init(serverID: "current", sessionID: UUID(), windowID: UUID(), paneID: claimedPaneUUID)
        var unclaimedPane = PaneState(paneId: "%3", sessionName: "ops", tmuxWindowId: "@3")
        unclaimedPane.workspaceIdentity = .init(serverID: "current", sessionID: UUID(), windowID: UUID(), paneID: unclaimedPaneUUID)
        let catalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: ["%2": claimedPane, "%3": unclaimedPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "current")
        )))

        // Working path: unassigned Folder Agent keeps physical RoomNavigation.
        let folderNav = try #require(RoomNavigation.notification(agentID: unclaimedAgent, hostID: "office", catalog: catalog))
        let folderResolved = IOSWorkspaceNavigationDestination.resolve(
            folderNav,
            targetAgentID: unclaimedAgent,
            catalog: catalog,
            rooms: [room]
        )
        guard case let .folder(resolvedFolder) = folderResolved else {
            Issue.record("Expected unassigned Folder Agent to stay on Folder navigation, got \(folderResolved)")
            return
        }
        #expect(resolvedFolder.sessionName == folderNav.sessionName)
        #expect(resolvedFolder.hostId == folderNav.hostId)
        #expect(resolvedFolder.paneSelection?.paneID == "%3")
        #expect(resolvedFolder.targetAgentID == unclaimedAgent)

        // Sibling: Workflow / Orbie jump carrying durable targetAgentID routes claimed Agent into Room.
        let orbieAgentNav = RoomNavigation(
            sessionName: "ctrlx",
            hostId: "office",
            reference: catalog.reference(paneID: "%2")?.sessionReference,
            paneSelection: .init(paneID: "%2"),
            targetAgentID: claimedAgent
        )
        let siblingResolved = IOSWorkspaceNavigationDestination.resolve(
            orbieAgentNav,
            catalog: catalog,
            rooms: [room]
        )
        guard case let .workspaceRoom(siblingRoomNav) = siblingResolved else {
            Issue.record("Expected Agent-targeted jump for claimed Agent to open unified Room")
            return
        }
        #expect(siblingRoomNav.roomID == room.id)
        #expect(siblingRoomNav.initialSelectedAgentID == claimedAgent)

        // Preserved: Orbie showFiles (restoresSelection == true, no targetAgentID, session-only ref) stays on Folder.
        let filesNav = RoomNavigation(
            sessionName: "ctrlx",
            hostId: "office",
            reference: catalog.reference(paneID: "%2")?.sessionReference,
            restoresSelection: true
        )
        #expect(IOSWorkspaceNavigationDestination.resolve(filesNav, catalog: catalog, rooms: [room]) == .folder(filesNav))

        // Guard: cross-account Host disallowed by active Room source stays on Folder.
        let disallowed = IOSWorkspaceNavigationDestination.resolve(
            orbieAgentNav,
            targetAgentID: claimedAgent,
            catalog: catalog,
            rooms: [room],
            allowsWorkspaceRoom: false
        )
        guard case let .folder(disallowedFolder) = disallowed else {
            Issue.record("Expected cross-account Host to remain on Folder navigation, got \(disallowed)")
            return
        }
        #expect(disallowedFolder.sessionName == "ctrlx" && disallowedFolder.paneSelection?.paneID == "%2")
    }

    @Test("Delayed Workflow and Orbie navigation rejects a recycled tmux pane number belonging to another Agent")
    func delayedWorkflowAndOrbieNavigationRejectsRecycledPaneNumber() throws {
        let hostID = UUID()
        let agentAPaneUUID = UUID()
        let agentBPaneUUID = UUID()
        let agentA = AgentID(hostID: hostID, paneID: agentAPaneUUID)

        let identityA = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: agentAPaneUUID)
        var paneA = PaneState(paneId: "%2", sessionName: "ctrlx", tmuxWindowId: "@2")
        paneA.workspaceIdentity = identityA
        let initialCatalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: ["%2": paneA],
            workspaceIdentity: .init(hostID: hostID, serverID: "s1")
        )))

        // Build delayed destinations for Agent A before sheet dismissal.
        let workflowInstance = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 100,
            processRuntimeID: "100:a",
            workspacePane: identityA,
            paneID: "%2",
            conversationID: "conv-a",
            displayName: "ctrlx · Dev",
            workingDirectory: "/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let workflowNav = try #require(RoomNavigation.workflow(instance: workflowInstance, hostID: "office", catalog: initialCatalog))
        #expect(workflowNav.targetAgentID == agentA)
        let orbieNav = RoomNavigation(
            sessionName: "ctrlx",
            hostId: "office",
            reference: initialCatalog.reference(paneID: "%2")?.sessionReference,
            paneSelection: .init(paneID: "%2"),
            targetAgentID: agentA
        )

        // Before dismissal finishes, Host reconnects and assigns "%2" to a different Agent B in Room B.
        let identityB = WorkspacePaneIdentity(serverID: "s2", sessionID: UUID(), windowID: UUID(), paneID: agentBPaneUUID)
        var paneB = PaneState(paneId: "%2", sessionName: "ctrlx", tmuxWindowId: "@2")
        paneB.workspaceIdentity = identityB
        let recycledCatalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: ["%2": paneB],
            workspaceIdentity: .init(hostID: hostID, serverID: "s2")
        )))
        let roomB = WorkspaceRoom(id: UUID(), name: "other-room", members: [.init(hostID: hostID, paneID: agentBPaneUUID)])

        for delayed in [workflowNav, orbieNav] {
            let resolved = IOSWorkspaceNavigationDestination.resolve(
                delayed,
                catalog: recycledCatalog,
                rooms: [roomB]
            )
            guard case let .unavailable(message) = resolved else {
                Issue.record("Recycled %2 belonging to Agent B must be rejected, got \(resolved)")
                return
            }
            #expect(message == NotificationNavigation.Issue.targetUnavailable.message)
        }

        // If Agent A itself survived and moved to "%9" in another session, re-validation follows Agent A cleanly.
        var movedPaneA = PaneState(paneId: "%9", sessionName: "moved", tmuxWindowId: "@9")
        movedPaneA.workspaceIdentity = identityA
        let movedCatalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: ["%9": movedPaneA],
            workspaceIdentity: .init(hostID: hostID, serverID: "s1")
        )))
        let roomA = WorkspaceRoom(id: UUID(), name: "ctrlx", members: [.init(hostID: hostID, paneID: agentAPaneUUID)])
        let movedInRoom = IOSWorkspaceNavigationDestination.resolve(workflowNav, catalog: movedCatalog, rooms: [roomA])
        guard case let .workspaceRoom(roomNavA) = movedInRoom else {
            Issue.record("Expected surviving Agent A in Room A to open Room A, got \(movedInRoom)")
            return
        }
        #expect(roomNavA.roomID == roomA.id && roomNavA.initialSelectedAgentID == agentA)

        let movedUnclaimed = IOSWorkspaceNavigationDestination.resolve(workflowNav, catalog: movedCatalog, rooms: [])
        guard case let .folder(folderNavA) = movedUnclaimed else {
            Issue.record("Expected surviving unclaimed Agent A to open updated Folder, got \(movedUnclaimed)")
            return
        }
        #expect(folderNavA.sessionName == "moved" && folderNavA.paneSelection?.paneID == "%9")
    }

    @Test("Handoff return and archived Agent launch route Room-claimed Agents into their Room while keeping unclaimed returns in place")
    func handoffReturnAndArchivedAgentLaunchPreserveRoomRoutingWithDurableAgentID() throws {
        let hostID = UUID()
        let sessionID = UUID()
        let otherSessionID = UUID()
        let claimedPaneUUID = UUID()
        let unclaimedPaneUUID = UUID()
        let otherClaimedPaneUUID = UUID()
        let claimedAgent = AgentID(hostID: hostID, paneID: claimedPaneUUID)
        let unclaimedAgent = AgentID(hostID: hostID, paneID: unclaimedPaneUUID)
        let otherClaimedAgent = AgentID(hostID: hostID, paneID: otherClaimedPaneUUID)
        let room = WorkspaceRoom(
            id: UUID(),
            name: "ctrlx",
            members: [
                .init(hostID: hostID, paneID: claimedPaneUUID),
                .init(hostID: hostID, paneID: otherClaimedPaneUUID),
            ]
        )

        var claimedPane = PaneState(paneId: "%2", sessionName: "ctrlx", tmuxWindowId: "@2")
        claimedPane.workspaceIdentity = .init(serverID: "s1", sessionID: sessionID, windowID: UUID(), paneID: claimedPaneUUID)
        var unclaimedPane = PaneState(paneId: "%3", sessionName: "ctrlx", tmuxWindowId: "@3")
        unclaimedPane.workspaceIdentity = .init(serverID: "s1", sessionID: sessionID, windowID: UUID(), paneID: unclaimedPaneUUID)
        var otherClaimedPane = PaneState(paneId: "%4", sessionName: "other", tmuxWindowId: "@4")
        otherClaimedPane.workspaceIdentity = .init(serverID: "s1", sessionID: otherSessionID, windowID: UUID(), paneID: otherClaimedPaneUUID)

        let catalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: ["%2": claimedPane, "%3": unclaimedPane, "%4": otherClaimedPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "s1")
        )))
        let allPanes = [claimedPane, unclaimedPane, otherClaimedPane]

        // 1. Same physical session Handoff return to a Room-claimed Agent leaves the fallback Folder
        //    and routes into the owning Room via durable targetAgentID.
        #expect(!WorkspaceRoomHandoffReturnTarget.shouldStayInFallbackSession(
            scopedPaneID: nil,
            currentSessionName: "ctrlx",
            actualSessionName: "ctrlx",
            targetAgentID: claimedAgent,
            rooms: [room]
        ))
        let handoffReturnNav = RoomNavigation(
            sessionName: "ctrlx",
            hostId: "office",
            reference: catalog.reference(sessionName: "ctrlx"),
            paneSelection: .init(paneID: "%2"),
            targetAgentID: claimedAgent
        )
        let handoffResolved = IOSWorkspaceNavigationDestination.resolve(
            handoffReturnNav,
            catalog: catalog,
            rooms: [room]
        )
        guard case let .workspaceRoom(handoffRoomNav) = handoffResolved else {
            Issue.record("Expected Handoff return to Room-claimed Agent to open Room, got \(handoffResolved)")
            return
        }
        #expect(handoffRoomNav.roomID == room.id && handoffRoomNav.initialSelectedAgentID == claimedAgent)

        // 2. Preserved path: same physical session Handoff return to an unclaimed Agent stays in place.
        #expect(WorkspaceRoomHandoffReturnTarget.shouldStayInFallbackSession(
            scopedPaneID: nil,
            currentSessionName: "ctrlx",
            actualSessionName: "ctrlx",
            targetAgentID: unclaimedAgent,
            rooms: [room]
        ))

        // 3. Sibling: cross-Folder already-running archived Agent launch attaches verified targetAgentID
        //    and resolves into its owning Room.
        let crossFolderArchived = RoomNavigation.archivedAgentLaunch(
            result: ArchivedAgentLaunchResult(
                roomID: otherSessionID,
                roomName: "other",
                windowID: "@4",
                paneID: "%4",
                alreadyRunning: true
            ),
            hostID: "office",
            catalog: catalog,
            panes: allPanes
        )
        #expect(crossFolderArchived.targetAgentID == otherClaimedAgent)
        guard
            case let .workspaceRoom(archivedRoomNav) = IOSWorkspaceNavigationDestination.resolve(
                crossFolderArchived,
                catalog: catalog,
                rooms: [room]
            ) else {
            Issue.record("Expected cross-Folder archived Agent launch for Room member to open Room")
            return
        }
        #expect(archivedRoomNav.roomID == room.id && archivedRoomNav.initialSelectedAgentID == otherClaimedAgent)

        // 3b. Delayed snapshot for cross-Folder archived Agent "%4": receipt arrives before "%4"
        //     is in the snapshot (targetAgentID == nil), then the snapshot populates "%4".
        //     Both ordinary Folder entry (`IOSWorkspaceNavigationDestination.resolve`) and
        //     post-mount deferred redirect (`resolvedTargetAgentID` + `DeferredRoomRedirectPolicy`)
        //     identify `otherClaimedAgent` and route into the owning Room.
        let preSnapshotCatalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: ["%2": claimedPane, "%3": unclaimedPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "s1")
        )))
        let delayedCrossFolderArchived = RoomNavigation.archivedAgentLaunch(
            result: ArchivedAgentLaunchResult(
                roomID: otherSessionID,
                roomName: "other",
                windowID: "@4",
                paneID: "%4",
                alreadyRunning: true
            ),
            hostID: "office",
            catalog: preSnapshotCatalog,
            panes: [claimedPane, unclaimedPane]
        )
        #expect(delayedCrossFolderArchived.targetAgentID == nil)
        #expect(delayedCrossFolderArchived.reference == nil)
        #expect(delayedCrossFolderArchived.expectedSessionID == otherSessionID)
        // Snapshot arrives before sheet dismissal -> ordinary Folder entry resolves straight into Room.
        guard
            case let .workspaceRoom(delayedArchivedRoomNav) = IOSWorkspaceNavigationDestination.resolve(
                delayedCrossFolderArchived,
                catalog: catalog,
                rooms: [room]
            ) else {
            Issue.record("Expected delayed snapshot for cross-Folder Room member %4 to resolve into Room")
            return
        }
        #expect(delayedArchivedRoomNav.roomID == room.id && delayedArchivedRoomNav.initialSelectedAgentID == otherClaimedAgent)
        // Same session name "other" and pane "%4" with a DIFFERENT session UUID must be rejected
        // even though initial `reference` was nil when the receipt arrived before the snapshot.
        let wrongOtherSessionID = UUID()
        var wrongUUIDOtherPane = PaneState(paneId: "%4", sessionName: "other", tmuxWindowId: "@4")
        wrongUUIDOtherPane.workspaceIdentity = .init(
            serverID: "s1",
            sessionID: wrongOtherSessionID,
            windowID: UUID(),
            paneID: otherClaimedPaneUUID
        )
        let wrongUUIDOtherCatalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: ["%2": claimedPane, "%3": unclaimedPane, "%4": wrongUUIDOtherPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "s1")
        )))
        let wrongUUIDOtherPanes = [claimedPane, unclaimedPane, wrongUUIDOtherPane]
        #expect(IOSWorkspaceNavigationDestination.resolve(
            delayedCrossFolderArchived,
            catalog: wrongUUIDOtherCatalog,
            rooms: [room]
        ) == .unavailable(NotificationNavigation.Issue.targetUnavailable.message))
        #expect(IOSWorkspaceRoomReturnDestination.resolve(
            currentRoomID: room.id,
            target: delayedCrossFolderArchived,
            catalog: wrongUUIDOtherCatalog,
            panes: wrongUUIDOtherPanes,
            rooms: [room]
        ) == .unavailable(NotificationNavigation.Issue.targetUnavailable.message))
        #expect(IOSWorkspaceNavigationDestination.resolvedTargetAgentID(
            for: delayedCrossFolderArchived,
            catalog: wrongUUIDOtherCatalog,
            panes: wrongUUIDOtherPanes
        ) == nil)
        // Post-mount two-stage snapshot check: while waiting for "other", neither the initial
        // missing-session catalog nor a later wrong-UUID "other" catalog can mount a workspace,
        // bind `observedReference`, or select an unclaimed wrong-session "%4".
        #expect(delayedCrossFolderArchived.observedWorkspaceReference(in: preSnapshotCatalog) == nil)
        #expect(delayedCrossFolderArchived.resolvedMountedSessionName(reference: nil, catalog: preSnapshotCatalog) == nil)
        #expect(delayedCrossFolderArchived.observedWorkspaceReference(in: wrongUUIDOtherCatalog) == nil)
        #expect(delayedCrossFolderArchived.resolvedMountedSessionName(reference: nil, catalog: wrongUUIDOtherCatalog) == nil)
        // Once the catalog with the matching `otherSessionID` arrives, observedReference binds to
        // `otherSessionID` and the verified session name resolves cleanly (allowing unclaimed
        // targets to mount/select and claimed targets to trigger deferred Room redirect).
        let verifiedObservedRef = delayedCrossFolderArchived.observedWorkspaceReference(in: catalog)
        #expect(verifiedObservedRef?.sessionID == otherSessionID)
        #expect(delayedCrossFolderArchived.resolvedMountedSessionName(reference: verifiedObservedRef, catalog: catalog) == "other")
        // Preserved: ordinary Folder navigation (`expectedSessionID == nil`) still resolves by name.
        let plainFolderNav = RoomNavigation(sessionName: "ctrlx", hostId: "office")
        #expect(plainFolderNav.observedWorkspaceReference(in: catalog)?.sessionID == sessionID)
        #expect(plainFolderNav.resolvedMountedSessionName(reference: nil, catalog: nil) == "ctrlx")
        // Snapshot arrives after Folder mounts -> deferred redirect resolves targetAgentID once catalog has %4.
        #expect(IOSWorkspaceNavigationDestination.resolvedTargetAgentID(
            for: delayedCrossFolderArchived,
            catalog: preSnapshotCatalog,
            panes: [claimedPane, unclaimedPane]
        ) == nil)
        let lateResolvedAgentID = IOSWorkspaceNavigationDestination.resolvedTargetAgentID(
            for: delayedCrossFolderArchived,
            catalog: catalog,
            panes: allPanes
        )
        #expect(lateResolvedAgentID == otherClaimedAgent)
        let delayedSelection = InitialPaneSelection(paneID: delayedCrossFolderArchived.paneSelection?.paneID)
        #expect(DeferredRoomRedirectPolicy.shouldRedirect(
            scopedPaneID: nil,
            allowsDeferredRedirect: delayedSelection.allowsDeferredRoomRedirect,
            targetAgentID: lateResolvedAgentID,
            allowsWorkspaceRoom: true,
            ownsTargetInRoom: true,
            targetIsLiveInCatalog: true
        ))

        // 3c. Same-Folder delayed snapshot for Room-claimed "%2" while viewing unassigned "%3":
        //     initially waiting before "%2" arrives, then promotes into Room navigation once "%2"
        //     appears in unfiltered windows (even though Folder's visibleWindows excludes "%2").
        let onlyUnclaimedWindows = TmuxWindow.groupPanes([unclaimedPane])
        let fullCtrlxUnfiltered = TmuxWindow.groupPanes([claimedPane, unclaimedPane])
        let fullCtrlxVisible = fullCtrlxUnfiltered.compactMap {
            $0.excludingClaimedPanes(hostID: hostID, claimedAgentIDs: [claimedAgent])
        }
        #expect(fullCtrlxVisible.count == 1 && fullCtrlxVisible[0].panes.map(\.paneId) == ["%3"])
        let pendingSameFolderClaimed = PendingArchivedLaunchTarget(
            hostID: "office",
            roomID: sessionID,
            roomName: "ctrlx",
            windowID: "@2",
            paneID: "%2",
            hostConnectionEpoch: UUID()
        )
        #expect(PendingArchivedLaunchResolution.resolve(
            target: pendingSameFolderClaimed,
            hostID: "office",
            visibleWindows: onlyUnclaimedWindows,
            unfilteredWindows: onlyUnclaimedWindows,
            catalog: preSnapshotCatalog,
            panes: [unclaimedPane],
            scopedPaneID: nil,
            allowsWorkspaceRoom: true,
            rooms: [room]
        ) == .waiting)
        let delayedSameFolderOutcome = PendingArchivedLaunchResolution.resolve(
            target: pendingSameFolderClaimed,
            hostID: "office",
            visibleWindows: fullCtrlxVisible,
            unfilteredWindows: fullCtrlxUnfiltered,
            catalog: catalog,
            panes: allPanes,
            scopedPaneID: nil,
            allowsWorkspaceRoom: true,
            rooms: [room]
        )
        guard case let .openRoomNavigation(promotedNav) = delayedSameFolderOutcome else {
            Issue.record("Expected same-Folder delayed Room-claimed %2 to promote to Room navigation, got \(delayedSameFolderOutcome)")
            return
        }
        #expect(promotedNav.targetAgentID == claimedAgent && promotedNav.expectedSessionID == sessionID)
        guard
            case let .workspaceRoom(promotedRoomNav) = IOSWorkspaceNavigationDestination.resolve(
                promotedNav,
                catalog: catalog,
                rooms: [room]
            ) else {
            Issue.record("Expected promoted same-Folder navigation to open owning Room")
            return
        }
        #expect(promotedRoomNav.roomID == room.id && promotedRoomNav.initialSelectedAgentID == claimedAgent)
        // Preserved: same-Folder unclaimed "%3" still selects in place when its snapshot arrives.
        let pendingSameFolderUnclaimed = PendingArchivedLaunchTarget(
            hostID: "office",
            roomID: sessionID,
            roomName: "ctrlx",
            windowID: "@3",
            paneID: "%3",
            hostConnectionEpoch: UUID()
        )
        #expect(PendingArchivedLaunchResolution.resolve(
            target: pendingSameFolderUnclaimed,
            hostID: "office",
            visibleWindows: fullCtrlxVisible,
            unfilteredWindows: fullCtrlxUnfiltered,
            catalog: catalog,
            panes: allPanes,
            scopedPaneID: nil,
            allowsWorkspaceRoom: true,
            rooms: [room]
        ) == .selectInPlace(windowID: fullCtrlxVisible[0].id, paneID: "%3"))
        // Guard: same-name "ctrlx" with a different session UUID does not match delayed wait.
        let wrongCtrlxTarget = PendingArchivedLaunchTarget(
            hostID: "office",
            roomID: UUID(),
            roomName: "ctrlx",
            windowID: "@2",
            paneID: "%2",
            hostConnectionEpoch: UUID()
        )
        #expect(PendingArchivedLaunchResolution.resolve(
            target: wrongCtrlxTarget,
            hostID: "office",
            visibleWindows: fullCtrlxVisible,
            unfilteredWindows: fullCtrlxUnfiltered,
            catalog: catalog,
            panes: allPanes,
            scopedPaneID: nil,
            allowsWorkspaceRoom: true,
            rooms: [room]
        ) == .waiting)

        // 4. Newly resumed archived Agent not yet in catalog keeps targetAgentID nil and opens Folder cleanly.
        let freshArchived = RoomNavigation.archivedAgentLaunch(
            result: ArchivedAgentLaunchResult(
                roomID: otherSessionID,
                roomName: "other",
                windowID: "@99",
                paneID: "%99",
                alreadyRunning: false
            ),
            hostID: "office",
            catalog: catalog,
            panes: allPanes
        )
        #expect(freshArchived.targetAgentID == nil)
        guard
            case let .folder(freshFolderNav) = IOSWorkspaceNavigationDestination.resolve(
                freshArchived,
                catalog: catalog,
                rooms: [room]
            ) else {
            Issue.record("Expected newly resumed archived Agent to open Folder cleanly")
            return
        }
        #expect(freshFolderNav.sessionName == "other" && freshFolderNav.paneSelection?.paneID == "%99")

        // 5. Mismatched roomID never attaches another session's pane UUID even if raw "%2" collides,
        //    and BOTH Room return navigation and Folder destination resolution reject the cross-session
        //    "%2" collision instead of selecting the wrong member in "ctrlx".
        let mismatchedResult = ArchivedAgentLaunchResult(
            roomID: otherSessionID,
            roomName: "other",
            windowID: "@2",
            paneID: "%2",
            alreadyRunning: true
        )
        let mismatchedArchived = RoomNavigation.archivedAgentLaunch(
            result: mismatchedResult,
            hostID: "office",
            catalog: catalog,
            panes: allPanes
        )
        #expect(mismatchedArchived.targetAgentID == nil)
        #expect(RoomNavigation.shouldRouteArchivedLaunchViaNavigation(
            result: mismatchedResult,
            navigation: mismatchedArchived,
            currentSessionName: "other",
            currentSessionID: otherSessionID,
            scopedPaneID: "%4",
            scopedAgentID: otherClaimedAgent,
            allowsWorkspaceRoom: true,
            rooms: [room]
        ))
        #expect(IOSWorkspaceRoomReturnDestination.resolve(
            currentRoomID: room.id,
            target: mismatchedArchived,
            catalog: catalog,
            panes: allPanes,
            rooms: [room],
            allowsWorkspaceRoom: true
        ) == .unavailable(NotificationNavigation.Issue.targetUnavailable.message))
        #expect(IOSWorkspaceNavigationDestination.resolve(
            mismatchedArchived,
            catalog: catalog,
            rooms: [room],
            allowsWorkspaceRoom: true
        ) == .unavailable(NotificationNavigation.Issue.targetUnavailable.message))
        // Preserved: newly resumed archived Agent "%99" not yet in catalog still opens fallback Folder.
        guard
            case let .openFallbackFolder(freshReturnFolder) = IOSWorkspaceRoomReturnDestination.resolve(
                currentRoomID: room.id,
                target: freshArchived,
                catalog: catalog,
                panes: allPanes,
                rooms: [room],
                allowsWorkspaceRoom: true
            ) else {
            Issue.record("Expected newly resumed archived Agent not yet in catalog to open fallback Folder")
            return
        }
        #expect(freshReturnFolder.sessionName == "other" && freshReturnFolder.paneSelection?.paneID == "%99")

        // 6. Inside a pane-scoped unified Room (viewing Agent A in physical session "ctrlx"),
        //    launching another Agent in the SAME physical session routes through Room return
        //    navigation (same-Room member switch, cross-Room switch, or fallback Folder), while
        //    re-launching Agent A itself or an unclaimed Agent inside a plain Folder stays in place.
        let sameSessionMemberBUUID = UUID()
        let sameSessionOtherRoomCUUID = UUID()
        let memberBAgent = AgentID(hostID: hostID, paneID: sameSessionMemberBUUID)
        let otherRoomCAgent = AgentID(hostID: hostID, paneID: sameSessionOtherRoomCUUID)
        let roomA = WorkspaceRoom(
            id: UUID(),
            name: "ctrlx",
            members: [
                .init(hostID: hostID, paneID: claimedPaneUUID),
                .init(hostID: hostID, paneID: sameSessionMemberBUUID),
            ]
        )
        let roomC = WorkspaceRoom(
            id: UUID(),
            name: "review",
            members: [.init(hostID: hostID, paneID: sameSessionOtherRoomCUUID)]
        )
        var memberBPane = PaneState(paneId: "%5", sessionName: "ctrlx", tmuxWindowId: "@5")
        memberBPane.workspaceIdentity = .init(serverID: "s1", sessionID: sessionID, windowID: UUID(), paneID: sameSessionMemberBUUID)
        var otherRoomCPane = PaneState(paneId: "%6", sessionName: "ctrlx", tmuxWindowId: "@6")
        otherRoomCPane.workspaceIdentity = .init(serverID: "s1", sessionID: sessionID, windowID: UUID(), paneID: sameSessionOtherRoomCUUID)
        let scopedCatalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: [
                "%2": claimedPane,
                "%3": unclaimedPane,
                "%5": memberBPane,
                "%6": otherRoomCPane,
            ],
            workspaceIdentity: .init(hostID: hostID, serverID: "s1")
        )))
        let scopedPanes = [claimedPane, unclaimedPane, memberBPane, otherRoomCPane]

        // 6a. Same-Room member B inside same physical session -> routes via navigation and selects B in roomA.
        let launchBResult = ArchivedAgentLaunchResult(
            roomID: sessionID, roomName: "ctrlx", windowID: "@5", paneID: "%5", alreadyRunning: true
        )
        let launchBNav = RoomNavigation.archivedAgentLaunch(
            result: launchBResult, hostID: "office", catalog: scopedCatalog, panes: scopedPanes
        )
        #expect(launchBNav.targetAgentID == memberBAgent)
        #expect(RoomNavigation.shouldRouteArchivedLaunchViaNavigation(
            result: launchBResult,
            navigation: launchBNav,
            currentSessionName: "ctrlx",
            currentSessionID: sessionID,
            scopedPaneID: "%2",
            scopedAgentID: claimedAgent,
            allowsWorkspaceRoom: true,
            rooms: [roomA, roomC]
        ))
        #expect(IOSWorkspaceRoomReturnDestination.resolve(
            currentRoomID: roomA.id,
            target: launchBNav,
            catalog: scopedCatalog,
            panes: scopedPanes,
            rooms: [roomA, roomC],
            allowsWorkspaceRoom: true
        ) == .selectMemberInCurrentRoom(memberBAgent))

        // 6b. Cross-Room member C inside same physical session -> routes via navigation and opens roomC.
        let launchCResult = ArchivedAgentLaunchResult(
            roomID: sessionID, roomName: "ctrlx", windowID: "@6", paneID: "%6", alreadyRunning: true
        )
        let launchCNav = RoomNavigation.archivedAgentLaunch(
            result: launchCResult, hostID: "office", catalog: scopedCatalog, panes: scopedPanes
        )
        #expect(launchCNav.targetAgentID == otherRoomCAgent)
        #expect(RoomNavigation.shouldRouteArchivedLaunchViaNavigation(
            result: launchCResult,
            navigation: launchCNav,
            currentSessionName: "ctrlx",
            currentSessionID: sessionID,
            scopedPaneID: "%2",
            scopedAgentID: claimedAgent,
            allowsWorkspaceRoom: true,
            rooms: [roomA, roomC]
        ))
        guard
            case let .openWorkspaceRoom(crossRoomReturnNav) = IOSWorkspaceRoomReturnDestination.resolve(
                currentRoomID: roomA.id,
                target: launchCNav,
                catalog: scopedCatalog,
                panes: scopedPanes,
                rooms: [roomA, roomC],
                allowsWorkspaceRoom: true
            ) else {
            Issue.record("Expected cross-Room archived Agent launch to open roomC")
            return
        }
        #expect(crossRoomReturnNav.roomID == roomC.id && crossRoomReturnNav.initialSelectedAgentID == otherRoomCAgent)

        // 6c. Unclaimed Agent in same physical session launched from scoped Room -> routes to fallback Folder,
        //     and if that unclaimed Agent migrated to another Folder before sheet dismissal, uses the latest route.
        let launchUnclaimedResult = ArchivedAgentLaunchResult(
            roomID: sessionID, roomName: "ctrlx", windowID: "@3", paneID: "%3", alreadyRunning: true
        )
        let launchUnclaimedNav = RoomNavigation.archivedAgentLaunch(
            result: launchUnclaimedResult, hostID: "office", catalog: scopedCatalog, panes: scopedPanes
        )
        #expect(RoomNavigation.shouldRouteArchivedLaunchViaNavigation(
            result: launchUnclaimedResult,
            navigation: launchUnclaimedNav,
            currentSessionName: "ctrlx",
            currentSessionID: sessionID,
            scopedPaneID: "%2",
            scopedAgentID: claimedAgent,
            allowsWorkspaceRoom: true,
            rooms: [roomA, roomC]
        ))
        let migratedSessionID = UUID()
        var migratedUnclaimedPane = PaneState(paneId: "%19", sessionName: "moved-folder", tmuxWindowId: "@19")
        migratedUnclaimedPane.workspaceIdentity = .init(
            serverID: "s1",
            sessionID: migratedSessionID,
            windowID: UUID(),
            paneID: unclaimedPaneUUID
        )
        let migratedCatalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office",
            paneStates: [
                "%2": claimedPane,
                "%19": migratedUnclaimedPane,
                "%5": memberBPane,
                "%6": otherRoomCPane,
            ],
            workspaceIdentity: .init(hostID: hostID, serverID: "s1")
        )))
        let migratedPanes = [claimedPane, migratedUnclaimedPane, memberBPane, otherRoomCPane]
        guard
            case let .openFallbackFolder(migratedFolderNav) = IOSWorkspaceRoomReturnDestination.resolve(
                currentRoomID: roomA.id,
                target: launchUnclaimedNav,
                catalog: migratedCatalog,
                panes: migratedPanes,
                rooms: [roomA, roomC],
                allowsWorkspaceRoom: true
            ) else {
            Issue.record("Expected migrated unclaimed Agent return to open updated fallback Folder")
            return
        }
        #expect(migratedFolderNav.sessionName == "moved-folder")
        #expect(migratedFolderNav.reference?.sessionID == migratedSessionID)
        #expect(migratedFolderNav.paneSelection?.paneID == "%19")
        #expect(migratedFolderNav.targetAgentID == unclaimedAgent)

        // 6d. Preserved paths: re-launching current scoped Agent A itself stays in place,
        //     and launching an unclaimed Agent inside a plain Folder (scopedPaneID == nil) stays in place.
        let launchAResult = ArchivedAgentLaunchResult(
            roomID: sessionID, roomName: "ctrlx", windowID: "@2", paneID: "%2", alreadyRunning: true
        )
        let launchANav = RoomNavigation.archivedAgentLaunch(
            result: launchAResult, hostID: "office", catalog: scopedCatalog, panes: scopedPanes
        )
        #expect(!RoomNavigation.shouldRouteArchivedLaunchViaNavigation(
            result: launchAResult,
            navigation: launchANav,
            currentSessionName: "ctrlx",
            currentSessionID: sessionID,
            scopedPaneID: "%2",
            scopedAgentID: claimedAgent,
            allowsWorkspaceRoom: true,
            rooms: [roomA, roomC]
        ))
        #expect(!RoomNavigation.shouldRouteArchivedLaunchViaNavigation(
            result: launchUnclaimedResult,
            navigation: launchUnclaimedNav,
            currentSessionName: "ctrlx",
            currentSessionID: sessionID,
            scopedPaneID: nil,
            scopedAgentID: nil,
            allowsWorkspaceRoom: true,
            rooms: [roomA, roomC]
        ))
    }
}
