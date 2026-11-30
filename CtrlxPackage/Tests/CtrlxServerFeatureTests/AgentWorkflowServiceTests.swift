import ConcurrencyExtras
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct AgentWorkflowServiceTests {
    @Test
    func expiredRunRequiresExplicitRenewalAndKeepsItsIdentity() async throws {
        let clock = LockIsolated(Date(timeIntervalSince1970: 1_800_000_000))
        let f = try await fixture(clock: { clock.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await f.service.start(definitionID: f.definition.id, expectedRevision: f.definition.revision, requestID: UUID(), authorizationExpiresAt: clock.value.addingTimeInterval(60))
        let paused = try await f.service.pause(runID: run.id, expectedRevision: run.revision)
        clock.withValue { $0 = $0.addingTimeInterval(120) }
        let scans = f.backend.scans, schedules = f.backend.scheduled.count
        await #expect(throws: AgentWorkflowError.self) { try await f.service.resume(runID: run.id, expectedRevision: paused.revision) }
        #expect(f.backend.scans == scans && f.backend.scheduled.count == schedules)
        let expiresAt = clock.value.addingTimeInterval(86_400)
        let response = try await f.service.handle(.init(.renewAndResume(run.id, expectedRevision: paused.revision, roundLimit: nil, authorizationExpiresAt: expiresAt), expectedHostID: run.definition.hostID))
        let resumed = try #require(response.run)
        #expect(resumed.summary.id == run.id && resumed.summary.round == run.round && resumed.summary.authorizationExpiresAt == expiresAt)
        #expect(resumed.summary.status == .running)
        #expect(try await f.store.snapshot().runs[0].invocations == paused.invocations)
        let restarted = AgentWorkflowStore(fileURL: await f.store.fileURL, hostID: run.definition.hostID)
        #expect(try await restarted.snapshot().runs[0].authorizationExpiresAt == expiresAt)
        await #expect(throws: AgentWorkflowError.self) { try await f.service.resume(runID: run.id, expectedRevision: paused.revision, authorizationExpiresAt: expiresAt) }
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    final private class Backend {
        var observations: [AgentWorkflowObservation]
        var failScan = false
        var scans = 0
        var scheduled: [UUID] = []
        var beforeScan: (() async -> Void)?

        init() {
            self.observations = ["Developer", "Reviewer"].enumerated().map { index, name in
                .init(
                    pluginID: "codex", processID: Int32(100 + index), processRuntimeID: "start-\(index)",
                    workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(index)", conversationID: UUID().uuidString,
                    displayName: name, workingDirectory: "/work",
                    capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
                )
            }
        }

        func scan() async throws -> [AgentWorkflowObservation] {
            scans += 1
            await beforeScan?()
            if failScan {
                throw AgentWorkflowError("Process inspection unavailable")
            }
            return observations
        }
    }

    private struct Fixture {
        let root: URL
        let store: AgentWorkflowStore
        let backend: Backend
        let service: AgentWorkflowService
        let definition: AgentWorkflowDefinition
    }

    private func fixture(clock: (@Sendable () -> Date)? = nil, completion: AgentWorkflowNode.Completion = .replyEnded, unboundDeveloper: Bool = false) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-service-\(UUID())")
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let backend = Backend()
        if unboundDeveloper {
            backend.observations[0].conversationID = ""
        }
        let service = AgentWorkflowService(
            store: store, scan: { _ in try await backend.scan() },
            schedule: { id in await MainActor.run { backend.scheduled.append(id) } }, now: clock ?? { now }
        )
        let instances = try await service.refreshInstancesCatalog()
        let nodes = instances.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id, completion: completion) }
        let definition = try await service.save(.init(
            name: "Review", hostID: hostID, nodes: nodes,
            edges: [.init(source: nodes[0].id, target: nodes[1].id)], entryNodeID: nodes[0].id,
            initialInput: .init(text: "Implement the task")
        ), expectedRevision: nil)
        return .init(root: root, store: store, backend: backend, service: service, definition: definition)
    }

    private func start(_ f: Fixture, id: UUID = UUID()) async throws -> AgentWorkflowRun {
        try await f.service.start(
            definitionID: f.definition.id, expectedRevision: f.definition.revision,
            requestID: id, authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
    }

    @Test(arguments: [false, true])
    func anotherWorkflowStartsAfterFirstReceiptConfirmsSharedCatalog(coldCatalog: Bool) async throws {
        let f = try await fixture(unboundDeveloper: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let observed = f.backend.observations
        let scans = LockIsolated(0)
        let catalog = AgentRuntimeCatalog(hostID: f.definition.hostID, scan: { previous in
            scans.withValue { $0 += 1 }
            return observed.map { value in
                guard value.conversationID.isEmpty, let known = previous.first(where: { value.matchesProcess($0) }), !known.conversationID.isEmpty else { return value }
                var result = AgentWorkflowObservation(known)
                result.readiness = .unavailable
                return result
            }
        })
        if !coldCatalog {
            _ = try await catalog.snapshot(refresh: true)
        }
        let instances = try await f.store.snapshot().instances
        let developer = try #require(instances.first { $0.paneID == observed[0].paneID })
        let reviewer = try #require(instances.first { $0.paneID == observed[1].paneID })
        let development = AgentWorkflowNode(name: "Developer", agentInstanceID: developer.id, completion: .explicit)
        let originalDefinition = try await f.service.save(.init(name: "Existing workflow", hostID: f.definition.hostID, nodes: [development], edges: [], entryNodeID: development.id), expectedRevision: nil)
        let original = try await f.service.start(definitionID: originalDefinition.id, expectedRevision: originalDefinition.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600))
        let writing = try await f.store.update(runID: original.id) {
            let invocation = try $0.prepareInvocation(nodeID: development.id, now: now)
            try $0.beginWriting(invocationID: invocation.id, instance: developer, now: now)
        }
        let invocation = try #require(writing.invocations.first)
        var confirmed = developer
        confirmed.conversationID = UUID().uuidString
        try await f.store.accept(runID: original.id, invocationID: invocation.id, instance: confirmed, nativeTurnID: "accepted-turn", transcriptPath: "/fixture/native.jsonl", bindFirstConversation: true)
        let review = AgentWorkflowNode(name: "Reviewer", agentInstanceID: reviewer.id)
        let definition = try await f.service.save(.init(name: "New workflow", hostID: f.definition.hostID, nodes: [review], edges: [], entryNodeID: review.id), expectedRevision: nil)
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(store: f.store, scan: { saved in
            await catalog.seedConfirmedConversations(saved)
            return try await catalog.snapshot(refresh: true).map(AgentWorkflowObservation.init)
        }, schedule: { id in scheduled.withValue { $0.append(id) } }, now: { now })
        let id = UUID()
        let started = try await service.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: id, authorizationExpiresAt: now.addingTimeInterval(3_600))
        #expect(started.id == id && started.status == .running)
        #expect(try await catalog.snapshot().first(where: { $0.matchesProcess(confirmed) })?.readiness == .unavailable)
        let count = scans.value
        #expect(try await service.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: id, authorizationExpiresAt: now.addingTimeInterval(3_600)) == started)
        #expect(scans.value == count && scheduled.value == [id])
        #expect(try await f.store.snapshot().runs.first(where: { $0.id == original.id })?.invocations.first?.nativeTurnID == "accepted-turn")
        await service.shutdown()
    }

    @Test
    func startsPersistedRunAndRetrySurvivesBusyAgentAndChangedTemplate() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        #expect(try await f.store.snapshot().runs == [run])
        #expect(f.backend.scheduled == [run.id])
        var definition = f.definition
        definition.initialInput.text = "Another task"
        _ = try await f.service.save(definition, expectedRevision: definition.revision)
        f.backend.failScan = true
        let snapshot = try await f.service.handle(.init(.runDefinition(run.id), expectedHostID: f.definition.hostID))
        #expect(snapshot.definition == run.definition)
        #expect(try await start(f, id: run.id) == run)
        #expect(f.backend.scans == 2)
        #expect(f.backend.scheduled == [run.id])
    }

    @Test
    func perRunTaskOverrideIsFrozenAndRetryDoesNotChangeTheTemplate() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let input = AgentWorkflowInput(text: "This run only: inspect the changed implementation")
        let id = UUID(), expires = now.addingTimeInterval(3_600)
        let run = try await f.service.start(
            definitionID: f.definition.id,
            expectedRevision: f.definition.revision,
            requestID: id,
            authorizationExpiresAt: expires,
            initialInput: input
        )
        #expect(run.definition.initialInput == input)
        #expect(try await f.store.snapshot().definitions == [f.definition])
        f.backend.failScan = true
        #expect(try await f.service.start(
            definitionID: f.definition.id,
            expectedRevision: f.definition.revision,
            requestID: id,
            authorizationExpiresAt: expires,
            initialInput: input
        ) == run)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.service.start(
                definitionID: f.definition.id,
                expectedRevision: f.definition.revision,
                requestID: id,
                authorizationExpiresAt: expires,
                initialInput: .init(text: "A different task")
            )
        }
        #expect(f.backend.scheduled == [id])
    }

    @Test
    func unavailableProcessScanKeepsCatalogAndRunUntouched() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await start(f)
        let before = try await f.service.snapshot()
        f.backend.failScan = true
        await #expect(throws: AgentWorkflowError.self) { try await f.service.snapshot(refreshInstances: true) }
        #expect(try await f.service.snapshot() == before)
        #expect(f.backend.scheduled.count == 1)
    }

    @Test(arguments: [false, true])
    func failedCatalogRecheckKeepsSavedStateAndDoesNotLoop(failScan: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await start(f)
        let before = try await f.store.snapshot()
        let scans = LockIsolated(0)
        let service = AgentWorkflowService(store: f.store, scan: { previous in
            let scan = scans.withValue { $0 += 1
                return $0
            }
            #expect(scan <= 2)
            if scan > 1, failScan {
                throw AgentWorkflowError("Process inspection unavailable")
            }
            var observations = previous.map { AgentWorkflowObservation($0) }
            observations[0].conversationID = ""
            observations[0].readiness = .unavailable
            observations[1].displayName = "Uncommitted scan"
            return observations
        }, schedule: { _ in Issue.record("A failed scan must not schedule tasks.") })
        if failScan {
            await #expect(throws: AgentWorkflowError.self) { try await service.refreshInstancesCatalog() }
        } else {
            await #expect(throws: AgentWorkflowCatalogChanged.self) { try await service.refreshInstancesCatalog() }
        }
        #expect(scans.value == 2)
        #expect(try await f.store.snapshot() == before)
        #expect(f.backend.scheduled.count == 1)
        await service.shutdown()
    }

    @Test
    func pausesResumesAndEndsWithoutCreatingAnotherRun() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        let paused = try await f.service.pause(runID: run.id, expectedRevision: run.revision)
        #expect(paused.status == .paused)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.service.resume(runID: run.id, expectedRevision: run.revision)
        }
        let resumed = try await f.service.resume(runID: run.id, expectedRevision: paused.revision)
        #expect(resumed.status == .running)
        #expect(f.backend.scheduled == [run.id, run.id])
        let ended = try await f.service.end(runID: run.id, expectedRevision: resumed.revision)
        #expect(ended.status == .ended)
        try await f.service.deleteRun(id: run.id, expectedRevision: ended.revision)
        #expect(try await f.service.snapshot().runs.isEmpty)
        #expect(try await f.service.snapshot().instances.count == 2)
    }

    @Test
    func pausedRunWithoutDeliveredTasksUsesTheRestartedAgent() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        let paused = try await f.service.pause(runID: run.id, expectedRevision: run.revision)
        f.backend.observations[0].processRuntimeID = "replacement-start"
        let resumed = try await f.service.resume(runID: run.id, expectedRevision: paused.revision)
        let snapshot = try await f.service.snapshot()
        #expect(resumed.status == .running)
        #expect(snapshot.instances.first?.id != run.instances.first?.id)
        #expect(resumed.instances.first?.id == snapshot.instances.first?.id)
        #expect(f.backend.scheduled == [run.id, run.id])
    }

    @Test(arguments: [
        (AgentWorkflowReadiness.draft, "unsent input or an open editor"),
        (.awaitingHuman, "pending question, approval, or queued input"),
        (.busy, "working or preparing input"),
        (.unavailable, "terminal input could not be verified as ready"),
    ])
    func blockedAgentPreventsStart(readiness: AgentWorkflowReadiness, reason: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.backend.observations[1].readiness = readiness
        let request = ManageAgentWorkflows(.start(
            definitionID: f.definition.id, expectedRevision: f.definition.revision,
            requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600)
        ), expectedHostID: f.definition.hostID)
        let response = try await f.service.handle(request)
        let rejection = try #require(response.startRejection)
        #expect(rejection.message.hasPrefix("Reviewer: ") && rejection.message.contains(reason))
        #expect(rejection.conflicts.isEmpty && response.run == nil)
        #expect(try await f.service.snapshot().runs.isEmpty)
        #expect(f.backend.scheduled.isEmpty)
        f.backend.observations[1].readiness = .ready
        #expect(try await f.service.handle(request).run != nil)
        #expect(f.backend.scheduled.count == 1)
    }

    @Test
    func overlappingViewersShareOneCatalogScan() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let entered = AsyncStream<Void>.makeStream()
        let released = AsyncStream<Void>.makeStream()
        f.backend.beforeScan = {
            entered.continuation.yield(())
            for await _ in released.stream {
                break
            }
        }
        let first = Task { try await f.service.refreshInstancesCatalog() }
        for await _ in entered.stream {
            break
        }
        let second = Task { try await f.service.refreshInstancesCatalog() }
        // Give the second request a chance to reach the already-pending scan.
        try await Task.sleep(for: .milliseconds(20))
        #expect(f.backend.scans == 2)
        released.continuation.finish()
        #expect(try await first.value == second.value)
        #expect(f.backend.scans == 2)
        await f.service.shutdown()
    }

    @Test
    func hostMonitorFindsExitWithoutAnyViewerRequest() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        f.backend.observations.removeFirst()
        await f.service.startMonitoring(interval: .milliseconds(10))
        for _ in 0..<100 {
            if try await f.store.snapshot().runs[0].issue != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        await f.service.shutdown()
        let saved = try await f.store.snapshot().runs[0]
        #expect(saved.id == run.id && saved.status == .running)
        #expect(saved.issue?.contains("Waiting for Agent") == true)
        #expect(f.backend.scheduled == [run.id])
        let scans = f.backend.scans
        try await Task.sleep(for: .milliseconds(30))
        #expect(f.backend.scans == scans)
    }

    @Test
    func explicitStepCanWaitForDiscussionWithoutIdleTimeout() async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value }, completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        let instance = run.instances[0]
        _ = try await f.store.update(runID: run.id) { execution in
            let task = try execution.prepareInvocation(nodeID: run.definition.entryNodeID, now: now)
            try execution.beginWriting(invocationID: task.id, instance: instance, now: now)
            try execution.accept(invocationID: task.id, instance: instance, nativeTurnID: "proposal", transcriptPath: "/fixture/native.jsonl")
            try execution.stopStepTurn(invocationID: task.id, turnID: "proposal")
        }
        try await f.service.checkActiveRuns()
        clock.setValue(now.addingTimeInterval(120))
        try await f.service.checkActiveRuns()
        let waiting = try await f.store.snapshot().runs[0]
        #expect(waiting.status == .running && waiting.invocations[0].result == nil)
        #expect(f.backend.scheduled == [run.id])
        #expect(try AgentWorkflowExecution(validating: waiting).readyNodeIDs.isEmpty)
    }

    @Test
    func idleWithoutVerifiedResultPausesButNeverResendsOrCompletes() async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        let instance = run.instances[0]
        let prepared = try await f.store.update(runID: run.id) { execution in
            let invocation = try execution.prepareInvocation(nodeID: execution.run.definition.entryNodeID, now: now)
            try execution.beginWriting(invocationID: invocation.id, instance: instance, now: now)
            try execution.accept(invocationID: invocation.id, instance: instance, nativeTurnID: "accepted")
        }
        let invocation = try #require(prepared.invocations.first)
        try await f.service.checkActiveRuns()
        clock.setValue(now.addingTimeInterval(59))
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .running)
        clock.setValue(now.addingTimeInterval(60))
        try await f.service.checkActiveRuns()
        let paused = try await f.store.snapshot().runs[0]
        #expect(paused.status == .paused)
        #expect(paused.issue?.contains("without a verified final result") == true)
        #expect(paused.invocations.count == 1 && paused.invocations[0].result == nil)
        #expect(f.backend.scheduled == [run.id])
        // A late *verified* final result is retained while handoffs stay paused.
        let completed = try await f.store.update(runID: run.id) {
            try $0.succeed(.init(invocationID: invocation.id, nativeTurnID: "accepted", text: "Final", completedAt: now), instance: instance, now: now)
        }
        #expect(completed.status == .paused)
        #expect(completed.invocations[0].result?.text == "Final")
    }

    @Test
    func terminalRunsAvoidScansAndExpiryKeepsPausedCatalogFresh() async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let scans = f.backend.scans
        try await f.service.checkActiveRuns()
        #expect(f.backend.scans == scans)
        _ = try await start(f)
        clock.setValue(now.addingTimeInterval(3_601))
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .paused)
        #expect(try await f.store.snapshot().runs[0].issue?.contains("authorization expired") == true)
        let afterExpiry = f.backend.scans
        try await f.service.checkActiveRuns()
        #expect(f.backend.scans == afterExpiry + 1)
        let paused = try #require(await f.store.snapshot().runs.first)
        let ended = try await f.service.end(runID: paused.id, expectedRevision: paused.revision)
        let afterEnd = f.backend.scans
        try await f.service.checkActiveRuns()
        #expect(f.backend.scans == afterEnd)
        #expect(try await f.store.snapshot().runs.first == ended)
    }

    @Test(arguments: [AgentWorkflowReadiness.awaitingHuman, .ready])
    func pausedMonitorRefreshesRecoveredInstanceWithoutResuming(readiness: AgentWorkflowReadiness) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        _ = try await f.service.pause(runID: run.id, expectedRevision: run.revision)
        f.backend.observations[1].readiness = .unavailable
        try await f.service.checkActiveRuns()
        let paused = try #require(await f.store.snapshot().runs.first)
        #expect(paused.status == .paused)

        // A native question can arrive after a transiently unrecognized TUI.
        // Refresh its navigation state without dispatching another task.
        f.backend.observations[1].readiness = readiness
        try await f.service.checkActiveRuns()
        let snapshot = try await f.store.snapshot()
        let response = try await f.service.handle(.init(.run(run.id)))
        #expect(snapshot.runs.first == paused)
        #expect(snapshot.instances[1].id == run.instances[1].id)
        #expect(snapshot.instances[1].readiness == readiness)
        #expect(response.run?.nodes[1].instance?.readiness == readiness)
        #expect(f.backend.scheduled == [run.id])
    }

    @Test(arguments: [AgentWorkflowReadiness.draft, .awaitingHuman])
    func backgroundMonitorAllowsHumanWork(readiness: AgentWorkflowReadiness) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await start(f)
        f.backend.observations[1].readiness = readiness
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .running)
        #expect(try await f.store.snapshot().runs[0].issue == nil)
        #expect(f.backend.scheduled.count == 1)
    }

    @Test(arguments: [false, true])
    func temporaryComposerIssueWaitsAndReschedulesWithoutContinue(copyMode: Bool) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        _ = try await f.store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: run.definition.entryNodeID, now: now)
        }
        f.backend.scheduled.removeAll()
        var live = run.instances[0]
        let composer = AgentWorkflowComposer(prompt: "› ", dimPlaceholder: "Ask Codex to do anything")
        let blocked = AgentWorkflowTerminalCapture(
            ansi: "› unsent draft\n\n", width: 80, height: 2, cursorX: 14, cursorY: 0,
            cursorVisible: true, bracketedPaste: nil, inCopyMode: copyMode, foregroundCommand: "codex"
        )
        AgentWorkflowComposerInspection.apply(blocked, composer: composer, to: &live)
        #expect(live.readiness == .unavailable && live.capabilityIssue == nil)
        #expect(live.inputIssue?.contains(copyMode ? "copy mode" : "start of the Agent input") == true)
        f.backend.observations[0] = AgentWorkflowObservation(live)
        try await f.service.checkActiveRuns()
        let waiting = try await f.store.snapshot()
        #expect(waiting.instances[0].inputIssue == live.inputIssue)
        #expect(waiting.runs[0].status == .running && waiting.runs[0].issue?.contains("Waiting for Agent") == true)
        #expect(try #require(waiting.runs[0].invocations.first).status == .pending)
        #expect(f.backend.scheduled.isEmpty)

        let ready = AgentWorkflowTerminalCapture(
            ansi: "› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n", width: 80, height: 2, cursorX: 2, cursorY: 0,
            cursorVisible: true, bracketedPaste: nil, inCopyMode: false, foregroundCommand: "codex"
        )
        AgentWorkflowComposerInspection.apply(ready, composer: composer, to: &live)
        #expect(live.readiness == .ready && live.inputIssue == nil && live.capabilityIssue == nil)
        f.backend.observations[0] = AgentWorkflowObservation(live)
        try await f.service.checkActiveRuns()
        let recovered = try await f.store.snapshot()
        #expect(recovered.instances[0].inputIssue == nil)
        #expect(recovered.runs[0].status == .running && recovered.runs[0].issue == nil)
        #expect(f.backend.scheduled == [run.id])
    }
}
