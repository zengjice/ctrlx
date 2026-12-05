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
        let intent = try #require(await fixture.store.snapshot().notifications?[fixture.run.id])
        #expect(intent.kind == .completed && intent.target.runID == completed.id)
        let restarted = AgentWorkflowStore(fileURL: fixture.directory.appendingPathComponent("ledger.json"), hostID: completed.definition.hostID)
        #expect(try await restarted.snapshot().notifications?[completed.id] == intent)
        _ = try await fixture.store.update(runID: completed.id) { _ in }
        #expect(try await fixture.store.snapshot().notifications?[completed.id]?.id == intent.id)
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
        #expect(try await f.store.pauseForApproval(context: context, requestID: "approval", body: "Allow?", action: nil))
        #expect(try await f.store.snapshot().notifications?[active.id]?.id == notice.id)
        #expect(try await f.store.snapshot().runs.first(where: { $0.id == active.id })?.invocations.first(where: { $0.id == failed.id })?.status == .failed)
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
