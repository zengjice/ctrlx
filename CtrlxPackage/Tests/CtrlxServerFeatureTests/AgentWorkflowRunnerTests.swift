import Clocks
import ConcurrencyExtras
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

private actor WorkflowDeliveryProbe {
    var writes: [AgentWorkflowInvocation] = []
    var persistedStatuses: [AgentWorkflowInvocationStatus] = []
    var prepared: [UUID] = []

    func preparing(_ id: UUID) {
        prepared.append(id)
    }

    func written(_ invocation: AgentWorkflowInvocation, persistedStatus: AgentWorkflowInvocationStatus) {
        writes.append(invocation)
        persistedStatuses.append(persistedStatus)
    }
}

struct AgentWorkflowRunnerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Fixture: Sendable {
        let directory: URL
        let store: AgentWorkflowStore
        let run: AgentWorkflowRun
    }

    private func fixture() async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-runner-\(UUID())")
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let instances = try await store.reconcile((0..<3).map { index in
            .init(
                pluginID: "codex",
                processID: Int32(index + 10),
                processRuntimeID: "runtime-\(index)",
                workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index)",
                conversationID: "conversation-\(index)",
                displayName: "Node \(index)",
                workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
        })
        let nodes = instances.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id) }
        let definition = try await store.saveDefinition(.init(
            name: "Parallel review",
            hostID: hostID,
            nodes: nodes,
            edges: [.init(source: nodes[0].id, target: nodes[1].id), .init(source: nodes[0].id, target: nodes[2].id)],
            entryNodeID: nodes[0].id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        return .init(directory: directory, store: store, run: run)
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<1_000 {
            if try await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw AgentWorkflowError("Timed out waiting for the test's workflow transition.")
    }

    private func waitForAcceptanceTimer(_ clock: TestClock<Duration>) async throws {
        try await waitUntil {
            do {
                try await clock.checkSuspension()
                return false
            } catch is Clocks.SuspensionError {
                return true
            }
        }
    }

    @Test(arguments: [false, true])
    func compactionCanDelayAcceptanceWithoutPausingOrResending(operatorPaused: Bool) async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = TestClock()
        let probe = WorkflowDeliveryProbe()
        let runner = AgentWorkflowRunner(store: fixture.store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { invocation, _ in
            await probe.written(invocation, persistedStatus: .writing)
        }), clock: AnyClock(clock), now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await runner.schedule(runID: fixture.run.id)
        try await waitForAcceptanceTimer(clock)
        let invocation = try #require(await probe.writes.first)
        let instance = try #require(invocation.instance)
        if operatorPaused {
            try await fixture.store.update(runID: fixture.run.id) { $0.pause(reason: "Operator paused", operatorInitiated: true) }
        }
        // The reported Codex turn spent 75 seconds compacting before its input
        // and UserPromptSubmit receipt became available.
        await clock.advance(by: .seconds(75))
        let waiting = try await fixture.store.snapshot().runs[0]
        #expect(waiting.status == (operatorPaused ? .paused : .running))
        #expect(waiting.invocations[0].status == .awaitingAcceptance)
        #expect(waiting.issue == (operatorPaused ? "Operator paused" : nil))
        try await runner.accepted(runID: fixture.run.id, invocationID: invocation.id, instance: instance, nativeTurnID: "delayed")
        await clock.advance(by: .seconds(225))
        let accepted = try await fixture.store.snapshot().runs[0]
        #expect(accepted.invocations[0].status == .running)
        #expect(accepted.issue == (operatorPaused ? "Operator paused" : nil))
        #expect(await probe.writes.count == 1)
        try await runner.succeeded(runID: fixture.run.id, result: .init(invocationID: invocation.id, nativeTurnID: "delayed", text: "Verified answer", completedAt: now), instance: instance)
        if operatorPaused {
            let paused = try await fixture.store.snapshot().runs[0]
            #expect(paused.status == .paused && paused.issue == "Operator paused")
            #expect(await probe.writes.count == 1)
        } else {
            try await waitUntil { await probe.writes.count == 3 }
            #expect(try await fixture.store.snapshot().runs[0].status == .running)
        }
        await runner.shutdown()
    }

    @Test
    func missingAcceptanceStillPausesAfterItsBoundedWaitWithoutResending() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = TestClock()
        let probe = WorkflowDeliveryProbe()
        let runner = AgentWorkflowRunner(store: fixture.store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { invocation, _ in
            await probe.written(invocation, persistedStatus: .writing)
        }), clock: AnyClock(clock), now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await runner.schedule(runID: fixture.run.id)
        try await waitForAcceptanceTimer(clock)
        await clock.advance(by: .seconds(299))
        #expect(try await fixture.store.snapshot().runs[0].status == .running)
        await clock.advance(by: .seconds(1))
        try await waitUntil { try await fixture.store.snapshot().runs[0].status == .paused }
        let paused = try await fixture.store.snapshot().runs[0]
        #expect(paused.invocations[0].status == .uncertain)
        #expect(paused.issue?.contains("did not confirm task acceptance") == true)
        await runner.schedule(runID: fixture.run.id)
        #expect(await probe.writes.count == 1)
        await runner.shutdown()
    }

    @Test
    func automaticRetryCreatesOneNewDeliveryAndWaitsForItsVerifiedResult() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = LockIsolated(now)
        let probe = WorkflowDeliveryProbe()
        let runner = AgentWorkflowRunner(store: fixture.store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { invocation, _ in
            let run = try await fixture.store.snapshot().runs[0]
            let persisted = try #require(run.invocations.first { $0.id == invocation.id })
            await probe.written(invocation, persistedStatus: persisted.status)
        }), now: { clock.value }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        let service = AgentWorkflowService(store: fixture.store, scan: { _ in fixture.run.instances.map(AgentWorkflowObservation.init) }, schedule: { await runner.schedule(runID: $0) }, now: { clock.value })
        await runner.schedule(runID: fixture.run.id)
        try await waitUntil { await probe.writes.count == 1 }
        let original = try #require(await probe.writes.first)
        let instance = try #require(original.instance)
        try await runner.accepted(runID: fixture.run.id, invocationID: original.id, instance: instance, nativeTurnID: "original")
        try await runner.failed(runID: fixture.run.id, invocationID: original.id, instance: instance, nativeTurnID: "original", reason: "Error running remote compact task: Connection failed: error sending request")
        try await service.checkActiveRuns()
        #expect(await probe.writes.count == 1)
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await service.checkActiveRuns()
        try await waitUntil { await probe.writes.count == 2 }
        let retried = await probe.writes[1]
        #expect(retried.id != original.id && retried.nodeID == original.nodeID && retried.round == original.round)
        #expect(try await fixture.store.snapshot().runs[0].invocations.first?.status == .failed)
        try await runner.accepted(runID: fixture.run.id, invocationID: retried.id, instance: instance, nativeTurnID: "retried")
        try await runner.succeeded(runID: fixture.run.id, result: .init(invocationID: retried.id, nativeTurnID: "retried", text: "Recovered answer", completedAt: clock.value), instance: instance)
        try await waitUntil { await probe.writes.count == 4 }
        let writes = await probe.writes
        #expect(Set(writes.map(\.id)).count == 4)
        #expect(Set(writes.dropFirst(2).map(\.nodeID)) == Set(fixture.run.definition.nodes.dropFirst().map(\.id)))
        #expect(try await fixture.store.snapshot().runs[0].invocations.first { $0.id == retried.id }?.result?.text == "Recovered answer")
        await runner.shutdown()
        await service.shutdown()
    }

    @Test
    func persistsBeforeWritingAndRunsFanOutWithoutDuplicateDelivery() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let probe = WorkflowDeliveryProbe()
        let runner = AgentWorkflowRunner(store: fixture.store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { invocation, _ in
            let run = try await fixture.store.snapshot().runs[0]
            let persisted = try #require(run.invocations.first { $0.id == invocation.id })
            await probe.written(invocation, persistedStatus: persisted.status)
        }), now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await runner.schedule(runID: fixture.run.id)
        await runner.schedule(runID: fixture.run.id)
        try await waitUntil { await probe.writes.count == 1 }
        let developer = try #require(await probe.writes.first)
        try await runner.accepted(runID: fixture.run.id, invocationID: developer.id, instance: fixture.run.instances[0], nativeTurnID: "turn-1")
        let result = AgentWorkflowResult(invocationID: developer.id, nativeTurnID: "turn-1", text: "Done", completedAt: now)
        try await runner.succeeded(runID: fixture.run.id, result: result, instance: fixture.run.instances[0])
        try await runner.succeeded(runID: fixture.run.id, result: result, instance: fixture.run.instances[0])
        try await waitUntil { await probe.writes.count == 3 }
        #expect(await probe.persistedStatuses == [.writing, .writing, .writing])
        #expect(await Set(probe.writes.map(\.id)).count == 3)
        let writes = await probe.writes
        #expect(Set(writes.dropFirst().compactMap(\.delivery.toAgentID)) == Set(fixture.run.instances.dropFirst().map(\.id)))
        await runner.shutdown()
    }

    @Test
    func pausingWhilePreparationAwaitsPreventsTerminalWrite() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let probe = WorkflowDeliveryProbe()
        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let runner = AgentWorkflowRunner(store: fixture.store, transport: .init(inspect: { $0 }, prepare: { invocation, _ in
            await probe.preparing(invocation.id)
            for await _ in release {
                break
            }
        }, write: { _, _ in Issue.record("Paused preparation must not reach the terminal") }), now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await runner.schedule(runID: fixture.run.id)
        try await waitUntil { await !probe.prepared.isEmpty }
        try await fixture.store.update(runID: fixture.run.id) { $0.pause(reason: "Human takeover") }
        continuation.yield(())
        try await waitUntil { try await fixture.store.snapshot().runs[0].issue != "Human takeover" }
        let state = try await fixture.store.snapshot().runs[0]
        #expect(state.status == .paused && state.invocations[0].status == .pending)
        await runner.shutdown()
    }

    @Test
    func provenUnwrittenInputCanResumeAndPreparationIsDiscarded() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let discarded = WorkflowDeliveryProbe()
        let runner = AgentWorkflowRunner(store: fixture.store, transport: .init(
            inspect: { $0 }, prepare: { _, _ in },
            write: { _, _ in throw AgentWorkflowInputNotWritten(reason: "Human took over before paste") },
            discard: { await discarded.preparing($0) }
        ), now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await runner.schedule(runID: fixture.run.id)
        try await waitUntil { await !discarded.prepared.isEmpty }
        let paused = try await fixture.store.snapshot().runs[0]
        #expect(paused.status == .paused && paused.invocations[0].status == .pending)
        let resumed = try await fixture.store.update(runID: fixture.run.id) {
            try $0.resume(instances: fixture.run.instances, now: now)
        }
        #expect(resumed.status == .running)
        await runner.shutdown()
    }

    @Test
    func failedWriteAndMissingAcknowledgementRemainUncertain() async throws {
        for failWrite in [true, false] {
            let fixture = try await fixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let probe = WorkflowDeliveryProbe()
            let runner = AgentWorkflowRunner(store: fixture.store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { invocation, _ in
                await probe.written(invocation, persistedStatus: .writing)
                if failWrite {
                    throw AgentWorkflowError("Connection lost after paste")
                }
            }), acceptanceTimeout: .milliseconds(10), now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
            await runner.schedule(runID: fixture.run.id)
            try await waitUntil { try await fixture.store.snapshot().runs[0].status == .paused }
            let state = try await fixture.store.snapshot().runs[0]
            #expect(state.invocations[0].status == .uncertain)
            await runner.schedule(runID: fixture.run.id)
            #expect(await probe.writes.count == 1)
            await runner.shutdown()
        }
    }

    @Test
    func stalePreflightLeavesInputUnwritten() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let runner = AgentWorkflowRunner(
            store: fixture.store,
            transport: .init(inspect: { original in
                var replaced = original
                replaced.conversationID = "reset"
                return replaced
            }, prepare: { _, _ in Issue.record("Identity must be checked before preparing") }, write: { _, _ in Issue.record("Changed Agent must not receive input") }),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        await runner.schedule(runID: fixture.run.id)
        try await waitUntil { try await fixture.store.snapshot().runs[0].issue != nil }
        #expect(try await fixture.store.snapshot().runs[0].invocations[0].status == .pending)
        #expect(try await fixture.store.snapshot().runs[0].status == .running)
        await runner.shutdown()
    }

    @Test(arguments: [AgentWorkflowReadiness.busy, .draft, .awaitingHuman, .unavailable])
    func blockedInputReportsItsSpecificCauseAndAgent(readiness: AgentWorkflowReadiness) async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let runner = AgentWorkflowRunner(
            store: fixture.store,
            transport: .init(inspect: { original in
                var live = original
                live.readiness = readiness
                return live
            }, prepare: { _, _ in Issue.record("Blocked input must not be prepared") }, write: { _, _ in Issue.record("Blocked input must not be submitted") }),
            now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        await runner.schedule(runID: fixture.run.id)
        try await waitUntil { try await fixture.store.snapshot().runs[0].issue != nil }
        let run = try await fixture.store.snapshot().runs[0]
        #expect(run.issue?.contains(fixture.run.instances[0].displayName) == true)
        let cause = switch readiness {
        case .busy: "still working"
        case .draft: "unsent draft"
        case .awaitingHuman: "needs a response"
        default: "not available yet"
        }
        #expect(run.issue?.contains(cause) == true)
        #expect(run.invocations[0].status == .pending)
        await runner.shutdown()
    }
}
