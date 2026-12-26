import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

@Suite("iOS Dashboard status")
struct IOSDashboardStatusTests {
    @Test("Viewing a chat reply removes its session and global attention entries together")
    @MainActor
    func viewedChatClearsAllAttentionSurfaces() {
        let store = RoomStore()
        let completion = PluginWorkflowTurn(nativeTurnID: "turn", transcriptPath: "/tmp/conversation.jsonl")
        let instance = AgentWorkflowInstance(
            hostID: UUID(),
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "runtime",
            workspacePane: .init(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "conversation",
            displayName: "Orbie",
            workingDirectory: "/tmp",
            capabilities: nil,
            readiness: .ready
        )
        let read = PaneState(
            paneId: "%1",
            sessionName: "Orbie",
            agentSession: .init(paneId: "%1", pluginID: "codex", state: .doneWorking(summary: "Finished"), completionTurn: completion),
            claudeSessionID: "conversation",
            workspaceIdentity: instance.workspacePane
        )
        let other = PaneState(paneId: "%2", sessionName: "Orbie", agentSession: .init(paneId: "%2", state: .doneWorking(summary: "Other Orbiter")))
        store.handleStateUpdate(.init(pairId: "office", paneStates: ["%1": read, "%2": other]))
        let hosts = [pairedHost("office")]
        #expect(IOSPendingAttention.items(hosts: hosts, paneStates: store.paneStates, catalogs: [:]).count == 2)
        #expect(store.markRoomHandled(paneId: "%1", hostId: "office", completion: .init(expectedInstance: instance, expectedCompletion: completion)))
        let status = IOSDashboardStatus(
            pairedHostIDs: ["office"],
            connectedHostIDs: ["office"],
            isConnecting: false,
            paneStates: store.paneStates,
            dashboardHosts: [],
            at: now
        )
        #expect(status.pendingCount == 1 && status.pendingText == "1")
        #expect(IOSPendingAttention.items(hosts: hosts, paneStates: store.paneStates, catalogs: [:]).map(\.id.paneId) == ["%2"])
        store.markRoomHandled(paneId: "%2", hostId: "office")
        #expect(store.rooms(for: "office").first?.displayedState == .idle)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: ["office"], refreshedHostIDs: ["office"], store: store) == 0)
    }

    private let now = Date(timeIntervalSince1970: 1_792_232_400)

    @Test("Unread completion cannot hide the workflow failure entry", arguments: [false, true])
    func workflowFailureOutranksUnreadCompletion(allWaiting: Bool) {
        let host = pairedHost("office")
        let node = AgentWorkflowNode(name: "Review", content: .init(text: "Review"))
        var definition = AgentWorkflowDefinition(name: "Bugfix", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id)
        definition.notifyOnAgentCompletion = true
        var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        run.status = .paused
        run.issue = "B failed"
        let workflow = AgentWorkflowPaneStatus(run: run, hostID: definition.hostID, needsAttention: true)
        var a = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .doneWorking(summary: "A complete")))
        var b = PaneState(paneId: "%2", sessionName: "work", agentSession: .init(paneId: "%2", state: allWaiting ? .doneWorking(summary: "Done") : .idle))
        a.workflow = workflow
        b.workflow = workflow
        var panes = [PaneKey(pairId: host.id, paneId: a.paneId): a, PaneKey(pairId: host.id, paneId: b.paneId): b]
        let pending = [a, b].pendingAttentionPanes
        #expect(pending.count == 1 && pending.filter(\.showsWorkflowAttention).count == 1)
        let items = IOSPendingAttention.items(hosts: [host], paneStates: panes, catalogs: [:])
        #expect(items.count == 1 && Set(items.map(\.id)).count == items.count)
        #expect(items.first?.status == .workflow && items.first?.workflow?.runID == run.id)
        #expect(IOSPendingAttention.directTarget(in: items, connectedHostIDs: [host.id])?.workflow?.runID == run.id)
        #expect(status(paired: [host.id], panes: panes).pendingCount == 1)
        let humanStates: [AgentState] = [.awaitingReplies(.init(questions: []), requestID: "question"), .awaitingPlanApproval(.init(title: "Plan", plan: ""), requestID: "plan")]
        for state in humanStates {
            a.agentSession?.state = state
            panes[.init(pairId: host.id, paneId: a.paneId)] = a
            #expect([a, b].pendingAttentionPanes.map(\.paneId) == [a.paneId])
            let human = IOSPendingAttention.items(hosts: [host], paneStates: panes, catalogs: [:])
            #expect(human.count == 1 && human.first?.workflow == nil)
            #expect(human.first?.status == (state.openForm?.requestID == "question" ? .reply : .approval))
        }
        a.workflow = nil
        a.agentSession?.state = .doneWorking(summary: "A complete")
        #expect([a].pendingAttentionPanes.count == 1 && !a.showsWorkflowAttention)
    }

    @Test("Awaiting workflow step reply routes directly to the Agent tab across states and older Hosts", arguments: [false, true], [false, true])
    func awaitingWorkflowStepReplyRoutesToAgentTab(agentIsIdle: Bool, legacySiblingAttention: Bool) throws {
        let host = pairedHost("office")
        let hostID = UUID()
        let sessionID = UUID()
        let reviewerPaneUUID = UUID()
        let developerPaneUUID = UUID()
        let reviewerIdentity = WorkspacePaneIdentity(serverID: "server", sessionID: sessionID, windowID: UUID(), paneID: reviewerPaneUUID)
        let developerIdentity = WorkspacePaneIdentity(serverID: "server", sessionID: sessionID, windowID: UUID(), paneID: developerPaneUUID)
        let reviewerInstance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 11, processRuntimeID: "runtime-11",
            workspacePane: reviewerIdentity, paneID: "%1", conversationID: "c1", displayName: "Reviewer",
            workingDirectory: "/work", capabilities: nil, readiness: .ready
        )
        let developerInstance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 12, processRuntimeID: "runtime-12",
            workspacePane: developerIdentity, paneID: "%2", conversationID: "c2", displayName: "Developer",
            workingDirectory: "/work", capabilities: nil, readiness: .ready
        )
        let devNode = AgentWorkflowNode(name: "Initial development", agentInstanceID: developerInstance.id, completion: .explicit)
        let reviewNode = AgentWorkflowNode(name: "Review", agentInstanceID: reviewerInstance.id)
        let definition = AgentWorkflowDefinition(
            name: "ctrlx workflow dev", hostID: hostID, nodes: [devNode, reviewNode],
            edges: [.init(source: devNode.id, target: reviewNode.id)], entryNodeID: devNode.id
        )
        var run = AgentWorkflowRun(
            definition: definition, instances: [reviewerInstance, developerInstance],
            createdAt: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        let callID = UUID()
        var call = AgentWorkflowInvocation(
            id: callID, nodeID: devNode.id, round: 1,
            delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: developerInstance.id, sources: [], input: .init()),
            createdAt: now
        )
        call.instance = developerInstance
        call.status = .running
        call.nativeTurnID = "turn-1"
        var turn = AgentWorkflowStepTurn(id: "turn-1", transcriptPath: "/mock/t.jsonl", prompt: "Develop")
        turn.stopped = true
        call.stepTurn = turn
        run.invocations = [call]

        let presentations = AgentWorkflowPaneStatus.presentations(
            runs: [run], hostID: hostID,
            attentionRunIDs: legacySiblingAttention ? [run.id] : []
        )
        var reviewerPane = PaneState(
            paneId: "%1", sessionName: "ctrlx", windowIndex: 0, tmuxWindowId: "@1", windowName: "workflow review",
            agentSession: .init(paneId: "%1", state: .idle), workspaceIdentity: reviewerIdentity
        )
        reviewerPane.workflow = presentations[reviewerIdentity]
        var developerPane = PaneState(
            paneId: "%2", sessionName: "ctrlx", windowIndex: 1, tmuxWindowId: "@2", windowName: "workflow dev",
            agentSession: .init(paneId: "%2", state: agentIsIdle ? .idle : .doneWorking(summary: "Which option?")),
            workspaceIdentity: developerIdentity
        )
        developerPane.workflow = presentations[developerIdentity]

        #expect(developerPane.isAwaitingWorkflowStepReply && !developerPane.showsWorkflowAttention)
        #expect(!reviewerPane.isAwaitingWorkflowStepReply)
        #expect([reviewerPane, developerPane].pendingAttentionPanes.map(\.paneId) == ["%2"])
        #expect([reviewerPane, developerPane].pendingAttentionSummary == PendingAttentionSummary(count: 1, hasQuestions: true))

        let paneStates: [PaneKey: PaneState] = [
            .init(pairId: host.id, paneId: "%1"): reviewerPane,
            .init(pairId: host.id, paneId: "%2"): developerPane,
        ]
        let catalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: host.id, paneStates: ["%1": reviewerPane, "%2": developerPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "server")
        )))
        let items = IOSPendingAttention.items(hosts: [host], paneStates: paneStates, catalogs: [host.id: catalog])
        #expect(items.count == 1)
        let direct = try #require(IOSPendingAttention.directTarget(in: items, connectedHostIDs: [host.id]))
        #expect(direct.id.paneId == "%2")
        #expect(direct.agentID == developerInstance.agentID)
        #expect(direct.workflow == nil)
        #expect(direct.status == .reply)
        #expect(direct.tabName == "workflow dev")

        let dashboardStatus = status(paired: [host.id], connected: [host.id], panes: paneStates)
        #expect(dashboardStatus.pendingCount == 1)
        #expect(dashboardStatus.attentionSymbol == .questionmarkCircle)

        // Two parallel awaiting steps in the same run both surface as direct Agent reply items.
        var secondCall = AgentWorkflowInvocation(
            id: UUID(), nodeID: reviewNode.id, round: 1,
            delivery: .init(runID: run.id, round: 1, invocationID: UUID(), toAgentID: reviewerInstance.id, sources: [], input: .init()),
            createdAt: now
        )
        secondCall.instance = reviewerInstance
        secondCall.status = .running
        secondCall.nativeTurnID = "turn-2"
        var secondTurn = AgentWorkflowStepTurn(id: "turn-2", transcriptPath: "/mock/t2.jsonl", prompt: "Review")
        secondTurn.stopped = true
        secondCall.stepTurn = secondTurn
        run.invocations.append(secondCall)
        let parallelPresentations = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: hostID, attentionRunIDs: [])
        reviewerPane.workflow = parallelPresentations[reviewerIdentity]
        developerPane.workflow = parallelPresentations[developerIdentity]
        let parallelItems = IOSPendingAttention.items(
            hosts: [host],
            paneStates: [.init(pairId: host.id, paneId: "%1"): reviewerPane, .init(pairId: host.id, paneId: "%2"): developerPane],
            catalogs: [host.id: catalog]
        )
        #expect(parallelItems.map(\.id.paneId) == ["%1", "%2"])
        #expect(parallelItems.allSatisfy { $0.status == .reply && $0.workflow == nil && $0.agentID != nil })
        #expect(IOSPendingAttention.directTarget(in: parallelItems, connectedHostIDs: [host.id]) == nil)

        // Open approval form preserves approval semantics rather than mislabeling as a question.
        developerPane.agentSession?.state = .awaitingPermission(.init(title: "Bash", description: "Run tests"), requestID: "perm")
        #expect([developerPane].pendingAttentionSummary == PendingAttentionSummary(count: 1, hasQuestions: false))
        let approvalItems = PendingAttentionItem.items(pairID: "local", hostName: "This Mac", panes: [developerPane]) { _ in developerInstance.agentID }
        #expect(approvalItems.first?.status == .approval && approvalItems.first?.workflow == nil)
    }

    @Test("Stalled workflow step routes directly to the Agent tab without flagging idle siblings")
    func stalledWorkflowStepRoutesDirectlyToAgentTab() throws {
        let host = pairedHost("office")
        let hostID = UUID()
        let sessionID = UUID()
        let reviewerIdentity = WorkspacePaneIdentity(serverID: "server", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let developerIdentity = WorkspacePaneIdentity(serverID: "server", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let reviewerInstance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 11, processRuntimeID: "runtime-11",
            workspacePane: reviewerIdentity, paneID: "%1", conversationID: "c1", displayName: "Reviewer",
            workingDirectory: "/work", capabilities: nil, readiness: .ready
        )
        let developerInstance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "antigravity", processID: 12, processRuntimeID: "runtime-12",
            workspacePane: developerIdentity, paneID: "%2", conversationID: "c2", displayName: "Developer",
            workingDirectory: "/work", capabilities: nil, readiness: .busy
        )
        let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: developerInstance.id, completion: .explicit)
        let reviewNode = AgentWorkflowNode(name: "Review", agentInstanceID: reviewerInstance.id)
        let definition = AgentWorkflowDefinition(
            name: "ctrlx workflow dev", hostID: hostID, nodes: [devNode, reviewNode],
            edges: [.init(source: devNode.id, target: reviewNode.id)], entryNodeID: devNode.id
        )
        var run = AgentWorkflowRun(
            definition: definition, instances: [reviewerInstance, developerInstance],
            createdAt: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        let callID = UUID()
        var call = AgentWorkflowInvocation(
            id: callID, nodeID: devNode.id, round: 1,
            delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: developerInstance.id, sources: [], input: .init()),
            createdAt: now
        )
        call.instance = developerInstance
        call.status = .running
        call.nativeTurnID = "turn-1"
        call.stalledSince = now.addingTimeInterval(-300)
        call.stallReason = "No progress for 5m."
        run.invocations = [call]

        let presentations = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: hostID, attentionRunIDs: [])
        var reviewerPane = PaneState(
            paneId: "%1", sessionName: "ctrlx", windowIndex: 0, tmuxWindowId: "@1", windowName: "workflow review",
            agentSession: .init(paneId: "%1", state: .idle), workspaceIdentity: reviewerIdentity
        )
        reviewerPane.workflow = presentations[reviewerIdentity]
        var developerPane = PaneState(
            paneId: "%2", sessionName: "ctrlx", windowIndex: 1, tmuxWindowId: "@2", windowName: "workflow dev",
            agentSession: .init(paneId: "%2", state: .working), workspaceIdentity: developerIdentity
        )
        developerPane.workflow = presentations[developerIdentity]

        #expect(developerPane.isWorkflowStepStalled && !developerPane.showsWorkflowAttention)
        #expect(!reviewerPane.isWorkflowStepStalled)
        #expect(AgentAttention(pane: developerPane) == .other)
        #expect([reviewerPane, developerPane].pendingAttentionPanes.map(\.paneId) == ["%2"])
        #expect([reviewerPane, developerPane].pendingAttentionSummary == PendingAttentionSummary(count: 1, hasQuestions: false))

        let paneStates: [PaneKey: PaneState] = [
            .init(pairId: host.id, paneId: "%1"): reviewerPane,
            .init(pairId: host.id, paneId: "%2"): developerPane,
        ]
        let catalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: host.id, paneStates: ["%1": reviewerPane, "%2": developerPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "server")
        )))
        let items = IOSPendingAttention.items(hosts: [host], paneStates: paneStates, catalogs: [host.id: catalog])
        #expect(items.count == 1)
        let direct = try #require(IOSPendingAttention.directTarget(in: items, connectedHostIDs: [host.id]))
        #expect(direct.id.paneId == "%2")
        #expect(direct.agentID == developerInstance.agentID)
        #expect(direct.workflow == nil)
        #expect(direct.status == .stalled)
    }

    @Test("Mac local and remote attention share filtering without colliding pane routes")
    func macAttentionUsesSameRules() {
        let host = pairedHost("office"), agentID = AgentID(hostID: UUID(), paneID: UUID())
        let localPane = PaneState(paneId: "%1", sessionName: "local", agentSession: .init(paneId: "%1", state: .awaitingReplies(.init(questions: []), requestID: "question")))
        let local = PendingAttentionItem.items(pairID: "local", hostName: "This Mac", panes: [localPane]) { _ in agentID }
        let remotePane = PaneState(paneId: "%1", sessionName: "remote", agentSession: .init(paneId: "%1", state: .doneWorking(summary: "Done")))
        let remote = IOSPendingAttention.items(hosts: [host], paneStates: [.init(pairId: host.id, paneId: "%1"): remotePane], catalogs: [:])
        #expect(local.first?.status == .reply && remote.first?.status == .completed)
        #expect(Set((local + remote).map(\.id)).count == 2)
        #expect(PendingAttentionItem.directTarget(in: local, connectedHostIDs: ["local"])?.agentID == agentID)
        #expect(PendingAttentionItem.directTarget(in: local + remote, connectedHostIDs: ["local", host.id]) == nil)
        #expect(PendingAttentionItem.directTarget(in: remote, connectedHostIDs: [host.id]) == nil)
    }

    @Test("Unread workflow completions surface in iOS bell, badge, and direct open even without live panes")
    @MainActor
    func unreadWorkflowCompletionSurfacesOnIOSAndClearsWhenAcknowledged() throws {
        let store = RoomStore()
        let office = pairedHost("office")
        let home = pairedHost("home")
        let hostID = UUID()
        let alert = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "ctrlx Bugfix v3",
            round: 2,
            completedAt: now
        )
        let unpairedAlert = AgentWorkflowCompletedAlert(
            target: .init(hostID: UUID(), runID: UUID(), eventID: UUID()),
            name: "Other Host Flow",
            round: 1,
            completedAt: now
        )

        // Pure-content / closed-pane completion on a Host with zero live panes still appears in the bell.
        store.handleStateUpdate(.init(pairId: office.id, paneStates: [:], unreadCompletedWorkflows: [alert]))
        store.handleStateUpdate(.init(pairId: home.id, paneStates: [:]))
        store.handleStateUpdate(.init(pairId: "unpaired", paneStates: [:], unreadCompletedWorkflows: [unpairedAlert]))

        let bellStatus = IOSDashboardStatus(
            pairedHostIDs: [office.id, home.id],
            connectedHostIDs: [office.id, home.id],
            isConnecting: false,
            paneStates: store.paneStates,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            dashboardHosts: [],
            at: now
        )
        #expect(bellStatus.pendingCount == 1 && bellStatus.pendingText == "1")
        #expect(bellStatus.attentionSymbol == .bellFill)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: [office.id, home.id], refreshedHostIDs: [office.id, home.id], store: store) == 1)

        let items = IOSPendingAttention.items(
            hosts: [office, home],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost
        )
        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(item.status == .completed)
        #expect(item.tabName == "ctrlx Bugfix v3")
        #expect(item.sessionName == "Workflow · 2 rounds")
        #expect(item.workflow == alert.target)
        #expect(item.agentID == nil)
        #expect(IOSPendingAttention.directTarget(in: items, connectedHostIDs: [office.id])?.workflow == alert.target)

        // Coexists cleanly with a live Agent question on the same Host without colliding IDs or suppressing question icon.
        let questionPane = PaneState(
            paneId: "%1",
            sessionName: "ctrlx",
            windowName: "dev",
            agentSession: .init(paneId: "%1", state: .awaitingReplies(.init(questions: []), requestID: "q1"))
        )
        store.handleStateUpdate(.init(pairId: office.id, paneStates: ["%1": questionPane], unreadCompletedWorkflows: [alert]))
        let mixedStatus = IOSDashboardStatus(
            pairedHostIDs: [office.id, home.id],
            connectedHostIDs: [office.id, home.id],
            isConnecting: false,
            paneStates: store.paneStates,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            dashboardHosts: [],
            at: now
        )
        #expect(mixedStatus.pendingCount == 2)
        #expect(mixedStatus.attentionSymbol == .questionmarkCircle)
        let mixedItems = IOSPendingAttention.items(
            hosts: [office, home],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost
        )
        #expect(mixedItems.count == 2)
        #expect(Set(mixedItems.map(\.id)).count == 2)
        #expect(mixedItems.filter { $0.status == .reply }.count == 1)
        #expect(mixedItems.filter { $0.status == .completed }.first?.workflow == alert.target)

        // Once the run is viewed on Host, snapshot omits unreadCompletedWorkflows and bell/badge drop accordingly.
        store.handleStateUpdate(.init(pairId: office.id, paneStates: ["%1": questionPane], unreadCompletedWorkflows: nil))
        #expect(store.unreadCompletedWorkflowsByHost[office.id] == nil)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: [office.id, home.id], refreshedHostIDs: [office.id, home.id], store: store) == 1)
        store.handleStateUpdate(.init(pairId: office.id, paneStates: [:], unreadCompletedWorkflows: nil))
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: [office.id, home.id], refreshedHostIDs: [office.id, home.id], store: store) == 0)
        #expect(IOSPendingAttention.items(
            hosts: [office, home],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost
        ).isEmpty)

        // Disconnect clears unread completed workflows as well.
        store.handleStateUpdate(.init(pairId: office.id, paneStates: [:], unreadCompletedWorkflows: [alert]))
        #expect(store.pendingAttentionSummary(for: [office.id]).count == 1)
        store.clearRooms(for: office.id)
        #expect(store.unreadCompletedWorkflowsByHost[office.id] == nil)
        #expect(store.unreadCompletedWorkflowCountByHost[office.id] == nil)
        #expect(store.pendingAttentionSummary(for: [office.id]).isEmpty)
    }

    @Test("Truncated unread completed workflow snapshots preserve total counts and surface Workflows overflow entry")
    @MainActor
    func truncatedCompletedWorkflowSnapshotsPreserveTotalCountAndOverflowNavigation() throws {
        let store = RoomStore()
        let office = pairedHost("office")
        let hostID = UUID()
        let newer = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Newest Flow",
            round: 2,
            completedAt: now
        )
        let older = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Second Flow",
            round: 1,
            completedAt: now.addingTimeInterval(-60)
        )

        // Truncated snapshot: 2 concrete details + total count 2,300.
        store.handleStateUpdate(.init(
            pairId: office.id,
            paneStates: [:],
            unreadCompletedWorkflows: [newer, older],
            unreadCompletedWorkflowCount: 2_300
        ))
        let status = IOSDashboardStatus(
            pairedHostIDs: [office.id],
            connectedHostIDs: [office.id],
            isConnecting: false,
            paneStates: store.paneStates,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost,
            dashboardHosts: [],
            at: now
        )
        #expect(status.pendingCount == 2_300 && status.pendingText == "99+")
        #expect(status.attentionSymbol == .bellFill)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: [office.id], refreshedHostIDs: [office.id], store: store) == 2_300)

        let items = IOSPendingAttention.items(
            hosts: [office],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost
        )
        #expect(items.count == 3)
        #expect(items.last?.tabName == "+2298 more completed workflows")
        #expect(items.last?.opensWorkflowHost == true && items.last?.canOpen == true)
        #expect(IOSPendingAttention.directTarget(in: items, connectedHostIDs: [office.id]) == nil)

        // Count-only snapshot (when paneStates filled the frame): opens Needs Attention list (P2-1) so Mark All Read is accessible.
        store.handleStateUpdate(.init(
            pairId: office.id,
            paneStates: [:],
            unreadCompletedWorkflows: nil,
            unreadCompletedWorkflowCount: 5,
            unreadCompletedWorkflowWatermark: 5
        ))
        let countOnlyStatus = IOSDashboardStatus(
            pairedHostIDs: [office.id],
            connectedHostIDs: [office.id],
            isConnecting: false,
            paneStates: store.paneStates,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost,
            dashboardHosts: [],
            at: now
        )
        #expect(countOnlyStatus.pendingCount == 5 && countOnlyStatus.attentionSymbol == .bellFill)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: [office.id], refreshedHostIDs: [office.id], store: store) == 5)
        let countOnlyItems = IOSPendingAttention.items(
            hosts: [office],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost
        )
        #expect(countOnlyItems.count == 1)
        let summaryRow = try #require(countOnlyItems.first)
        #expect(summaryRow.opensWorkflowHost && summaryRow.canOpen && summaryRow.tabName == "5 completed workflows")
        #expect(IOSPendingAttention.directTarget(in: countOnlyItems, connectedHostIDs: [office.id]) == nil)
    }

    @Test("Completed Mark All Read clears workflows and completed Agent tabs on iOS while preserving Waiting for You and updating badges")
    @MainActor
    func completedMarkAllReadClearsCompletedSectionAndBadgesWhilePreservingWaitingForYou() async {
        let store = RoomStore()
        let office = pairedHost("office")
        let hostID = UUID()
        let sessionID = UUID()
        let doneIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let manualWaitingIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let questionIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())

        let donePane = PaneState(
            paneId: "%1",
            sessionName: "work",
            windowIndex: 0,
            tmuxWindowId: "@1",
            windowName: "done-tab",
            agentSession: .init(
                paneId: "%1",
                pluginID: "codex",
                state: .doneWorking(summary: "Done"),
                processRuntimeID: "rt-1",
                completionTurn: .init(nativeTurnID: "turn-1", transcriptPath: "/tmp/t.jsonl"),
                completionID: UUID()
            ),
            claudeSessionID: "conv-1",
            workspaceIdentity: doneIdentity
        )
        let manualWaitingDonePane = PaneState(
            paneId: "%2",
            sessionName: "work",
            windowIndex: 1,
            tmuxWindowId: "@2",
            windowName: "pinned-waiting",
            agentSession: .init(paneId: "%2", pluginID: "codex", state: .doneWorking(summary: "Done")),
            cliSessionState: .waiting,
            workspaceIdentity: manualWaitingIdentity
        )
        let questionPane = PaneState(
            paneId: "%3",
            sessionName: "work",
            windowIndex: 2,
            tmuxWindowId: "@3",
            windowName: "question-tab",
            agentSession: .init(paneId: "%3", pluginID: "codex", state: .awaitingReplies(.init(questions: []), requestID: "q-1")),
            workspaceIdentity: questionIdentity
        )
        let completedAlert = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Bugfix",
            round: 2,
            completedAt: now
        )

        let initialSnapshot = SessionStateMessage(
            pairId: office.id,
            paneStates: ["%1": donePane, "%2": manualWaitingDonePane, "%3": questionPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
            supportsWorkspaceInputIdentity: true,
            supportsConditionalMarkHandled: true,
            supportsAcknowledgeCompletedWorkflows: true,
            unreadCompletedWorkflows: [completedAlert],
            unreadCompletedWorkflowCount: 99,
            unreadCompletedWorkflowWatermark: 99
        )
        store.handleStateUpdate(initialSnapshot)
        var inputState = ViewerWorkspaceInputState()
        inputState.update(initialSnapshot)
        let capturedInputState = inputState

        let initialItems = IOSPendingAttention.items(
            hosts: [office],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost
        )
        #expect(Set(initialItems.filter { $0.status != .completed }.map(\.id.paneId)) == ["%2", "%3"])
        #expect(initialItems.filter { $0.status == .completed }.count == 3) // donePane + completedAlert + overflow row
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: [office.id], refreshedHostIDs: [office.id], store: store) == 102)

        let plan = CompletedAttentionClearPlan.remote(
            hosts: [office],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost,
            completedWorkflowWatermarks: store.unreadCompletedWorkflowWatermarkByHost
        )
        let controller = CompletedAttentionClearController()
        let client = CompletedAttentionRemoteHostClient(
            pairID: office.id,
            hostName: office.displayName,
            isHostConnected: { true },
            hasReceivedSessionState: { true },
            hostAgentWorkflowVersion: { AgentWorkflowWire.version },
            supportsAcknowledgeCompletedWorkflows: { true },
            supportsConditionalMarkHandled: { true },
            supportsWorkspaceInputIdentity: { true },
            workspaceHostID: { hostID },
            paneBinding: { capturedInputState.binding(paneID: $0) },
            currentPaneState: { store.paneState(for: $0, hostId: office.id) },
            requestWorkflow: { op, _ in
                #expect(op == .acknowledgeCompletedNotifications(upToSequence: 99))
                // Simulate Host publishing updated snapshot with unread completed workflows cleared.
                store.handleStateUpdate(SessionStateMessage(
                    pairId: office.id,
                    paneStates: ["%1": donePane, "%2": manualWaitingDonePane, "%3": questionPane],
                    workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
                    supportsWorkspaceInputIdentity: true,
                    supportsConditionalMarkHandled: true,
                    supportsAcknowledgeCompletedWorkflows: true
                ))
                return AgentWorkflowResponse(hostID: hostID)
            },
            sendMarkHandled: { _, _, _ in .success(.success(for: UUID())) },
            applyLocalMarkHandled: { paneID, expectedWorkspacePane, completion in
                store.markRoomHandled(
                    paneId: paneID,
                    hostId: office.id,
                    expectedWorkspacePane: expectedWorkspacePane,
                    completion: completion
                )
            }
        )

        await controller.clearAndWait(plan: plan) { target in
            await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
        }
        #expect(controller.errorMessage == nil)

        let remainingItems = IOSPendingAttention.items(
            hosts: [office],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost
        )
        #expect(remainingItems.filter { $0.status == .completed }.isEmpty)
        #expect(Set(remainingItems.filter { $0.status != .completed }.map(\.id.paneId)) == ["%2", "%3"])
        let remainingStatus = IOSDashboardStatus(
            pairedHostIDs: [office.id],
            connectedHostIDs: [office.id],
            isConnecting: false,
            paneStates: store.paneStates,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost,
            dashboardHosts: [],
            at: now
        )
        #expect(remainingStatus.pendingCount == 2 && remainingStatus.attentionSymbol == .questionmarkCircle)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: [office.id], refreshedHostIDs: [office.id], store: store) == 2)
    }

    private func status(
        paired: Set<String> = ["office", "home"], connected: Set<String> = ["office", "home"],
        connecting: Bool = false, panes: [PaneKey: PaneState] = [:], hosts: [DashboardHost] = [], elapsed: Double = 0
    ) -> IOSDashboardStatus {
        .init(
            pairedHostIDs: paired, connectedHostIDs: connected, isConnecting: connecting,
            paneStates: panes, dashboardHosts: hosts, at: now.addingTimeInterval(elapsed)
        )
    }

    private func host(_ id: String, used: Double = 95, provider: String = "codex") -> DashboardHost {
        .init(
            id: id, name: id, isConnected: true, isSupported: true,
            snapshot: .init(hostID: UUID(), generatedAt: now, timeZoneIdentifier: "UTC", accounts: [
                .init(
                    id: "default", pluginID: provider, providerName: provider, label: "Account", configurationLabel: "Default",
                    identity: .init(providerID: provider, accountID: "user", workspaceID: "team", poolID: provider),
                    authentication: .signedIn, availability: .available, quotaObservedAt: now,
                    windows: [.init(id: "weekly", title: "7 days", usedPercent: used, resetsAt: now.addingTimeInterval(3_600))]
                ),
            ]),
            requestedAt: now, receivedAt: now
        )
    }

    @Test("Connection states use only currently paired Hosts")
    func connections() {
        #expect(status().connection == .connected)
        #expect(status(connected: ["office", "removed"]).connection == .partial)
        #expect(status(connected: ["office", "removed"]).connectedCount == 1)
        #expect(status(connected: ["removed"], connecting: true).connection == .connecting)
        #expect(status(connected: []).connection == .disconnected)
        #expect(status(paired: [], connecting: true).connection == .unpaired)
        #expect(status(paired: []).hostCount == 0)
        #expect(status(connected: ["office"]).connectionDescription == "1 of 2 Hosts connected")
    }

    @Test("Attention follows Mac semantics without merging matching names or pane IDs across Hosts")
    func attentionAcrossHosts() {
        let done = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .doneWorking(summary: nil)))
        let terminal = PaneState(paneId: "%2", sessionName: "shell", cliSessionState: .waiting)
        var panes: [PaneKey: PaneState] = [:]
        for host in ["office", "home", "removed"] {
            panes[.init(pairId: host, paneId: "%1")] = done
            panes[.init(pairId: host, paneId: "%2")] = terminal
            panes[.init(pairId: host, paneId: "%3")] = PaneState(paneId: "%3", sessionName: "shell", cliSessionState: .waiting)
        }
        #expect(status(panes: panes).pendingCount == 4)
        // Cached attention remains visible when a Host disconnects, as in the Mac menu.
        #expect(status(connected: [], panes: panes).pendingCount == 4)
        panes[.init(pairId: "home", paneId: "%1")]?.agentSession?.markHandled()
        #expect(status(panes: panes).pendingCount == 3)
        panes[.init(pairId: "office", paneId: "%1")]?.cliSessionState = .idle
        #expect(status(panes: panes).pendingCount == 2)
        #expect(status(paired: ["home"], panes: panes).pendingCount == 1)
    }

    @Test("The toolbar uses a question mark when a paired Host is waiting for an answer")
    func attentionSymbol() {
        let questionKey = PaneKey(pairId: "home", paneId: "%1")
        let question = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(
            paneId: "%1", state: .awaitingReplies(.init(questions: []), requestID: "question")
        ))
        let done = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(
            paneId: "%1", state: .doneWorking(summary: nil)
        ))
        var panes = [questionKey: question, PaneKey(pairId: "office", paneId: "%1"): done]

        #expect(status(panes: panes).attentionSymbol == .questionmarkCircle)
        #expect(status(panes: panes).pendingCount == 2)
        #expect(status(paired: ["office"], panes: panes).attentionSymbol == .bellFill)
        panes[questionKey]?.cliSessionState = .idle
        #expect(status(panes: panes).attentionSymbol == .bellFill)
    }

    @Test("Attention rows follow the badge, with distinct targets across Hosts")
    func attentionRows() {
        let waiting = PaneState(paneId: "%1", sessionName: "work", windowName: "review", agentSession: .init(
            paneId: "%1", state: .awaitingPlanApproval(.init(title: "Plan", plan: ""), requestID: "request")
        ))
        let done = PaneState(paneId: "%1", sessionName: "work", windowName: "review", agentSession: .init(
            paneId: "%1", state: .doneWorking(summary: nil)
        ))
        let panes: [PaneKey: PaneState] = [
            .init(pairId: "office", paneId: "%1"): waiting,
            .init(pairId: "home", paneId: "%1"): done,
            .init(pairId: "home", paneId: "%2"): .init(paneId: "%2", sessionName: "shell", isActive: true, windowName: "tools", isWindowActive: true, cliSessionState: .waiting),
            .init(pairId: "home", paneId: "%3"): .init(paneId: "%3", sessionName: "shell", cliSessionState: .waiting),
            .init(pairId: "removed", paneId: "%1"): waiting,
        ]
        let items = IOSPendingAttention.items(hosts: ["office", "home"].map(pairedHost), paneStates: panes, catalogs: [:])
        #expect(items.count == status(panes: panes).pendingCount)
        #expect(items.map(\.id) == [
            .init(pairId: "office", paneId: "%1"),
            .init(pairId: "home", paneId: "%2"),
            .init(pairId: "home", paneId: "%1"),
        ])
        #expect(items.map(\.status) == [.approval, .waiting, .completed])
    }

    @Test("Attention labels distinguish duplicate window and Host names")
    func duplicateAttentionNames() {
        let hosts = zip(["office", "home"], ["alice", "bob"]).map { id, username in
            PairedHost(id: id, hostName: "Studio", username: username, partnerPublicKey: "", partnerPublicKeyId: "")
        }
        let panes = [
            PaneState(paneId: "%1", sessionName: "work", windowIndex: 3, windowName: "codex"),
            PaneState(paneId: "%2", sessionName: "work", windowIndex: 8, windowName: "codex"),
            PaneState(paneId: "%3", sessionName: "other", windowIndex: 5, windowName: "codex"),
            PaneState(paneId: "%4", sessionName: "other", windowIndex: 5, paneIndex: 1, windowName: "codex"),
        ]
        let states = Dictionary(uniqueKeysWithValues: hosts.flatMap { host in
            panes.map { pane in
                var pane = pane
                pane.agentSession = .init(paneId: pane.paneId, state: .doneWorking(summary: nil))
                return (PaneKey(pairId: host.id, paneId: pane.paneId), pane)
            }
        })
        let items = IOSPendingAttention.items(hosts: hosts, paneStates: states, catalogs: [:])
        #expect(items.filter { $0.id.pairId == "office" }.map(\.tabName) == [
            "codex · Pane 1", "codex · Pane 2", "codex · Window 3", "codex · Window 8",
        ])
        #expect(Set(items.map(\.hostName)) == ["Studio (alice)", "Studio (bob)"])
    }

    @Test("Attention labels number split panes from one using all panes in the window", arguments: [0, 1])
    func attentionPaneNumbers(baseIndex: Int) {
        let host = pairedHost("office")
        let firstSplitPane = PaneKey(pairId: host.id, paneId: "%2")
        var panes: [PaneKey: PaneState] = [
            .init(pairId: host.id, paneId: "%1"): .init(paneId: "%1", sessionName: "work", paneIndex: baseIndex, windowName: "solo", agentSession: .init(paneId: "%1", state: .doneWorking(summary: nil))),
            firstSplitPane: .init(paneId: "%2", sessionName: "work", windowIndex: 1, paneIndex: baseIndex, windowName: "split", agentSession: .init(paneId: "%2", state: .doneWorking(summary: nil))),
            .init(pairId: host.id, paneId: "%3"): .init(paneId: "%3", sessionName: "work", windowIndex: 1, paneIndex: baseIndex + 1, windowName: "split", agentSession: .init(paneId: "%3", state: .doneWorking(summary: nil))),
        ]
        #expect(IOSPendingAttention.items(hosts: [host], paneStates: panes, catalogs: [:]).map(\.tabName) == [
            "solo", "split · Pane 1", "split · Pane 2",
        ])
        panes[firstSplitPane]?.agentSession?.markHandled()
        #expect(IOSPendingAttention.items(hosts: [host], paneStates: panes, catalogs: [:]).map(\.tabName) == [
            "solo", "split · Pane 2",
        ])
    }

    @Test("Only one verified, connected target opens directly and resolves its exact pane")
    func singleAttentionTarget() throws {
        let hostID = UUID()
        let paneID = UUID()
        let pane = PaneState(
            paneId: "%7", sessionName: "work", tmuxWindowId: "@2", paneIndex: 1, windowName: "review",
            agentSession: .init(paneId: "%7", state: .doneWorking(summary: nil)),
            workspaceIdentity: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: paneID)
        )
        let catalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office", paneStates: ["%7": pane], workspaceIdentity: .init(hostID: hostID, serverID: "server")
        )))
        let hosts = [pairedHost("office")]
        let panes = [PaneKey(pairId: "office", paneId: "%7"): pane]
        let items = IOSPendingAttention.items(hosts: hosts, paneStates: panes, catalogs: ["office": catalog])
        let item = try #require(IOSPendingAttention.directTarget(in: items, connectedHostIDs: ["office"]))
        #expect(item.agentID == AgentID(hostID: hostID, paneID: paneID))
        #expect(item.tabName == "review")
        #expect(RoomNavigation.notification(agentID: item.agentID, hostID: item.id.pairId, catalog: catalog)?.paneSelection?.paneID == "%7")
        #expect(IOSPendingAttention.directTarget(in: [], connectedHostIDs: ["office"]) == nil)
        #expect(IOSPendingAttention.directTarget(in: items, connectedHostIDs: []) == nil)

        let pending = PaneState(paneId: "%8", sessionName: "other", cliSessionState: .waiting)
        let multiple = IOSPendingAttention.items(
            hosts: hosts, paneStates: panes.merging([.init(pairId: "office", paneId: "%8"): pending]) { current, _ in current },
            catalogs: ["office": catalog]
        )
        #expect(multiple.count == 2)
        #expect(IOSPendingAttention.directTarget(in: multiple, connectedHostIDs: ["office"]) == nil)
        let unverified = IOSPendingAttention.items(hosts: hosts, paneStates: panes, catalogs: [:])
        #expect(IOSPendingAttention.directTarget(in: unverified, connectedHostIDs: ["office"]) == nil)
    }

    private func pairedHost(_ id: String) -> PairedHost {
        .init(id: id, hostName: id.capitalized, username: "", partnerPublicKey: "", partnerPublicKeyId: "")
    }

    @Test("A large badge stays compact while accessibility keeps the full count")
    func largeCount() {
        let panes = Dictionary(uniqueKeysWithValues: (0..<120).map { index in
            let id = "%\(index)"
            return (PaneKey(pairId: "office", paneId: id), PaneState(paneId: id, agentSession: .init(paneId: id), cliSessionState: .waiting))
        })
        #expect(status().pendingText == nil)
        #expect(status(panes: panes).pendingText == "99+")
        #expect(status(panes: panes).attentionAccessibilityValue == "120 need attention")
    }

    @Test("App badge waits for complete Host snapshots and follows the toolbar count")
    @MainActor
    func badgeWaitsForSnapshots() {
        let store = RoomStore()
        let paired: Set = ["office", "home"]
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: paired, store: store) == nil)
        let done = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .doneWorking(summary: nil)))
        store.handleStateUpdate(.init(pairId: "office", paneStates: ["%1": done]))
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: paired, store: store) == nil)
        store.handleStateUpdate(.init(pairId: "home", paneStates: ["%1": done]))
        // A previous foreground period's complete snapshots are still stale on return.
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: [], store: store) == nil)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: ["office"], store: store) == nil)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: paired, store: store) == 2)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: paired, store: store) == status(panes: store.paneStates).pendingCount)

        store.handleAgentStatus(.init(pairId: "office", sessionId: "%1", pluginId: "codex", state: .working, timestamp: now))
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: paired, store: store) == 1)
        store.handleStateUpdate(.init(pairId: "home", paneStates: [:]))
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: paired, store: store) == 0)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: paired, store: store) == status(panes: store.paneStates).pendingCount)

        store.clearRooms(for: "office")
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: paired, store: store) == nil)
        store.handleStateUpdate(.init(pairId: "office", paneStates: [:]))
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: paired, refreshedHostIDs: paired, store: store) == 0)
    }

    @Test("Unpairing excludes the removed Host's attention from the app badge")
    @MainActor
    func badgeFollowsPairing() {
        let store = RoomStore()
        store.handleStateUpdate(.init(pairId: "removed", paneStates: [
            "%1": .init(paneId: "%1", sessionName: "shell", cliSessionState: .waiting),
        ]))
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: ["removed"], refreshedHostIDs: ["removed"], store: store) == 1)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: ["home"], refreshedHostIDs: ["home"], store: store) == nil)
        store.handleStateUpdate(.init(pairId: "home", paneStates: [:]))
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: ["home"], refreshedHostIDs: ["home"], store: store) == 0)
        #expect(IOSDashboardStatus.badgeCount(pairedHostIDs: [], refreshedHostIDs: [], store: store) == 0)
    }

    @Test("Low accounts deduplicate across Hosts and support both built-in providers")
    func lowQuotas() {
        #expect(status(hosts: [host("office"), host("home")]).lowQuotaCount == 1)
        #expect(status(hosts: [host("office", used: 90), host("home", used: 90, provider: "claude-code")]).lowQuotaCount == 2)
        #expect(status(hosts: [host("office", used: 89)]).lowQuotaCount == 0)
        // The two warnings are independent; quota must not replace attention.
        let value = status(panes: [.init(pairId: "office", paneId: "%1"): PaneState(
            paneId: "%1", sessionName: "shell", cliSessionState: .waiting
        )], hosts: [host("office")])
        #expect(value.pendingCount == 1)
        #expect(value.lowQuotaCount == 1)
    }

    @Test("Disconnect and unpair suppress cached quota warnings immediately")
    func liveConnectionOverridesDashboardCache() {
        let low = host("office")
        #expect(status(connected: ["home"], hosts: [low]).lowQuotaCount == 0)
        #expect(status(paired: ["home"], hosts: [low]).lowQuotaCount == 0)
        var disconnected = low
        disconnected.isConnected = false
        #expect(status(hosts: [disconnected]).lowQuotaCount == 0)
        #expect(status(hosts: [low], elapsed: 121).lowQuotaCount == 0)
    }

    @Test("Invalid and expired quota readings never become alerts", arguments: ["failed", "expired", "unknown", "stale", "transportError"])
    func unavailableQuota(reason: String) {
        var low = host("office")
        switch reason {
        case "failed": low.snapshot?.accounts[0].availability = .failed
        case "expired": low.snapshot?.accounts[0].windows[0].resetsAt = now
        case "unknown": low.snapshot?.accounts[0].identity = nil
        case "stale": low.snapshot?.accounts[0].quotaObservedAt = now.addingTimeInterval(-301)
        default: low.error = "Refresh failed"
        }
        #expect(status(hosts: [low]).lowQuotaCount == 0)
        #expect(status(hosts: [host("office"), host("home", used: 50)]).lowQuotaCount == 0)
    }
}
