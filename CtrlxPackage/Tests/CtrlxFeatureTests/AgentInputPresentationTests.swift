import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

@Suite("Agent input presentation")
struct AgentInputPresentationTests {
    @Test("Disconnecting clears Home protection without losing the selection needed after reconnect")
    @MainActor
    func disconnectAndReconnect() throws {
        let store = RoomStore()
        let pane = PaneState(paneId: "%1", sessionName: "work")
        let snapshot = SessionStateMessage(pairId: "host", paneStates: [pane.paneId: pane])
        store.handleStateUpdate(snapshot)
        let window = try #require(store.windows(for: "host").first)
        let activePaneID = pane.paneId
        let chatPaneIDs: Set<String> = [activePaneID]
        #expect(AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: window,
            activePaneID: activePaneID, chatPaneIDs: chatPaneIDs
        ))

        store.clearRooms(for: "host")
        #expect(store.windows(for: "host").isEmpty)
        #expect(WindowSelectionReconciliation.resolve(
            selectedWindowId: window.id, candidates: [], selectedPaneId: activePaneID
        ) == .unchanged)
        #expect(!AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: store.windows(for: "host").first,
            activePaneID: activePaneID, chatPaneIDs: chatPaneIDs
        ))

        store.handleStateUpdate(snapshot)
        let restored = try #require(store.windows(for: "host").first)
        #expect(AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: restored,
            activePaneID: activePaneID, chatPaneIDs: chatPaneIDs
        ))
    }

    @Test("A surviving window cannot use a removed pane's Chat preference")
    func removedPane() throws {
        let window = try #require(TmuxWindow.groupPanes([
            PaneState(paneId: "%1", sessionName: "work"),
        ]).first)
        #expect(!AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: window,
            activePaneID: "%2", chatPaneIDs: ["%1", "%2"]
        ))
    }

    @Test("Only the focused Chat split pane protects the Home gesture", arguments: ["%1", "%2", nil] as [String?])
    func focusedSplitPane(activePaneID: String?) throws {
        let window = try #require(TmuxWindow.groupPanes([
            PaneState(paneId: "%1", sessionName: "work", isActive: true),
            PaneState(paneId: "%2", sessionName: "work", paneIndex: 1),
        ]).first)
        #expect(AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: window,
            activePaneID: activePaneID, chatPaneIDs: ["%2"]
        ) == (activePaneID == "%2"))
    }

    @Test("Hidden screens, resource tabs and Terminal mode keep the system default")
    func otherSurfaces() throws {
        let window = try #require(TmuxWindow.groupPanes([
            PaneState(paneId: "%1", sessionName: "work"),
        ]).first)
        #expect(!AgentInputPresentation.defersHomeGesture(
            isViewVisible: false, visibleWindow: window,
            activePaneID: "%1", chatPaneIDs: ["%1"]
        ))
        #expect(!AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: nil,
            activePaneID: "%1", chatPaneIDs: ["%1"]
        ))
        #expect(!AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: window,
            activePaneID: "%1", chatPaneIDs: []
        ))
    }

    @Test("Quick input follows its setting and keyboard mode")
    func quickInputVisibility() {
        #expect(!AgentInputPresentation.showsResponseForm(
            isBlocking: false,
            quickInputEnabled: false,
            keyboardActive: false
        ))
        #expect(AgentInputPresentation.showsResponseForm(
            isBlocking: false,
            quickInputEnabled: true,
            keyboardActive: false
        ))
        #expect(!AgentInputPresentation.showsResponseForm(
            isBlocking: false,
            quickInputEnabled: true,
            keyboardActive: true
        ))
    }

    @Test("Blocking forms remain visible in every input mode")
    func blockingFormVisibility() {
        #expect(AgentInputPresentation.showsResponseForm(
            isBlocking: true,
            quickInputEnabled: false,
            keyboardActive: true
        ))
        #expect(AgentInputPresentation.showsResponseForm(
            isBlocking: true,
            quickInputEnabled: true,
            keyboardActive: false
        ))
    }

    @Test("Terminal mode suppresses visual AskUserQuestion popups while keeping approvals and quick reply")
    func terminalResponseFormSuppressesQuestionsOnly() {
        let question = AgentResponseRequest.askUserQuestion(AskUserQuestionRequest(questions: [
            .init(
                id: "q1",
                question: "Pick a target",
                header: "Target",
                options: [.init(id: "opt1", label: "Mac", description: "macOS app")],
                multiSelect: false
            ),
        ]))
        let permission = AgentResponseRequest.permission(PermissionRequest(title: "Run", description: "Allow command?"))
        let plan = AgentResponseRequest.approvePlan(ApprovePlanRequest(title: "Plan", plan: "1. Edit"))
        let prompt = AgentResponseRequest.prompt(PromptRequest(title: "Continue"))
        let reply = AgentResponseRequest.replyAfterStop(ReplyAfterStopRequest(title: "Reply", summary: "Done"))

        #expect(!AgentInputPresentation.supportsTerminalResponseForm(question))
        for quickInput in [false, true] {
            for keyboardActive in [false, true] {
                #expect(!AgentInputPresentation.showsResponseForm(
                    for: question,
                    quickInputEnabled: quickInput,
                    keyboardActive: keyboardActive
                ))
            }
        }

        #expect(AgentInputPresentation.supportsTerminalResponseForm(permission))
        #expect(AgentInputPresentation.showsResponseForm(for: permission, quickInputEnabled: false, keyboardActive: true))
        #expect(AgentInputPresentation.supportsTerminalResponseForm(plan))
        #expect(AgentInputPresentation.showsResponseForm(for: plan, quickInputEnabled: false, keyboardActive: true))
        #expect(AgentInputPresentation.supportsTerminalResponseForm(prompt))
        #expect(AgentInputPresentation.showsResponseForm(for: prompt, quickInputEnabled: true, keyboardActive: false))
        #expect(!AgentInputPresentation.showsResponseForm(for: prompt, quickInputEnabled: false, keyboardActive: true))
        #expect(AgentInputPresentation.supportsTerminalResponseForm(reply))
        #expect(AgentInputPresentation.showsResponseForm(for: reply, quickInputEnabled: true, keyboardActive: false))
        #expect(!AgentInputPresentation.showsResponseForm(for: reply, quickInputEnabled: true, keyboardActive: true))
        #expect(!AgentInputPresentation.showsResponseForm(for: reply, quickInputEnabled: false, keyboardActive: false))
    }

    @Test("Paused workflow attention banner yields to an open blocking form and reappears after dismissal")
    @MainActor
    func workflowBannerCoordinationWithBlockingForm() {
        let hostID = UUID()
        let pane = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let agent = AgentWorkflowInstance(
            hostID: hostID, pluginID: "antigravity", processID: 1, processRuntimeID: "rt",
            workspacePane: pane, paneID: "%1", conversationID: "conv", displayName: "Orbie dev",
            workingDirectory: "/work", capabilities: .init(maximumInputBytes: 10_000), readiness: .ready
        )
        let node = AgentWorkflowNode(name: "Develop", agentInstanceID: agent.id, completion: .explicit)
        let definition = AgentWorkflowDefinition(name: "ctrlx orbie dev", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)

        var pausedRun = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600))
        pausedRun.status = .paused
        let pausedAttention = AgentWorkflowPaneStatus(run: pausedRun, hostID: hostID, needsAttention: true, paneID: pane.paneID)
        #expect(!AgentInputPresentation.showsWorkflowBanner(for: pausedAttention, showingBlockingResponseForm: true))
        #expect(AgentInputPresentation.showsWorkflowBanner(for: pausedAttention, showingBlockingResponseForm: false))

        var runningRun = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600))
        let runningQuiet = AgentWorkflowPaneStatus(run: runningRun, hostID: hostID, needsAttention: false, paneID: pane.paneID)
        #expect(!AgentInputPresentation.showsWorkflowBanner(for: runningQuiet, showingBlockingResponseForm: false))

        let callID = UUID()
        var call = AgentWorkflowInvocation(id: callID, nodeID: node.id, round: 1, delivery: .init(runID: runningRun.id, round: 1, invocationID: callID, toAgentID: agent.id, sources: [], input: .init(text: "Task")), createdAt: .now)
        call.instance = agent
        call.status = .running
        var turn = AgentWorkflowStepTurn(id: "turn", transcriptPath: "/tmp/t", prompt: "Task")
        turn.stopped = true
        call.stepTurn = turn
        runningRun.invocations = [call]
        let awaitingCompletion = AgentWorkflowPaneStatus(run: runningRun, hostID: hostID, needsAttention: false, paneID: pane.paneID)
        #expect(AgentInputPresentation.showsWorkflowBanner(for: awaitingCompletion, showingBlockingResponseForm: true))

        var interruptedRun = pausedRun
        call.interruptedTurnID = "turn"
        interruptedRun.invocations = [call]
        let interrupted = AgentWorkflowPaneStatus(run: interruptedRun, hostID: hostID, needsAttention: true, paneID: pane.paneID)
        #expect(AgentInputPresentation.showsWorkflowBanner(for: interrupted, showingBlockingResponseForm: true))
    }

    @Test("Question response form omits blank headers, normalizes non-empty ones, and caps saved Other preview lines")
    @MainActor
    func questionHeaderNormalization() {
        #expect(AskUserQuestionResponseView.normalizedHeader("") == nil)
        #expect(AskUserQuestionResponseView.normalizedHeader("   \n\t ") == nil)
        #expect(AskUserQuestionResponseView.normalizedHeader(" Streaming ") == "STREAMING")
        #expect((1...4).contains(AskUserQuestionResponseView.otherPreviewLineLimit))
    }
}
