import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

@Suite("iOS Room workflow row selection")
struct RoomWorkflowPresentationTests {
    private let hostID = UUID()

    private func makeInstance(paneNum: Int, name: String) -> AgentWorkflowInstance {
        AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: Int32(100 + paneNum),
            processRuntimeID: "rt-\(paneNum)",
            workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%\(paneNum)",
            conversationID: "c-\(paneNum)",
            displayName: name,
            workingDirectory: "/work",
            capabilities: nil,
            readiness: .ready
        )
    }

    private func makePane(
        _ instance: AgentWorkflowInstance,
        workflow: AgentWorkflowPaneStatus?
    ) -> PaneState {
        var pane = PaneState(
            paneId: instance.paneID,
            sessionName: "ctrlx",
            agentSession: .init(paneId: instance.paneID, state: .idle),
            workspaceIdentity: instance.workspacePane
        )
        pane.workflow = workflow
        return pane
    }

    @Test("Same-run multi-pane selection prioritizes Waiting for reply > May be stuck > Needs attention > regular regardless of pane order", arguments: [false, true])
    func sameRunMultiPaneAttentionPriorityIsOrderIndependent(reversed: Bool) {
        let dev = makeInstance(paneNum: 1, name: "Dev")
        let rev = makeInstance(paneNum: 2, name: "Review")
        let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, completion: .explicit)
        let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: rev.id, completion: .explicit)
        let def = AgentWorkflowDefinition(
            name: "ctrlx Bugfix",
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [],
            entryNodeID: devNode.id
        )
        var run = AgentWorkflowRun(
            definition: def,
            instances: [dev, rev],
            createdAt: Date(),
            authorizationExpiresAt: .distantFuture
        )

        // 1. Waiting for reply (dev) vs stalled (rev) -> Waiting for reply wins in both orders.
        var awaitingCall = AgentWorkflowInvocation(
            id: UUID(), nodeID: devNode.id, round: 1,
            delivery: .init(runID: run.id, round: 1, invocationID: UUID(), toAgentID: dev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        awaitingCall.instance = dev
        awaitingCall.status = .running
        awaitingCall.nativeTurnID = "t-dev"
        var stoppedTurn = AgentWorkflowStepTurn(id: "t-dev", transcriptPath: "/mock", prompt: "Implement")
        stoppedTurn.stopped = true
        awaitingCall.stepTurn = stoppedTurn

        var stalledCall = AgentWorkflowInvocation(
            id: UUID(), nodeID: revNode.id, round: 1,
            delivery: .init(runID: run.id, round: 1, invocationID: UUID(), toAgentID: rev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        stalledCall.instance = rev
        stalledCall.status = .running
        stalledCall.nativeTurnID = "t-rev"
        stalledCall.stalledSince = Date().addingTimeInterval(-300)
        stalledCall.stallReason = "No progress for 5m."
        run.invocations = [awaitingCall, stalledCall]

        let awaitingAndStalled = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: hostID, attentionRunIDs: [])
        let pair1 = [
            makePane(dev, workflow: awaitingAndStalled[dev.workspacePane]),
            makePane(rev, workflow: awaitingAndStalled[rev.workspacePane]),
        ]
        let selected1 = RoomWorkflowPresentation.displayedStatuses(for: reversed ? Array(pair1.reversed()) : pair1)
        #expect(selected1.count == 1)
        #expect(selected1.first?.awaitingStepCompletion == true)

        // 2. Stalled (rev) vs generic needsAttention (dev) -> May be stuck wins in both orders.
        run.invocations = [stalledCall]
        let stalledAndNeedsAttention = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: hostID, attentionRunIDs: [run.id])
        let pair2 = [
            makePane(dev, workflow: stalledAndNeedsAttention[dev.workspacePane]),
            makePane(rev, workflow: stalledAndNeedsAttention[rev.workspacePane]),
        ]
        let selected2 = RoomWorkflowPresentation.displayedStatuses(for: reversed ? Array(pair2.reversed()) : pair2)
        #expect(selected2.count == 1)
        #expect(selected2.first?.stalled == true)

        // 3. Stalled (rev) vs regular running (dev) -> May be stuck wins in both orders.
        let stalledAndRegular = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: hostID, attentionRunIDs: [])
        let pair3 = [
            makePane(dev, workflow: stalledAndRegular[dev.workspacePane]),
            makePane(rev, workflow: stalledAndRegular[rev.workspacePane]),
        ]
        let selected3 = RoomWorkflowPresentation.displayedStatuses(for: reversed ? Array(pair3.reversed()) : pair3)
        #expect(selected3.count == 1)
        #expect(selected3.first?.stalled == true)

        // 4. Generic needsAttention vs regular running (same run) -> needsAttention wins in both orders.
        run.invocations = []
        let attentionStatus = AgentWorkflowPaneStatus(run: run, hostID: hostID, needsAttention: true, paneID: dev.workspacePane.paneID)
        let regularStatus = AgentWorkflowPaneStatus(run: run, hostID: hostID, needsAttention: false, paneID: rev.workspacePane.paneID)
        let pair4 = [
            makePane(dev, workflow: attentionStatus),
            makePane(rev, workflow: regularStatus),
        ]
        let selected4 = RoomWorkflowPresentation.displayedStatuses(for: reversed ? Array(pair4.reversed()) : pair4)
        #expect(selected4.count == 1)
        #expect(selected4.first?.needsAttention == true)

        // 5. Waiting on background vs regular running -> Waiting on background wins (still blue / not needsAttention);
        //    May be stuck vs Waiting on background -> May be stuck wins; Needs attention vs Waiting on background -> Needs attention wins.
        var bgCall = AgentWorkflowInvocation(
            id: UUID(), nodeID: devNode.id, round: 1,
            delivery: .init(runID: run.id, round: 1, invocationID: UUID(), toAgentID: dev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        bgCall.instance = dev
        bgCall.status = .running
        bgCall.nativeTurnID = "t-bg"
        var plainCall = AgentWorkflowInvocation(
            id: UUID(), nodeID: revNode.id, round: 1,
            delivery: .init(runID: run.id, round: 1, invocationID: UUID(), toAgentID: rev.id, sources: [], input: .init()),
            createdAt: Date()
        )
        plainCall.instance = rev
        plainCall.status = .running
        plainCall.nativeTurnID = "t-plain"
        run.invocations = [bgCall, plainCall]
        let bgAndRegular = AgentWorkflowPaneStatus.presentations(
            runs: [run], hostID: hostID, attentionRunIDs: [], backgroundWaitingInvocationIDs: [bgCall.id]
        )
        let pair5 = [
            makePane(dev, workflow: bgAndRegular[dev.workspacePane]),
            makePane(rev, workflow: bgAndRegular[rev.workspacePane]),
        ]
        let selected5 = RoomWorkflowPresentation.displayedStatuses(for: reversed ? Array(pair5.reversed()) : pair5)
        #expect(selected5.count == 1)
        #expect(selected5.first?.waitingForBackgroundWork == true)
        #expect(selected5.first?.needsAttention == false)

        run.invocations = [bgCall, stalledCall]
        let bgAndStalled = AgentWorkflowPaneStatus.presentations(
            runs: [run], hostID: hostID, attentionRunIDs: [], backgroundWaitingInvocationIDs: [bgCall.id]
        )
        let pair6 = [
            makePane(dev, workflow: bgAndStalled[dev.workspacePane]),
            makePane(rev, workflow: bgAndStalled[rev.workspacePane]),
        ]
        let selected6 = RoomWorkflowPresentation.displayedStatuses(for: reversed ? Array(pair6.reversed()) : pair6)
        #expect(selected6.count == 1)
        #expect(selected6.first?.stalled == true)

        // R6: `.finishing` run waiting on background still ranks above regular pane and reports "Waiting on background".
        var finishingRun = run
        finishingRun.status = .finishing
        finishingRun.invocations = [bgCall, plainCall]
        let finishingBg = AgentWorkflowPaneStatus.presentations(
            runs: [finishingRun], hostID: hostID, attentionRunIDs: [], backgroundWaitingInvocationIDs: [bgCall.id]
        )
        let pair7 = [
            makePane(dev, workflow: finishingBg[dev.workspacePane]),
            makePane(rev, workflow: finishingBg[rev.workspacePane]),
        ]
        let selected7 = RoomWorkflowPresentation.displayedStatuses(for: reversed ? Array(pair7.reversed()) : pair7)
        #expect(selected7.count == 1)
        #expect(selected7.first?.waitingForBackgroundWork == true)
        #expect(selected7.first?.title == "Waiting on background")
    }

    @Test("Distinct active runs stay separate and terminal runs are filtered out")
    func distinctRunsDisplayIndependentlyAndTerminalRunsStayHidden() {
        let a = makeInstance(paneNum: 1, name: "A")
        let b = makeInstance(paneNum: 2, name: "B")
        let c = makeInstance(paneNum: 3, name: "C")
        let d = makeInstance(paneNum: 4, name: "D")

        func makeRun(name: String, instance: AgentWorkflowInstance, status: AgentWorkflowRunStatus) -> AgentWorkflowRun {
            let node = AgentWorkflowNode(name: "Step", agentInstanceID: instance.id)
            var run = AgentWorkflowRun(
                definition: .init(name: name, hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
                instances: [instance],
                createdAt: Date(),
                authorizationExpiresAt: .distantFuture
            )
            run.status = status
            return run
        }

        let runBeta = makeRun(name: "ctrlx performance", instance: a, status: .running)
        let runAlpha = makeRun(name: "ctrlx Bugfix", instance: b, status: .paused)
        let runAlphaSecond = makeRun(name: "ctrlx Bugfix", instance: a, status: .running)
        let runCompleted = makeRun(name: "ctrlx done", instance: c, status: .completed)
        let runEnded = makeRun(name: "ctrlx stopped", instance: d, status: .ended)

        let panes = [
            makePane(a, workflow: AgentWorkflowPaneStatus(run: runBeta, hostID: hostID, paneID: a.workspacePane.paneID)),
            makePane(b, workflow: AgentWorkflowPaneStatus(run: runAlpha, hostID: hostID, paneID: b.workspacePane.paneID)),
            makePane(makeInstance(paneNum: 5, name: "E"), workflow: AgentWorkflowPaneStatus(run: runAlphaSecond, hostID: hostID)),
            makePane(c, workflow: AgentWorkflowPaneStatus(run: runCompleted, hostID: hostID, needsAttention: true, paneID: c.workspacePane.paneID)),
            makePane(d, workflow: AgentWorkflowPaneStatus(run: runEnded, hostID: hostID, paneID: d.workspacePane.paneID)),
        ]
        let displayed = RoomWorkflowPresentation.displayedStatuses(for: panes)
        let expectedAlphaIDs = [runAlpha.id, runAlphaSecond.id].sorted { $0.uuidString < $1.uuidString }
        #expect(displayed.map(\.name) == ["ctrlx Bugfix", "ctrlx Bugfix", "ctrlx performance"])
        #expect(displayed.map(\.runID) == expectedAlphaIDs + [runBeta.id])
    }

    @Test("Same-name workflows sort deterministically by executing Agent name with current room prefix stripped")
    func sameNameWorkflowsSortByExecutingAgentName() {
        let devZ = makeInstance(paneNum: 1, name: "ctrlx · ux dev")
        let devA = makeInstance(paneNum: 2, name: "ctrlx · alpha dev")
        let nodeZ = AgentWorkflowNode(name: "Repair", agentInstanceID: devZ.id)
        let nodeA = AgentWorkflowNode(name: "Review", agentInstanceID: devA.id)

        var runZ = AgentWorkflowRun(
            definition: .init(name: "general feature", hostID: hostID, nodes: [nodeZ], edges: [], entryNodeID: nodeZ.id),
            instances: [devZ], createdAt: Date(), authorizationExpiresAt: .distantFuture
        )
        var callZ = AgentWorkflowInvocation(
            id: UUID(), nodeID: nodeZ.id, round: 1,
            delivery: .init(runID: runZ.id, round: 1, invocationID: UUID(), toAgentID: devZ.id, sources: [], input: .init()),
            createdAt: Date()
        )
        callZ.instance = devZ
        callZ.status = .running
        runZ.invocations = [callZ]

        var runA = AgentWorkflowRun(
            definition: .init(name: "general feature", hostID: hostID, nodes: [nodeA], edges: [], entryNodeID: nodeA.id),
            instances: [devA], createdAt: Date(), authorizationExpiresAt: .distantFuture
        )
        runA.round = 2
        var callA = AgentWorkflowInvocation(
            id: UUID(), nodeID: nodeA.id, round: 2,
            delivery: .init(runID: runA.id, round: 2, invocationID: UUID(), toAgentID: devA.id, sources: [], input: .init()),
            createdAt: Date()
        )
        callA.instance = devA
        callA.status = .running
        runA.invocations = [callA]

        let panes = [
            makePane(devZ, workflow: AgentWorkflowPaneStatus(run: runZ, hostID: hostID, paneID: devZ.workspacePane.paneID)),
            makePane(devA, workflow: AgentWorkflowPaneStatus(run: runA, hostID: hostID, paneID: devA.workspacePane.paneID)),
        ]
        let displayed = RoomWorkflowPresentation.displayedStatuses(for: panes, roomName: "ctrlx")
        #expect(displayed.map(\.activeAgentNames) == [["ctrlx · alpha dev"], ["ctrlx · ux dev"]])
    }
}
