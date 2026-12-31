import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
@Suite("Completed attention clear plan and executor")
struct CompletedAttentionClearPlanTests {
    private let now = Date(timeIntervalSince1970: 1_792_232_400)

    private func pairedHost(_ id: String, name: String? = nil) -> PairedHost {
        .init(
            id: id,
            hostName: name ?? id.capitalized,
            username: "",
            partnerPublicKey: "",
            partnerPublicKeyId: ""
        )
    }

    private func makePane(
        id: String,
        session: String = "work",
        windowIndex: Int = 0,
        tmuxWindowId: String? = nil,
        pluginID: String = "codex",
        state: AgentState = .doneWorking(summary: "Finished"),
        cliState: CLIRoomState? = nil,
        identity: WorkspacePaneIdentity? = nil,
        conversationID: String? = "conv-1",
        runtimeID: String? = "runtime-1",
        completionTurn: PluginWorkflowTurn? = .init(nativeTurnID: "turn-1", transcriptPath: "/tmp/t.jsonl"),
        completionID: UUID? = nil,
        hasQuestion: Bool = false
    ) -> PaneState {
        var agent = AgentSession(
            paneId: id,
            pluginID: pluginID,
            state: state,
            processRuntimeID: runtimeID,
            completionTurn: completionTurn,
            completionID: completionID
        )
        if hasQuestion {
            agent.recordQuestion("q-1")
        }
        return PaneState(
            paneId: id,
            sessionName: session,
            windowIndex: windowIndex,
            tmuxWindowId: tmuxWindowId ?? "@\(windowIndex + 1)",
            windowName: "tab-\(id)",
            agentSession: agent,
            cliSessionState: cliState,
            claudeSessionID: conversationID,
            workspaceIdentity: identity
        )
    }

    @Test("P2-1: Single concrete completed item opens directly, while count-only summary or multiple items open list")
    func singleConcreteItemDirectOpensWhileSummaryOrMultipleOpensList() throws {
        let host = pairedHost("office")
        let hostID = UUID()
        let alert = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Bugfix",
            round: 2,
            completedAt: now
        )

        // 1. Single concrete completed workflow -> opens directly.
        let singleWorkflow = PendingAttentionItem.items(
            hosts: [host],
            paneStates: [:],
            catalogs: [:],
            completedWorkflows: [host.id: [alert]]
        )
        #expect(PendingAttentionItem.directTarget(in: singleWorkflow, connectedHostIDs: [host.id])?.workflow == alert.target)

