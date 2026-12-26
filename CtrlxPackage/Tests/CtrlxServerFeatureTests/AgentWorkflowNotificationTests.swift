import ConcurrencyExtras
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

struct AgentWorkflowNotificationTests {
    @Test(arguments: [false, true])
    func viewingAcknowledgesOnlyTheEventAndKeepsTheRunAndDeliveryHistory(completed: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let run = completed ? try await f.complete() : try await f.store.update(runID: f.run.id) { $0.pause(reason: "Agent failed") }
        let event = try #require(await f.store.snapshot().notifications?[run.id])
        let service = AgentWorkflowService(store: f.store, scan: { _ in [] }, schedule: { _ in })
        let unread = try await service.handle(.init(.run(run.id), expectedHostID: run.definition.hostID))
        #expect(unread.supportsNotificationRead == true && unread.run?.notification?.viewedAt == nil)
        await #expect(throws: AgentWorkflowError.self) {
            try await service.handle(.init(.acknowledgeNotification(runID: run.id, eventID: event.id)))
        }
        let response = try await service.handle(.init(.acknowledgeNotification(runID: run.id, eventID: event.id), expectedHostID: run.definition.hostID))
        let seen = try #require(response.run?.notification)
        #expect(seen.viewedAt != nil && !seen.needsAttention && seen.id == event.id)
        #expect(try await f.store.snapshot().runs.first == run)
        try await f.store.acknowledgeNotification(runID: run.id, eventID: event.id, now: Date().addingTimeInterval(60))
        #expect(try await f.store.snapshot().notifications?[run.id] == seen)
        let delivery = AgentWorkflowNotificationDelivery(store: f.store, destinations: { ["local", "phone"] }, send: { _, _ in Issue.record("Viewed notifications must not be retried") })
        try await delivery.flush()
        let reopened = AgentWorkflowStore(fileURL: await f.store.fileURL, hostID: run.definition.hostID)
        #expect(try await reopened.snapshot().notifications?[run.id] == seen)
    }

    @Test
    func staleReadCannotDismissANewerFailureOrAnApproval() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        _ = try await f.store.update(runID: f.run.id) { $0.pause(reason: "First failure") }
        let first = try #require(await f.store.snapshot().notifications?[f.run.id])
        try await f.store.acknowledgeNotification(runID: f.run.id, eventID: first.id)
        _ = try await f.store.update(runID: f.run.id) { $0.pause(reason: "Second failure") }
        let second = try #require(await f.store.snapshot().notifications?[f.run.id])
        #expect(second.id != first.id && second.needsAttention)
        try await f.store.acknowledgeNotification(runID: f.run.id, eventID: first.id)
        #expect(try await f.store.snapshot().notifications?[f.run.id] == second)
        var archive = try await f.store.snapshot()
        archive.notifications?[f.run.id]?.approvalRequestID = "approval"
        try await f.store.commit(archive)
        try await f.store.acknowledgeNotification(runID: f.run.id, eventID: second.id)
        #expect(try await f.store.snapshot().notifications?[f.run.id]?.needsAttention == true)
    }

    @Test
    func viewingDuringDeliveryStopsTheRemainingDestinations() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        _ = try await f.complete()
        let sent = LockIsolated<[String]>([])
        let delivery = AgentWorkflowNotificationDelivery(store: f.store, destinations: { ["local", "phone"] }, send: { event, destination in
            sent.withValue { $0.append(destination) }
            try await f.store.acknowledgeNotification(runID: event.target.runID, eventID: event.id)
        })
        try await delivery.flush()
        try await delivery.flush()
        let event = try #require(await f.store.snapshot().notifications?[f.run.id])
        #expect(sent.value == ["local"] && event.viewedAt != nil)
        #expect(event.deliveries?.first { $0.destination == "local" }?.submittedAt != nil)
        #expect(event.deliveries?.first { $0.destination == "phone" }?.submittedAt == nil)
    }

    private struct Fixture {
        let directory: URL
        let store: AgentWorkflowStore
        let run: AgentWorkflowRun

        func complete() async throws -> AgentWorkflowRun {
            try await store.update(runID: run.id) { execution in
                for node in execution.run.definition.nodes {
                    _ = try execution.prepareInvocation(nodeID: node.id, now: Date())
                }
            }
        }
    }

    private func fixture() async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-notifications-\(UUID())")
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID)
        let review = AgentWorkflowNode(name: "Review", content: .init(text: "Approved"))
        let commit = AgentWorkflowNode(name: "Commit", content: .init(text: "Final handoff"))
        let definition = try await store.saveDefinition(.init(
            name: "Develop and review", hostID: hostID, nodes: [review, commit],
            edges: [.init(source: review.id, target: commit.id)], entryNodeID: review.id
        ), expectedRevision: nil)
        let run = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        return .init(directory: directory, store: store, run: run)
    }

    @Test
    func completionIntentWaitsForFinalStepAndIsDurable() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let first = try #require(fixture.run.definition.nodes.first)
        _ = try await fixture.store.update(runID: fixture.run.id) {
            _ = try $0.prepareInvocation(nodeID: first.id, now: Date())
        }
        #expect(try await fixture.store.snapshot().notifications?[fixture.run.id] == nil)
        let completed = try await fixture.complete()
        #expect(completed.status == .completed)
        let snapshot = try await fixture.store.snapshot()
        let intent = try #require(snapshot.notifications?[fixture.run.id])
        #expect(intent.kind == .completed && intent.target.runID == completed.id)
        #expect(snapshot.unreadCompletedAlerts.map(\.target) == [intent.target])
        let restarted = AgentWorkflowStore(fileURL: fixture.directory.appendingPathComponent("ledger.json"), hostID: completed.definition.hostID)
        #expect(try await restarted.snapshot().notifications?[completed.id] == intent)
        #expect(try await restarted.snapshot().unreadCompletedAlerts.map(\.target) == [intent.target])
        _ = try await fixture.store.update(runID: completed.id) { _ in }
        #expect(try await fixture.store.snapshot().notifications?[completed.id]?.id == intent.id)
        try await fixture.store.deleteRun(id: completed.id, expectedRevision: completed.revision)
        #expect(try await fixture.store.snapshot().unreadCompletedAlerts.isEmpty)
    }

    @Test
    func manualPauseAndEndAreSilentButNewBlockingEpisodesAlert() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        _ = try await fixture.store.update(runID: fixture.run.id) { $0.pause(reason: "Operator pause", operatorInitiated: true) }
        #expect(try await fixture.store.snapshot().notifications?[fixture.run.id] == nil)
        _ = try await fixture.store.update(runID: fixture.run.id) { $0.pause(reason: "Agent failed while paused") }
        let pausedFailure = try #require(await fixture.store.snapshot().notifications?[fixture.run.id])
        #expect(pausedFailure.kind == .attention && pausedFailure.issue == "Agent failed while paused")
        #expect(try await fixture.store.snapshot().unreadCompletedAlerts.isEmpty)
        _ = try await fixture.store.update(runID: fixture.run.id) { $0.pause(reason: "Agent failed while paused") }
        #expect(try await fixture.store.snapshot().notifications?[fixture.run.id]?.id == pausedFailure.id)
        _ = try await fixture.store.update(runID: fixture.run.id) { try $0.resume(instances: [], now: Date()) }
        _ = try await fixture.store.update(runID: fixture.run.id) { $0.pause(reason: "Receipt verification timed out") }
        let first = try #require(await fixture.store.snapshot().notifications?[fixture.run.id])
        #expect(first.kind == .attention)
        _ = try await fixture.store.update(runID: fixture.run.id) { $0.pause(reason: "Receipt verification timed out") }
        #expect(try await fixture.store.snapshot().notifications?[fixture.run.id]?.id == first.id)
        _ = try await fixture.store.update(runID: fixture.run.id) { try $0.resume(instances: [], now: Date()) }
        #expect(try await fixture.store.snapshot().notifications?[fixture.run.id] == nil)
        _ = try await fixture.store.update(runID: fixture.run.id) { $0.pause(reason: "Agent unavailable") }
        #expect(try await fixture.store.snapshot().notifications?[fixture.run.id]?.id != first.id)
        _ = try await fixture.store.update(runID: fixture.run.id) { $0.end() }
        #expect(try await fixture.store.snapshot().notifications?[fixture.run.id] == nil)
        #expect(try await fixture.store.snapshot().unreadCompletedAlerts.isEmpty)
    }

    @Test("A parallel failure keeps priority over an in-flight approval")
    func approvalCannotReplaceParallelFailure() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let observations = (0..<2).map { index in
            AgentWorkflowObservation(
                pluginID: "codex", processID: Int32(100 + index), processRuntimeID: "runtime-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index)", conversationID: "native-\(index)", displayName: "Agent \(index)", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let instances = try await f.store.reconcile(observations)
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Start"))
        let a = AgentWorkflowNode(name: "A", agentInstanceID: instances[0].id)
        let b = AgentWorkflowNode(name: "B", agentInstanceID: instances[1].id)
        let definition = try await f.store.saveDefinition(.init(
            name: "Parallel",
            hostID: f.run.definition.hostID,
            nodes: [entry, a, b],
            edges: [.init(source: entry.id, target: a.id), .init(source: entry.id, target: b.id)],
            entryNodeID: entry.id
        ), expectedRevision: nil)
        let started = try await f.store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600))
        let active = try await f.store.update(runID: started.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: .now)
            for (node, instance) in zip([a, b], instances) {
                let call = try execution.prepareInvocation(nodeID: node.id, now: .now)
                try execution.beginWriting(invocationID: call.id, instance: instance, now: .now)
                try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: node.name)
            }
        }
        let context = try #require(await f.store.notificationContext(agentID: instances[0].agentID, runtimeID: instances[0].processRuntimeID, conversationID: instances[0].conversationID))
        let failed = try #require(active.invocations.first { $0.nodeID == b.id })
        _ = try await f.store.update(runID: active.id) {
            try $0.fail(invocationID: failed.id, instance: instances[1], nativeTurnID: "B", reason: "Branch failed")
        }
        let notice = try #require(await f.store.snapshot().notifications?[active.id])
        #expect(try await f.store.recordApprovalNotification(context: context, requestID: "approval", body: "Allow?", action: nil))
        #expect(try await f.store.snapshot().notifications?[active.id]?.id == notice.id)
        #expect(try await f.store.snapshot().runs.first(where: { $0.id == active.id })?.invocations.first(where: { $0.id == failed.id })?.status == .failed)
    }

    @Test("Reconciling approval notifications keeps live requests and clears resolved ones")
    func reconcileApprovalNotifications() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let pane = WorkspacePaneIdentity(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = try #require(await f.store.reconcile([.init(
            pluginID: "antigravity", processID: 101, processRuntimeID: "101:start", workspacePane: pane,
            paneID: "%9", conversationID: "conv-1", displayName: "Repair", workingDirectory: "/work",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )]).first)
        let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id)
        let definition = try await f.store.saveDefinition(.init(
            name: "Dev loop", hostID: f.run.definition.hostID, nodes: [node], edges: [], entryNodeID: node.id
        ), expectedRevision: nil)
        let started = try await f.store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600))
        _ = try await f.store.update(runID: started.id) { execution in
            let call = try execution.prepareInvocation(nodeID: node.id, now: .now)
            try execution.beginWriting(invocationID: call.id, instance: instance, now: .now)
            try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: "turn-1")
        }
        let context = try #require(await f.store.notificationContext(agentID: instance.agentID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID))
        #expect(try await f.store.recordApprovalNotification(context: context, requestID: "req-1", body: "Run command", action: nil))
        // Non-approval pause notification on another run must never be touched.
        _ = try await f.store.update(runID: f.run.id) { $0.pause(reason: "Failure") }
        let failureNotice = try #require(await f.store.snapshot().notifications?[f.run.id])

        try await f.store.reconcileApprovalNotifications(activeApprovalsByPane: ["%9": "req-1"], activeApprovalsByAgent: [instance.agentID: "req-1"])
        #expect(try await f.store.snapshot().notification(for: started.id)?.approvalRequestID == "req-1")
        #expect(try await f.store.snapshot().notification(for: f.run.id) == failureNotice)

        try await f.store.reconcileApprovalNotifications(activeApprovalsByPane: [:], activeApprovalsByAgent: [:])
        #expect(try await f.store.snapshot().notification(for: started.id) == nil)
        #expect(try await f.store.snapshot().notification(for: f.run.id) == failureNotice)
    }

    @Test("Parallel approvals deliver independently, retry failed destinations, and fall back to remaining open approvals")
    func parallelApprovalsDeliverRetryAndFallBack() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let observations = (0..<2).map { index in
            AgentWorkflowObservation(
                pluginID: "codex", processID: Int32(200 + index), processRuntimeID: "runtime-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index + 10)", conversationID: "native-\(index)", displayName: "Agent \(index)", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let instances = try await f.store.reconcile(observations)
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Start"))
        let nodeA = AgentWorkflowNode(name: "Branch A", agentInstanceID: instances[0].id)
        let nodeB = AgentWorkflowNode(name: "Branch B", agentInstanceID: instances[1].id)
        let definition = try await f.store.saveDefinition(.init(
            name: "Parallel Approvals",
            hostID: f.run.definition.hostID,
            nodes: [entry, nodeA, nodeB],
            edges: [.init(source: entry.id, target: nodeA.id), .init(source: entry.id, target: nodeB.id)],
            entryNodeID: entry.id
        ), expectedRevision: nil)
        let started = try await f.store.start(
            definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(),
            now: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600)
        )
        let active = try await f.store.update(runID: started.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: .now)
            for (node, instance) in zip([nodeA, nodeB], instances) {
                let call = try execution.prepareInvocation(nodeID: node.id, now: .now)
                try execution.beginWriting(invocationID: call.id, instance: instance, now: .now)
                try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: node.name)
            }
        }
        let contextA = try #require(await f.store.notificationContext(agentID: instances[0].agentID, runtimeID: instances[0].processRuntimeID, conversationID: instances[0].conversationID))
        let contextB = try #require(await f.store.notificationContext(agentID: instances[1].agentID, runtimeID: instances[1].processRuntimeID, conversationID: instances[1].conversationID))

        // Record both A and B (plus duplicate B) before the first flush; fail phone for A while local succeeds.
        #expect(try await f.store.recordApprovalNotification(context: contextA, requestID: "req-a", body: "Approve A", action: nil))
        #expect(try await f.store.recordApprovalNotification(context: contextB, requestID: "req-b", body: "Approve B", action: nil))
        #expect(try await f.store.recordApprovalNotification(context: contextB, requestID: "req-b", body: "Approve B", action: nil))
        let service = AgentWorkflowService(store: f.store, scan: { _ in [] }, schedule: { _ in })
        #expect(try await service.handle(.init(.run(active.id), expectedHostID: active.definition.hostID)).run?.notification?.approvalRequestID == "req-b")
        let time = LockIsolated(Date())
        let sent = LockIsolated<[(String, String)]>([])
        let failPhoneForA = LockIsolated(true)
        let delivery = AgentWorkflowNotificationDelivery(store: f.store, destinations: { ["local", "phone"] }, send: { event, destination in
            let key = event.approvalRequestID ?? "other"
            sent.withValue { $0.append((key, destination)) }
            if key == "req-a", destination == "phone", failPhoneForA.value {
                throw AgentWorkflowError("Relay offline")
            }
        }, now: { time.value })
        try await delivery.flush()
        #expect(sent.value.filter { $0.0 == "req-a" }.map(\.1) == ["local", "phone"])
        #expect(sent.value.filter { $0.0 == "req-b" }.map(\.1) == ["local", "phone"])

        // Clearing B surfaces still-open A without resending A to local; phone retries after backoff.
        try await f.store.clearApprovalNotifications(forPane: instances[1].paneID, agentID: instances[1].agentID, keepingRequestID: nil)
        let afterClearB = try await f.store.snapshot()
        #expect(afterClearB.notification(for: active.id)?.approvalRequestID == "req-a")
        #expect(afterClearB.attentionRunIDs.contains(active.id))
        #expect(try await service.handle(.init(.run(active.id), expectedHostID: active.definition.hostID)).run?.notification?.approvalRequestID == "req-a")

        failPhoneForA.withValue { $0 = false }
        time.withValue { $0 = $0.addingTimeInterval(60) }
        try await delivery.flush()
        #expect(sent.value.filter { $0.0 == "req-a" }.map(\.1) == ["local", "phone", "phone"])

        // Reconciling with A still open preserves A; resolving A clears the attention entry.
        try await f.store.reconcileApprovalNotifications(
            activeApprovalsByPane: [instances[0].paneID: "req-a"],
            activeApprovalsByAgent: [instances[0].agentID: "req-a"]
        )
        #expect(try await f.store.snapshot().notification(for: active.id)?.approvalRequestID == "req-a")
        try await f.store.clearApprovalNotifications(forPane: instances[0].paneID, agentID: instances[0].agentID, keepingRequestID: nil)
        let afterClearA = try await f.store.snapshot()
        #expect(afterClearA.notification(for: active.id) == nil)
        #expect(!afterClearA.attentionRunIDs.contains(active.id))
    }

    @Test("Parallel approval and explicit step awaiting reply coexist in both orders", arguments: [true, false])
    func parallelApprovalAndAwaitingStepReplyCoexist(approvalFirst: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let observations = (0..<2).map { index in
            AgentWorkflowObservation(
                pluginID: "codex", processID: Int32(300 + index), processRuntimeID: "runtime-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index + 20)", conversationID: "native-\(index)", displayName: "Agent \(index)", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let instances = try await f.store.reconcile(observations)
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Start"))
        let nodeA = AgentWorkflowNode(name: "Approval Step", agentInstanceID: instances[0].id)
        let nodeB = AgentWorkflowNode(name: "Explicit Step", agentInstanceID: instances[1].id, completion: .explicit)
        let definition = try await f.store.saveDefinition(.init(
            name: "Mixed Parallel",
            hostID: f.run.definition.hostID,
            nodes: [entry, nodeA, nodeB],
            edges: [.init(source: entry.id, target: nodeA.id), .init(source: entry.id, target: nodeB.id)],
            entryNodeID: entry.id
        ), expectedRevision: nil)
        let started = try await f.store.start(
            definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(),
            now: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600)
        )
        let active = try await f.store.update(runID: started.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: .now)
            let callA = try execution.prepareInvocation(nodeID: nodeA.id, now: .now)
            try execution.beginWriting(invocationID: callA.id, instance: instances[0], now: .now)
            try execution.accept(invocationID: callA.id, instance: instances[0], nativeTurnID: "a-1")
            let callB = try execution.prepareInvocation(nodeID: nodeB.id, now: .now)
            try execution.beginWriting(invocationID: callB.id, instance: instances[1], now: .now)
            try execution.didWrite(invocationID: callB.id)
            try execution.accept(invocationID: callB.id, instance: instances[1], nativeTurnID: "b-1", transcriptPath: "/mock/b.jsonl")
        }
        let callB = try #require(active.invocations.first { $0.nodeID == nodeB.id })
        let contextA = try #require(await f.store.notificationContext(agentID: instances[0].agentID, runtimeID: instances[0].processRuntimeID, conversationID: instances[0].conversationID))

        if approvalFirst {
            #expect(try await f.store.recordApprovalNotification(context: contextA, requestID: "req-a", body: "Run tests?", action: nil))
            _ = try await f.store.recordCompletionEvidence(.init(
                runID: active.id, invocation: callB, instance: instances[1],
                candidate: .init(kind: .stopCandidate, nativeTurnID: "b-1", transcriptPath: "/mock/b.jsonl", text: "Need user answer")
            ))
        } else {
            _ = try await f.store.recordCompletionEvidence(.init(
                runID: active.id, invocation: callB, instance: instances[1],
                candidate: .init(kind: .stopCandidate, nativeTurnID: "b-1", transcriptPath: "/mock/b.jsonl", text: "Need user answer")
            ))
            #expect(try await f.store.recordApprovalNotification(context: contextA, requestID: "req-a", body: "Run tests?", action: nil))
        }

        // Both distinct notifications are delivered once each, with no duplicate on a second flush.
        let sentIDs = LockIsolated<[String]>([])
        let delivery = AgentWorkflowNotificationDelivery(store: f.store, destinations: { ["local"] }, send: { event, _ in
            sentIDs.withValue { $0.append(event.approvalRequestID ?? "awaiting:\(event.stepTurnID ?? "")") }
        })
        try await delivery.flush()
        try await delivery.flush()
        #expect(Set(sentIDs.value) == ["req-a", "awaiting:b-1"])
        #expect(sentIDs.value.count == 2)

        if approvalFirst {
            // Replying to B leaves approval A visible and keeps run attention active.
            _ = try await f.store.update(runID: active.id) { execution in
                try execution.observeStepTurn(
                    invocationID: callB.id, instance: instances[1],
                    turn: .init(id: "b-2", transcriptPath: "/mock/b.jsonl", prompt: "User reply")
                )
            }
            let afterReply = try await f.store.snapshot()
            #expect(afterReply.notification(for: active.id)?.approvalRequestID == "req-a")
            #expect(afterReply.attentionRunIDs.contains(active.id))
            #expect(afterReply.runLevelAttentionRunIDs.contains(active.id))

            // Manual pause stays silent even with an open approval, retains the record, and clearing removes it.
            _ = try await f.store.update(runID: active.id) { $0.pause(reason: "Operator pause", operatorInitiated: true) }
            let paused = try await f.store.snapshot()
            #expect(paused.notification(for: active.id) == nil)
            #expect(!paused.attentionRunIDs.contains(active.id))
            #expect(paused.approvalNotifications?[active.id]?.count == 1)
            try await f.store.clearApprovalNotifications(forPane: instances[0].paneID, agentID: instances[0].agentID, keepingRequestID: nil)
            #expect(try await f.store.snapshot().approvalNotifications == nil)
        } else {
            // Clearing approval A falls back to still-waiting step B without re-sending to local.
            try await f.store.clearApprovalNotifications(forPane: instances[0].paneID, agentID: instances[0].agentID, keepingRequestID: nil)
            let afterClearA = try await f.store.snapshot()
            #expect(afterClearA.notification(for: active.id)?.awaitingStepReply == true)
            #expect(afterClearA.notification(for: active.id)?.invocationID == callB.id)
            #expect(afterClearA.attentionRunIDs.contains(active.id))
            #expect(!afterClearA.runLevelAttentionRunIDs.contains(active.id))
            try await delivery.flush()
            #expect(sentIDs.value.count == 2)
        }
    }

    @Test("Manual pause and authorization renewal keep open approvals silent while paused and resume retries")
    func manualPauseAndRenewalPreserveOpenApprovalsOnResume() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let readyObservation = AgentWorkflowObservation(
            pluginID: "codex", processID: 401, processRuntimeID: "runtime-401",
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%41", conversationID: "native-401", displayName: "Agent A", workingDirectory: "/work",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let awaitingObservation = AgentWorkflowObservation(
            pluginID: readyObservation.pluginID, processID: readyObservation.processID, processRuntimeID: readyObservation.processRuntimeID,
            workspacePane: readyObservation.workspacePane, paneID: readyObservation.paneID, conversationID: readyObservation.conversationID,
            displayName: readyObservation.displayName, workingDirectory: readyObservation.workingDirectory,
            capabilities: readyObservation.capabilities, readiness: .awaitingHuman
        )
        let instance = try #require(await f.store.reconcile([readyObservation]).first)
        let node = AgentWorkflowNode(name: "Branch A", agentInstanceID: instance.id)
        let definition = try await f.store.saveDefinition(.init(
            name: "Pause Resume Approvals",
            hostID: f.run.definition.hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let now = Date()
        let started = try await f.store.start(
            definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(),
            now: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        let active = try await f.store.update(runID: started.id) { execution in
            let call = try execution.prepareInvocation(nodeID: node.id, now: now)
            try execution.beginWriting(invocationID: call.id, instance: instance, now: now)
            try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: "turn-a")
        }
        let context = try #require(await f.store.notificationContext(agentID: instance.agentID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID))
        #expect(try await f.store.recordApprovalNotification(context: context, requestID: "req-a", body: "Allow command?", action: nil))
        let original = try #require(await f.store.snapshot().notification(for: active.id))

        let time = LockIsolated(now)
        let sent = LockIsolated<[(UUID, String)]>([])
        let failPhone = LockIsolated(true)
        let delivery = AgentWorkflowNotificationDelivery(store: f.store, destinations: { ["local", "phone"] }, send: { event, destination in
            sent.withValue { $0.append((event.id, destination)) }
            if destination == "phone", failPhone.value {
                throw AgentWorkflowError("Phone offline")
            }
        }, now: { time.value })
        try await delivery.flush()
        #expect(sent.value.map(\.1) == ["local", "phone"])

        // 1. Manual pause silences display and delivery without deleting the record.
        let service = AgentWorkflowService(store: f.store, scan: { _ in [awaitingObservation] }, schedule: { _ in }, now: { time.value })
        let paused = try await service.pause(runID: active.id, expectedRevision: active.revision)
        let pausedArchive = try await f.store.snapshot()
        #expect(pausedArchive.notification(for: active.id) == nil)
        #expect(!pausedArchive.attentionRunIDs.contains(active.id))
        #expect(pausedArchive.approvalNotifications?[active.id]?.first?.id == original.id)
        failPhone.withValue { $0 = false }
        time.withValue { $0 = $0.addingTimeInterval(120) }
        try await delivery.flush()
        #expect(sent.value.count == 2)

        // Resuming with the approval still open restores visibility and retries only phone.
        let resumed = try await service.resume(runID: active.id, expectedRevision: paused.revision)
        #expect(resumed.status == .running)
        try await f.store.reconcileApprovalNotifications(
            activeApprovalsByPane: [instance.paneID: "req-a"],
            activeApprovalsByAgent: [instance.agentID: "req-a"]
        )
        let afterResume = try await f.store.snapshot()
        #expect(afterResume.notification(for: active.id)?.id == original.id)
        #expect(afterResume.attentionRunIDs.contains(active.id))
        #expect(try await service.handle(.init(.run(active.id), expectedHostID: active.definition.hostID)).run?.notification?.id == original.id)
        try await delivery.flush()
        #expect(sent.value.map(\.1) == ["local", "phone", "phone"])

        // 2. Manual pause before first delivery stays silent while paused and delivers to all destinations on resume.
        let contextAfterResume = try #require(await f.store.notificationContext(agentID: instance.agentID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID))
        #expect(try await f.store.recordApprovalNotification(context: contextAfterResume, requestID: "req-b", body: "Second approval?", action: nil))
        let second = try #require(await f.store.snapshot().notification(for: active.id))
        let pausedBeforeSend = try await service.pause(runID: active.id, expectedRevision: resumed.revision)
        try await delivery.flush()
        #expect(sent.value.filter { $0.0 == second.id }.isEmpty)
        let resumedForSend = try await service.resume(runID: active.id, expectedRevision: pausedBeforeSend.revision)
        #expect(resumedForSend.status == .running)
        failPhone.withValue { $0 = true }
        try await delivery.flush()
        #expect(sent.value.filter { $0.0 == second.id }.map(\.1) == ["local", "phone"])

        // 3. Fault pause + renewAuthorization + resume also keeps an open approval and its retry state.
        let faultPaused = try await f.store.update(runID: active.id) { $0.pause(reason: "Transient check failure") }
        let renewed = try await service.resume(
            runID: active.id, expectedRevision: faultPaused.revision,
            authorizationExpiresAt: time.value.addingTimeInterval(7_200)
        )
        #expect(renewed.status == .running)
        #expect(try await f.store.snapshot().notification(for: active.id)?.id == second.id)
        failPhone.withValue { $0 = false }
        time.withValue { $0 = $0.addingTimeInterval(120) }
        try await delivery.flush()
        #expect(sent.value.filter { $0.0 == second.id }.map(\.1) == ["local", "phone", "phone"])

        // 4. Clearing an approval while manually paused keeps it cleared after resuming.
        let pausedAgain = try await service.pause(runID: active.id, expectedRevision: renewed.revision)
        try await f.store.clearApprovalNotifications(forPane: instance.paneID, agentID: instance.agentID, keepingRequestID: nil)
        let resumedClean = try await service.resume(runID: active.id, expectedRevision: pausedAgain.revision)
        #expect(resumedClean.status == .running)
        #expect(try await f.store.snapshot().notification(for: active.id) == nil)
        #expect(try await !f.store.snapshot().attentionRunIDs.contains(active.id))
    }

    @Test("Historical failures in the same round do not suppress approvals after a retry starts", arguments: ["beforeFailure", "duringFailure", "afterRetry"])
    func sameRoundRetryRestoresAndAllowsApprovals(timing: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let observations = (0..<2).map { index in
            AgentWorkflowObservation(
                pluginID: "codex", processID: Int32(500 + index), processRuntimeID: "runtime-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index + 50)", conversationID: "native-\(index)", displayName: "Agent \(index)", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let instances = try await f.store.reconcile(observations)
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Start"))
        let nodeA = AgentWorkflowNode(name: "Branch A", agentInstanceID: instances[0].id)
        let nodeB = AgentWorkflowNode(name: "Branch B", agentInstanceID: instances[1].id)
        let definition = try await f.store.saveDefinition(.init(
            name: "Same-Round Retry Approvals",
            hostID: f.run.definition.hostID,
            nodes: [entry, nodeA, nodeB],
            edges: [.init(source: entry.id, target: nodeA.id), .init(source: entry.id, target: nodeB.id)],
            entryNodeID: entry.id
        ), expectedRevision: nil)
        let now = Date()
        let started = try await f.store.start(
            definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(),
            now: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        let active = try await f.store.update(runID: started.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: now)
            for (node, instance) in zip([nodeA, nodeB], instances) {
                let call = try execution.prepareInvocation(nodeID: node.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: instance, now: now)
                try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: "\(node.name)-1")
            }
        }
        let contextA = try #require(await f.store.notificationContext(agentID: instances[0].agentID, runtimeID: instances[0].processRuntimeID, conversationID: instances[0].conversationID))
        let failedB = try #require(active.invocations.first { $0.nodeID == nodeB.id })
        let sent = LockIsolated<[String]>([])
        let delivery = AgentWorkflowNotificationDelivery(store: f.store, destinations: { ["local"] }, send: { event, _ in
            sent.withValue { $0.append(event.approvalRequestID ?? "non-approval:\(event.issue ?? event.kind.rawValue)") }
        })

        if timing == "beforeFailure" {
            #expect(try await f.store.recordApprovalNotification(context: contextA, requestID: "req-a", body: "Allow A?", action: nil))
        }

        // Branch B fails; failure notice takes priority over any approval while active failure remains.
        let paused = try await f.store.update(runID: active.id) {
            try $0.fail(invocationID: failedB.id, instance: instances[1], nativeTurnID: "Branch B-1", reason: "Branch B failed")
        }
        let failureNotice = try #require(await f.store.snapshot().notification(for: active.id))
        #expect(failureNotice.approvalRequestID == nil && failureNotice.issue == "Branch B failed")

        if timing == "duringFailure" {
            let pausedContextA = try #require(await f.store.notificationContext(agentID: instances[0].agentID, runtimeID: instances[0].processRuntimeID, conversationID: instances[0].conversationID))
            #expect(try await f.store.recordApprovalNotification(context: pausedContextA, requestID: "req-a", body: "Allow A?", action: nil))
            #expect(try await f.store.snapshot().notification(for: active.id)?.id == failureNotice.id)
        }

        try await delivery.flush()
        #expect(sent.value == ["non-approval:Branch B failed"])

        // Resume and retry B in the same round: historical B1(.failed) stays in invocations while B2 is running.
        let service = AgentWorkflowService(store: f.store, scan: { _ in observations }, schedule: { _ in }, now: { now })
        _ = try await service.resume(runID: active.id, expectedRevision: paused.revision)
        let retried = try await f.store.update(runID: active.id) { execution in
            let retryB = try execution.prepareInvocation(nodeID: nodeB.id, now: now)
            try execution.beginWriting(invocationID: retryB.id, instance: instances[1], now: now)
            try execution.accept(invocationID: retryB.id, instance: instances[1], nativeTurnID: "Branch B-2")
        }
        #expect(retried.round == 1 && retried.status == .running)
        #expect(retried.invocations.contains { $0.id == failedB.id && $0.status == .failed })

        let expectedRequestID: String
        if timing == "afterRetry" {
            let contextB = try #require(await f.store.notificationContext(agentID: instances[1].agentID, runtimeID: instances[1].processRuntimeID, conversationID: instances[1].conversationID))
            #expect(try await f.store.recordApprovalNotification(context: contextB, requestID: "req-b2", body: "Allow retried B?", action: nil))
            expectedRequestID = "req-b2"
        } else {
            expectedRequestID = "req-a"
        }

        let afterRetry = try await f.store.snapshot()
        #expect(afterRetry.notification(for: active.id)?.approvalRequestID == expectedRequestID)
        #expect(afterRetry.notification(for: active.id)?.issue == nil)
        #expect(afterRetry.attentionRunIDs.contains(active.id))
        #expect(try await service.handle(.init(.run(active.id), expectedHostID: active.definition.hostID)).run?.notification?.approvalRequestID == expectedRequestID)

        try await delivery.flush()
        #expect(sent.value == ["non-approval:Branch B failed", expectedRequestID])
    }

    @Test("Legacy schema-16 approval notifications migrate on load without losing delivery retries", arguments: ["awaitingReply", "parallelRetry", "manualPause"])
    func legacyApprovalNotificationsMigrateOnLoad(scenario: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-legacy-approval-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID()
        let seedStore = AgentWorkflowStore(fileURL: directory.appendingPathComponent("seed.json"), hostID: hostID, notificationHostName: "Mac")
        let readyObservations = (0..<2).map { index in
            AgentWorkflowObservation(
                pluginID: "codex", processID: Int32(600 + index), processRuntimeID: "runtime-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index + 60)", conversationID: "native-\(index)", displayName: "Agent \(index)", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let resumedObservations = [
            AgentWorkflowObservation(
                pluginID: readyObservations[0].pluginID, processID: readyObservations[0].processID, processRuntimeID: readyObservations[0].processRuntimeID,
                workspacePane: readyObservations[0].workspacePane, paneID: readyObservations[0].paneID, conversationID: readyObservations[0].conversationID,
                displayName: readyObservations[0].displayName, workingDirectory: readyObservations[0].workingDirectory,
                capabilities: readyObservations[0].capabilities, readiness: .awaitingHuman
            ),
            readyObservations[1],
        ]
        let instances = try await seedStore.reconcile(readyObservations)
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Start"))
        let nodeA = AgentWorkflowNode(name: "Branch A", agentInstanceID: instances[0].id, completion: .explicit)
        let nodeB = AgentWorkflowNode(name: "Branch B", agentInstanceID: instances[1].id, completion: .explicit)
        let definition = try await seedStore.saveDefinition(.init(
            name: "Legacy Parallel",
            hostID: hostID,
            nodes: [entry, nodeA, nodeB],
            edges: [.init(source: entry.id, target: nodeA.id), .init(source: entry.id, target: nodeB.id)],
            entryNodeID: entry.id
        ), expectedRevision: nil)
        let baseTime = Date()
        let started = try await seedStore.start(
            definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(),
            now: baseTime, authorizationExpiresAt: baseTime.addingTimeInterval(3_600)
        )
        let active = try await seedStore.update(runID: started.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: baseTime)
            for (node, instance) in zip([nodeA, nodeB], instances) {
                let call = try execution.prepareInvocation(nodeID: node.id, now: baseTime)
                try execution.beginWriting(invocationID: call.id, instance: instance, now: baseTime)
                try execution.didWrite(invocationID: call.id)
                try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: "\(node.name)-1", transcriptPath: "/mock/\(node.name).jsonl")
            }
        }
        let callA = try #require(active.invocations.first { $0.nodeID == nodeA.id })
        let callB = try #require(active.invocations.first { $0.nodeID == nodeB.id })

        // Build a HEAD-format schema-16 ledger with the approval saved in archive.notifications[runID].
        var legacyArchive = try await seedStore.snapshot()
        let runIndex = try #require(legacyArchive.runs.firstIndex { $0.id == active.id })
        legacyArchive.runs[runIndex].status = .paused
        legacyArchive.runs[runIndex].issue = "Branch A: Allow command?"
        let action = NotificationActionContext(
            sessionId: instances[0].paneID, pluginId: instances[0].pluginID,
            requestId: "req-a", form: .permission(.init(alwaysSuggestionID: nil))
        )
        var legacyEvent = AgentWorkflowNotification(
            run: legacyArchive.runs[runIndex], hostID: hostID, kind: .attention,
            hostName: "Mac", invocationID: callA.id, createdAt: baseTime
        )
        legacyEvent.nodeName = nodeA.name
        legacyEvent.agentID = instances[0].agentID
        legacyEvent.paneID = instances[0].paneID
        legacyEvent.action = action
        legacyEvent.approvalRequestID = "req-a"
        legacyEvent.attentionDetail = "Allow command?"
        var localDelivery = AgentWorkflowNotification.Delivery(destination: "local")
        localDelivery.attempts = 1
        localDelivery.lastAttemptAt = baseTime
        localDelivery.submittedAt = baseTime
        var phoneDelivery = AgentWorkflowNotification.Delivery(destination: "phone")
        phoneDelivery.attempts = 1
        phoneDelivery.lastAttemptAt = baseTime
        phoneDelivery.error = "Phone offline"
        legacyEvent.deliveries = [localDelivery, phoneDelivery]
        legacyArchive.notifications = [active.id: legacyEvent]
        legacyArchive.approvalNotifications = scenario == "awaitingReply" ? [active.id: [legacyEvent]] : nil

        let legacyFile = directory.appendingPathComponent("legacy-ledger.json")
        try JSONEncoder().encode(legacyArchive).write(to: legacyFile)

        // Loading migrates the legacy approval without changing pause state or duplicating records.
        let store = AgentWorkflowStore(fileURL: legacyFile, hostID: hostID, notificationHostName: "Mac")
        let migrated = try await store.snapshot()
        #expect(migrated.runs.first(where: { $0.id == active.id })?.status == .paused)
        #expect(migrated.notifications == nil)
        #expect(migrated.approvalNotifications?[active.id] == [legacyEvent])
        #expect(migrated.notification(for: active.id) == legacyEvent)

        // Reopening the migrated ledger retains exact delivery state and never resends local.
        let reopened = AgentWorkflowStore(fileURL: legacyFile, hostID: hostID, notificationHostName: "Mac")
        #expect(try await reopened.snapshot().approvalNotifications?[active.id] == [legacyEvent])
        let time = LockIsolated(baseTime)
        let sent = LockIsolated<[(UUID, String, String?)]>([])
        let delivery = AgentWorkflowNotificationDelivery(store: reopened, destinations: { ["local", "phone"] }, send: { event, destination in
            sent.withValue { $0.append((event.id, destination, event.approvalRequestID)) }
        }, now: { time.value })
        // Within backoff window, neither already-submitted local nor backed-off phone is sent.
        try await delivery.flush()
        #expect(sent.value.isEmpty)

        // Resume via service with A still awaiting human approval; duplicate re-report keeps original eventID.
        let service = AgentWorkflowService(
            store: reopened, scan: { _ in resumedObservations }, schedule: { _ in },
            resumeStep: { _, _ in }, now: { time.value }
        )
        let pausedRun = try #require(await reopened.snapshot().runs.first { $0.id == active.id })
        let resumed = try await service.resume(runID: active.id, expectedRevision: pausedRun.revision)
        #expect(resumed.status == .running)
        try await reopened.reconcileApprovalNotifications(
            activeApprovalsByPane: [instances[0].paneID: "req-a"],
            activeApprovalsByAgent: [instances[0].agentID: "req-a"]
        )
        let contextA = try #require(await reopened.notificationContext(agentID: instances[0].agentID, runtimeID: instances[0].processRuntimeID, conversationID: instances[0].conversationID))
        #expect(try await reopened.recordApprovalNotification(context: contextA, requestID: "req-a", body: "Allow command?", action: action))
        #expect(try await reopened.snapshot().approvalNotifications?[active.id]?.map(\.id) == [legacyEvent.id])

        switch scenario {
        case "awaitingReply":
            let liveB = try #require(resumed.invocations.first { $0.id == callB.id })
            _ = try await reopened.recordCompletionEvidence(.init(
                runID: active.id, invocation: liveB, instance: instances[1],
                candidate: .init(kind: .stopCandidate, nativeTurnID: "Branch B-1", transcriptPath: "/mock/Branch B.jsonl", text: "Need input on B")
            ))
            _ = try await reopened.update(runID: active.id) { execution in
                try execution.observeStepTurn(
                    invocationID: callB.id, instance: instances[1],
                    turn: .init(id: "Branch B-2", transcriptPath: "/mock/Branch B.jsonl", prompt: "User reply to B")
                )
            }
            #expect(try await reopened.snapshot().notification(for: active.id)?.id == legacyEvent.id)
            time.withValue { $0 = $0.addingTimeInterval(120) }
            try await delivery.flush()
            #expect(sent.value.filter { $0.0 == legacyEvent.id }.map(\.1) == ["phone"])

        case "parallelRetry":
            let failed = try await reopened.update(runID: active.id) {
                try $0.fail(invocationID: callB.id, instance: instances[1], nativeTurnID: "Branch B-1", reason: "Branch B failed")
            }
            #expect(try await reopened.snapshot().notification(for: active.id)?.approvalRequestID == nil)
            _ = try await service.resume(runID: active.id, expectedRevision: failed.revision)
            _ = try await reopened.update(runID: active.id) { execution in
                let retryB = try execution.prepareInvocation(nodeID: nodeB.id, now: time.value)
                try execution.beginWriting(invocationID: retryB.id, instance: instances[1], now: time.value)
                try execution.didWrite(invocationID: retryB.id)
                try execution.accept(invocationID: retryB.id, instance: instances[1], nativeTurnID: "Branch B-2", transcriptPath: "/mock/Branch B.jsonl")
            }
            #expect(try await reopened.snapshot().notification(for: active.id)?.id == legacyEvent.id)
            time.withValue { $0 = $0.addingTimeInterval(120) }
            try await delivery.flush()
            #expect(sent.value.filter { $0.0 == legacyEvent.id }.map(\.1) == ["phone"])

        case "manualPause":
            let pausedAgain = try await service.pause(runID: active.id, expectedRevision: resumed.revision)
            #expect(try await reopened.snapshot().notification(for: active.id) == nil)
            #expect(try await !reopened.snapshot().attentionRunIDs.contains(active.id))
            time.withValue { $0 = $0.addingTimeInterval(120) }
            try await delivery.flush()
            #expect(sent.value.isEmpty)

            _ = try await service.resume(runID: active.id, expectedRevision: pausedAgain.revision)
            #expect(try await reopened.snapshot().notification(for: active.id)?.id == legacyEvent.id)
            try await delivery.flush()
            #expect(sent.value.filter { $0.0 == legacyEvent.id }.map(\.1) == ["phone"])

        default:
            Issue.record("Unexpected scenario \(scenario)")
        }
    }

    @Test
    func migrationDoesNotNotifyHistoricalCompletions() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        _ = try await fixture.complete()
        var archive = try await fixture.store.snapshot()
        archive.schemaVersion = 11
        archive.notifications = nil
        let file = fixture.directory.appendingPathComponent("legacy.json")
        try JSONEncoder().encode(archive).write(to: file)
        let restored = try await AgentWorkflowStore(fileURL: file, hostID: archive.hostID).snapshot()
        #expect(restored.notifications == nil)
        #expect(restored.runs.first?.status == .completed)
        #expect(FileManager.default.fileExists(atPath: file.appendingPathExtension("schema-11.backup").path))
    }

    @Test
    func retriesAfterRestartOnlySendFailedDestinationsAndDoNotChangeRunRevision() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let completed = try await fixture.complete()
        let time = LockIsolated(Date())
        let sent = LockIsolated<[String]>([])
        let delivery = AgentWorkflowNotificationDelivery(store: fixture.store, destinations: { ["local", "phone"] }, send: { _, target in
            sent.withValue { $0.append(target) }
            if target == "phone" {
                throw AgentWorkflowError("Relay offline")
            }
        }, now: { time.value })
        try await delivery.flush()
        try await delivery.flush()
        #expect(sent.value == ["local", "phone"])
        let first = try #require(await fixture.store.snapshot().notifications?[completed.id])
        #expect(first.deliveries?.first(where: { $0.destination == "phone" })?.error == "Relay offline")
        #expect(try await fixture.store.snapshot().runs.first?.revision == completed.revision)
        time.withValue { $0 = $0.addingTimeInterval(60) }
        let restarted = AgentWorkflowStore(fileURL: fixture.directory.appendingPathComponent("ledger.json"), hostID: completed.definition.hostID)
        let retry = AgentWorkflowNotificationDelivery(store: restarted, destinations: { ["local", "phone"] }, send: { _, target in
            sent.withValue { $0.append(target) }
        }, now: { time.value })
        try await retry.flush()
        try await retry.flush()
        #expect(sent.value == ["local", "phone", "phone"])
        #expect(try await restarted.snapshot().notifications?[completed.id]?.deliveries?.allSatisfy { $0.submittedAt != nil } == true)
    }

    @Test
    func terminalLookupKeepsRecentCompletionWithoutLiveProcessCatalog() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let hostID = fixture.run.definition.hostID
        let pane = WorkspacePaneIdentity(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = try #require(await fixture.store.reconcile([.init(
            pluginID: "codex", processID: 101, processRuntimeID: "101:start", workspacePane: pane,
            paneID: "%1", conversationID: "native", displayName: "Developer", workingDirectory: "/work",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )]).first)
        let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instance.id)
        let definition = try await fixture.store.saveDefinition(.init(name: "Agent work", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id), expectedRevision: nil)
        let run = try await fixture.store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
        #expect(try await fixture.store.suppressesProgressNotifications(agentID: instance.agentID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID))
        #expect(try await fixture.store.suppressesProgressNotifications(agentID: instance.agentID, runtimeID: "different-process", conversationID: instance.conversationID) == false)
        let restored = AgentWorkflowStore(fileURL: await fixture.store.fileURL, hostID: hostID)
        #expect(try await restored.suppressesProgressNotifications(agentID: instance.agentID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID))
        _ = try await fixture.store.update(runID: run.id) { execution in
            let invocation = try execution.prepareInvocation(nodeID: node.id, now: Date())
            try execution.beginWriting(invocationID: invocation.id, instance: instance, now: Date())
            try execution.accept(invocationID: invocation.id, instance: instance, nativeTurnID: "turn")
            try execution.succeed(.init(invocationID: invocation.id, nativeTurnID: "turn", text: "Done", completedAt: Date()), instance: instance, now: Date())
        }
        _ = try await fixture.store.reconcile([])
        let service = AgentWorkflowService(store: fixture.store, scan: { _ in [] }, schedule: { _ in })
        let response = try await service.handle(.init(.terminal(pane)))
        #expect(response.run?.summary.id == run.id)
        #expect(response.run?.summary.status == .completed)
        #expect(response.run?.notification?.kind == .completed)
        #expect(response.run?.notification?.subtitle == "1 round")
        #expect(response.run?.notification?.body == "Result: Done")
        let reopened = AgentWorkflowStore(fileURL: await fixture.store.fileURL, hostID: hostID)
        #expect(try await reopened.snapshot().notifications?[run.id]?.subtitle == "1 round")
        #expect(try await reopened.suppressesProgressNotifications(agentID: instance.agentID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID) == false)
    }
}
