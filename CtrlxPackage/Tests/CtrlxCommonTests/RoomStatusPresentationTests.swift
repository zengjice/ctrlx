import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

struct RoomStatusPresentationTests {
    @Test("Async questions survive working updates, viewing and snapshot round trips")
    func asyncQuestionLifecycle() throws {
        var agent = AgentSession(paneId: "%1", pluginID: "codex", state: .working)
        agent.recordQuestion("session:first")
        agent.recordQuestion("session:first")
        agent.recordQuestion("session:second")
        agent.state = .working
        agent.markHandled()
        var pane = PaneState(paneId: "%1", sessionName: "work", agentSession: agent)
        pane = try JSONDecoder().decode(PaneState.self, from: JSONEncoder().encode(pane))
        #expect(pane.agentSession?.pendingQuestionIDs?.count == 2)
        #expect(pane.displayedState == .waiting)
        #expect([pane].pendingAttentionPanes.count == 1)
        #expect(RoomStatusPresentation(agent: pane.agentSession, cliState: nil, panes: [pane])?.indicator == .attention(.question))
        agent.resolveQuestion("session:first")
        #expect(agent.hasPendingQuestions && agent.isWorking)
        agent.resolveQuestion("session:second")
        pane.agentSession = agent
        #expect([pane].pendingAttentionPanes.isEmpty)
        #expect(RoomStatusPresentation(agent: agent, cliState: nil, panes: [pane])?.indicator == .working)
    }

    @Test("A terminal-only session shows waiting from its inactive pane")
    func inactiveTerminalPaneOverride() throws {
        let panes = [
            PaneState(paneId: "%1", sessionName: "work", isActive: true),
            PaneState(paneId: "%2", sessionName: "work", paneIndex: 1, cliSessionState: .waiting),
        ]
        let session = try #require(RemoteRoom.groupWindows(TmuxWindow.groupPanes(panes)).first)
        let active = try #require(session.activeWindow?.activePane)
        #expect(active.paneId == "%1")
        #expect(active.cliSessionState == nil)

        let status = RoomStatusPresentation(agent: session.agentSession, cliState: session.cliSessionState, panes: panes)
        #expect(status?.indicator == .attention(.other))
        #expect(status?.label == "Waiting for input")
    }

    @Test("Session rows show questions in either pane order and honor manual overrides", arguments: [false, true])
    func questionPriority(questionFirst: Bool) {
        let states: [AgentState] = [
            .doneWorking(summary: nil),
            .awaitingReplies(.init(questions: []), requestID: "question"),
        ]
        let panes = (questionFirst ? Array(states.reversed()) : states).enumerated().map { index, state in
            let id = "%\(index)"
            return PaneState(paneId: id, agentSession: .init(paneId: id, state: state))
        }
        let agent = panes.representativeAgentPane?.agentSession
        let question = RoomStatusPresentation(agent: agent, cliState: nil, panes: panes)
        #expect(question?.indicator == .attention(.question))
        #expect(question?.label == "Questions")

        for cliState in CLIRoomState.allCases {
            let overridden = RoomStatusPresentation(agent: agent, cliState: cliState, panes: panes)
            #expect(overridden == RoomStatusPresentation(cliState: cliState))
        }
    }

    @Test("Awaiting workflow step reply reports question attention even after viewing")
    func awaitingWorkflowStepReplyAttention() {
        let hostID = UUID()
        let devPaneID = UUID()
        let siblingPaneID = UUID()
        let devInstance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "r1",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: devPaneID),
            paneID: "%1", conversationID: "c1", displayName: "Dev", workingDirectory: "/work",
            capabilities: nil, readiness: .ready
        )
        let siblingInstance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 2, processRuntimeID: "r2",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: siblingPaneID),
            paneID: "%2", conversationID: "c2", displayName: "Review", workingDirectory: "/work",
            capabilities: nil, readiness: .ready
        )
        let node = AgentWorkflowNode(name: "Develop", agentInstanceID: devInstance.id, completion: .explicit)
        var run = AgentWorkflowRun(
            definition: .init(name: "Dev", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
            instances: [devInstance, siblingInstance], createdAt: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600)
        )
        let callID = UUID()
        var call = AgentWorkflowInvocation(
            id: callID, nodeID: node.id, round: 1,
            delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: devInstance.id, sources: [], input: .init()),
            createdAt: .now
        )
        call.instance = devInstance
        call.status = .running
        call.nativeTurnID = "t1"
        var turn = AgentWorkflowStepTurn(id: "t1", transcriptPath: "/mock", prompt: "Fix")
        turn.stopped = true
        call.stepTurn = turn
        run.invocations = [call]

        let statuses = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: hostID, attentionRunIDs: [])
        var devPane = PaneState(paneId: "%1", agentSession: .init(paneId: "%1", state: .idle), workspaceIdentity: devInstance.workspacePane)
        devPane.workflow = statuses[devInstance.workspacePane]
        var siblingPane = PaneState(paneId: "%2", agentSession: .init(paneId: "%2", state: .idle), workspaceIdentity: siblingInstance.workspacePane)
        siblingPane.workflow = statuses[siblingInstance.workspacePane]

        #expect(AgentAttention(pane: devPane) == .question)
        #expect(AgentAttention(panes: [siblingPane, devPane]) == .question)
        #expect(AgentAttention(pane: siblingPane) == nil)

        devPane.agentSession?.state = .awaitingPermission(.init(title: "Bash", description: "Run"), requestID: "req")
        #expect(AgentAttention(pane: devPane) == .other)
    }
}