        // 2. Single concrete completed agent tab -> opens directly.
        let paneIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let pane = makePane(id: "%1", identity: paneIdentity)
        let catalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: host.id,
            paneStates: ["%1": pane],
            workspaceIdentity: .init(hostID: hostID, serverID: "srv")
        )))
        let singleAgent = PendingAttentionItem.items(
            hosts: [host],
            paneStates: [.init(pairId: host.id, paneId: "%1"): pane],
            catalogs: [host.id: catalog]
        )
        #expect(PendingAttentionItem.directTarget(in: singleAgent, connectedHostIDs: [host.id])?.agentID == AgentID(hostID: hostID, paneID: paneIdentity.paneID))

        // 3. Single count-only workflow summary row -> opens list (directTarget == nil) so Mark All Read is accessible.
        let countOnly = PendingAttentionItem.items(
            hosts: [host],
            paneStates: [:],
            catalogs: [:],
            completedWorkflows: [:],
            completedWorkflowCounts: [host.id: 5]
        )
        #expect(countOnly.count == 1)
        #expect(countOnly.first?.opensWorkflowHost == true && countOnly.first?.canOpen == true)
        #expect(PendingAttentionItem.directTarget(in: countOnly, connectedHostIDs: [host.id]) == nil)

        // 4. Multiple items -> opens list.
        let mixed = PendingAttentionItem.items(
            hosts: [host],
            paneStates: [.init(pairId: host.id, paneId: "%1"): pane],
            catalogs: [host.id: catalog],
            completedWorkflows: [host.id: [alert]]
        )
        #expect(mixed.count == 2)
        #expect(PendingAttentionItem.directTarget(in: mixed, connectedHostIDs: [host.id]) == nil)
    }

    @Test("P2-4: Manual cliSessionState == .waiting overlapping doneWorking displays in Waiting and is excluded from plan and write")
    func manualWaitingOverlappingDoneWorkingIsUnifiedAcrossDisplayPlanAndStore() throws {
        let host = pairedHost("office")
        let hostID = UUID()
        let sessionID = UUID()
        let manualIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let doneIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let questionIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let approvalIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())

        let manualWaitingDone = makePane(id: "%1", windowIndex: 0, state: .doneWorking(summary: "Done"), cliState: .waiting, identity: manualIdentity)
        let plainDone = makePane(id: "%2", windowIndex: 1, state: .doneWorking(summary: "Done"), cliState: nil, identity: doneIdentity)
        let questionDone = makePane(id: "%3", windowIndex: 2, state: .doneWorking(summary: "Done"), identity: questionIdentity, hasQuestion: true)
        let approval = makePane(
            id: "%4",
            windowIndex: 3,
            state: .awaitingPermission(.init(title: "Shell", description: "Allow?"), requestID: "req-1"),
            identity: approvalIdentity
        )

        let store = RoomStore()
        let state = SessionStateMessage(
            pairId: host.id,
            paneStates: [
                "%1": manualWaitingDone,
                "%2": plainDone,
                "%3": questionDone,
                "%4": approval,
            ],
            workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
            supportsWorkspaceInputIdentity: true,
            supportsConditionalMarkHandled: true
        )
        store.handleStateUpdate(state)

        // Layer 1: Display puts manual waiting + question + approval in Waiting for You, only plainDone in Completed.
        let items = PendingAttentionItem.items(
            hosts: [host],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost
        )
        let waitingIDs = Set(items.filter { $0.status != .completed }.map(\.id.paneId))
        let completedIDs = items.filter { $0.status == .completed }.map(\.id.paneId)
        #expect(waitingIDs == ["%1", "%3", "%4"])
        #expect(items.first(where: { $0.id.paneId == "%1" })?.status == .waiting)
        #expect(completedIDs == ["%2"])

        // Layer 2: Clear plan includes ONLY %2.
        let plan = CompletedAttentionClearPlan.remote(
            hosts: [host],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost
        )
        let target = try #require(plan.hosts.first)
        #expect(target.completedAgentPanes.map(\.paneId) == ["%2"])

        // Layer 3: RoomStore write guard refuses completedAttentionOnly clear on %1 and %3, succeeds on %2.
        let guardCmd = MarkHandled(completedAttentionOnly: true)
        #expect(!store.markRoomHandled(paneId: "%1", hostId: host.id, expectedWorkspacePane: manualIdentity, completion: guardCmd))
        #expect(store.session(for: "%1", hostId: host.id)?.state == .doneWorking(summary: "Done"))
        #expect(!store.markRoomHandled(paneId: "%3", hostId: host.id, expectedWorkspacePane: questionIdentity, completion: guardCmd))
        #expect(store.session(for: "%3", hostId: host.id)?.state == .doneWorking(summary: "Done"))
        #expect(store.markRoomHandled(paneId: "%2", hostId: host.id, expectedWorkspacePane: doneIdentity, completion: guardCmd))
        #expect(store.session(for: "%2", hostId: host.id)?.state == .idle)
    }

    @Test("P2-2: RoomStore tracks and clears workflow completion watermarks including zero and count-only snapshots")
    func roomStoreTracksAndClearsWorkflowWatermarks() {
        let store = RoomStore()
        let hostID = UUID()
        let alert = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Legacy Flow",
            round: 1,
            completedAt: now
        )

        // Pre-upgrade unread alerts report watermark 0.
        store.handleStateUpdate(.init(
            pairId: "office",
            paneStates: [:],
            unreadCompletedWorkflows: [alert],
            unreadCompletedWorkflowWatermark: 0
        ))
        #expect(store.unreadCompletedWorkflowWatermarkByHost["office"] == 0)

        // Count-only snapshot retains its watermark.
        store.handleStateUpdate(.init(
            pairId: "office",
            paneStates: [:],
            unreadCompletedWorkflows: nil,
            unreadCompletedWorkflowCount: 7,
            unreadCompletedWorkflowWatermark: 42
        ))
        #expect(store.unreadCompletedWorkflowCountByHost["office"] == 7)
        #expect(store.unreadCompletedWorkflowWatermarkByHost["office"] == 42)

        // Clearing completed workflows removes the watermark.
        store.handleStateUpdate(.init(pairId: "office", paneStates: [:]))
        #expect(store.unreadCompletedWorkflowWatermarkByHost["office"] == nil)

        // clearRooms also removes the watermark.
        store.handleStateUpdate(.init(
            pairId: "office",
            paneStates: [:],
            unreadCompletedWorkflows: [alert],
            unreadCompletedWorkflowWatermark: 5
        ))
        #expect(store.unreadCompletedWorkflowWatermarkByHost["office"] == 5)
        store.clearRooms(for: "office")
        #expect(store.unreadCompletedWorkflowWatermarkByHost["office"] == nil)
    }

    @Test("Modern Host uses single bulk watermark RPC, count-only hostID lookup, conditional MarkHandled, and turn-less fallback")
    func remoteExecutorModernHostFlow() async throws {
        let host = pairedHost("office")
        let hostID = UUID()
        let sessionID = UUID()
        let turnPaneID = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let turnlessPaneID = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let turnCompletionID = UUID()
        let turnlessCompletionID = UUID()
        let turnPane = makePane(id: "%1", windowIndex: 0, identity: turnPaneID, completionID: turnCompletionID)
        let turnlessPane = makePane(
            id: "%2",
            windowIndex: 1,
            pluginID: "omp",
            identity: turnlessPaneID,
            completionTurn: nil,
            completionID: turnlessCompletionID
        )
        let alert = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Flow 1",
            round: 1,
            completedAt: now
        )

        let store = RoomStore()
        let snapshot = SessionStateMessage(
            pairId: host.id,
            paneStates: ["%1": turnPane, "%2": turnlessPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
            supportsWorkspaceInputIdentity: true,
            supportsConditionalMarkHandled: true,
            supportsAcknowledgeCompletedWorkflows: true,
            unreadCompletedWorkflows: [alert],
            unreadCompletedWorkflowCount: 99,
            unreadCompletedWorkflowWatermark: 99
        )
        store.handleStateUpdate(snapshot)
        let stateBox = ModernHostProbe()
        var inputState = ViewerWorkspaceInputState()
        inputState.update(snapshot)
        let capturedInputState = inputState

        let plan = CompletedAttentionClearPlan.remote(
            hosts: [host],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost,
            completedWorkflowWatermarks: store.unreadCompletedWorkflowWatermarkByHost
        )
        let target = try #require(plan.hosts.first)
        #expect(target.hasUnreadCompletedWorkflows && target.hasHiddenWorkflowOverflow && target.workflowWatermark == 99)
        #expect(target.completedAgentPanes.count == 2)

        let client = CompletedAttentionRemoteHostClient(
            pairID: host.id,
            hostName: host.displayName,
            isHostConnected: { true },
            hasReceivedSessionState: { true },
            hostAgentWorkflowVersion: { AgentWorkflowWire.version },
            supportsAcknowledgeCompletedWorkflows: { true },
            supportsConditionalMarkHandled: { true },
            supportsWorkspaceInputIdentity: { true },
            workspaceHostID: { hostID },
            paneBinding: { capturedInputState.binding(paneID: $0) },
            currentPaneState: { store.paneState(for: $0, hostId: host.id) },
            requestWorkflow: { op, expectedHostID in
                stateBox.workflowOps.append((op, expectedHostID))
                var resp = AgentWorkflowResponse(hostID: hostID)
                resp.acknowledgedNotificationCount = 99
                return resp
            },
            sendMarkHandled: { command, paneID, binding in
                stateBox.markCalls.append((command, paneID, binding))
                return .success(.success(for: UUID()))
            },
            applyLocalMarkHandled: { paneID, expectedWorkspacePane, completion in
                store.markRoomHandled(
                    paneId: paneID,
                    hostId: host.id,
                    expectedWorkspacePane: expectedWorkspacePane,
                    completion: completion
                )
            }
        )

        let errors = await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
        #expect(errors.isEmpty)
        try #require(stateBox.workflowOps.count == 1)
        #expect(stateBox.workflowOps[0].0 == .acknowledgeCompletedNotifications(upToSequence: 99))
        #expect(stateBox.workflowOps[0].1 == hostID)
        try #require(stateBox.markCalls.count == 2)
        #expect(stateBox.markCalls[0].1 == "%1" && stateBox.markCalls[0].0.expectedCompletionID == turnCompletionID && stateBox.markCalls[0].0.completedAttentionOnly == true)
        #expect(stateBox.markCalls[0].2 == .pane(pairID: host.id, hostID: hostID, identity: turnPaneID))
        #expect(stateBox.markCalls[1].1 == "%2" && !stateBox.markCalls[1].0.isConditional && stateBox.markCalls[1].0.expectedCompletionID == turnlessCompletionID && stateBox.markCalls[1].0.completedAttentionOnly == true)
        #expect(stateBox.markCalls[1].2 == .pane(pairID: host.id, hostID: hostID, identity: turnlessPaneID))
        #expect(store.session(for: "%1", hostId: host.id)?.state == .idle)
        #expect(store.session(for: "%2", hostId: host.id)?.state == .idle)

        // Count-only snapshot with no catalog or visible workflow targets resolves hostID via .runs(offset: 0).
        let countOnlyTarget = try #require(CompletedAttentionClearPlan.hostTarget(
            pairID: host.id,
            hostName: host.displayName,
            hostID: nil,
            panes: [],
            completedWorkflows: [],
            totalCompletedWorkflowCount: 5,
            completedWorkflowWatermark: 12
        ))
        let countOnlyProbe = ModernHostProbe()
        let countOnlyClient = CompletedAttentionRemoteHostClient(
            pairID: host.id,
            hostName: host.displayName,
            isHostConnected: { true },
            hasReceivedSessionState: { true },
            hostAgentWorkflowVersion: { AgentWorkflowWire.version },
            supportsAcknowledgeCompletedWorkflows: { true },
            supportsConditionalMarkHandled: { true },
            supportsWorkspaceInputIdentity: { false },
            workspaceHostID: { nil },
            paneBinding: { _ in .legacy(pairID: host.id) },
            currentPaneState: { _ in nil },
            requestWorkflow: { op, expectedHostID in
                countOnlyProbe.workflowOps.append((op, expectedHostID))
                return AgentWorkflowResponse(hostID: hostID)
            },
            sendMarkHandled: { _, _, _ in .success(.success(for: UUID())) },
            applyLocalMarkHandled: { _, _, _ in }
        )
        let countOnlyErrors = await CompletedAttentionClearExecutor.clearRemoteHost(countOnlyTarget, client: countOnlyClient)
        #expect(countOnlyErrors.isEmpty)
        try #require(countOnlyProbe.workflowOps.count == 2)
        #expect(countOnlyProbe.workflowOps[0].0 == .runs(offset: 0) && countOnlyProbe.workflowOps[0].1 == nil)
        #expect(countOnlyProbe.workflowOps[1].0 == .acknowledgeCompletedNotifications(upToSequence: 12) && countOnlyProbe.workflowOps[1].1 == hostID)
    }

    @Test("P2-3: Older Host falls back to per-item workflow ack, warns on overflow, and clears Agent tabs unconditionally")
    func remoteExecutorOlderHostFallback() async throws {
        let host = pairedHost("legacy", name: "Old Mac")
        let hostID = UUID()
        let alert1 = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Flow A",
            round: 1,
            completedAt: now
        )
        let alert2 = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Flow B",
            round: 1,
            completedAt: now.addingTimeInterval(-10)
        )
        let pane = makePane(id: "%5", identity: nil)
        let store = RoomStore()
        store.handleStateUpdate(.init(
            pairId: host.id,
            paneStates: ["%5": pane],
            unreadCompletedWorkflows: [alert1, alert2],
            unreadCompletedWorkflowCount: 55
        ))

        let plan = CompletedAttentionClearPlan.remote(
            hosts: [host],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost,
            completedWorkflowWatermarks: store.unreadCompletedWorkflowWatermarkByHost
        )
        let target = try #require(plan.hosts.first)

        let probe = ModernHostProbe()
        let client = CompletedAttentionRemoteHostClient(
            pairID: host.id,
            hostName: host.displayName,
            isHostConnected: { true },
            hasReceivedSessionState: { true },
            hostAgentWorkflowVersion: { AgentWorkflowWire.version },
            supportsAcknowledgeCompletedWorkflows: { false },
            supportsConditionalMarkHandled: { false },
            supportsWorkspaceInputIdentity: { false },
            workspaceHostID: { nil },
            paneBinding: { _ in .legacy(pairID: host.id) },
            currentPaneState: { store.paneState(for: $0, hostId: host.id) },
            requestWorkflow: { op, expectedHostID in
                probe.workflowOps.append((op, expectedHostID))
                return AgentWorkflowResponse(hostID: hostID)
            },
            sendMarkHandled: { command, paneID, binding in
                probe.markCalls.append((command, paneID, binding))
                return .success(.success(for: UUID()))
            },
            applyLocalMarkHandled: { paneID, expectedWorkspacePane, completion in
                store.markRoomHandled(
                    paneId: paneID,
                    hostId: host.id,
                    expectedWorkspacePane: expectedWorkspacePane,
                    completion: completion
                )
            }
        )

        let errors = await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
        #expect(probe.workflowOps.map(\.0) == [
            .acknowledgeNotification(runID: alert1.target.runID, eventID: alert1.target.eventID),
            .acknowledgeNotification(runID: alert2.target.runID, eventID: alert2.target.eventID),
        ])
        #expect(errors == ["Update Old Mac to clear remaining completed workflows."])
        try #require(probe.markCalls.count == 1)
        #expect(!probe.markCalls[0].0.isConditional && probe.markCalls[0].0.expectedCompletionID == nil && probe.markCalls[0].0.completedAttentionOnly == true)
        #expect(probe.markCalls[0].2 == .legacy(pairID: host.id))
        #expect(store.session(for: "%5", hostId: host.id)?.state == .idle)
    }

    @Test("P2-3: Modern Host protects turn-less OMP completion against an in-flight new reply while workflow ack runs")
    func modernHostProtectsTurnlessPaneAgainstInFlightNewReply() async throws {
        let host = pairedHost("office")
        let hostID = UUID()
        let sessionID = UUID()
        let ompIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let firstCompletionID = UUID()
        let secondCompletionID = UUID()
        let ompPane = makePane(
            id: "%1",
            windowIndex: 0,
            pluginID: "omp",
            state: .doneWorking(summary: "First reply"),
            identity: ompIdentity,
            completionTurn: nil,
            completionID: firstCompletionID
        )
        let alert = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Flow",
            round: 1,
            completedAt: now
        )
        let store = RoomStore()
        let snapshot = SessionStateMessage(
            pairId: host.id,
            paneStates: ["%1": ompPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
            supportsWorkspaceInputIdentity: true,
            supportsConditionalMarkHandled: true,
            supportsAcknowledgeCompletedWorkflows: true,
            unreadCompletedWorkflows: [alert],
            unreadCompletedWorkflowWatermark: 1
        )
        store.handleStateUpdate(snapshot)
        var inputState = ViewerWorkspaceInputState()
        inputState.update(snapshot)
        let capturedInputState = inputState

        let plan = CompletedAttentionClearPlan.remote(
            hosts: [host],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost,
            completedWorkflowWatermarks: store.unreadCompletedWorkflowWatermarkByHost
        )
        let target = try #require(plan.hosts.first)
        let probe = ModernHostProbe()

        // While workflow bulk ack is awaiting, OMP finishes a brand-new reply (completionID changes).
        let client = CompletedAttentionRemoteHostClient(
            pairID: host.id,
            hostName: host.displayName,
            isHostConnected: { true },
            hasReceivedSessionState: { true },
            hostAgentWorkflowVersion: { AgentWorkflowWire.version },
            supportsAcknowledgeCompletedWorkflows: { true },
            supportsConditionalMarkHandled: { true },
            supportsWorkspaceInputIdentity: { true },
            workspaceHostID: { hostID },
            paneBinding: { capturedInputState.binding(paneID: $0) },
            currentPaneState: { store.paneState(for: $0, hostId: host.id) },
            requestWorkflow: { op, expectedHostID in
                probe.workflowOps.append((op, expectedHostID))
                store.handleAgentStatus(.init(
                    pairId: host.id,
                    sessionId: "%1",
                    pluginId: "omp",
                    state: .working,
                    timestamp: self.now.addingTimeInterval(1)
                ))
                store.handleAgentStatus(.init(
                    pairId: host.id,
                    sessionId: "%1",
                    pluginId: "omp",
                    state: .doneWorking(summary: "Second reply"),
                    timestamp: self.now.addingTimeInterval(2),
                    completionID: secondCompletionID
                ))
                return AgentWorkflowResponse(hostID: hostID)
            },
            sendMarkHandled: { command, paneID, binding in
                probe.markCalls.append((command, paneID, binding))
                return .success(.success(for: UUID()))
            },
            applyLocalMarkHandled: { paneID, expectedWorkspacePane, completion in
                store.markRoomHandled(
                    paneId: paneID,
                    hostId: host.id,
                    expectedWorkspacePane: expectedWorkspacePane,
                    completion: completion
                )
            }
        )

        let errors = await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
        #expect(errors.isEmpty)
        #expect(probe.workflowOps.count == 1)
        // New reply already superseded firstCompletionID -> skipped cleanly without clearing Second reply.
        #expect(probe.markCalls.isEmpty)
        #expect(store.session(for: "%1", hostId: host.id)?.state == .doneWorking(summary: "Second reply"))
        #expect(store.session(for: "%1", hostId: host.id)?.completionID == secondCompletionID)
    }

    @Test("P2-3: Modern Host refuses unconditional clear when verifiable completion identity is missing")
    func modernHostRefusesUnconditionalClearWhenCompletionIdentityIsMissing() async throws {
        let host = pairedHost("office", name: "Office Mac")
        let hostID = UUID()
        let sessionID = UUID()
        let ompIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        // Simulates a pane on a modern Host lacking both `completionID` and `completionTurn`.
        let unverifiedPane = makePane(
            id: "%1",
            windowIndex: 0,
            pluginID: "omp",
            state: .doneWorking(summary: "Unverified"),
            identity: ompIdentity,
            completionTurn: nil,
            completionID: nil
        )
        let store = RoomStore()
        let snapshot = SessionStateMessage(
            pairId: host.id,
            paneStates: ["%1": unverifiedPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
            supportsWorkspaceInputIdentity: true,
            supportsConditionalMarkHandled: true,
            supportsAcknowledgeCompletedWorkflows: true
        )
        store.handleStateUpdate(snapshot)
        var inputState = ViewerWorkspaceInputState()
        inputState.update(snapshot)
        let capturedInputState = inputState

        let plan = CompletedAttentionClearPlan.remote(
            hosts: [host],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost
        )
        let target = try #require(plan.hosts.first)
        let probe = ModernHostProbe()
        let client = CompletedAttentionRemoteHostClient(
            pairID: host.id,
            hostName: host.displayName,
            isHostConnected: { true },
            hasReceivedSessionState: { true },
            hostAgentWorkflowVersion: { AgentWorkflowWire.version },
            supportsAcknowledgeCompletedWorkflows: { true },
            supportsConditionalMarkHandled: { true },
            supportsWorkspaceInputIdentity: { true },
            workspaceHostID: { hostID },
            paneBinding: { capturedInputState.binding(paneID: $0) },
            currentPaneState: { store.paneState(for: $0, hostId: host.id) },
            requestWorkflow: { _, _ in AgentWorkflowResponse(hostID: hostID) },
            sendMarkHandled: { command, paneID, binding in
                probe.markCalls.append((command, paneID, binding))
                return .success(.success(for: UUID()))
            },
            applyLocalMarkHandled: { paneID, expectedWorkspacePane, completion in
                store.markRoomHandled(
                    paneId: paneID,
                    hostId: host.id,
                    expectedWorkspacePane: expectedWorkspacePane,
                    completion: completion
                )
            }
        )

        let errors = await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
        #expect(probe.markCalls.isEmpty)
        #expect(store.session(for: "%1", hostId: host.id)?.state == .doneWorking(summary: "Unverified"))
        try #require(errors.count == 1)
        #expect(errors[0].contains("Office Mac"))

        // If a brand-new reply with a completionID supersedes the unverified state
        // mid-clear, the executor MUST NOT adopt and clear the new reply either.
        let newerID = UUID()
        let newerPane = makePane(
            id: "%1",
            windowIndex: 0,
            pluginID: "omp",
            state: .doneWorking(summary: "Brand new reply"),
            identity: ompIdentity,
            completionTurn: nil,
            completionID: newerID
        )
        store.handleStateUpdate(SessionStateMessage(
            pairId: host.id,
            paneStates: ["%1": newerPane],
            workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
            supportsWorkspaceInputIdentity: true,
            supportsConditionalMarkHandled: true,
            supportsAcknowledgeCompletedWorkflows: true
        ))
        let supersededErrors = await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
        #expect(supersededErrors.isEmpty)
        #expect(probe.markCalls.isEmpty)
        #expect(store.session(for: "%1", hostId: host.id)?.completionID == newerID)
    }

    @Test("P2-5: Modern Host clears switched conversation via completionID even before the full snapshot updates claudeSessionID")
    func modernHostClearsSwitchedConversationBeforeFullSnapshotArrives() async throws {
        let host = pairedHost("office", name: "Office Mac")
        let hostID = UUID()
        let sessionID = UUID()
        let paneIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let turnC = PluginWorkflowTurn(nativeTurnID: "turn-c", transcriptPath: "/tmp/session-c.jsonl")
        let completionIDC = UUID()

        let paneBIdle = makePane(
            id: "%1",
            windowIndex: 0,
            pluginID: "codex",
            state: .idle,
            identity: paneIdentity,
            conversationID: "session-B"
        )
        let paneCDoneOnHost = makePane(
            id: "%1",
            windowIndex: 0,
            pluginID: "codex",
            state: .doneWorking(summary: "C done"),
            identity: paneIdentity,
            conversationID: "session-C",
            completionTurn: turnC,
            completionID: completionIDC
        )
        let store = RoomStore()
        let initialSnapshot = SessionStateMessage(
            pairId: host.id,
            paneStates: ["%1": paneBIdle],
            workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
            supportsWorkspaceInputIdentity: true,
            supportsConditionalMarkHandled: true,
            supportsAcknowledgeCompletedWorkflows: true
        )
        store.handleStateUpdate(initialSnapshot)
        var inputState = ViewerWorkspaceInputState()
        inputState.update(initialSnapshot)
        let capturedInputState = inputState

        store.handleAgentStatus(.init(
            pairId: host.id,
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "C done"),
            timestamp: now,
            completionTurn: turnC,
            completionID: completionIDC,
            conversationID: "session-C"
        ))
        #expect(store.paneState(for: "%1", hostId: host.id)?.claudeSessionID == "session-B")

        let plan = CompletedAttentionClearPlan.remote(
            hosts: [host],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost
        )
        let target = try #require(plan.hosts.first)
        let probe = ModernHostProbe()
        let client = CompletedAttentionRemoteHostClient(
            pairID: host.id,
            hostName: host.displayName,
            isHostConnected: { true },
            hasReceivedSessionState: { true },
            hostAgentWorkflowVersion: { AgentWorkflowWire.version },
            supportsAcknowledgeCompletedWorkflows: { true },
            supportsConditionalMarkHandled: { true },
            supportsWorkspaceInputIdentity: { true },
            workspaceHostID: { hostID },
            paneBinding: { capturedInputState.binding(paneID: $0) },
            currentPaneState: { store.paneState(for: $0, hostId: host.id) },
            requestWorkflow: { _, _ in AgentWorkflowResponse(hostID: hostID) },
            sendMarkHandled: { command, paneID, binding in
                probe.markCalls.append((command, paneID, binding))
                #expect(command.matches(paneCDoneOnHost))
                return .success(.success(for: UUID()))
            },
            applyLocalMarkHandled: { paneID, expectedWorkspacePane, completion in
                store.markRoomHandled(
                    paneId: paneID,
                    hostId: host.id,
                    expectedWorkspacePane: expectedWorkspacePane,
                    completion: completion
                )
            }
        )

        let errors = await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
        #expect(errors.isEmpty)
        try #require(probe.markCalls.count == 1)
        #expect(probe.markCalls[0].0.expectedCompletionID == completionIDC)
        #expect(probe.markCalls[0].0.expectedInstance == nil)
        #expect(store.session(for: "%1", hostId: host.id)?.state == .idle)
    }

    @Test("P2-5: Conversation switch incremental completion ahead of full snapshot clears the same event instead of silently skipping", arguments: [true, false])
    func sessionSwitchIncrementalStatusAheadOfFullSnapshotClearsSameCompletion(modernCompletionIDHost: Bool) async throws {
        let host = pairedHost("office", name: "Office Mac")
        let hostID = UUID()
        let sessionID = UUID()
        let paneIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let turnC = PluginWorkflowTurn(nativeTurnID: "turn-c", transcriptPath: "/tmp/session-c.jsonl")
        let completionIDC: UUID? = modernCompletionIDHost ? UUID() : nil

        // Pane initially holds idle conversation B from an earlier snapshot.
        let paneBIdle = makePane(
            id: "%1",
            windowIndex: 0,
            pluginID: "codex",
            state: .idle,
            identity: paneIdentity,
            conversationID: "session-B",
            completionTurn: nil,
            completionID: nil
        )
        let alert = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Flow",
            round: 1,
            completedAt: now
        )

        let store = RoomStore()
        let initialSnapshot = SessionStateMessage(
            pairId: host.id,
            paneStates: ["%1": paneBIdle],
            workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
            supportsWorkspaceInputIdentity: true,
            supportsConditionalMarkHandled: true,
            supportsAcknowledgeCompletedWorkflows: modernCompletionIDHost,
            unreadCompletedWorkflows: [alert],
            unreadCompletedWorkflowWatermark: 1
        )
        store.handleStateUpdate(initialSnapshot)
        var inputState = ViewerWorkspaceInputState()
        inputState.update(initialSnapshot)
        let capturedInputState = inputState

        // Conversation C completes via incremental status BEFORE C's full snapshot arrives:
        // RoomStore updates completionTurn/completionID while claudeSessionID still says "session-B".
        store.handleAgentStatus(.init(
            pairId: host.id,
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "C done"),
            timestamp: now,
            completionTurn: turnC,
            completionID: completionIDC,
            conversationID: "session-C"
        ))
        #expect(store.paneState(for: "%1", hostId: host.id)?.claudeSessionID == "session-B")

        let plan = CompletedAttentionClearPlan.remote(
            hosts: [host],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost,
            completedWorkflowWatermarks: store.unreadCompletedWorkflowWatermarkByHost
        )
        let target = try #require(plan.hosts.first)
        let probe = ModernHostProbe()

        // Full snapshot for session-C arrives while workflow acknowledgement is in flight,
        // updating claudeSessionID to "session-C" for the exact same completion event.
        let paneCDone = makePane(
            id: "%1",
            windowIndex: 0,
            pluginID: "codex",
            state: .doneWorking(summary: "C done"),
            identity: paneIdentity,
            conversationID: "session-C",
            completionTurn: turnC,
            completionID: completionIDC
        )
        let client = CompletedAttentionRemoteHostClient(
            pairID: host.id,
            hostName: host.displayName,
            isHostConnected: { true },
            hasReceivedSessionState: { true },
            hostAgentWorkflowVersion: { AgentWorkflowWire.version },
            supportsAcknowledgeCompletedWorkflows: { modernCompletionIDHost },
            supportsConditionalMarkHandled: { true },
            supportsWorkspaceInputIdentity: { true },
            workspaceHostID: { hostID },
            paneBinding: { capturedInputState.binding(paneID: $0) },
            currentPaneState: { store.paneState(for: $0, hostId: host.id) },
            requestWorkflow: { op, expectedHostID in
                probe.workflowOps.append((op, expectedHostID))
                store.handleStateUpdate(SessionStateMessage(
                    pairId: host.id,
                    paneStates: ["%1": paneCDone],
                    workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
                    supportsWorkspaceInputIdentity: true,
                    supportsConditionalMarkHandled: true,
                    supportsAcknowledgeCompletedWorkflows: modernCompletionIDHost
                ))
                return AgentWorkflowResponse(hostID: hostID)
            },
            sendMarkHandled: { command, paneID, binding in
                probe.markCalls.append((command, paneID, binding))
                #expect(command.matches(paneCDone))
                return .success(.success(for: UUID()))
            },
            applyLocalMarkHandled: { paneID, expectedWorkspacePane, completion in
                store.markRoomHandled(
                    paneId: paneID,
                    hostId: host.id,
                    expectedWorkspacePane: expectedWorkspacePane,
                    completion: completion
                )
            }
        )

        let errors = await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
        #expect(errors.isEmpty)
        try #require(probe.markCalls.count == 1)
        if modernCompletionIDHost {
            #expect(probe.markCalls[0].0.expectedCompletionID == completionIDC)
        } else {
            #expect(probe.markCalls[0].0.expectedInstance?.conversationID == "session-C")
            #expect(probe.markCalls[0].0.expectedCompletion == turnC)
        }
        #expect(store.session(for: "%1", hostId: host.id)?.state == .idle)
    }

    @Test("P2-5: Unavailable workspace binding on a still-completed pane reports a retryable error instead of silent skip")
    func remoteExecutorReportsErrorWhenWorkspaceBindingIsUnavailableOnStillCompletedPane() async throws {
        let host = pairedHost("office", name: "Office Mac")
        let hostID = UUID()
        let sessionID = UUID()
        let stillThereID = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let vanishedID = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let stillTherePane = makePane(id: "%1", windowIndex: 0, identity: stillThereID, completionID: UUID())
        let vanishedPane = makePane(id: "%2", windowIndex: 1, identity: vanishedID, completionID: UUID())
        let alert = AgentWorkflowCompletedAlert(
            target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
            name: "Flow",
            round: 1,
            completedAt: now
        )

        let store = RoomStore()
        // Mixed/incomplete routing: catalog is nil while workflow supplies target.hostID and %1 remains Completed.
        let snapshot = SessionStateMessage(
            pairId: host.id,
            paneStates: ["%1": stillTherePane, "%2": vanishedPane],
            workspaceIdentity: nil,
            supportsWorkspaceInputIdentity: true,
            supportsConditionalMarkHandled: true,
            supportsAcknowledgeCompletedWorkflows: true,
            unreadCompletedWorkflows: [alert],
            unreadCompletedWorkflowWatermark: 1
        )
        store.handleStateUpdate(snapshot)
        #expect(store.workspaceCatalogsByHost[host.id] == nil)

        let plan = CompletedAttentionClearPlan.remote(
            hosts: [host],
            paneStates: store.paneStates,
            catalogs: store.workspaceCatalogsByHost,
            completedWorkflows: store.unreadCompletedWorkflowsByHost,
            completedWorkflowCounts: store.unreadCompletedWorkflowCountByHost,
            completedWorkflowWatermarks: store.unreadCompletedWorkflowWatermarkByHost
        )
        let target = try #require(plan.hosts.first)
        #expect(target.hostID == hostID)
        #expect(target.completedAgentPanes.map(\.paneId) == ["%1", "%2"])

        let probe = ModernHostProbe()
        let client = CompletedAttentionRemoteHostClient(
            pairID: host.id,
            hostName: host.displayName,
            isHostConnected: { true },
            hasReceivedSessionState: { true },
            hostAgentWorkflowVersion: { AgentWorkflowWire.version },
            supportsAcknowledgeCompletedWorkflows: { true },
            supportsConditionalMarkHandled: { true },
            supportsWorkspaceInputIdentity: { true },
            workspaceHostID: { nil },
            paneBinding: { _ in .unavailable },
            currentPaneState: { paneID in
                // %2 genuinely vanished before clearing; %1 is still present and Completed.
                paneID == "%2" ? nil : store.paneState(for: paneID, hostId: host.id)
            },
            requestWorkflow: { op, expectedHostID in
                probe.workflowOps.append((op, expectedHostID))
                return AgentWorkflowResponse(hostID: hostID)
            },
            sendMarkHandled: { command, paneID, binding in
                probe.markCalls.append((command, paneID, binding))
                return .success(.success(for: UUID()))
            },
            applyLocalMarkHandled: { paneID, expectedWorkspacePane, completion in
                store.markRoomHandled(
                    paneId: paneID,
                    hostId: host.id,
                    expectedWorkspacePane: expectedWorkspacePane,
                    completion: completion
                )
            }
        )

        let errors = await CompletedAttentionClearExecutor.clearRemoteHost(target, client: client)
        #expect(probe.workflowOps.count == 1)
        #expect(probe.markCalls.isEmpty)
        #expect(store.session(for: "%1", hostId: host.id)?.state == .doneWorking(summary: "Finished"))
        try #require(errors.count == 1)
        #expect(errors[0].contains("Office Mac"))

        // Contrast: when ONLY the vanished pane is targeted, it skips cleanly with no error.
        let vanishedOnly = CompletedAttentionClearPlan.HostTarget(
            pairID: host.id,
            hostName: host.displayName,
            hostID: hostID,
            hasUnreadCompletedWorkflows: false,
            workflowWatermark: nil,
            visibleWorkflowTargets: [],
            hasHiddenWorkflowOverflow: false,
            completedAgentPanes: target.completedAgentPanes.filter { $0.paneId == "%2" }
        )
        let vanishedErrors = await CompletedAttentionClearExecutor.clearRemoteHost(vanishedOnly, client: client)
        #expect(vanishedErrors.isEmpty)
    }

    @MainActor
    final private class ModernHostProbe {
        var workflowOps: [(ManageAgentWorkflows.Operation, UUID?)] = []
        var markCalls: [(MarkHandled, String, ViewerWorkspaceInputBinding?)] = []
    }

    @MainActor
    final private class ParallelClearProbe {
        var startedHosts: Set<String> = []
        var succeededHosts: [String] = []
        var hostAContinuation: CheckedContinuation<Void, Never>?
        var shouldFailHostB = true
        var reentrantCalled = false
    }

    @Test("Controller runs multiple Hosts in parallel, preserves partial success on failure, ignores re-entrancy, and supports retry")
    func controllerRunsInParallelHandlesPartialFailureAndRetry() async {
        let controller = CompletedAttentionClearController()
        let hostA = CompletedAttentionClearPlan.HostTarget(
            pairID: "host-a",
            hostName: "Office Mac",
            hostID: UUID(),
            hasUnreadCompletedWorkflows: true,
            workflowWatermark: 5,
            visibleWorkflowTargets: [],
            hasHiddenWorkflowOverflow: false,
            completedAgentPanes: []
        )
        let hostB = CompletedAttentionClearPlan.HostTarget(
            pairID: "host-b",
            hostName: "Home Mac",
            hostID: UUID(),
            hasUnreadCompletedWorkflows: true,
            workflowWatermark: 3,
            visibleWorkflowTargets: [],
            hasHiddenWorkflowOverflow: false,
            completedAgentPanes: []
        )
        let plan = CompletedAttentionClearPlan(hosts: [hostA, hostB])
        let probe = ParallelClearProbe()

        let clearTask = Task { @MainActor in
            await controller.clearAndWait(plan: plan) { target in
                probe.startedHosts.insert(target.pairID)
                if target.pairID == "host-a" {
                    await withCheckedContinuation { continuation in
                        probe.hostAContinuation = continuation
                    }
                    probe.succeededHosts.append(target.pairID)
                    return []
                }
                if probe.shouldFailHostB {
                    return ["Home Mac is offline."]
                }
                probe.succeededHosts.append(target.pairID)
                return []
            }
        }

        defer {
            let pending = probe.hostAContinuation
            probe.hostAContinuation = nil
            pending?.resume()
        }

        // Wait until both hosts have started concurrently (Host B started before Host A was released).
        let deadline = ContinuousClock.now + .seconds(2)
        while probe.startedHosts.count < 2 || probe.hostAContinuation == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(controller.isClearing)
        #expect(probe.startedHosts == ["host-a", "host-b"])

        // Re-entrancy while clearing is ignored.
        controller.clear(plan: plan) { _ in
            probe.reentrantCalled = true
            return []
        }
        #expect(!probe.reentrantCalled)

        let continuation = probe.hostAContinuation
        probe.hostAContinuation = nil
        continuation?.resume()
        await clearTask.value

        #expect(!controller.isClearing)
        #expect(probe.succeededHosts == ["host-a"])
        #expect(controller.errorMessage == "Home Mac is offline.")

        // Retrying clears the remaining failed host and removes the error.
        probe.shouldFailHostB = false
        await controller.clearAndWait(plan: CompletedAttentionClearPlan(hosts: [hostB])) { target in
            probe.succeededHosts.append(target.pairID)
            return []
        }
        #expect(probe.succeededHosts == ["host-a", "host-b"])
        #expect(controller.errorMessage == nil)
    }
}
