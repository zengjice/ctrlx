import CodexPluginCore
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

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
            now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600)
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

    @Test("Approval pause and actionable notification are durable and deduplicated")
    func approvalNotification() async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        #expect(try await f.store.notificationContext(agentID: f.instance.agentID, runtimeID: "replaced", conversationID: f.instance.conversationID) == nil)
        let context = try #require(await f.store.notificationContext(agentID: f.instance.agentID, runtimeID: f.instance.processRuntimeID, conversationID: f.instance.conversationID))
        let action = NotificationActionContext(sessionId: f.instance.paneID, pluginId: f.instance.pluginID, requestId: "approve", form: .permission(.init(alwaysSuggestionID: nil)))
        #expect(try await f.store.pauseForApproval(context: context, requestID: "approve", body: "Allow Bash?", action: action))
        let first = try #require(await f.store.snapshot().notifications?[f.run.id])
        #expect(first.eventType == "agent.approval")
        #expect(first.agentID == f.instance.agentID && first.action == action)
        #expect(first.title.contains(f.run.definition.name))
        #expect(first.subtitle?.contains(context.nodeName) == true && first.body == "Allow Bash?")
        #expect(try await f.store.snapshot().runs.first?.status == .paused)
        #expect(try await f.store.pauseForApproval(context: context, requestID: "approve", body: "Allow Bash?", action: action))
        #expect(try await f.store.snapshot().notifications?[f.run.id]?.id == first.id)
        let fileURL = await f.store.fileURL
        let reopened = AgentWorkflowStore(fileURL: fileURL, hostID: f.instance.hostID)
        #expect(try await reopened.snapshot().notifications?[f.run.id] == first)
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
    }

    @Test("An older approval cannot replace a newer operator pause")
    func approvalPreservesOperatorControl() async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let context = try #require(await f.store.notificationContext(agentID: f.instance.agentID, runtimeID: f.instance.processRuntimeID, conversationID: f.instance.conversationID))
        _ = try await f.store.update(runID: f.run.id) { $0.pause(reason: "Operator pause", operatorInitiated: true) }
        #expect(try await !f.store.pauseForApproval(context: context, requestID: "old", body: "Allow?", action: nil))
        #expect(try await f.store.snapshot().runs.first?.issue == "Operator pause")
        #expect(try await f.store.snapshot().notifications?[f.run.id] == nil)
    }

    @Test("Resolving an Agent approval resumes the run and clears the approval alert")
    func approvalResolutionResumesRunAndClearsAlert() async throws {
        let f = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let context = try #require(await f.store.notificationContext(agentID: f.instance.agentID, runtimeID: f.instance.processRuntimeID, conversationID: f.instance.conversationID))
        let action = NotificationActionContext(sessionId: f.instance.paneID, pluginId: f.instance.pluginID, requestId: "approve-1", form: .permission(.init(alwaysSuggestionID: nil)))
        #expect(try await f.store.pauseForApproval(context: context, requestID: "approve-1", body: "Run command?", action: action))
        #expect(try await f.store.snapshot().runs.first?.status == .paused)
        #expect(try await f.store.snapshot().notifications?[f.run.id]?.needsAttention == true)

        // Same open approval or mismatched runtime/conversation must not resume the run.
        let stillOpen = try await f.store.resolveApproval(
            agentID: f.instance.agentID,
            runtimeID: f.instance.processRuntimeID,
            conversationID: f.instance.conversationID,
            openApprovalRequestID: "approve-1"
        )
        #expect(!stillOpen.modified && stillOpen.resumedRunIDs.isEmpty)
        let wrongRuntime = try await f.store.resolveApproval(
            agentID: f.instance.agentID,
            runtimeID: "other-runtime",
            conversationID: f.instance.conversationID,
            openApprovalRequestID: nil
        )
        #expect(!wrongRuntime.modified && wrongRuntime.resumedRunIDs.isEmpty)
        let wrongConversation = try await f.store.resolveApproval(
            agentID: f.instance.agentID,
            runtimeID: f.instance.processRuntimeID,
            conversationID: "other-conversation",
            openApprovalRequestID: nil
        )
        #expect(!wrongConversation.modified && wrongConversation.resumedRunIDs.isEmpty)
        #expect(try await f.store.snapshot().runs.first?.status == .paused)

        // Once the Agent leaves awaitingPermission (e.g. .working or .awaitingReplies), the run resumes cleanly.
        let resolved = try await f.store.resolveApproval(
            agentID: f.instance.agentID,
            runtimeID: f.instance.processRuntimeID,
            conversationID: f.instance.conversationID,
            openApprovalRequestID: nil
        )
        #expect(resolved == .init(modified: true, resumedRunIDs: [f.run.id]))
        let archive = try await f.store.snapshot()
        let run = try #require(archive.runs.first)
        #expect(run.status == .running)
        #expect(run.issue == nil)
        #expect(archive.notifications?[f.run.id] == nil)
        let attentionRunIDs = Set(archive.notifications?.values.filter(\.needsAttention).map(\.target.runID) ?? [])
        let status = AgentWorkflowPaneStatus(run: run, hostID: f.instance.hostID, needsAttention: attentionRunIDs.contains(run.id), paneID: f.instance.workspacePane.paneID)
        #expect(status.status == .running && !status.needsAttention)
    }

    @Test("Resolving an approval settles a step that already succeeded while paused")
    func approvalResolutionSettlesCompletedStep() async throws {
        let f = try await fixture(completion: .replyEnded)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let context = try #require(await f.store.notificationContext(agentID: f.instance.agentID, runtimeID: f.instance.processRuntimeID, conversationID: f.instance.conversationID))
        #expect(try await f.store.pauseForApproval(context: context, requestID: "approve-finish", body: "Run command?", action: nil))
        _ = try await f.store.update(runID: f.run.id) { execution in
            _ = try execution.succeed(.init(invocationID: f.invocation.id, nativeTurnID: "turn-1", text: "Done", completedAt: .now), instance: f.instance, now: .now)
        }
        #expect(try await f.store.snapshot().runs.first?.status == .paused)
        let resolved = try await f.store.resolveApproval(
            agentID: f.instance.agentID,
            runtimeID: f.instance.processRuntimeID,
            conversationID: f.instance.conversationID,
            openApprovalRequestID: nil
        )
        #expect(resolved.modified && resolved.resumedRunIDs.isEmpty)
        let archive = try await f.store.snapshot()
        #expect(archive.runs.first?.status == .completed)
        #expect(archive.notifications?[f.run.id]?.kind == .completed)
    }

    @Test("Non-approval pauses, restarts, and expired runs are never clobbered or auto-resumed")
    func approvalResolutionPreservesNonApprovalPauses() async throws {
        // 1. Pre-existing manual pause is never overwritten by a later approval.
        let manual = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: manual.directory) }
        _ = try await manual.store.update(runID: manual.run.id) { $0.pause(reason: "Paused by operator", operatorInitiated: true) }
        let manualContext = try #require(await manual.store.notificationContext(agentID: manual.instance.agentID, runtimeID: manual.instance.processRuntimeID, conversationID: manual.instance.conversationID))
        #expect(try await !manual.store.pauseForApproval(context: manualContext, requestID: "late-approval", body: "Allow?", action: nil))
        #expect(try await manual.store.snapshot().runs.first?.issue == "Paused by operator")

        // 2. Host restart after approval pause blocks automatic resume.
        let restarted = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: restarted.directory) }
        let restartContext = try #require(await restarted.store.notificationContext(agentID: restarted.instance.agentID, runtimeID: restarted.instance.processRuntimeID, conversationID: restarted.instance.conversationID))
        #expect(try await restarted.store.pauseForApproval(context: restartContext, requestID: "pre-restart", body: "Allow?", action: nil))
        let reopened = AgentWorkflowStore(fileURL: await restarted.store.fileURL, hostID: restarted.instance.hostID)
        let afterRestart = try await reopened.resolveApproval(
            agentID: restarted.instance.agentID,
            runtimeID: restarted.instance.processRuntimeID,
            conversationID: restarted.instance.conversationID,
            openApprovalRequestID: nil
        )
        #expect(!afterRestart.modified && afterRestart.resumedRunIDs.isEmpty)
        #expect(try await reopened.snapshot().runs.first?.status == .paused)

        // 3. Operator pause after approval pause blocks automatic resume.
        let superseded = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: superseded.directory) }
        let supersededContext = try #require(await superseded.store.notificationContext(agentID: superseded.instance.agentID, runtimeID: superseded.instance.processRuntimeID, conversationID: superseded.instance.conversationID))
        #expect(try await superseded.store.pauseForApproval(context: supersededContext, requestID: "req-1", body: "Allow?", action: nil))
        _ = try await superseded.store.update(runID: superseded.run.id) { $0.pause(reason: "Manual hold", operatorInitiated: true) }
        let afterManual = try await superseded.store.resolveApproval(
            agentID: superseded.instance.agentID,
            runtimeID: superseded.instance.processRuntimeID,
            conversationID: superseded.instance.conversationID,
            openApprovalRequestID: nil
        )
        #expect(!afterManual.modified && afterManual.resumedRunIDs.isEmpty)
        #expect(try await superseded.store.snapshot().runs.first?.status == .paused)

        // 4. Expired authorization blocks automatic resume.
        let expired = try await fixture(completion: .explicit)
        defer { try? FileManager.default.removeItem(at: expired.directory) }
        let expiredContext = try #require(await expired.store.notificationContext(agentID: expired.instance.agentID, runtimeID: expired.instance.processRuntimeID, conversationID: expired.instance.conversationID))
        #expect(try await expired.store.pauseForApproval(context: expiredContext, requestID: "req-exp", body: "Allow?", action: nil))
        let atExpiry = try await expired.store.resolveApproval(
            agentID: expired.instance.agentID,
            runtimeID: expired.instance.processRuntimeID,
            conversationID: expired.instance.conversationID,
            openApprovalRequestID: nil,
            now: expired.run.authorizationExpiresAt
        )
        #expect(!atExpiry.modified && atExpiry.resumedRunIDs.isEmpty)
        #expect(try await expired.store.snapshot().runs.first?.status == .paused)
    }

    @Test("Parallel approvals transfer ownership, issue, and notification copy until every branch resolves", arguments: ["resolveBFirst", "resolveAFirst", "fallbackDetail"])
    func approvalResolutionTransfersOwnershipAcrossParallelApprovals(scenario: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-parallel-approvals-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID, notificationHostName: "Mac Host")
        let observations = (0..<2).map { index in
            AgentWorkflowObservation(
                pluginID: "antigravity", processID: Int32(200 + index), processRuntimeID: "rt-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index + 1)", conversationID: "conv-\(index)", displayName: "Agent \(index)", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let instances = try await store.reconcile(observations)
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Start"))
        let a = AgentWorkflowNode(name: "Branch A", agentInstanceID: instances[0].id)
        let b = AgentWorkflowNode(name: "Branch B", agentInstanceID: instances[1].id)
        let definition = try await store.saveDefinition(.init(
            name: "Parallel approvals",
            hostID: hostID,
            nodes: [entry, a, b],
            edges: [.init(source: entry.id, target: a.id), .init(source: entry.id, target: b.id)],
            entryNodeID: entry.id
        ), expectedRevision: nil)
        let started = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600))
        _ = try await store.update(runID: started.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: .now)
            for (node, instance) in zip([a, b], instances) {
                let call = try execution.prepareInvocation(nodeID: node.id, now: .now)
                try execution.beginWriting(invocationID: call.id, instance: instance, now: .now)
                try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: node.name)
            }
        }
        let contextA = try #require(await store.notificationContext(agentID: instances[0].agentID, runtimeID: instances[0].processRuntimeID, conversationID: instances[0].conversationID))
        let contextB = try #require(await store.notificationContext(agentID: instances[1].agentID, runtimeID: instances[1].processRuntimeID, conversationID: instances[1].conversationID))
        #expect(try await store.pauseForApproval(context: contextA, requestID: "req-a", body: "Allow A?", action: nil))
        #expect(try await store.pauseForApproval(context: contextB, requestID: "req-b", body: "Allow B?", action: nil))
        let noticeBefore = try #require(await store.snapshot().notifications?[started.id])
        #expect(noticeBefore.approvalRequestID == "req-b")

        if scenario == "resolveAFirst" {
            let openB = AgentWorkflowStore.OpenApproval(
                agentID: instances[1].agentID,
                runtimeID: instances[1].processRuntimeID,
                conversationID: instances[1].conversationID,
                paneID: instances[1].paneID,
                requestID: "req-b",
                detail: "Allow B?"
            )
            let afterA = try await store.resolveApproval(
                agentID: instances[0].agentID,
                runtimeID: instances[0].processRuntimeID,
                conversationID: instances[0].conversationID,
                openApprovalRequestID: nil,
                closingRequestIDs: ["req-a"],
                openApprovals: [openB]
            )
            #expect(!afterA.modified && afterA.resumedRunIDs.isEmpty)
            let midArchive = try await store.snapshot()
            #expect(midArchive.runs.first?.status == .paused)
            #expect(midArchive.runs.first?.issue == "Branch B: approval required. Allow B?")
            #expect(midArchive.notifications?[started.id]?.approvalRequestID == "req-b")
            #expect(midArchive.notifications?[started.id]?.body == "Allow B?")

            let afterB = try await store.resolveApproval(
                agentID: instances[1].agentID,
                runtimeID: instances[1].processRuntimeID,
                conversationID: instances[1].conversationID,
                openApprovalRequestID: nil,
                closingRequestIDs: ["req-b"],
                openApprovals: []
            )
            #expect(afterB == .init(modified: true, resumedRunIDs: [started.id]))
            let finalArchive = try await store.snapshot()
            #expect(finalArchive.runs.first?.status == .running)
            #expect(finalArchive.notifications?[started.id] == nil)
            return
        }

        // Simulate partial delivery before transfer: "local" delivered, "phone" still pending.
        let now = LockIsolated(Date())
        let phoneOnline = LockIsolated(false)
        let delivered = LockIsolated<[(destination: String, subtitle: String?, body: String, requestID: String?)]>([])
        let delivery = AgentWorkflowNotificationDelivery(
            store: store,
            destinations: { ["local", "phone"] },
            send: { event, destination in
                if destination == "phone", !phoneOnline.value {
                    throw AgentWorkflowError("Offline")
                }
                delivered.withValue {
                    $0.append((destination, event.subtitle, event.body, event.approvalRequestID))
                }
            },
            now: { now.value }
        )
        try await delivery.flush()
        #expect(delivered.value.map(\.destination) == ["local"])

        let detailA: String? = scenario == "fallbackDetail" ? nil : "Run command: echo A"
        let openA = AgentWorkflowStore.OpenApproval(
            agentID: instances[0].agentID,
            runtimeID: instances[0].processRuntimeID,
            conversationID: instances[0].conversationID,
            paneID: instances[0].paneID,
            requestID: "req-a",
            detail: detailA
        )
        let afterB = try await store.resolveApproval(
            agentID: instances[1].agentID,
            runtimeID: instances[1].processRuntimeID,
            conversationID: instances[1].conversationID,
            openApprovalRequestID: nil,
            closingRequestIDs: ["req-b"],
            openApprovals: [openA]
        )
        #expect(afterB.modified && afterB.resumedRunIDs.isEmpty)
        let afterBArchive = try await store.snapshot()
        let expectedIssue = scenario == "fallbackDetail"
            ? "Branch A: approval required."
            : "Branch A: approval required. Run command: echo A"
        let expectedBody = scenario == "fallbackDetail"
            ? "Approval required for Branch A."
            : "Run command: echo A"
        #expect(afterBArchive.runs.first?.status == .paused)
        #expect(afterBArchive.runs.first?.issue == expectedIssue)
        let reassigned = try #require(afterBArchive.notifications?[started.id])
        #expect(reassigned.id == noticeBefore.id)
        #expect(reassigned.approvalRequestID == "req-a")
        #expect(reassigned.agentID == instances[0].agentID)
        #expect(reassigned.paneID == instances[0].paneID)
        #expect(reassigned.nodeName == "Branch A")
        #expect(reassigned.issue == expectedIssue)
        #expect(reassigned.subtitle == "Mac Host · Branch A · Agent 0")
        #expect(reassigned.body == expectedBody)

        // Pending destinations receive A's updated copy without re-sending to already-submitted destinations.
        phoneOnline.setValue(true)
        now.withValue { $0 = $0.addingTimeInterval(60) }
        try await delivery.flush()
        try #require(delivered.value.count == 2)
        #expect(delivered.value[1].destination == "phone")
        #expect(delivered.value[1].subtitle == "Mac Host · Branch A · Agent 0")
        #expect(delivered.value[1].body == expectedBody)
        #expect(delivered.value[1].requestID == "req-a")

        // Resolving A with no remaining open approvals resumes the run and clears the alert.
        let afterA = try await store.resolveApproval(
            agentID: instances[0].agentID,
            runtimeID: instances[0].processRuntimeID,
            conversationID: instances[0].conversationID,
            openApprovalRequestID: nil,
            closingRequestIDs: ["req-a"],
            openApprovals: []
        )
        #expect(afterA == .init(modified: true, resumedRunIDs: [started.id]))
        let finalArchive = try await store.snapshot()
        #expect(finalArchive.runs.first?.status == .running)
        #expect(finalArchive.notifications?[started.id] == nil)
    }

    @Test("Stale state callbacks never clear a live permission or plan approval, while genuine resolution resumes once", arguments: ["permission", "plan"])
    @MainActor
    func staleStateCallbackCannotResolveNewerApproval(kind: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-stale-approval-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID)
        let observations = (0..<2).map { index in
            AgentWorkflowObservation(
                pluginID: "antigravity", processID: Int32(300 + index), processRuntimeID: "rt-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index + 1)", conversationID: "conv-\(index)", displayName: "Agent \(index)", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let instances = try await store.reconcile(observations)
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Start"))
        let branchA = AgentWorkflowNode(name: "Branch A", agentInstanceID: instances[0].id, completion: .explicit)
        let branchB = AgentWorkflowNode(name: "Branch B", agentInstanceID: instances[1].id)
        let definition = try await store.saveDefinition(.init(
            name: "Approval guard",
            hostID: hostID,
            nodes: [entry, branchA, branchB],
            edges: [.init(source: entry.id, target: branchA.id), .init(source: entry.id, target: branchB.id)],
            entryNodeID: entry.id
        ), expectedRevision: nil)
        let run = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600))
        let preparedRun = try await store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: .now)
            let callA = try execution.prepareInvocation(nodeID: branchA.id, now: .now)
            try execution.beginWriting(invocationID: callA.id, instance: instances[0], now: .now)
            try execution.accept(invocationID: callA.id, instance: instances[0], nativeTurnID: "turn-a")
            _ = try execution.prepareInvocation(nodeID: branchB.id, now: .now)
        }
        let callBID = try #require(preparedRun.invocations.first(where: { $0.nodeID == branchB.id })?.id)

        let inspectCount = LockIsolated(0)
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(
                inspect: { instance in
                    inspectCount.withValue { $0 += 1 }
                    return instance
                },
                prepare: { _, _ in },
                write: { _, _ in
                    // Deliberately delay the first write so any premature revision
                    // snapshot before `didWrite` fails deterministically.
                    try await Task.sleep(for: .milliseconds(30))
                }
            ),
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[DeviceNameClient.self].current = { "Mac Host" }
        } operation: {
            let coordinator = AppCoordinator()
            let recovery = WorkspaceRecoveryController(
                store: .inMemory(),
                tmux: WorkspaceTmuxClient(
                    capture: { .init(serverID: instances[0].workspacePane.serverID, sessions: []) },
                    restore: { _ in .init(state: .init(serverID: instances[0].workspacePane.serverID, sessions: []), failures: [], createdPaneIDs: []) }
                ),
                system: .init(bootID: { "test-boot" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                mode: { .layoutAndAgents },
                captureExtras: { $0 },
                present: { _, _ in },
                resumeAgents: { source, _, _, _ in (source, []) },
                resolveHostID: { _ in hostID }
            )
            await recovery.start(periodic: false)
            coordinator.workspaceRecovery = recovery
            coordinator.agentWorkflowStore = store
            coordinator.agentWorkflowRunner = runner

            let approvalState: AgentState = kind == "plan"
                ? .awaitingPlanApproval(.init(title: "Approve Plan", plan: "Step 1"), requestID: "req-a")
                : .awaitingPermission(.init(title: "Run command", description: "git status"), requestID: "req-a")
            let pane = PaneState(
                paneId: instances[0].paneID,
                sessionName: "work",
                windowName: "Orbie dev",
                agentSession: .init(
                    paneId: instances[0].paneID,
                    pluginID: instances[0].pluginID,
                    state: approvalState,
                    processRuntimeID: instances[0].processRuntimeID
                ),
                claudeSessionID: instances[0].conversationID,
                workspaceIdentity: instances[0].workspacePane
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            #expect(coordinator.agentID(forPane: instances[0].paneID) == instances[0].agentID)

            // Pause through the real notification entry while req-a is open on the pane.
            await coordinator.handlePluginNotification(
                .init(title: "Approval", body: "Approve action?", kind: .approval),
                paneId: instances[0].paneID,
                pluginID: instances[0].pluginID,
                formState: approvalState
            )
            #expect(try await store.snapshot().runs.first?.status == .paused)
            #expect(try await store.snapshot().notifications?[run.id]?.approvalRequestID == "req-a")

            // 1. A delayed callback closing an older request (or even naming req-a while req-a is still live on the pane) must not resume or schedule Branch B.
            let identity = AppCoordinator.WorkflowApprovalIdentity(agentID: instances[0].agentID, runtimeID: instances[0].processRuntimeID, conversationID: instances[0].conversationID)
            await coordinator.resolveWorkflowApprovalIfNeeded(paneID: instances[0].paneID, closingRequestIDs: ["req-old"], identity: identity)
            await coordinator.resolveWorkflowApprovalIfNeeded(paneID: instances[0].paneID, closingRequestIDs: ["req-a"], identity: identity)
            let openReqA = AgentWorkflowStore.OpenApproval(
                agentID: instances[0].agentID,
                runtimeID: instances[0].processRuntimeID,
                conversationID: instances[0].conversationID,
                paneID: instances[0].paneID,
                requestID: "req-a",
                detail: "Approve action?"
            )
            let storeBlockedByOpen = try await store.resolveApproval(
                agentID: instances[0].agentID,
                runtimeID: instances[0].processRuntimeID,
                conversationID: instances[0].conversationID,
                openApprovalRequestID: nil,
                closingRequestIDs: nil,
                openApprovals: [openReqA]
            )
            #expect(!storeBlockedByOpen.modified && storeBlockedByOpen.resumedRunIDs.isEmpty)
            let storeBlockedByClosingID = try await store.resolveApproval(
                agentID: instances[0].agentID,
                runtimeID: instances[0].processRuntimeID,
                conversationID: instances[0].conversationID,
                openApprovalRequestID: nil,
                closingRequestIDs: ["req-old"],
                openApprovals: []
            )
            #expect(!storeBlockedByClosingID.modified && storeBlockedByClosingID.resumedRunIDs.isEmpty)
            try await Task.sleep(for: .milliseconds(50))
            #expect(try await store.snapshot().runs.first?.status == .paused)
            #expect(try await store.snapshot().notifications?[run.id]?.approvalRequestID == "req-a")
            #expect(inspectCount.value == 0)

            // 2. When the live pane genuinely leaves approval into a question (.awaitingReplies), handlePluginState resumes once, clears the alert, and dispatches Branch B.
            let question = AskUserQuestionRequest(questions: [.init(id: "q0", question: "Next step?", header: "", options: [.init(id: "q0-o0", label: "Proceed", description: "")], multiSelect: false)])
            await coordinator.handlePluginState(
                pluginID: instances[0].pluginID,
                sessionID: instances[0].conversationID,
                state: .awaitingReplies(question, requestID: "q-1"),
                tmuxPane: instances[0].paneID,
                projectPath: nil,
                permissionMode: nil
            )
            var resumedArchive = try await store.snapshot()
            for _ in 0..<200 {
                if resumedArchive.runs.first?.invocations.first(where: { $0.id == callBID })?.status == .awaitingAcceptance {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
                resumedArchive = try await store.snapshot()
            }
            #expect(resumedArchive.runs.first?.invocations.first(where: { $0.id == callBID })?.status == .awaitingAcceptance)
            #expect(resumedArchive.runs.first?.status == .running)
            #expect(resumedArchive.notifications?[run.id] == nil)
            let livePane = try #require(coordinator.windowManager.paneStates[instances[0].paneID])
            let workflowStatus = try #require(coordinator.windowManager.workflowStatus(for: livePane))
            #expect(workflowStatus.status == .running && !workflowStatus.needsAttention)
            #expect(inspectCount.value == 1)

            // 3. A subsequent .working transition does not re-modify or re-dispatch.
            let revisionAfterResume = resumedArchive.runs.first?.revision
            await coordinator.handlePluginState(
                pluginID: instances[0].pluginID,
                sessionID: instances[0].conversationID,
                state: .working,
                tmuxPane: instances[0].paneID,
                projectPath: nil,
                permissionMode: nil
            )
            #expect(try await store.snapshot().runs.first?.revision == revisionAfterResume)
            #expect(inspectCount.value == 1)

            // 4. A late approval notification for an already-closed request must not re-pause the run.
            await coordinator.handlePluginNotification(
                .init(title: "Approval", body: "Late alert", kind: .approval),
                paneId: instances[0].paneID,
                pluginID: instances[0].pluginID,
                formState: approvalState
            )
            #expect(try await store.snapshot().runs.first?.status == .running)
            #expect(try await store.snapshot().notifications?[run.id] == nil)
        }
        await runner.shutdown()
    }

    @Test(
        "Direct same-pane approval replacement clears superseded pause when final approval closes, including late notifications and parallel branches",
        arguments: ["aThenBLateNotification", "bReplacesANotificationFirst", "bReplacesALateNotification", "bReplacesAWithParallelApproval"]
    )
    @MainActor
    func samePaneApprovalReplacementClearsSupersededPause(scenario: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-replaced-approval-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID, notificationHostName: "Mac Host")
        let observations = (0..<2).map { index in
            AgentWorkflowObservation(
                pluginID: "antigravity", processID: Int32(400 + index), processRuntimeID: "rt-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index + 1)", conversationID: "conv-\(index)", displayName: "Agent \(index)", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let instances = try await store.reconcile(observations)
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Start"))
        let branchA = AgentWorkflowNode(name: "Branch A", agentInstanceID: instances[0].id, completion: .explicit)
        let branchB = AgentWorkflowNode(name: "Branch B", agentInstanceID: instances[1].id)
        let definition = try await store.saveDefinition(.init(
            name: "Replaced approval",
            hostID: hostID,
            nodes: [entry, branchA, branchB],
            edges: [.init(source: entry.id, target: branchA.id), .init(source: entry.id, target: branchB.id)],
            entryNodeID: entry.id
        ), expectedRevision: nil)
        let run = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600))
        let parallelApproval = scenario == "bReplacesAWithParallelApproval"
        _ = try await store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: .now)
            let callA = try execution.prepareInvocation(nodeID: branchA.id, now: .now)
            try execution.beginWriting(invocationID: callA.id, instance: instances[0], now: .now)
            try execution.accept(invocationID: callA.id, instance: instances[0], nativeTurnID: "turn-a")
            let callB = try execution.prepareInvocation(nodeID: branchB.id, now: .now)
            if parallelApproval {
                try execution.beginWriting(invocationID: callB.id, instance: instances[1], now: .now)
                try execution.accept(invocationID: callB.id, instance: instances[1], nativeTurnID: "turn-b")
            }
        }

        let inspectCount = LockIsolated(0)
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(
                inspect: { instance in
                    inspectCount.withValue { $0 += 1 }
                    return instance
                },
                prepare: { _, _ in },
                write: { _, _ in }
            ),
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[DeviceNameClient.self].current = { "Mac Host" }
        } operation: {
            let coordinator = AppCoordinator()
            let recovery = WorkspaceRecoveryController(
                store: .inMemory(),
                tmux: WorkspaceTmuxClient(
                    capture: { .init(serverID: instances[0].workspacePane.serverID, sessions: []) },
                    restore: { _ in .init(state: .init(serverID: instances[0].workspacePane.serverID, sessions: []), failures: [], createdPaneIDs: []) }
                ),
                system: .init(bootID: { "test-boot" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                mode: { .layoutAndAgents },
                captureExtras: { $0 },
                present: { _, _ in },
                resumeAgents: { source, _, _, _ in (source, []) },
                resolveHostID: { _ in hostID }
            )
            await recovery.start(periodic: false)
            coordinator.workspaceRecovery = recovery
            coordinator.agentWorkflowStore = store
            coordinator.agentWorkflowRunner = runner

            let paneA = PaneState(
                paneId: instances[0].paneID,
                sessionName: "work",
                windowName: "Orbie dev",
                agentSession: .init(
                    paneId: instances[0].paneID,
                    pluginID: instances[0].pluginID,
                    state: .working,
                    processRuntimeID: instances[0].processRuntimeID
                ),
                claudeSessionID: instances[0].conversationID,
                workspaceIdentity: instances[0].workspacePane
            )
            let branchBApproval = AgentState.awaitingPermission(.init(title: "Run command", description: "Allow B?"), requestID: "req-branch-b")
            let paneB = PaneState(
                paneId: instances[1].paneID,
                sessionName: "work",
                windowName: "Reviewer",
                agentSession: .init(
                    paneId: instances[1].paneID,
                    pluginID: instances[1].pluginID,
                    state: parallelApproval ? branchBApproval : .working,
                    processRuntimeID: instances[1].processRuntimeID
                ),
                claudeSessionID: instances[1].conversationID,
                workspaceIdentity: instances[1].workspacePane
            )
            coordinator.windowManager.setPaneStatesForPreview([paneA, paneB])

            let reqA = AgentState.awaitingPermission(.init(title: "Run command", description: "Allow A1?"), requestID: "conv:step-0:A")
            let reqB = AgentState.awaitingPermission(.init(title: "Run command", description: "Allow A2?"), requestID: "conv:step-0:B")

            // Step 1: Approval A opens and pauses the run.
            await coordinator.handlePluginState(
                pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                state: reqA, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
            )
            await coordinator.handlePluginNotification(
                .init(title: "Antigravity", body: "Allow A1?", kind: .approval),
                paneId: instances[0].paneID, pluginID: instances[0].pluginID, formState: reqA
            )
            #expect(try await store.snapshot().runs.first?.status == .paused)
            #expect(try await store.snapshot().notifications?[run.id]?.approvalRequestID == "conv:step-0:A")

            if scenario == "aThenBLateNotification" {
                // Control: A closes normally first, then B opens and closes before B's notification arrives.
                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                    state: .working, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                for _ in 0..<100 where inspectCount.value == 0 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(try await store.snapshot().runs.first?.status == .running)
                #expect(inspectCount.value == 1)

                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                    state: reqB, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                    state: .working, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                await coordinator.handlePluginNotification(
                    .init(title: "Antigravity", body: "Allow A2?", kind: .approval),
                    paneId: instances[0].paneID, pluginID: instances[0].pluginID, formState: reqB
                )
            } else {
                // Direct replacement: B replaces A without an intermediate PostToolUse for A.
                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                    state: reqB, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                if scenario == "bReplacesANotificationFirst" {
                    await coordinator.handlePluginNotification(
                        .init(title: "Antigravity", body: "Allow A2?", kind: .approval),
                        paneId: instances[0].paneID, pluginID: instances[0].pluginID, formState: reqB
                    )
                    #expect(try await store.snapshot().notifications?[run.id]?.approvalRequestID == "conv:step-0:B")
                }
                // While B is open, the workflow remains paused and never schedules Branch B.
                try await Task.sleep(for: .milliseconds(30))
                #expect(try await store.snapshot().runs.first?.status == .paused)
                #expect(inspectCount.value == 0)

                // B finishes and switches pane back to .working.
                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                    state: .working, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                if scenario != "bReplacesANotificationFirst" {
                    // Delayed notification for B arrives after B has already closed.
                    await coordinator.handlePluginNotification(
                        .init(title: "Antigravity", body: "Allow A2?", kind: .approval),
                        paneId: instances[0].paneID, pluginID: instances[0].pluginID, formState: reqB
                    )
                }
            }

            if parallelApproval {
                // Branch B still has an open approval, so the run stays paused and transfers ownership to Branch B.
                let midArchive = try await store.snapshot()
                #expect(midArchive.runs.first?.status == .paused)
                #expect(midArchive.runs.first?.issue == "Branch B: approval required. Run command: Allow B?")
                let transferred = try #require(midArchive.notifications?[run.id])
                #expect(transferred.approvalRequestID == "req-branch-b")
                #expect(transferred.agentID == instances[1].agentID)
                #expect(transferred.subtitle == "Mac Host · Branch B · Agent 1")
                #expect(transferred.body == "Run command: Allow B?")

                // Closing Branch B's approval finally resumes the run once and clears the alert.
                await coordinator.handlePluginState(
                    pluginID: instances[1].pluginID, sessionID: instances[1].conversationID,
                    state: .working, tmuxPane: instances[1].paneID, projectPath: nil, permissionMode: nil
                )
            } else if scenario != "aThenBLateNotification" {
                for _ in 0..<100 where inspectCount.value == 0 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(inspectCount.value == 1)
            }

            // Follow-up question and working state must not re-pause or resurrect the old approval alert.
            let question = AskUserQuestionRequest(questions: [.init(id: "q0", question: "Choose plan", header: "", options: [.init(id: "q0-o0", label: "Plan 1", description: "")], multiSelect: false)])
            await coordinator.handlePluginState(
                pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                state: .awaitingReplies(question, requestID: "conv:step-0:Q"), tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
            )
            await coordinator.handlePluginState(
                pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                state: .working, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
            )

            let finalArchive = try await store.snapshot()
            #expect(finalArchive.runs.first?.status == .running)
            #expect(finalArchive.notifications?[run.id] == nil)
            let livePane = try #require(coordinator.windowManager.paneStates[instances[0].paneID])
            let workflowStatus = try #require(coordinator.windowManager.workflowStatus(for: livePane))
            #expect(workflowStatus.status == .running && !workflowStatus.needsAttention)
            if !parallelApproval {
                #expect(inspectCount.value == 1)
            }
            #expect(coordinator.pendingClosedWorkflowApprovalsByPane[instances[0].paneID] == nil)
        }
        await runner.shutdown()
    }

    @Test(
        "Interleaved approval close callbacks preserve unreconciled IDs across B open/close, parallel branches, and session switches",
        arguments: [
            "beforeBOpensLateBNotification",
            "duringBOpenEarlyBNotification",
            "afterBClosesLateBNotification",
            "duringBOpenLateBNotification",
            "duringBOpenLateBNotificationParallel",
            "sessionSwitchDoesNotCarryOverClosedApproval",
        ]
    )
    @MainActor
    func interleavedApprovalCallbacksClearOrPreservePause(scenario: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-interleaved-approval-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID, notificationHostName: "Mac Host")
        let observations = (0..<2).map { index in
            AgentWorkflowObservation(
                pluginID: "antigravity", processID: Int32(500 + index), processRuntimeID: "rt-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index + 1)", conversationID: "conv-\(index)", displayName: "Agent \(index)", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let instances = try await store.reconcile(observations)
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Start"))
        let branchA = AgentWorkflowNode(name: "Branch A", agentInstanceID: instances[0].id, completion: .explicit)
        let branchB = AgentWorkflowNode(name: "Branch B", agentInstanceID: instances[1].id)
        let definition = try await store.saveDefinition(.init(
            name: "Interleaved approval",
            hostID: hostID,
            nodes: [entry, branchA, branchB],
            edges: [.init(source: entry.id, target: branchA.id), .init(source: entry.id, target: branchB.id)],
            entryNodeID: entry.id
        ), expectedRevision: nil)
        let run = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600))
        let parallelApproval = scenario == "duringBOpenLateBNotificationParallel"
        let preparedRun = try await store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: .now)
            let callA = try execution.prepareInvocation(nodeID: branchA.id, now: .now)
            try execution.beginWriting(invocationID: callA.id, instance: instances[0], now: .now)
            try execution.accept(invocationID: callA.id, instance: instances[0], nativeTurnID: "turn-a")
            let callB = try execution.prepareInvocation(nodeID: branchB.id, now: .now)
            if parallelApproval {
                try execution.beginWriting(invocationID: callB.id, instance: instances[1], now: .now)
                try execution.accept(invocationID: callB.id, instance: instances[1], nativeTurnID: "turn-b")
            }
        }
        let callBID = try #require(preparedRun.invocations.first(where: { $0.nodeID == branchB.id })?.id)

        let inspectCount = LockIsolated(0)
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(
                inspect: { instance in
                    inspectCount.withValue { $0 += 1 }
                    return instance
                },
                prepare: { _, _ in },
                write: { _, _ in }
            ),
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        func waitForBranchBAcceptance() async throws -> AgentWorkflowArchive {
            var archive = try await store.snapshot()
            for _ in 0..<200 {
                if archive.runs.first?.invocations.first(where: { $0.id == callBID })?.status == .awaitingAcceptance {
                    return archive
                }
                try await Task.sleep(for: .milliseconds(10))
                archive = try await store.snapshot()
            }
            return archive
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[DeviceNameClient.self].current = { "Mac Host" }
        } operation: {
            let coordinator = AppCoordinator()
            let recovery = WorkspaceRecoveryController(
                store: .inMemory(),
                tmux: WorkspaceTmuxClient(
                    capture: { .init(serverID: instances[0].workspacePane.serverID, sessions: []) },
                    restore: { _ in .init(state: .init(serverID: instances[0].workspacePane.serverID, sessions: []), failures: [], createdPaneIDs: []) }
                ),
                system: .init(bootID: { "test-boot" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                mode: { .layoutAndAgents },
                captureExtras: { $0 },
                present: { _, _ in },
                resumeAgents: { source, _, _, _ in (source, []) },
                resolveHostID: { _ in hostID }
            )
            await recovery.start(periodic: false)
            coordinator.workspaceRecovery = recovery
            coordinator.agentWorkflowStore = store
            coordinator.agentWorkflowRunner = runner

            let paneA = PaneState(
                paneId: instances[0].paneID,
                sessionName: "work",
                windowName: "Orbie dev",
                agentSession: .init(
                    paneId: instances[0].paneID,
                    pluginID: instances[0].pluginID,
                    state: .working,
                    processRuntimeID: instances[0].processRuntimeID
                ),
                claudeSessionID: instances[0].conversationID,
                workspaceIdentity: instances[0].workspacePane
            )
            let branchBApproval = AgentState.awaitingPermission(.init(title: "Run command", description: "Allow B?"), requestID: "req-branch-b")
            let paneB = PaneState(
                paneId: instances[1].paneID,
                sessionName: "work",
                windowName: "Reviewer",
                agentSession: .init(
                    paneId: instances[1].paneID,
                    pluginID: instances[1].pluginID,
                    state: parallelApproval ? branchBApproval : .working,
                    processRuntimeID: instances[1].processRuntimeID
                ),
                claudeSessionID: instances[1].conversationID,
                workspaceIdentity: instances[1].workspacePane
            )
            coordinator.windowManager.setPaneStatesForPreview([paneA, paneB])

            let reqA = AgentState.awaitingPermission(.init(title: "Run command", description: "Allow A?"), requestID: "conv:step-0:A")
            let reqB = AgentState.awaitingPermission(.init(title: "Run command", description: "Allow B?"), requestID: "conv:step-0:B")

            // 1. Approval A opens and pauses the run.
            await coordinator.handlePluginState(
                pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                state: reqA, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
            )
            await coordinator.handlePluginNotification(
                .init(title: "Antigravity", body: "Allow A?", kind: .approval),
                paneId: instances[0].paneID, pluginID: instances[0].pluginID, formState: reqA
            )
            #expect(try await store.snapshot().runs.first?.status == .paused)
            #expect(try await store.snapshot().notifications?[run.id]?.approvalRequestID == "conv:step-0:A")

            // 2. Approval A leaves to .working; capture its pending closing set before any async push completes.
            let previousRequestID = coordinator.windowManager.paneStates[instances[0].paneID]?.agentSession?.state.openApprovalRequestID
            let previousIdentity = coordinator.workflowApprovalIdentity(forPane: instances[0].paneID)
            coordinator.windowManager.applyState(
                pluginID: instances[0].pluginID,
                sessionID: instances[0].conversationID,
                state: .working,
                tmuxPane: instances[0].paneID,
                projectPath: nil
            )
            let closingA = try #require(coordinator.recordPendingClosedWorkflowApprovals(
                paneID: instances[0].paneID,
                previousRequestID: previousRequestID,
                previousIdentity: previousIdentity,
                newRequestID: coordinator.windowManager.paneStates[instances[0].paneID]?.agentSession?.state.openApprovalRequestID,
                currentIdentity: coordinator.workflowApprovalIdentity(forPane: instances[0].paneID)
            ))

            if scenario == "beforeBOpensLateBNotification" {
                // Row 1: A's close callback completes before B opens; B later closes before B's notification arrives.
                await coordinator.resolveWorkflowApprovalIfNeeded(
                    paneID: instances[0].paneID,
                    closingRequestIDs: closingA.requestIDs,
                    identity: closingA.identity
                )
                let resumed = try await waitForBranchBAcceptance()
                #expect(resumed.runs.first?.status == .running)
                let revisionAfterA = resumed.runs.first?.revision
                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                    state: reqB, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                    state: .working, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                await coordinator.handlePluginNotification(
                    .init(title: "Antigravity", body: "Allow B?", kind: .approval),
                    paneId: instances[0].paneID, pluginID: instances[0].pluginID, formState: reqB
                )
                #expect(try await store.snapshot().runs.first?.revision == revisionAfterA)
            } else if scenario == "sessionSwitchDoesNotCarryOverClosedApproval" {
                // Switching conversation invalidates A's pending closed IDs and blocks A's stale callback.
                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: "conv-switched",
                    state: reqB, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                await coordinator.resolveWorkflowApprovalIfNeeded(
                    paneID: instances[0].paneID,
                    closingRequestIDs: closingA.requestIDs,
                    identity: closingA.identity
                )
                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: "conv-switched",
                    state: .working, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                let switchedArchive = try await store.snapshot()
                #expect(switchedArchive.runs.first?.status == .paused)
                #expect(switchedArchive.notifications?[run.id]?.approvalRequestID == "conv:step-0:A")
                #expect(inspectCount.value == 0)
                #expect(coordinator.pendingClosedWorkflowApprovalsByPane[instances[0].paneID] == nil)
                return
            } else {
                // Rows 2, 3, 4 & parallel: B opens while A's closing callback is still suspended.
                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                    state: reqB, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                if scenario == "duringBOpenEarlyBNotification" {
                    await coordinator.handlePluginNotification(
                        .init(title: "Antigravity", body: "Allow B?", kind: .approval),
                        paneId: instances[0].paneID, pluginID: instances[0].pluginID, formState: reqB
                    )
                    #expect(try await store.snapshot().notifications?[run.id]?.approvalRequestID == "conv:step-0:B")
                }
                if scenario != "afterBClosesLateBNotification" {
                    // A's delayed callback runs while B is live: must stay paused and preserve A.
                    await coordinator.resolveWorkflowApprovalIfNeeded(
                        paneID: instances[0].paneID,
                        closingRequestIDs: closingA.requestIDs,
                        identity: closingA.identity
                    )
                }
                try await Task.sleep(for: .milliseconds(30))
                #expect(try await store.snapshot().runs.first?.status == .paused)
                #expect(inspectCount.value == 0)

                // B closes to .working; if B's notification was delayed it arrives afterwards.
                await coordinator.handlePluginState(
                    pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                    state: .working, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
                )
                if scenario != "duringBOpenEarlyBNotification" {
                    await coordinator.handlePluginNotification(
                        .init(title: "Antigravity", body: "Allow B?", kind: .approval),
                        paneId: instances[0].paneID, pluginID: instances[0].pluginID, formState: reqB
                    )
                }
                if scenario == "afterBClosesLateBNotification" {
                    // Row 3: A's delayed callback arrives after B has already closed and resumed the run.
                    let resumed = try await waitForBranchBAcceptance()
                    let revisionAfterB = resumed.runs.first?.revision
                    await coordinator.resolveWorkflowApprovalIfNeeded(
                        paneID: instances[0].paneID,
                        closingRequestIDs: closingA.requestIDs,
                        identity: closingA.identity
                    )
                    #expect(try await store.snapshot().runs.first?.revision == revisionAfterB)
                }
            }

            if parallelApproval {
                // Pane A finished A and B, so ownership transfers to Branch B's still-open approval.
                let midArchive = try await store.snapshot()
                #expect(midArchive.runs.first?.status == .paused)
                #expect(midArchive.runs.first?.issue == "Branch B: approval required. Run command: Allow B?")
                let transferred = try #require(midArchive.notifications?[run.id])
                #expect(transferred.approvalRequestID == "req-branch-b")
                #expect(transferred.agentID == instances[1].agentID)
                #expect(transferred.subtitle == "Mac Host · Branch B · Agent 1")
                #expect(transferred.body == "Run command: Allow B?")

                await coordinator.handlePluginState(
                    pluginID: instances[1].pluginID, sessionID: instances[1].conversationID,
                    state: .working, tmuxPane: instances[1].paneID, projectPath: nil, permissionMode: nil
                )
            } else {
                let resumed = try await waitForBranchBAcceptance()
                #expect(resumed.runs.first?.invocations.first(where: { $0.id == callBID })?.status == .awaitingAcceptance)
            }

            // Follow-up question + working must leave the run running with no workflow banner.
            let question = AskUserQuestionRequest(questions: [.init(id: "q0", question: "Next?", header: "", options: [.init(id: "q0-o0", label: "Continue", description: "")], multiSelect: false)])
            await coordinator.handlePluginState(
                pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                state: .awaitingReplies(question, requestID: "conv:step-0:Q"), tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
            )
            await coordinator.handlePluginState(
                pluginID: instances[0].pluginID, sessionID: instances[0].conversationID,
                state: .working, tmuxPane: instances[0].paneID, projectPath: nil, permissionMode: nil
            )

            let finalArchive = try await store.snapshot()
            #expect(finalArchive.runs.first?.status == .running)
            #expect(finalArchive.notifications?[run.id] == nil)
            let livePane = try #require(coordinator.windowManager.paneStates[instances[0].paneID])
            let workflowStatus = try #require(coordinator.windowManager.workflowStatus(for: livePane))
            #expect(workflowStatus.status == .running && !workflowStatus.needsAttention)
            if !parallelApproval {
                #expect(inspectCount.value == 1)
            }
            #expect(coordinator.pendingClosedWorkflowApprovalsByPane[instances[0].paneID] == nil)
        }
        await runner.shutdown()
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
}
