@testable import CtrlxCore
import ConcurrencyExtras
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentWorkflowAutoResumeConcurrencyTests {
    @Test(arguments: [false, true])
    func parallelCompletionCannotBypassRecoveryInputProtection(humanInput: Bool) async throws {
        let now = Date(), host = UUID(), gate = AgentWorkflowInputGate()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-recovery-concurrency-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: host, inputGate: gate)
        let observations = LockIsolated((0..<3).map { index in
            AgentWorkflowObservation(
                pluginID: "codex", processID: Int32(100 + index), processRuntimeID: "old-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index)", conversationID: "conversation-\(index)", displayName: "Agent \(index)",
                workingDirectory: "/work", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        })
        let instances = try await store.reconcile(observations.value)
        let nodes = instances.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id) }
        let definition = try await store.saveDefinition(.init(
            name: "Parallel recovery", hostID: host, nodes: nodes,
            edges: [.init(source: nodes[0].id, target: nodes[1].id), .init(source: nodes[0].id, target: nodes[2].id)],
            entryNodeID: nodes[0].id, initialInput: .init(text: "Original task")
        ), expectedRevision: nil)
        let run = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let failed = try await store.update(runID: run.id) { execution in
            let entry = try execution.prepareInvocation(nodeID: nodes[0].id, now: now)
            try execution.beginWriting(invocationID: entry.id, instance: instances[0], now: now)
            try execution.accept(invocationID: entry.id, instance: instances[0], nativeTurnID: "entry")
            try execution.succeed(.init(invocationID: entry.id, nativeTurnID: "entry", text: "Entry complete", completedAt: now), instance: instances[0], now: now)
            for index in 1...2 {
                let call = try execution.prepareInvocation(nodeID: nodes[index].id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: instances[index], now: now)
                try execution.accept(invocationID: call.id, instance: instances[index], nativeTurnID: "turn-\(index)")
            }
            let call = try #require(execution.run.invocations.first { $0.nodeID == nodes[1].id })
            try execution.fail(invocationID: call.id, instance: instances[1], nativeTurnID: "turn-1", reason: "Your access token could not be refreshed. Please log out and sign in again.")
        }
        let parallel = try #require(failed.invocations.first { $0.nodeID == nodes[2].id })
        let writes = LockIsolated(0)
        let delivery = AgentWorkflowTerminalTransport(store: store, gate: gate, temporaryDirectory: root.appendingPathComponent("input"), inspect: { $0 }, submit: { _, _, _, validate, _ in
            try validate { writes.withValue { $0 += 1 } }
        }, onFailure: { Issue.record("\($0)") })
        let runner = AgentWorkflowRunner(store: store, transport: delivery.transport, onFailure: { Issue.record("\($0)") })
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        defer { entered.continuation.finish()
            release.continuation.finish()
        }
        let recovery = AgentWorkflowAutoResume(store: store, gate: gate, restart: { _, original, claim, _, validate in
            try await validate()
            try gate.validate(claim)
            return observations.withValue {
                $0[1].processID += 100
                $0[1].processRuntimeID = "resumed"
                return $0[1].instance(hostID: host, id: original.id)
            }
        }, refresh: {
            try await store.reconcile(observations.value)
        }, schedule: { _ in
            // Hold the recovery's scheduling callback while another branch
            // schedules through the normal completion path.
            entered.continuation.yield()
            for await _ in release.stream {
                break
            }
            await runner.schedule(runID: run.id)
        })
        let checking = Task { try await recovery.check() }
        defer { checking.cancel() }
        do {
            var iterator = entered.stream.makeAsyncIterator()
            _ = await iterator.next()
            #expect(try await store.snapshot().runs[0].status == .running)
            if humanInput {
                try await gate.human(paneID: instances[1].paneID) { }
            }
            try await runner.succeeded(runID: run.id, result: .init(invocationID: parallel.id, nativeTurnID: "turn-2", text: "Parallel output", completedAt: now), instance: instances[2])
            var settled = false
            for _ in 0..<1_000 {
                let current = try await store.snapshot().runs[0]
                if writes.value > 0 || current.status == .paused {
                    settled = true
                    break
                }
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(settled)
            release.continuation.yield()
            try await checking.value
            await runner.shutdown()
            let current = try await store.snapshot().runs[0]
            #expect(writes.value == (humanInput ? 0 : 1))
            #expect(current.status == (humanInput ? .paused : .running))
            #expect(current.invocations.first { $0.id == parallel.id }?.result?.text == "Parallel output")
            #expect(current.invocations.filter { $0.nodeID == nodes[1].id }.count == 2)
        } catch {
            release.continuation.finish()
            checking.cancel()
            _ = try? await checking.value
            await runner.shutdown()
            throw error
        }
    }
}
