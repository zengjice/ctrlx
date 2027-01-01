import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import OpenCodePluginCore
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

struct AgentWorkflowFinishTests {
    private struct Fixture: Sendable {
        let directory: URL
        let store: AgentWorkflowStore
        let service: AgentWorkflowAgentService
        let instance: AgentWorkflowInstance
        let run: AgentWorkflowRun
        let invocation: AgentWorkflowInvocation
        let peer: PluginIngressPeer

        func request(id: UUID? = nil, reason: String = "Review passed", method: String = "workflow.finish") -> JSONRPCRequest {
            .init(id: UUID().uuidString, method: method, params: [
                "invocationId": .string((id ?? invocation.id).uuidString), "reason": .string(reason),
            ])
        }
    }

    private func fixture(
        allowsFinish: Bool = true,
        completion: AgentWorkflowNode.Completion = .replyEnded,
        loop: Bool = false,
        afterLoop: Bool = false,
        maximumRounds: Int = 5,
        notifyOnAgentCompletion: Bool? = nil,
        onCompleted: @escaping @Sendable (AgentWorkflowRun) -> Void = { _ in },
        inspect: @escaping @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance = { $0 },
        synchronizeEvents: @escaping @Sendable (UUID) async throws -> Void = { _ in }
    ) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-finish-\(UUID())")
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID, onCompleted: onCompleted)
        let instance = try #require(await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "conversation", displayName: "Reviewer", workingDirectory: directory.path,
            capabilities: .init(maximumInputBytes: 10_000), readiness: .ready
        )]).first)
        let node = AgentWorkflowNode(name: "Reviewer", agentInstanceID: instance.id, allowsFinish: allowsFinish, completion: completion)
        var draft = AgentWorkflowDefinition(
            name: "Review", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
            loop: loop ? .init(finalNodeID: node.id, maximumRounds: maximumRounds) : nil
        )
        if afterLoop {
            let repair = AgentWorkflowNode(name: "Repair", content: .init(text: "Fix findings"))
            let summary = AgentWorkflowNode(name: "Summary", content: .init(text: "Summarize review"))
            let handoff = AgentWorkflowNode(name: "Handoff", content: .init(text: "Final handoff"))
            draft.nodes += [repair, summary, handoff]
            draft.edges = [
                .init(source: node.id, target: repair.id),
                .init(source: node.id, target: summary.id),
                .init(source: summary.id, target: handoff.id),
            ]
            draft.loop = .init(finalNodeID: repair.id, maximumRounds: maximumRounds, entryNodeID: node.id, exitNodeID: summary.id)
        }
        draft.notifyOnAgentCompletion = notifyOnAgentCompletion
        let definition = try await store.saveDefinition(draft, expectedRevision: nil)
        let transcriptPath: String
        if afterLoop {
            let transcript = directory.appendingPathComponent("native.jsonl")
            try Data("""
            {"type":"session_meta","payload":{"id":"conversation"}}
            {"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-1"}}

            """.utf8).write(to: transcript)
            transcriptPath = transcript.path
        } else {
            transcriptPath = "/fixture/native.jsonl"
        }
        let run = try await store.start(
            definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(),
            now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let active = try await store.update(runID: run.id) {
            let invocation = try $0.prepareInvocation(nodeID: node.id, now: Date())
            try $0.beginWriting(invocationID: invocation.id, instance: instance, now: Date())
            try $0.accept(invocationID: invocation.id, instance: instance, nativeTurnID: "turn-1", transcriptPath: transcriptPath)
        }
        let peer = try #require(PluginIngressPeer.capture(peerPID: 11, userID: 501) { pid in
            switch pid {
            case 11: .init(processID: 11, parentProcessID: 10, userID: 501, startSeconds: 101, startMicroseconds: 0)
            case 10: .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            default: nil
            }
        })
        return try .init(
            directory: directory, store: store,
            service: AgentWorkflowAgentService(store: store, inspect: inspect, synchronizeEvents: synchronizeEvents, provider: { _ in CodexPluginCore() }),
            instance: instance, run: active, invocation: #require(active.invocations.first), peer: peer
        )
    }

    @Test(arguments: ["workflow.completeStep", "workflow.exitLoop", "workflow.finish"])
    func confirmedCallerDoesNotWaitForUnrelatedCatalogRefresh(method: String) async throws {
        let f = try await fixture(allowsFinish: method == "workflow.finish", completion: .explicit, afterLoop: method == "workflow.exitLoop")
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let inspections = LockIsolated(0)
        let service = AgentWorkflowAgentService(store: f.store, inspect: {
            inspections.withValue { $0 += 1 }
            return $0
        }, synchronizeEvents: { _ in }, refreshInstances: {
            Issue.record("A known caller must not refresh unrelated Agents")
            throw AgentWorkflowCatalogChanged()
        }, provider: { _ in CodexPluginCore() })
        var request = f.request(method: method)
        if method == "workflow.completeStep" {
            request = .init(id: UUID().uuidString, method: method, params: ["invocationId": .string(f.invocation.id.uuidString)])
        }
        let response = await service.handle(request, peer: f.peer)
        #expect(response.ok, "\(response.error?.message ?? "")")
        #expect(inspections.value > 0)
        let saved = try await f.store.snapshot().runs[0]
        #expect(saved.invocations[0].stepTurn?.completionRequested == true)
        #expect(saved.invocations[0].result == nil, "The final native reply still requires verification")
    }

    @Test
    func statusReadsOnlyTheCallersInvocationWithoutMutation() async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let request = JSONRPCRequest(id: "status", method: "workflow.status", params: ["invocationId": .string(f.invocation.id.uuidString)])
        let before = try await f.store.snapshot()
        let response = await f.service.handle(request, peer: f.peer)
        #expect(response.ok && response.result?["status"] == .string("running"))
        #expect(response.result?["nativeAccepted"] == .bool(true) && response.result?["completionRequested"] == .bool(false))
        #expect(await f.service.handle(request, peer: nil).error?.code == "workflow_denied")
        let wrong = JSONRPCRequest(id: "wrong", method: "workflow.status", params: ["invocationId": .string(UUID().uuidString)])
        #expect(await f.service.handle(wrong, peer: f.peer).error?.code == "workflow_denied")
        let replaced = AgentWorkflowAgentService(store: f.store, inspect: { instance in
            var current = instance
            current.conversationID = "another-conversation"
            return current
        }, synchronizeEvents: { _ in })
        #expect(await replaced.handle(request, peer: f.peer).error?.code == "workflow_denied")
        #expect(try await f.store.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func skippingCatalogRefreshStillRejectsAnUnverifiedCaller(changedConversation: Bool) async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let service = AgentWorkflowAgentService(store: f.store, inspect: { instance in
            if !changedConversation {
                throw AgentWorkflowInspectionUnavailable()
            }
            var changed = instance
            changed.conversationID = "another-conversation"
            return changed
        }, synchronizeEvents: { _ in }, refreshInstances: {
            Issue.record("The current writer is already present in the catalog")
        })
        let before = try await f.store.snapshot()
        #expect(await !service.handle(f.request(), peer: f.peer).ok)
        #expect(try await f.store.snapshot() == before)
    }

    @Test
    func anUnknownCallerStillRequiresDiscoveryAndOwnership() async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let stranger = try #require(PluginIngressPeer.capture(peerPID: 99, userID: 501) { pid in
            pid == 99 ? .init(processID: 99, parentProcessID: 1, userID: 501, startSeconds: 200, startMicroseconds: 0) : nil
        })
        let refreshes = LockIsolated(0)
        let service = AgentWorkflowAgentService(store: f.store, inspect: {
            Issue.record("A foreign caller must not inspect this invocation")
            return $0
        }, synchronizeEvents: { _ in }, refreshInstances: { refreshes.withValue { $0 += 1 } })
        let before = try await f.store.snapshot()
        #expect(await service.handle(f.request(), peer: stranger).error?.code == "workflow_denied")
        #expect(refreshes.value == 1)
        #expect(try await f.store.snapshot() == before)
    }

    @Test("Reply-end completion acknowledges complete-step without changing the run", arguments: [
        AgentWorkflowRunStatus.running, .paused, .completed, .ended,
    ])
    func automaticCompletionIsInformational(status: AgentWorkflowRunStatus) async throws {
        let f = try await fixture(allowsFinish: false, synchronizeEvents: { _ in
            Issue.record("An informational acknowledgement must not wait for receipt verification")
            throw AgentWorkflowError("The Agent's current turn is awaiting receipt verification.")
        })
        defer { try? FileManager.default.removeItem(at: f.directory) }
        if status != .running {
            try await f.store.update(runID: f.run.id) {
                switch status {
                case .paused: $0.pause(reason: "Operator pause")
                case .completed:
                    try $0.succeed(.init(invocationID: f.invocation.id, nativeTurnID: "turn-1", text: "Verified answer", completedAt: .now), instance: f.instance, now: .now)
                case .ended: $0.end()
                default: Issue.record("Unexpected test status")
                }
            }
        }
        let before = try await f.store.snapshot().runs[0]
        let ledger = f.directory.appendingPathComponent("ledger.json")
        let bytes = try Data(contentsOf: ledger)
        let request = JSONRPCRequest(id: "step", method: "workflow.completeStep", params: ["invocationId": .string(f.invocation.id.uuidString)])
        for _ in 0..<2 {
            let response = await f.service.handle(request, peer: f.peer)
            #expect(response.ok)
            #expect(response.result?["status"] == .string(status.rawValue))
            #expect(response.result?["message"]?.stringValue?.contains("automatically") == true)
            #expect(try await f.store.snapshot().runs[0] == before)
            #expect(try Data(contentsOf: ledger) == bytes)
        }
        if status == .running || status == .paused {
            #expect(before.invocations[0].result == nil && before.invocations[0].stepTurn == nil)
            let completed = try await f.store.update(runID: f.run.id) {
                try $0.succeed(.init(invocationID: f.invocation.id, nativeTurnID: "turn-1", text: "Final answer", completedAt: .now), instance: f.instance, now: .now)
            }
            #expect(completed.invocations[0].status == .succeeded)
            #expect(completed.status == (status == .paused ? .paused : .completed))
        }
    }

    @Test("Reply-end complete-step still verifies the caller and live conversation", arguments: [false, true])
    func automaticCompletionChecksIdentity(changedConversation: Bool) async throws {
        let f = try await fixture(inspect: { instance in
            var live = instance
            if changedConversation {
                live.conversationID = "another-conversation"
            }
            return live
        })
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let request = JSONRPCRequest(id: "step", method: "workflow.completeStep", params: ["invocationId": .string(f.invocation.id.uuidString)])
        let stranger = try #require(PluginIngressPeer.capture(peerPID: 12, userID: 501) { pid in
            .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        })
        #expect(await f.service.handle(request, peer: nil).error?.code == "workflow_denied")
        #expect(await f.service.handle(request, peer: stranger).error?.code == "workflow_denied")
        if changedConversation {
            #expect(await f.service.handle(request, peer: f.peer).error?.code == "workflow_denied")
        }
        #expect(try await f.store.snapshot().runs[0] == f.run)
    }

    @Test(arguments: [false, true])
    func approvedLoopHandsOffVerifiedResultOnlyOnce(restart: Bool) async throws {
        let f = try await fixture(afterLoop: true, maximumRounds: 1)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let steps = f.run.definition.nodes
        let reviewID = f.invocation.id
        let command = f.request(method: "workflow.exitLoop")
        #expect(f.invocation.delivery.input.text.contains("ctrlx workflow exit-loop"))
        let original = AgentWorkflowRunState(f.run, currentInstances: [f.instance])
        #expect(original.nodes[2].waitsForLoopExit == true)
        #expect(try AgentWorkflowExecution(validating: f.run).readyNodeIDs.isEmpty)
        #expect(await f.service.handle(f.request(), peer: f.peer).error?.code == "workflow_denied")
        #expect(await f.service.handle(command, peer: nil).error?.code == "workflow_denied")
        let path = try #require(f.invocation.nativeTranscriptPath)
        try #require(await f.store.observeSubmission(.init(
            kind: .submitted, nativeTurnID: "turn-1", transcriptPath: path, text: f.invocation.delivery.input.text
        ), instance: f.instance) == .ready)
        if restart {
            try await f.store.update(runID: f.run.id) { $0.pause(reason: "Operator paused") }
        }
        #expect(await f.service.handle(command, peer: f.peer).error == nil)
        #expect(await f.service.handle(command, peer: f.peer).error == nil)
        let requested = try #require(try await f.store.snapshot().runs.first)
        #expect(requested.loopExitRequest?.invocationID == reviewID)
        #expect(requested.finishRequest == nil)
        #expect(try AgentWorkflowExecution(validating: requested).readyNodeIDs.isEmpty)

        let review = AgentWorkflowResult(invocationID: reviewID, nativeTurnID: "turn-1", text: "VERIFIED_REVIEW", completedAt: .now)
        try await f.store.update(runID: f.run.id) { try $0.succeed(review, instance: f.instance, now: .now) }
        let store: AgentWorkflowStore
        if restart {
            store = AgentWorkflowStore(fileURL: f.directory.appendingPathComponent("ledger.json"), hostID: f.run.definition.hostID)
            let restored = try #require(try await store.snapshot().runs.first)
            #expect(restored.status == .paused && restored.hasExitedLoop)
            #expect(try AgentWorkflowExecution(validating: restored).readyNodeIDs.isEmpty)
            try await store.update(runID: f.run.id) { try $0.resume(instances: [f.instance], now: .now) }
        } else {
            store = f.store
        }
        let result = try await store.update(runID: f.run.id) { execution in
            #expect(execution.readyNodeIDs == [steps[2].id])
            let summary = try execution.prepareInvocation(nodeID: steps[2].id, now: .now)
            #expect(try execution.prepareInvocation(nodeID: steps[2].id, now: .now).id == summary.id)
            #expect(summary.delivery.sources.map(\.resultID) == [review.id])
            #expect(summary.result?.text.contains("VERIFIED_REVIEW") == true)
            #expect(execution.run.status == .running)
            #expect(execution.readyNodeIDs == [steps[3].id])
            _ = try execution.prepareInvocation(nodeID: steps[3].id, now: .now)
        }
        #expect(result.status == .completed && result.round == 1)
        #expect(result.invocations.map(\.nodeID) == [steps[0].id, steps[2].id, steps[3].id])
        #expect(AgentWorkflowRunState(result, currentInstances: [f.instance]).nodes[1].isSkipped)
        #expect(try AgentWorkflowExecution(validating: result).readyNodeIDs.isEmpty)
    }

    @Test
    func noApprovalContinuesRepairAndStillPausesAtRoundLimit() async throws {
        let f = try await fixture(afterLoop: true, maximumRounds: 1)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let repair = f.run.definition.nodes[1]
        let result = try await f.store.update(runID: f.run.id) { execution in
            try execution.succeed(.init(invocationID: f.invocation.id, nativeTurnID: "turn-1", text: "Changes required", completedAt: .now), instance: f.instance, now: .now)
            #expect(execution.readyNodeIDs == [repair.id])
            _ = try execution.prepareInvocation(nodeID: repair.id, now: .now)
        }
        #expect(result.status == .paused)
        #expect(result.loopExitRequest == nil)
        #expect(result.invocations.map(\.nodeID) == [f.invocation.nodeID, repair.id])
    }

    @Test("Approval notification is durable, deduplicated, and keeps the workflow running")
    func approvalNotification() async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        #expect(try await f.store.notificationContext(agentID: f.instance.agentID, runtimeID: "replaced", conversationID: f.instance.conversationID) == nil)
        let context = try #require(await f.store.notificationContext(agentID: f.instance.agentID, runtimeID: f.instance.processRuntimeID, conversationID: f.instance.conversationID))
        let action = NotificationActionContext(sessionId: f.instance.paneID, pluginId: f.instance.pluginID, requestId: "approve", form: .permission(.init(alwaysSuggestionID: nil)))
        #expect(try await f.store.recordApprovalNotification(context: context, requestID: "approve", body: "Allow Bash?", action: action))
        let first = try #require(await f.store.snapshot().notification(for: f.run.id))
        #expect(first.eventType == "agent.approval")
        #expect(first.agentID == f.instance.agentID && first.action == action)
        #expect(first.title.contains(f.run.definition.name))
        #expect(first.subtitle?.contains(context.nodeName) == true && first.body == "Allow Bash?")
        #expect(try await f.store.snapshot().runs.first?.status == .running)
        #expect(try await f.store.snapshot().runs.first?.issue == nil)
        #expect(try await f.store.recordApprovalNotification(context: context, requestID: "approve", body: "Allow Bash?", action: action))
        #expect(try await f.store.snapshot().notification(for: f.run.id)?.id == first.id)
        let fileURL = await f.store.fileURL
        let reopened = AgentWorkflowStore(fileURL: fileURL, hostID: f.instance.hostID)
        #expect(try await reopened.snapshot().notification(for: f.run.id) == first)
        let run = try #require(await reopened.snapshot().runs.first)
        let status = AgentWorkflowPaneStatus(run: run, hostID: f.instance.hostID, needsAttention: true)
        #expect(status.title == "Needs attention" && status.nodeName == context.nodeName)
        #expect(try JSONDecoder().decode(AgentWorkflowPaneStatus.self, from: JSONEncoder().encode(status)) == status)
        var firstPane = PaneState(paneId: "%1", agentSession: .init(paneId: "%1", state: .working))
        firstPane.workflow = status
        var secondPane = PaneState(paneId: "%2", agentSession: .init(paneId: "%2", state: .working))
        secondPane.workflow = status
        #expect([firstPane, secondPane].pendingAttentionPanes.count == 1)
        secondPane.agentSession?.recordQuestion("native:question")
        let pending = [firstPane, secondPane].pendingAttentionPanes
        #expect(pending.map(\.paneId) == ["%2"])
        let presentations = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: f.instance.hostID, attentionRunIDs: [run.id])
        #expect(presentations[f.instance.workspacePane]?.runID == run.id)

        // Keeping the active approval retains the notification; resolving clears it without pausing.
        try await f.store.clearApprovalNotifications(forPane: f.instance.paneID, agentID: f.instance.agentID, keepingRequestID: "approve")
        #expect(try await f.store.snapshot().notification(for: f.run.id)?.id == first.id)
        try await f.store.clearApprovalNotifications(forPane: f.instance.paneID, agentID: f.instance.agentID, keepingRequestID: nil)
        #expect(try await f.store.snapshot().notification(for: f.run.id) == nil)
        #expect(try await f.store.snapshot().runs.first?.status == .running)
    }

    @Test("Approval notification does not block automatic advancement after step completion")
    func approvalAllowsAutomaticWorkflowContinuation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-approval-continue-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID)
        let instance = try #require(await store.reconcile([.init(
            pluginID: "antigravity", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%205", conversationID: "conversation", displayName: "Repair", workingDirectory: directory.path,
            capabilities: .init(maximumInputBytes: 10_000), readiness: .ready
        )]).first)
        let repair = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id, completion: .explicit)
        let handoff = AgentWorkflowNode(name: "Handoff", content: .init(text: "Done"))
        let definition = try await store.saveDefinition(.init(
            name: "Dev", hostID: hostID, nodes: [repair, handoff],
            edges: [.init(source: repair.id, target: handoff.id)], entryNodeID: repair.id
        ), expectedRevision: nil)
        let started = try await store.start(
            definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(),
            now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let active = try await store.update(runID: started.id) { execution in
            let call = try execution.prepareInvocation(nodeID: repair.id, now: Date())
            try execution.beginWriting(invocationID: call.id, instance: instance, now: Date())
            try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: "turn-1", transcriptPath: "/fixture/native.jsonl")
        }
        let invocation = try #require(active.invocations.first)
        let context = try #require(await store.notificationContext(agentID: instance.agentID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID))
        let action = NotificationActionContext(sessionId: instance.paneID, pluginId: instance.pluginID, requestId: "approve-run", form: .permission(.init(alwaysSuggestionID: nil)))
        #expect(try await store.recordApprovalNotification(context: context, requestID: "approve-run", body: "Run command: ./scripts/unit-tests.sh", action: action))
        #expect(try await store.snapshot().runs.first?.status == .running)
        #expect(try await store.snapshot().notification(for: active.id)?.approvalRequestID == "approve-run")

        // Even if the step completes before a separate clear event, the workflow
        // stays running, prunes the obsolete approval alert, and advances downstream.
        _ = try await store.update(runID: active.id) { execution in
            try execution.requestStepCompletion(invocationID: invocation.id, instance: instance, turnID: "turn-1", now: .now)
        }
        try await store.recordVerifiedAnswer(
            runID: active.id,
            result: .init(invocationID: invocation.id, nativeTurnID: "turn-1", text: "Fixed and verified.", completedAt: .now),
            instance: instance,
            nativeEnd: nil,
            now: .now
        )
        let after = try await store.snapshot()
        let updatedRun = try #require(after.runs.first)
        #expect(updatedRun.status == .running)
        #expect(updatedRun.invocations.first(where: { $0.id == invocation.id })?.status == .succeeded)
        #expect(after.notification(for: active.id) == nil)
        #expect(after.approvalNotifications == nil)

        // Runner immediately schedules and executes the downstream node without manual resume.
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: {
            Issue.record(Comment(rawValue: $0))
        })
        await runner.schedule(runID: active.id)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while try await store.snapshot().runs.first?.status != .completed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let completed = try #require(await store.snapshot().runs.first)
        #expect(completed.status == .completed)
        #expect(completed.invocations.count == 2)
        #expect(try await store.snapshot().notifications?[active.id]?.kind == .completed)
    }

    @Test("An older approval cannot replace a newer operator pause or existing pause")
    func approvalPreservesOperatorControl() async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let context = try #require(await f.store.notificationContext(agentID: f.instance.agentID, runtimeID: f.instance.processRuntimeID, conversationID: f.instance.conversationID))
        _ = try await f.store.update(runID: f.run.id) { $0.pause(reason: "Operator pause", operatorInitiated: true) }
        #expect(try await !f.store.recordApprovalNotification(context: context, requestID: "old", body: "Allow?", action: nil))
        #expect(try await f.store.snapshot().runs.first?.issue == "Operator pause")
        #expect(try await f.store.snapshot().notification(for: f.run.id) == nil)
    }

    @Test("Workflow alerts once and individual stop alerts are opt-in", arguments: [nil, true] as [Bool?])
    func completionNotifications(notifyOnAgentCompletion: Bool?) async throws {
        let completedRuns = LockIsolated([UUID]())
        let onCompleted: @Sendable (AgentWorkflowRun) -> Void = { run in
            completedRuns.withValue { $0.append(run.id) }
        }
        let f = try await fixture(notifyOnAgentCompletion: notifyOnAgentCompletion, onCompleted: onCompleted)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let runner = AgentWorkflowRunner(store: f.store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: {
            Issue.record(Comment(rawValue: $0))
        })
        let router = AgentWorkflowEventRouter(store: f.store, runner: runner, inspect: { $0 })
        let notices = LockIsolated([String]())
        let states = LockIsolated([AgentState]())
        let dispatcher = PluginEventDispatcher(
            onState: { _, _, state, _, _, _ in states.withValue { $0.append(state) } },
            onNotification: { _, _, notice, _ in notices.withValue { $0.append(notice.title) } },
            onWorkflow: { event, _ in
                guard event.workflow?.kind == .stopCandidate, event.workflow?.nativeTurnID == "turn-1" else { return }
                do {
                    try await f.store.update(runID: f.run.id) {
                        try $0.succeed(.init(invocationID: f.invocation.id, nativeTurnID: "turn-1", text: "Done", completedAt: .now), instance: f.instance, now: .now)
                    }
                } catch { Issue.record(Comment(rawValue: error.localizedDescription)) }
            },
            shouldSuppressAgentCompletion: { event, peer in
                do { return try await router.suppressesAgentCompletion(event, peer: peer) }
                catch {
                    Issue.record(Comment(rawValue: error.localizedDescription))
                    return false
                }
            }
        )
        func event(_ title: String, turn: String, kind: PluginWorkflowEvent.Kind = .stopCandidate) -> PluginEvent {
            .init(
                pluginID: "codex",
                sessionID: f.instance.conversationID,
                state: .doneWorking(summary: nil),
                notification: .init(title: title, body: "Done"),
                tmuxPane: f.instance.paneID,
                workflow: .init(kind: kind, nativeTurnID: turn, transcriptPath: "/fixture/native.jsonl", text: "Done")
            )
        }
        func emptyStop(_ title: String, turn: String, path: String = "/fixture/native.jsonl", reply: String? = "") throws -> PluginEvent {
            let payload = try JSONSerialization.data(withJSONObject: [
                "hook_event_name": "Stop", "turn_id": turn,
                "last_assistant_message": reply.map { $0 as Any } ?? NSNull(), "transcript_path": path,
            ])
            let base = PluginEvent(
                pluginID: f.instance.pluginID, sessionID: f.instance.conversationID,
                state: .doneWorking(summary: reply), notification: .init(title: title, body: ""), tmuxPane: f.instance.paneID
            )
            return PluginWorkflowHook.addingEvidence(to: base, from: .init(pluginID: base.pluginID, context: [:], payload: payload), nativeTurnKey: "turn_id")
        }
        #expect(completedRuns.value.isEmpty)
        await dispatcher.dispatch(event("Manual turn", turn: "manual"), ingressPeer: f.peer)
        await dispatcher.dispatch(event("Turn failed", turn: "turn-1", kind: .failed), ingressPeer: f.peer)
        try await dispatcher.dispatch(emptyStop("Other tool-only turn", turn: "manual"), ingressPeer: f.peer)
        try await dispatcher.dispatch(emptyStop("Other transcript", turn: "turn-1", path: "/fixture/other.jsonl"), ingressPeer: f.peer)
        let toolOnly = try emptyStop("Workflow tool-only turn", turn: "turn-1")
        #expect(toolOnly.workflow == nil)
        await dispatcher.dispatch(toolOnly, ingressPeer: f.peer)
        let noReply = try emptyStop("Workflow turn without reply", turn: "turn-1", reply: nil)
        #expect(noReply.workflow == nil)
        await dispatcher.dispatch(noReply, ingressPeer: f.peer)
        #expect(completedRuns.value.isEmpty)
        await dispatcher.dispatch(event("Workflow turn", turn: "turn-1"), ingressPeer: f.peer)
        let unsuppressed = ["Manual turn", "Other tool-only turn", "Other transcript"]
        let workflowNotices = ["Workflow tool-only turn", "Workflow turn without reply", "Workflow turn"]
        #expect(notices.value == unsuppressed + (notifyOnAgentCompletion == true ? workflowNotices : []))
        #expect(states.value.count == 7)
        #expect(states.value[1] == .idle)
        #expect(states.value[4].needsAttention == (notifyOnAgentCompletion == true))
        #expect(completedRuns.value == [f.run.id])

        let sameRun = try await f.store.update(runID: f.run.id) { _ in }
        #expect(sameRun.status == .completed)
        let reopened = await AgentWorkflowStore(fileURL: f.store.fileURL, hostID: f.instance.hostID, onCompleted: onCompleted)
        let saved = try await reopened.snapshot()
        #expect(saved.runs.first?.definition.notifyOnAgentCompletion == notifyOnAgentCompletion)
        #expect(completedRuns.value == [f.run.id])
    }

    @Test(arguments: [false, true])
    func explicitCompletionRespectsPauseAndFinishEndsTheWholeRun(finishesWorkflow: Bool) async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        _ = try await f.store.update(runID: f.run.id) { $0.pause(reason: "Operator pause") }
        let request = finishesWorkflow ? f.request() : JSONRPCRequest(id: "step", method: "workflow.completeStep", params: ["invocationId": .string(f.invocation.id.uuidString)])
        try #require(await f.service.handle(request, peer: f.peer).ok)
        let completed = try await f.store.update(runID: f.run.id) {
            try $0.succeed(.init(invocationID: f.invocation.id, nativeTurnID: "turn-1", text: "Done", completedAt: .now), instance: f.instance, now: .now)
        }
        #expect(completed.status == .paused && completed.invocations[0].status == .succeeded)
        let resumed = try await f.store.update(runID: f.run.id) { try $0.resume(instances: [f.instance], now: .now) }
        #expect(resumed.status == .completed)
        #expect((resumed.finishRequest != nil) == finishesWorkflow)
    }

    @Test(arguments: [false, true])
    func explicitCompletionRejectsExpiredEndedOrChangedTurns(ended: Bool) async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let request = JSONRPCRequest(id: "step", method: "workflow.completeStep", params: ["invocationId": .string(f.invocation.id.uuidString)])
        let expired = AgentWorkflowAgentService(store: f.store, inspect: { $0 }, synchronizeEvents: { _ in }, now: { f.run.authorizationExpiresAt })
        #expect(await expired.handle(request, peer: f.peer).error?.code == "workflow_denied")
        if ended {
            _ = try await f.store.update(runID: f.run.id) { $0.end() }
            #expect(await f.service.handle(request, peer: f.peer).error?.code == "workflow_denied")
        } else {
            _ = try await f.store.update(runID: f.run.id) { try $0.observeStepTurn(invocationID: f.invocation.id, instance: f.instance, turn: .init(id: "next", transcriptPath: "/fixture/native.jsonl", prompt: "Continue")) }
            await #expect(throws: AgentWorkflowError.self) {
                try await f.store.update(runID: f.run.id) { try $0.requestStepCompletion(invocationID: f.invocation.id, instance: f.instance, turnID: "turn-1", now: .now) }
            }
        }
    }

    @Test
    func acceptedRequestIsDurableIdempotentAndWaitsForFinalAnswer() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        #expect(f.invocation.delivery.input.text.contains("--invocation \(f.invocation.id.uuidString)"))
        let first = await f.service.handle(f.request(), peer: f.peer)
        let repeated = await f.service.handle(f.request(reason: "Must not replace the accepted reason"), peer: f.peer)
        #expect(first.ok && repeated.ok)
        #expect(first.result?["status"] == .string("finishing"))
        let archive = try JSONDecoder().decode(AgentWorkflowArchive.self, from: Data(contentsOf: f.directory.appendingPathComponent("ledger.json")))
        #expect(archive.runs[0].status == .finishing)
        #expect(archive.runs[0].finishRequest?.reason == "Review passed")
        #expect(archive.runs[0].invocations[0].result == nil)
        let result = AgentWorkflowResult(invocationID: f.invocation.id, nativeTurnID: "turn-1", text: "Final review", completedAt: Date())
        let done = try await f.store.update(runID: f.run.id) { _ = try $0.succeed(result, instance: f.instance, now: Date()) }
        #expect(done.status == .completed)
    }

    @Test
    func missingEvidenceAndSelfReportedIdentityAreRejected() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        #expect(await f.service.handle(f.request(), peer: nil).error?.code == "workflow_denied")
        var params = f.request().params
        params["_peerPID"] = .int(10)
        params["agentId"] = .string(f.instance.id.uuidString)
        let forged = JSONRPCRequest(id: "forged", method: "workflow.finish", params: params)
        #expect(await f.service.handle(forged, peer: f.peer).error?.code == "invalid_params")
        let stranger = try #require(PluginIngressPeer.capture(peerPID: 12, userID: 501) { pid in
            .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        })
        #expect(await f.service.handle(f.request(), peer: stranger).error?.code == "workflow_denied")
        #expect(try await f.store.snapshot().runs[0].finishRequest == nil)
    }

    @Test(arguments: [false, true])
    func finishAcrossPermissionPauseWaitsForOperatorWithoutAnotherRound(pauseBeforeRequest: Bool) async throws {
        let f = try await fixture(loop: true, maximumRounds: 1)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        if !pauseBeforeRequest {
            try #require(await f.service.handle(f.request(), peer: f.peer).ok)
        }
        _ = try await f.store.update(runID: f.run.id) { $0.pause(reason: "Permission requires a human response") }
        let response = await f.service.handle(f.request(), peer: f.peer)
        try #require(response.ok)
        #expect(response.result?["status"] == .string("paused"))
        let completed = try await f.store.update(runID: f.run.id) {
            _ = try $0.succeed(.init(invocationID: f.invocation.id, nativeTurnID: "turn-1", text: "Review passed", completedAt: .now), instance: f.instance, now: .now)
        }
        #expect(completed.status == .paused)
        #expect(completed.issue == "Permission requires a human response")
        #expect(completed.finishRequest?.invocationID == f.invocation.id)
        #expect(completed.invocations[0].status == .succeeded)
        #expect(try AgentWorkflowExecution(validating: completed).readyNodeIDs.isEmpty)
        let resumed = try await f.store.update(runID: f.run.id) { try $0.resume(instances: [f.instance], now: .now) }
        #expect(resumed.status == .completed)
        #expect(resumed.round == 1 && resumed.invocations.count == 1)
    }

    @Test
    func ungrantedNodeCannotRequestFinish() async throws {
        let f = try await fixture(allowsFinish: false)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        #expect(!f.invocation.delivery.input.text.contains("ctrlx workflow finish"))
        #expect(await f.service.handle(f.request(), peer: f.peer).error?.code == "workflow_denied")
    }

    @Test
    func changedConversationAndReusedProcessCannotRequestFinish() async throws {
        let f = try await fixture(inspect: { instance in
            var replacement = instance
            replacement.conversationID = "new-conversation"
            return replacement
        })
        defer { try? FileManager.default.removeItem(at: f.directory) }
        #expect(await f.service.handle(f.request(), peer: f.peer).error?.code == "workflow_denied")
        let reusedPID = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 200, startMicroseconds: 0)
        })
        #expect(await f.service.handle(f.request(), peer: reusedPID).error?.code == "workflow_denied")
    }

    @Test(arguments: [false, true])
    func expiryAndEndCannotBeUndoneByFinish(paused: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        if paused {
            _ = try await f.store.update(runID: f.run.id) { $0.pause(reason: "Human input") }
        }
        let expired = AgentWorkflowAgentService(store: f.store, inspect: { $0 }, synchronizeEvents: { _ in }, now: { f.run.authorizationExpiresAt })
        #expect(await expired.handle(f.request(), peer: f.peer).error?.code == "workflow_denied")
        _ = try await f.store.update(runID: f.run.id) { $0.end() }
        #expect(await f.service.handle(f.request(), peer: f.peer).error?.code == "workflow_denied")
        #expect(try await f.store.snapshot().runs[0].status == .ended)
    }

    @Test
    func delayedCommandFromPreviousRoundCannotFinishCurrentRound() async throws {
        let f = try await fixture(loop: true)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let next = try await f.store.update(runID: f.run.id) {
            _ = try $0.succeed(.init(invocationID: f.invocation.id, nativeTurnID: "turn-1", text: "Continue", completedAt: Date()), instance: f.instance, now: Date())
            let second = try $0.prepareInvocation(nodeID: f.invocation.nodeID, now: Date())
            try $0.beginWriting(invocationID: second.id, instance: f.instance, now: Date())
            try $0.accept(invocationID: second.id, instance: f.instance, nativeTurnID: "turn-2")
        }
        #expect(await f.service.handle(f.request(), peer: f.peer).error?.code == "workflow_denied")
        #expect(try await f.store.snapshot().runs[0].status == .running)
        let secondID = try #require(next.invocations.last?.id)
        #expect(await f.service.handle(f.request(id: secondID), peer: f.peer).ok)
    }

    @Test(arguments: ["", " \n\t", String(repeating: "界", count: 2_731)])
    func invalidReasonsDoNotChangeRun(_ reason: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        #expect(await f.service.handle(f.request(reason: reason), peer: f.peer).error?.code == "invalid_params")
        #expect(try await f.store.snapshot().runs[0].finishRequest == nil)
    }

    @Test(arguments: [
        "workflow.completeStep",
        "workflow.exitLoop",
        "workflow.finish",
        "workflow.status",
        "workflow.attachments",
    ])
    func mistypedInvocationAndForeignCallerReturnUniformNonOracleDenial(method: String) async throws {
        let f = try await fixture(
            allowsFinish: method == "workflow.finish",
            completion: .explicit,
            afterLoop: method == "workflow.exitLoop"
        )
        defer { try? FileManager.default.removeItem(at: f.directory) }
        if method == "workflow.exitLoop", let path = f.invocation.nativeTranscriptPath {
            try #require(await f.store.observeSubmission(.init(
                kind: .submitted, nativeTurnID: "turn-1", transcriptPath: path, text: f.invocation.delivery.input.text
            ), instance: f.instance) == .ready)
        }
        let expectedMessage =
            "No workflow invocation matching this ID is owned by this caller. Verify the exact --invocation UUID supplied with this step."
        let realRaw = f.invocation.id.uuidString
        let flippedLast = realRaw.hasSuffix("0") ? "1" : "0"
        let typoID = try #require(UUID(uuidString: String(realRaw.dropLast()) + flippedLast))
        #expect(typoID != f.invocation.id)

        func makeRequest(invocationID: UUID) -> JSONRPCRequest {
            if method == "workflow.finish" || method == "workflow.exitLoop" {
                return f.request(id: invocationID, method: method)
            }
            return .init(id: UUID().uuidString, method: method, params: ["invocationId": .string(invocationID.uuidString)])
        }

        let stranger = try #require(PluginIngressPeer.capture(peerPID: 99, userID: 501) { pid in
            pid == 99 ? .init(processID: 99, parentProcessID: 1, userID: 501, startSeconds: 200, startMicroseconds: 0) : nil
        })
        let syncCalls = LockIsolated(0)
        let inspectCalls = LockIsolated(0)
        let blockSync = LockIsolated(true)
        let service = AgentWorkflowAgentService(
            store: f.store,
            inspect: { instance in
                inspectCalls.withValue { $0 += 1 }
                return instance
            },
            synchronizeEvents: { _ in
                syncCalls.withValue { $0 += 1 }
                if blockSync.value {
                    throw AgentWorkflowError("The Agent's current turn is awaiting receipt verification.")
                }
            },
            provider: { _ in CodexPluginCore() }
        )

        let before = try await f.store.snapshot()
        let ownerTypo = await service.handle(makeRequest(invocationID: typoID), peer: f.peer)
        let foreignReal = await service.handle(makeRequest(invocationID: f.invocation.id), peer: stranger)
        let foreignTypo = await service.handle(makeRequest(invocationID: typoID), peer: stranger)

        for response in [ownerTypo, foreignReal, foreignTypo] {
            #expect(response.result == nil)
            #expect(response.error?.code == "workflow_denied")
            #expect(response.error?.message == expectedMessage)
            #expect(response.error?.message.contains(realRaw) != true)
        }
        #expect(syncCalls.value == 0)
        #expect(inspectCalls.value == 0)
        #expect(try await f.store.snapshot() == before)

        // Working path: exact invocation UUID from the owning caller succeeds.
        blockSync.setValue(false)
        let valid = await service.handle(makeRequest(invocationID: f.invocation.id), peer: f.peer)
        #expect(valid.ok, "\(valid.error?.message ?? "")")
    }

    @Test
    func unacceptedExitLoopDoesNotLeakStateToForeignCaller() async throws {
        let f = try await fixture(allowsFinish: false, completion: .explicit, afterLoop: true)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        _ = try await f.store.update(runID: f.run.id) { $0.end() }
        let pendingRun = try await f.store.start(
            definitionID: f.run.definition.id,
            expectedRevision: f.run.definition.revision,
            requestID: UUID(),
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let unaccepted = try await f.store.update(runID: pendingRun.id) {
            _ = try $0.prepareInvocation(nodeID: f.run.definition.entryNodeID, now: Date())
        }
        let unacceptedID = try #require(unaccepted.invocations.first?.id)
        let stranger = try #require(PluginIngressPeer.capture(peerPID: 99, userID: 501) { pid in
            pid == 99 ? .init(processID: 99, parentProcessID: 1, userID: 501, startSeconds: 200, startMicroseconds: 0) : nil
        })
        let response = await f.service.handle(f.request(id: unacceptedID, method: "workflow.exitLoop"), peer: stranger)
        let unknown = await f.service.handle(f.request(id: UUID(), method: "workflow.exitLoop"), peer: stranger)
        let expectedMessage =
            "No workflow invocation matching this ID is owned by this caller. Verify the exact --invocation UUID supplied with this step."
        #expect(response.error?.code == "workflow_denied")
        #expect(response.error?.message == expectedMessage)
        #expect(unknown.error?.code == response.error?.code)
        #expect(unknown.error?.message == response.error?.message)
    }

    @Test(arguments: [
        ("workflow.completeStep", AgentWorkflowNode.Completion.replyEnded),
        ("workflow.completeStep", AgentWorkflowNode.Completion.explicit),
        ("workflow.exitLoop", AgentWorkflowNode.Completion.explicit),
        ("workflow.finish", AgentWorkflowNode.Completion.explicit),
        ("workflow.status", AgentWorkflowNode.Completion.replyEnded),
        ("workflow.attachments", AgentWorkflowNode.Completion.replyEnded),
    ])
    func switchedConversationOnSameProcessIsRejectedUniformlyAcrossAllCommands(
        method: String,
        completion: AgentWorkflowNode.Completion
    ) async throws {
        let f = try await fixture(
            allowsFinish: method == "workflow.finish",
            completion: completion,
            afterLoop: method == "workflow.exitLoop"
        )
        defer { try? FileManager.default.removeItem(at: f.directory) }
        if method == "workflow.exitLoop", let path = f.invocation.nativeTranscriptPath {
            try #require(await f.store.observeSubmission(.init(
                kind: .submitted, nativeTurnID: "turn-1", transcriptPath: path, text: f.invocation.delivery.input.text
            ), instance: f.instance) == .ready)
        }
        // Same tab and same PID executes /new, switching from conversation A to B, and catalog refreshes.
        var switchedObservation = AgentWorkflowObservation(f.instance)
        switchedObservation.conversationID = "conversation-b"
        let switchedInstance = try #require(await f.store.reconcile([switchedObservation]).first)
        #expect(switchedInstance.processID == f.instance.processID)
        #expect(switchedInstance.processRuntimeID == f.instance.processRuntimeID)
        #expect(switchedInstance.conversationID == "conversation-b")

        let expectedMessage =
            "No workflow invocation matching this ID is owned by this caller. Verify the exact --invocation UUID supplied with this step."
        let syncCalls = LockIsolated(0)
        let inspectCalls = LockIsolated(0)
        let service = AgentWorkflowAgentService(
            store: f.store,
            inspect: { _ in
                inspectCalls.withValue { $0 += 1 }
                return switchedInstance
            },
            synchronizeEvents: { _ in
                syncCalls.withValue { $0 += 1 }
                throw AgentWorkflowError("The Agent's current turn is awaiting receipt verification.")
            },
            provider: { _ in CodexPluginCore() }
        )

        func makeRequest(invocationID: UUID) -> JSONRPCRequest {
            if method == "workflow.finish" || method == "workflow.exitLoop" {
                return f.request(id: invocationID, method: method)
            }
            return .init(id: UUID().uuidString, method: method, params: ["invocationId": .string(invocationID.uuidString)])
        }

        let before = try await f.store.snapshot()
        let oldInvocation = await service.handle(makeRequest(invocationID: f.invocation.id), peer: f.peer)
        let unknownInvocation = await service.handle(makeRequest(invocationID: UUID()), peer: f.peer)

        for response in [oldInvocation, unknownInvocation] {
            #expect(response.result == nil)
            #expect(response.error?.code == "workflow_denied")
            #expect(response.error?.message == expectedMessage)
        }
        #expect(syncCalls.value == 0)
        #expect(inspectCalls.value == 0)
        #expect(try await f.store.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func pendingExplicitContinuationSynchronizesBeforeOwnershipRecheck(promotesDuringSync: Bool) async throws {
        let f = try await fixture(allowsFinish: false, completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let stopped = try await f.store.update(runID: f.run.id) { execution in
            try execution.observeStepTurn(
                invocationID: f.invocation.id,
                instance: f.instance,
                turn: .init(id: "turn-1", transcriptPath: "/fixture/native.jsonl", prompt: f.invocation.delivery.input.text)
            )
            try execution.stopStepTurn(invocationID: f.invocation.id, turnID: "turn-1")
        }
        var continuedObs = AgentWorkflowObservation(f.instance)
        continuedObs.processID = 20
        continuedObs.processRuntimeID = "501:20:200:0"
        continuedObs.conversationID = "continued-conversation"
        let continued = try #require(await f.store.reconcile([continuedObs]).first)
        let stoppedInvocation = try #require(stopped.invocations.first)
        let permit = try #require(await f.store.authorizeContinuation(stoppedInvocation, instance: continued))
        try await f.store.finishContinuation(stoppedInvocation, authorization: permit, written: true)

        let peer = try #require(PluginIngressPeer.capture(peerPID: 20, userID: 501) { pid in
            pid == 20 ? .init(processID: 20, parentProcessID: 1, userID: 501, startSeconds: 200, startMicroseconds: 0) : nil
        })
        let syncCalls = LockIsolated(0)
        let service = AgentWorkflowAgentService(
            store: f.store,
            inspect: { $0 },
            synchronizeEvents: { _ in
                syncCalls.withValue { $0 += 1 }
                if promotesDuringSync {
                    _ = try await f.store.update(runID: f.run.id) { execution in
                        try execution.observeStepTurn(
                            invocationID: f.invocation.id,
                            instance: continued,
                            turn: .init(id: "turn-2", transcriptPath: "/fixture/continued.jsonl", prompt: "Continue")
                        )
                    }
                }
            }
        )
        let request = JSONRPCRequest(id: "step", method: "workflow.completeStep", params: ["invocationId": .string(f.invocation.id.uuidString)])
        let response = await service.handle(request, peer: peer)
        #expect(syncCalls.value >= 1)
        if promotesDuringSync {
            #expect(response.ok, "\(response.error?.message ?? "")")
            let updated = try await f.store.snapshot().runs[0].invocations[0]
            #expect(updated.stepTurn?.id == "turn-2" && updated.stepTurn?.completionRequested == true)
        } else {
            #expect(response.error?.code == "workflow_denied")
        }
    }

    @Test(arguments: [
        ("workflow.completeStep", AgentWorkflowNode.Completion.replyEnded),
        ("workflow.completeStep", AgentWorkflowNode.Completion.explicit),
        ("workflow.exitLoop", AgentWorkflowNode.Completion.explicit),
        ("workflow.finish", AgentWorkflowNode.Completion.explicit),
        ("workflow.status", AgentWorkflowNode.Completion.replyEnded),
        ("workflow.attachments", AgentWorkflowNode.Completion.replyEnded),
    ])
    func staleCatalogLiveConversationSwitchMatchesUnknownDenialAcrossAllCommands(
        method: String,
        completion: AgentWorkflowNode.Completion
    ) async throws {
        let f = try await fixture(
            allowsFinish: method == "workflow.finish",
            completion: completion,
            afterLoop: method == "workflow.exitLoop"
        )
        defer { try? FileManager.default.removeItem(at: f.directory) }
        if method == "workflow.exitLoop", let path = f.invocation.nativeTranscriptPath {
            try #require(await f.store.observeSubmission(.init(
                kind: .submitted, nativeTurnID: "turn-1", transcriptPath: path, text: f.invocation.delivery.input.text
            ), instance: f.instance) == .ready)
        }
        // Catalog still holds conversation A, while live inspect already sees conversation B on the same PID.
        var switched = f.instance
        switched.conversationID = "conversation-b"
        let liveSwitched = switched
        let expectedMessage =
            "No workflow invocation matching this ID is owned by this caller. Verify the exact --invocation UUID supplied with this step."
        let syncCalls = LockIsolated(0)
        let service = AgentWorkflowAgentService(
            store: f.store,
            inspect: { _ in liveSwitched },
            synchronizeEvents: { _ in
                syncCalls.withValue { $0 += 1 }
                throw AgentWorkflowError("The Agent's current turn is awaiting receipt verification.")
            },
            provider: { _ in CodexPluginCore() }
        )

        func makeRequest(invocationID: UUID) -> JSONRPCRequest {
            if method == "workflow.finish" || method == "workflow.exitLoop" {
                return f.request(id: invocationID, method: method)
            }
            return .init(id: UUID().uuidString, method: method, params: ["invocationId": .string(invocationID.uuidString)])
        }

        let before = try await f.store.snapshot()
        let switchedResp = await service.handle(makeRequest(invocationID: f.invocation.id), peer: f.peer)
        let unknownResp = await service.handle(makeRequest(invocationID: UUID()), peer: f.peer)

        for response in [switchedResp, unknownResp] {
            #expect(response.result == nil)
            #expect(response.error?.code == "workflow_denied")
            #expect(response.error?.message == expectedMessage)
        }
        #expect(syncCalls.value == 0)
        #expect(try await f.store.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func unboundFirstDeliveryAndPendingReceiptConflictRejectCrossConversationAccess(hasPendingReceiptForA: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-unbound-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID)
        let unboundObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "", displayName: "Developer", workingDirectory: directory.path,
            capabilities: .init(maximumInputBytes: 10_000), readiness: .ready
        )
        let unbound = try #require(await store.reconcile([unboundObs]).first)
        let node = AgentWorkflowNode(name: "Developer", agentInstanceID: unbound.id, allowsFinish: true, completion: .explicit)
        let definition = try await store.saveDefinition(
            .init(name: "Unbound", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
            expectedRevision: nil
        )
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let awaiting = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: node.id, now: Date())
            try execution.beginWriting(invocationID: call.id, instance: unbound, now: Date())
            try execution.didWrite(invocationID: call.id)
        }
        let call = try #require(awaiting.invocations.first)
        if hasPendingReceiptForA {
            var writerA = unbound
            writerA.conversationID = UUID().uuidString
            let recorded = try await store.recordPendingReceipt(.init(
                runID: run.id,
                invocation: call,
                instance: writerA,
                candidate: .init(
                    kind: .submitted,
                    nativeTurnID: "turn-a",
                    transcriptPath: directory.appendingPathComponent("a.jsonl").path,
                    text: call.delivery.input.text
                ),
                hookStartedAt: Date()
            ))
            #expect(recorded)
        }
        var switchedObs = unboundObs
        switchedObs.conversationID = UUID().uuidString
        let switchedB = try #require(await store.reconcile([switchedObs]).first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 11, userID: 501) { pid in
            switch pid {
            case 11: .init(processID: 11, parentProcessID: 10, userID: 501, startSeconds: 101, startMicroseconds: 0)
            case 10: .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            default: nil
            }
        })
        let expectedMessage =
            "No workflow invocation matching this ID is owned by this caller. Verify the exact --invocation UUID supplied with this step."
        let syncCalls = LockIsolated(0)
        let inspectCalls = LockIsolated(0)
        let service = AgentWorkflowAgentService(
            store: store,
            inspect: { _ in
                inspectCalls.withValue { $0 += 1 }
                return switchedB
            },
            synchronizeEvents: { _ in
                syncCalls.withValue { $0 += 1 }
                throw AgentWorkflowError("The Agent's current turn is awaiting receipt verification.")
            },
            provider: { _ in CodexPluginCore() }
        )

        let statusResp = await service.handle(.init(id: "s", method: "workflow.status", params: ["invocationId": .string(call.id.uuidString)]), peer: peer)
        let attachResp = await service.handle(.init(id: "a", method: "workflow.attachments", params: ["invocationId": .string(call.id.uuidString)]), peer: peer)
        let exitResp = await service.handle(.init(id: "e", method: "workflow.exitLoop", params: ["invocationId": .string(call.id.uuidString), "reason": .string("Done")]), peer: peer)
        for response in [statusResp, attachResp, exitResp] {
            #expect(response.result == nil)
            #expect(response.error?.code == "workflow_denied")
            #expect(response.error?.message == expectedMessage)
        }
        #expect(syncCalls.value == 0)
        #expect(inspectCalls.value == 0)

        if hasPendingReceiptForA {
            let completeResp = await service.handle(.init(id: "c", method: "workflow.completeStep", params: ["invocationId": .string(call.id.uuidString)]), peer: peer)
            let finishResp = await service.handle(.init(id: "f", method: "workflow.finish", params: ["invocationId": .string(call.id.uuidString), "reason": .string("Done")]), peer: peer)
            for response in [completeResp, finishResp] {
                #expect(response.result == nil)
                #expect(response.error?.code == "workflow_denied")
                #expect(response.error?.message == expectedMessage)
            }
            #expect(syncCalls.value == 0)
            #expect(inspectCalls.value == 0)
        }
    }

    @Test(arguments: [
        ("workflow.completeStep", AgentWorkflowNode.Completion.replyEnded),
        ("workflow.completeStep", AgentWorkflowNode.Completion.explicit),
        ("workflow.exitLoop", AgentWorkflowNode.Completion.explicit),
        ("workflow.finish", AgentWorkflowNode.Completion.explicit),
        ("workflow.status", AgentWorkflowNode.Completion.replyEnded),
        ("workflow.attachments", AgentWorkflowNode.Completion.replyEnded),
    ], ["unavailable", "identityError"])
    func staleCatalogInspectionErrorsMatchUnknownDenialAcrossAllCommands(
        command: (String, AgentWorkflowNode.Completion),
        errorKind: String
    ) async throws {
        let (method, completion) = command
        let f = try await fixture(
            allowsFinish: method == "workflow.finish",
            completion: completion,
            afterLoop: method == "workflow.exitLoop"
        )
        defer { try? FileManager.default.removeItem(at: f.directory) }
        if method == "workflow.exitLoop", let path = f.invocation.nativeTranscriptPath {
            try #require(await f.store.observeSubmission(.init(
                kind: .submitted, nativeTurnID: "turn-1", transcriptPath: path, text: f.invocation.delivery.input.text
            ), instance: f.instance) == .ready)
        }
        let expectedMessage =
            "No workflow invocation matching this ID is owned by this caller. Verify the exact --invocation UUID supplied with this step."
        let syncCalls = LockIsolated(0)
        let service = AgentWorkflowAgentService(
            store: f.store,
            inspect: { _ in
                if errorKind == "unavailable" {
                    throw AgentWorkflowInspectionUnavailable()
                }
                throw AgentWorkflowError("Cannot verify the Agent's current process and conversation.")
            },
            synchronizeEvents: { _ in
                syncCalls.withValue { $0 += 1 }
                throw AgentWorkflowError("The Agent's current turn is awaiting receipt verification.")
            },
            provider: { _ in CodexPluginCore() }
        )

        func makeRequest(invocationID: UUID) -> JSONRPCRequest {
            if method == "workflow.finish" || method == "workflow.exitLoop" {
                return f.request(id: invocationID, method: method)
            }
            return .init(id: UUID().uuidString, method: method, params: ["invocationId": .string(invocationID.uuidString)])
        }

        let before = try await f.store.snapshot()
        let deniedResp = await service.handle(makeRequest(invocationID: f.invocation.id), peer: f.peer)
        let unknownResp = await service.handle(makeRequest(invocationID: UUID()), peer: f.peer)

        for response in [deniedResp, unknownResp] {
            #expect(response.result == nil)
            #expect(response.error?.code == "workflow_denied")
            #expect(response.error?.message == expectedMessage)
        }
        #expect(syncCalls.value == 0)
        #expect(try await f.store.snapshot() == before)
    }

    @Test(arguments: ["dualWriterAmbiguous", "nativeChatSwitched", "activeSingleWriter"])
    @MainActor
    func realCodexActiveSessionInspectionBlocksDualWritersAndAllowsActiveSession(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-dual-writer-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID()
        let windowID = UUID()
        let paneUUID = UUID()
        let workspacePane = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let conversationA = UUID().uuidString
        let conversationB = UUID().uuidString
        let sep = String(PaneInfo.fieldSeparator)
        let paneMetaRow = ["%1", "100", "codex", "0", "1:100", root.path].joined(separator: sep)
        let targetRow = [
            "%1", "Work", "0", "0", "codex", root.path, "120", "24", "1", "Codex", "", "Codex",
            "1", "", "", "", "@1", "1:100", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@1",
            currentPath: root.path, windowName: "Codex", workspaceIdentity: workspacePane
        )

        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let instanceA = try #require(await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: workspacePane, paneID: "%1", conversationID: conversationA,
            displayName: "Work · Codex", workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 10_000), readiness: .ready
        )]).first)
        let node = AgentWorkflowNode(name: "Reviewer", agentInstanceID: instanceA.id, allowsFinish: true, completion: .explicit)
        let repairNode = AgentWorkflowNode(name: "Repair", content: .init(text: "Fix findings"))
        let summaryNode = AgentWorkflowNode(name: "Summary", content: .init(text: "Summarize"))
        let definition = try await store.saveDefinition(
            .init(
                name: "DualWriter", hostID: hostID,
                nodes: [node, repairNode, summaryNode],
                edges: [
                    .init(source: node.id, target: repairNode.id),
                    .init(source: node.id, target: summaryNode.id),
                ],
                entryNodeID: node.id,
                loop: .init(finalNodeID: repairNode.id, maximumRounds: 5, entryNodeID: node.id, exitNodeID: summaryNode.id)
            ),
            expectedRevision: nil
        )
        let started = try await store.start(
            definitionID: definition.id, expectedRevision: definition.revision,
            requestID: UUID(), now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let transcriptURL = root.appendingPathComponent("rollout-\(conversationA).jsonl")
        let running = try await store.update(runID: started.id) { execution in
            let call = try execution.prepareInvocation(nodeID: node.id, now: Date())
            try execution.beginWriting(invocationID: call.id, instance: instanceA, now: Date())
            try execution.accept(invocationID: call.id, instance: instanceA, nativeTurnID: "turn-1", transcriptPath: transcriptURL.path)
            try execution.observeStepTurn(
                invocationID: call.id, instance: instanceA,
                turn: .init(id: "turn-1", transcriptPath: transcriptURL.path, prompt: call.delivery.input.text)
            )
        }
        let call = try #require(running.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 11, userID: 501) { pid in
            switch pid {
            case 11: .init(processID: 11, parentProcessID: 10, userID: 501, startSeconds: 101, startMicroseconds: 0)
            case 10: .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            default: nil
            }
        })

        let activeSessionID: String? = switch scenario {
        case "dualWriterAmbiguous": nil
        case "nativeChatSwitched": conversationB
        default: conversationA
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in
                pid == "10" ? "501:10:100:0" : nil
            }
            // Both A and B remain open writable rollouts on PID 10 after /new.
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { pid, runtime, id in
                pid == "10" && runtime == "501:10:100:0" && (id == conversationA || id == conversationB)
            }
            $0[AgentSessionIdentityClient.self].codexSessionID = { pid, runtime in
                guard pid == "10", runtime == "501:10:100:0" else { return nil }
                return activeSessionID
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", root.path], version: "codex-cli 0.180.1")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let ps = "PID PPID COMM\n100 1 zsh\n10 100 /opt/homebrew/bin/codex\n"
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    let output = arguments.contains(where: { $0.contains("pane_pid") }) ? paneMetaRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: CodexPluginCore())
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane])
            let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [] }
            try await catalog.seedBridges([
                .init(
                    pluginID: "codex", conversationID: conversationA, paneID: "%1",
                    processID: 10, processRuntimeID: "501:10:100:0", version: PluginWorkflowHook.bridgeVersion
                ),
            ])
            coordinator.agentRuntimeCatalog = catalog

            // Preserved contract: authenticated receipt verification (verifyNativeWriter: true without requireActiveSession)
            // continues to accept codexOwnsSession(A) even when /new retains both rollout files.
            let receiptVerified = try await coordinator.inspectWorkflowInstance(instanceA, verifyNativeWriter: true)
            #expect(receiptVerified.conversationID == conversationA)

            let syncCalls = LockIsolated(0)
            let service = AgentWorkflowAgentService(
                store: store,
                inspect: { try await coordinator.inspectWorkflowInstance($0, verifyNativeWriter: true, requireActiveSession: true) },
                synchronizeEvents: { _ in syncCalls.withValue { $0 += 1 } },
                provider: { _ in CodexPluginCore() }
            )
            let expectedMessage =
                "No workflow invocation matching this ID is owned by this caller. Verify the exact --invocation UUID supplied with this step."

            if scenario == "activeSingleWriter" {
                let statusResp = await service.handle(
                    .init(id: "status", method: "workflow.status", params: ["invocationId": .string(call.id.uuidString)]),
                    peer: peer
                )
                #expect(statusResp.ok, "\(statusResp.error?.message ?? "")")
                #expect(statusResp.result?["runId"] == .string(started.id.uuidString))

                let completeResp = await service.handle(
                    .init(id: "complete", method: "workflow.completeStep", params: ["invocationId": .string(call.id.uuidString)]),
                    peer: peer
                )
                #expect(completeResp.ok, "\(completeResp.error?.message ?? "")")
                #expect(try await store.snapshot().runs[0].invocations[0].stepTurn?.completionRequested == true)
            } else {
                let before = try await store.snapshot()
                let methods = ["workflow.status", "workflow.attachments", "workflow.completeStep", "workflow.exitLoop", "workflow.finish"]
                for method in methods {
                    let params: [String: JSONValue] = (method == "workflow.exitLoop" || method == "workflow.finish")
                        ? ["invocationId": .string(call.id.uuidString), "reason": .string("Done")]
                        : ["invocationId": .string(call.id.uuidString)]
                    let unknownParams: [String: JSONValue] = (method == "workflow.exitLoop" || method == "workflow.finish")
                        ? ["invocationId": .string(UUID().uuidString), "reason": .string("Done")]
                        : ["invocationId": .string(UUID().uuidString)]
                    let actual = await service.handle(.init(id: method, method: method, params: params), peer: peer)
                    let unknown = await service.handle(.init(id: "u-\(method)", method: method, params: unknownParams), peer: peer)
                    #expect(actual.result == nil)
                    #expect(actual.error?.code == "workflow_denied")
                    #expect(actual.error?.message == expectedMessage)
                    #expect(actual.error?.message == unknown.error?.message)
                }
                #expect(syncCalls.value == 0)
                #expect(try await store.snapshot() == before)
            }
        }
    }

    @Test(arguments: ["switchedToB", "unknown", "lostControlAfterVerified", "activeA", "legacyUnavailable"])
    @MainActor
    func realOpenCodeActiveSessionInspectionEnforcesControlChannel(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-opencode-active-session-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID()
        let windowID = UUID()
        let paneUUID = UUID()
        let workspacePane = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let conversationA = "ses_aaaaaaaaaaaaaaaaaaaaaaaaaa"
        let conversationB = "ses_bbbbbbbbbbbbbbbbbbbbbbbbbb"
        let sep = String(PaneInfo.fieldSeparator)
        let paneMetaRow = ["%1", "100", "opencode", "0", "1:100", root.path].joined(separator: sep)
        let targetRow = [
            "%1", "Work", "0", "0", "opencode", root.path, "120", "24", "1", "OpenCode", "", "OpenCode",
            "1", "", "", "", "@1", "1:100", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@1",
            currentPath: root.path, windowName: "OpenCode",
            agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: "501:10:100:0"),
            claudeSessionID: conversationA,
            workspaceIdentity: workspacePane
        )
        let savedSource = try #require(AgentForkSource(pane: targetPane))
        let savedIdentity = AgentSessionIdentity(source: savedSource, processID: "10", runtimeID: "501:10:100:0")

        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let instanceA = try #require(await store.reconcile([.init(
            pluginID: "opencode", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: workspacePane, paneID: "%1", conversationID: conversationA,
            displayName: "Work · OpenCode", workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 10_000), readiness: .ready
        )]).first)
        let node = AgentWorkflowNode(name: "Reviewer", agentInstanceID: instanceA.id, allowsFinish: true, completion: .explicit)
        let repairNode = AgentWorkflowNode(name: "Repair", content: .init(text: "Fix findings"))
        let summaryNode = AgentWorkflowNode(name: "Summary", content: .init(text: "Summarize"))
        let definition = try await store.saveDefinition(
            .init(
                name: "OpenCodeActive", hostID: hostID,
                nodes: [node, repairNode, summaryNode],
                edges: [
                    .init(source: node.id, target: repairNode.id),
                    .init(source: node.id, target: summaryNode.id),
                ],
                entryNodeID: node.id,
                loop: .init(finalNodeID: repairNode.id, maximumRounds: 5, entryNodeID: node.id, exitNodeID: summaryNode.id)
            ),
            expectedRevision: nil
        )
        let started = try await store.start(
            definitionID: definition.id, expectedRevision: definition.revision,
            requestID: UUID(), now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let transcriptURL = root.appendingPathComponent("opencode-\(conversationA).jsonl")
        let running = try await store.update(runID: started.id) { execution in
            let call = try execution.prepareInvocation(nodeID: node.id, now: Date())
            try execution.beginWriting(invocationID: call.id, instance: instanceA, now: Date())
            try execution.accept(invocationID: call.id, instance: instanceA, nativeTurnID: "msg_1", transcriptPath: transcriptURL.path)
            try execution.observeStepTurn(
                invocationID: call.id, instance: instanceA,
                turn: .init(id: "msg_1", transcriptPath: transcriptURL.path, prompt: call.delivery.input.text)
            )
        }
        let call = try #require(running.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 11, userID: 501) { pid in
            switch pid {
            case 11: .init(processID: 11, parentProcessID: 10, userID: 501, startSeconds: 101, startMicroseconds: 0)
            case 10: .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            default: nil
            }
        })

        let initialControlState: OpenCodeActiveSessionState = switch scenario {
        case "switchedToB": .verified(conversationB)
        case "unknown": .unknown
        case "legacyUnavailable": .unavailable
        default: .verified(conversationA)
        }
        let controlState = LockIsolated(initialControlState)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].load = { paneID in paneID == "%1" ? savedIdentity : nil }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in pid == "10" ? "501:10:100:0" : nil }
            $0[OpenCodeNativeControlClient.self].activeSession = { _, _, _ in controlState.value }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/opencode", arguments: [], version: "opencode 1.0.0")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let ps = "PID PPID COMM\n100 1 zsh\n10 100 /opt/homebrew/bin/opencode\n"
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    let output = arguments.contains(where: { $0.contains("pane_pid") }) ? paneMetaRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane])
            let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [] }
            try await catalog.seedBridges([
                .init(
                    pluginID: "opencode", conversationID: conversationA, paneID: "%1",
                    processID: 10, processRuntimeID: "501:10:100:0", version: PluginWorkflowHook.bridgeVersion
                ),
            ])
            coordinator.agentRuntimeCatalog = catalog

            let syncCalls = LockIsolated(0)
            let service = AgentWorkflowAgentService(
                store: store,
                inspect: { try await coordinator.inspectWorkflowInstance($0, verifyNativeWriter: true, requireActiveSession: true) },
                synchronizeEvents: { _ in syncCalls.withValue { $0 += 1 } },
                provider: { _ in ocCore }
            )
            let expectedMessage =
                "No workflow invocation matching this ID is owned by this caller. Verify the exact --invocation UUID supplied with this step."

            if scenario == "lostControlAfterVerified" {
                let first = await service.handle(
                    .init(id: "s0", method: "workflow.status", params: ["invocationId": .string(call.id.uuidString)]),
                    peer: peer
                )
                #expect(first.ok, "\(first.error?.message ?? "")")
                controlState.setValue(.unavailable)
            }

            if scenario == "activeA" || scenario == "legacyUnavailable" {
                let statusResp = await service.handle(
                    .init(id: "status", method: "workflow.status", params: ["invocationId": .string(call.id.uuidString)]),
                    peer: peer
                )
                #expect(statusResp.ok, "\(statusResp.error?.message ?? "")")
                #expect(statusResp.result?["runId"] == .string(started.id.uuidString))

                let completeResp = await service.handle(
                    .init(id: "complete", method: "workflow.completeStep", params: ["invocationId": .string(call.id.uuidString)]),
                    peer: peer
                )
                #expect(completeResp.ok, "\(completeResp.error?.message ?? "")")
                #expect(try await store.snapshot().runs[0].invocations[0].stepTurn?.completionRequested == true)
            } else {
                let before = try await store.snapshot()
                for method in ["workflow.status", "workflow.attachments", "workflow.completeStep", "workflow.exitLoop", "workflow.finish"] {
                    let params: [String: JSONValue] = (method == "workflow.exitLoop" || method == "workflow.finish")
                        ? ["invocationId": .string(call.id.uuidString), "reason": .string("Done")]
                        : ["invocationId": .string(call.id.uuidString)]
                    let unknownParams: [String: JSONValue] = (method == "workflow.exitLoop" || method == "workflow.finish")
                        ? ["invocationId": .string(UUID().uuidString), "reason": .string("Done")]
                        : ["invocationId": .string(UUID().uuidString)]
                    let actual = await service.handle(.init(id: method, method: method, params: params), peer: peer)
                    let unknown = await service.handle(.init(id: "u-\(method)", method: method, params: unknownParams), peer: peer)
                    #expect(actual.result == nil)
                    #expect(actual.error?.code == "workflow_denied")
                    #expect(actual.error?.message == expectedMessage)
                    #expect(actual.error?.message == unknown.error?.message)
                }
                #expect(syncCalls.value == 0)
                #expect(try await store.snapshot() == before)
            }
        }
    }

    @Test(arguments: ["switchedToB", "absent", "unknown", "unavailableAfterRoot", "activeA"])
    @MainActor
    func realAntigravityActiveSessionInspectionEnforcesLivePresence(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-active-session-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID()
        let windowID = UUID()
        let paneUUID = UUID()
        let workspacePane = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let conversationA = UUID().uuidString
        let conversationB = UUID().uuidString
        let sep = String(PaneInfo.fieldSeparator)
        let paneMetaRow = ["%1", "100", "agy", "0", "1:100", root.path].joined(separator: sep)
        let targetRow = [
            "%1", "Work", "0", "0", "agy", root.path, "120", "24", "1", "Antigravity", "", "Antigravity",
            "1", "", "", "", "@1", "1:100", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@1",
            currentPath: root.path, windowName: "Antigravity",
            agentSession: .init(paneId: "%1", pluginID: "antigravity", state: .idle, processRuntimeID: "501:10:100:0"),
            claudeSessionID: conversationA,
            workspaceIdentity: workspacePane
        )
        let savedSource = try #require(AgentForkSource(pane: targetPane))
        let savedIdentity = AgentSessionIdentity(source: savedSource, processID: "10", runtimeID: "501:10:100:0")

        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let instanceA = try #require(await store.reconcile([.init(
            pluginID: "antigravity", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: workspacePane, paneID: "%1", conversationID: conversationA,
            displayName: "Work · Antigravity", workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 10_000), readiness: .ready
        )]).first)
        let node = AgentWorkflowNode(name: "Reviewer", agentInstanceID: instanceA.id, allowsFinish: true, completion: .explicit)
        let repairNode = AgentWorkflowNode(name: "Repair", content: .init(text: "Fix findings"))
        let summaryNode = AgentWorkflowNode(name: "Summary", content: .init(text: "Summarize"))
        let definition = try await store.saveDefinition(
            .init(
                name: "AntigravityActive", hostID: hostID,
                nodes: [node, repairNode, summaryNode],
                edges: [
                    .init(source: node.id, target: repairNode.id),
                    .init(source: node.id, target: summaryNode.id),
                ],
                entryNodeID: node.id,
                loop: .init(finalNodeID: repairNode.id, maximumRounds: 5, entryNodeID: node.id, exitNodeID: summaryNode.id)
            ),
            expectedRevision: nil
        )
        let started = try await store.start(
            definitionID: definition.id, expectedRevision: definition.revision,
            requestID: UUID(), now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let transcriptURL = root.appendingPathComponent("agy-\(conversationA).jsonl")
        let running = try await store.update(runID: started.id) { execution in
            let call = try execution.prepareInvocation(nodeID: node.id, now: Date())
            try execution.beginWriting(invocationID: call.id, instance: instanceA, now: Date())
            try execution.accept(invocationID: call.id, instance: instanceA, nativeTurnID: "step-0", transcriptPath: transcriptURL.path)
            try execution.observeStepTurn(
                invocationID: call.id, instance: instanceA,
                turn: .init(id: "step-0", transcriptPath: transcriptURL.path, prompt: call.delivery.input.text)
            )
        }
        let call = try #require(running.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 11, userID: 501) { pid in
            switch pid {
            case 11: .init(processID: 11, parentProcessID: 10, userID: 501, startSeconds: 101, startMicroseconds: 0)
            case 10: .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            default: nil
            }
        })

        let initialPresenceState: AntigravityLivePresenceState = switch scenario {
        case "switchedToB": .verified(conversationB, configurationRoot: root.path)
        case "absent": .absent(configurationRoot: root.path)
        case "unknown": .unknown
        default: .verified(conversationA, configurationRoot: root.path)
        }
        let presenceState = LockIsolated(initialPresenceState)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].load = { paneID in paneID == "%1" ? savedIdentity : nil }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in pid == "10" ? "501:10:100:0" : nil }
            $0[AntigravityProcessSessionClient.self].livePresence = { _, _ in presenceState.value }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/agy", arguments: [], version: "agy 1.6.0")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let ps = "PID PPID COMM\n100 1 zsh\n10 100 /opt/homebrew/bin/agy\n"
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    let output = arguments.contains(where: { $0.contains("pane_pid") }) ? paneMetaRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane])
            let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [] }
            try await catalog.seedBridges([
                .init(
                    pluginID: "antigravity", conversationID: conversationA, paneID: "%1",
                    processID: 10, processRuntimeID: "501:10:100:0", version: PluginWorkflowHook.bridgeVersion
                ),
            ])
            coordinator.agentRuntimeCatalog = catalog

            let syncCalls = LockIsolated(0)
            let service = AgentWorkflowAgentService(
                store: store,
                inspect: { try await coordinator.inspectWorkflowInstance($0, verifyNativeWriter: true, requireActiveSession: true) },
                synchronizeEvents: { _ in syncCalls.withValue { $0 += 1 } },
                provider: { _ in agyCore }
            )
            let expectedMessage =
                "No workflow invocation matching this ID is owned by this caller. Verify the exact --invocation UUID supplied with this step."

            if scenario == "unavailableAfterRoot" {
                let first = await service.handle(
                    .init(id: "s0", method: "workflow.status", params: ["invocationId": .string(call.id.uuidString)]),
                    peer: peer
                )
                #expect(first.ok, "\(first.error?.message ?? "")")
                presenceState.setValue(.unavailable)
            }

            if scenario == "activeA" {
                let statusResp = await service.handle(
                    .init(id: "status", method: "workflow.status", params: ["invocationId": .string(call.id.uuidString)]),
                    peer: peer
                )
                #expect(statusResp.ok, "\(statusResp.error?.message ?? "")")
                #expect(statusResp.result?["runId"] == .string(started.id.uuidString))

                let completeResp = await service.handle(
                    .init(id: "complete", method: "workflow.completeStep", params: ["invocationId": .string(call.id.uuidString)]),
                    peer: peer
                )
                #expect(completeResp.ok, "\(completeResp.error?.message ?? "")")
                #expect(try await store.snapshot().runs[0].invocations[0].stepTurn?.completionRequested == true)
            } else {
                let before = try await store.snapshot()
                for method in ["workflow.status", "workflow.attachments", "workflow.completeStep", "workflow.exitLoop", "workflow.finish"] {
                    let params: [String: JSONValue] = (method == "workflow.exitLoop" || method == "workflow.finish")
                        ? ["invocationId": .string(call.id.uuidString), "reason": .string("Done")]
                        : ["invocationId": .string(call.id.uuidString)]
                    let unknownParams: [String: JSONValue] = (method == "workflow.exitLoop" || method == "workflow.finish")
                        ? ["invocationId": .string(UUID().uuidString), "reason": .string("Done")]
                        : ["invocationId": .string(UUID().uuidString)]
                    let actual = await service.handle(.init(id: method, method: method, params: params), peer: peer)
                    let unknown = await service.handle(.init(id: "u-\(method)", method: method, params: unknownParams), peer: peer)
                    #expect(actual.result == nil)
                    #expect(actual.error?.code == "workflow_denied")
                    #expect(actual.error?.message == expectedMessage)
                    #expect(actual.error?.message == unknown.error?.message)
                }
                #expect(syncCalls.value == 0)
                #expect(try await store.snapshot() == before)
            }
        }
    }
}
