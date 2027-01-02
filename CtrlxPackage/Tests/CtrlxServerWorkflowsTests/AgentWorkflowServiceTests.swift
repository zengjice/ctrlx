@testable import CtrlxCore
import AntigravityPluginCore
import ConcurrencyExtras
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentWorkflowServiceTests {
    @Test
    func runListKeepsHistoricalTaskAndAgentNamesAfterConfigurationAndCatalogChanges() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let started = try await f.service.start(
            definitionID: f.definition.id, expectedRevision: f.definition.revision, requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600), initialInput: .init(text: "Run-specific task\nwith more context"),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        _ = try await f.service.end(runID: started.id, expectedRevision: started.revision)
        var changed = f.definition
        changed.initialInput.text = "Task for a future run"
        _ = try await f.service.save(changed, expectedRevision: changed.revision)
        for index in f.backend.observations.indices {
            f.backend.observations[index].displayName = "Renamed Agent \(index)"
        }
        let current = try await f.service.refreshInstancesCatalog()
        #expect(current.map(\.displayName) != started.instances.map(\.displayName))
        let response = try await f.service.handle(.init(.runs(offset: 0), expectedHostID: f.definition.hostID))
        let summary = try #require(response.runs?.items.first)
        #expect(summary.id == started.id && summary.status == .ended)
        #expect(summary.agentNames == started.instances.map(\.displayName))
        #expect(summary.initialTaskPreview == "Run-specific task\nwith more context")
    }

    @Test
    func expiredRunRequiresExplicitRenewalAndKeepsItsIdentity() async throws {
        let clock = LockIsolated(Date(timeIntervalSince1970: 1_800_000_000))
        let f = try await fixture(clock: { clock.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await f.service.start(definitionID: f.definition.id, expectedRevision: f.definition.revision, requestID: UUID(), authorizationExpiresAt: clock.value.addingTimeInterval(60), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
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

        init(pluginID: String = "codex", reviewerPluginID: String? = nil) {
            self.observations = ["Developer", "Reviewer"].enumerated().map { index, name in
                .init(
                    pluginID: index == 0 ? pluginID : (reviewerPluginID ?? pluginID), processID: Int32(100 + index), processRuntimeID: "start-\(index)",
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

    private func fixture(clock: (@Sendable () -> Date)? = nil, completion: AgentWorkflowNode.Completion = .replyEnded, unboundDeveloper: Bool = false, pluginID: String = "codex", reviewerPluginID: String? = nil, retryConfiguration: @escaping @Sendable () async -> AgentWorkflowRetryConfiguration = { .init() }, inputGate: AgentWorkflowInputGate? = .init(), skipRetryFeedback: @escaping AgentWorkflowRetryFeedback.Skip = { _, _, _ in false }) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-service-\(UUID())")
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: inputGate)
        let backend = Backend(pluginID: pluginID, reviewerPluginID: reviewerPluginID)
        if unboundDeveloper {
            backend.observations[0].conversationID = ""
        }
        let service = AgentWorkflowService(
            store: store, scan: { _ in try await backend.scan() },
            schedule: { id in await MainActor.run { backend.scheduled.append(id) } }, now: clock ?? { now }, retryConfiguration: retryConfiguration, skipRetryFeedback: skipRetryFeedback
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

    private func start(_ f: Fixture, id: UUID = UUID(), at date: Date? = nil) async throws -> AgentWorkflowRun {
        try await f.service.start(
            definitionID: f.definition.id, expectedRevision: f.definition.revision,
            requestID: id, authorizationExpiresAt: (date ?? now).addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
    }

    private func failEntry(_ f: Fixture, runID: UUID, reason: String, at timestamp: Date) async throws -> AgentWorkflowRun {
        let current = try #require(await f.store.snapshot().runs.first { $0.id == runID })
        let node = try #require(current.definition.nodes.first { $0.id == current.definition.entryNodeID })
        let instance = try #require(current.definition.instance(for: node.agentInstanceID, in: current.instances))
        return try await f.store.update(runID: runID) {
            let call = try $0.prepareInvocation(nodeID: f.definition.entryNodeID, now: timestamp)
            try $0.beginWriting(invocationID: call.id, instance: instance, now: timestamp)
            let turnID = UUID().uuidString
            try $0.accept(invocationID: call.id, instance: instance, nativeTurnID: turnID)
            try $0.fail(invocationID: call.id, instance: instance, nativeTurnID: turnID, reason: reason)
        }
    }

    @Test(arguments: [false, true])
    func antigravityLocationRetriesOnlyWhenSelected(selected: Bool) async throws {
        let clock = LockIsolated(now)
        var rules = AgentWorkflowRetryRule.defaultEnabled
        if selected {
            rules.insert(.antigravityLocation)
        }
        let enabled = rules
        let f = try await fixture(clock: { clock.value }, pluginID: "antigravity", retryConfiguration: { .init(enabledRules: enabled) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        _ = try await failEntry(f, runID: run.id, reason: "FAILED_PRECONDITION (code 400): User location is not supported for\nthe API use.", at: clock.value)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == (selected ? .running : .paused))
        #expect(f.backend.scheduled.count == (selected ? 2 : 1))
    }

    @Test
    func disablingRetryDuringPreflightCancelsThePendingRetry() async throws {
        let clock = LockIsolated(now)
        let rules = LockIsolated(AgentWorkflowRetryRule.defaultEnabled)
        let f = try await fixture(clock: { clock.value }, retryConfiguration: { .init(enabledRules: rules.value) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        _ = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
        try await f.service.checkActiveRuns()
        let disableAt = f.backend.scans + 2
        f.backend.beforeScan = {
            if f.backend.scans == disableAt {
                rules.setValue([])
            }
        }
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(rules.value.isEmpty)
        #expect(try await f.store.snapshot().runs[0].status == .paused)
        #expect(f.backend.scheduled.count == 1)

        f.backend.beforeScan = nil
        rules.setValue(AgentWorkflowRetryRule.defaultEnabled)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .running)
        #expect(f.backend.scheduled.count == 2)
    }

    @Test
    func disablingAllRulesStillAllowsManualResume() async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value }, retryConfiguration: { .init(enabledRules: []) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        _ = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(300) }
        try await f.service.checkActiveRuns()
        let paused = try #require(await f.store.snapshot().runs.first { $0.id == run.id })
        #expect(paused.status == .paused && f.backend.scheduled.count == 1)
        let resumed = try await f.service.resume(runID: run.id, expectedRevision: paused.revision)
        #expect(resumed.status == .running && f.backend.scheduled.count == 2)
    }

    @Test
    func narrowingAgentScopeDuringPreflightStopsThePendingRetry() async throws {
        let clock = LockIsolated(now)
        let configuration = LockIsolated(AgentWorkflowRetryConfiguration())
        let f = try await fixture(clock: { clock.value }, retryConfiguration: { configuration.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        _ = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
        try await f.service.checkActiveRuns()
        let narrowAt = f.backend.scans + 2
        f.backend.beforeScan = {
            if f.backend.scans == narrowAt {
                configuration.withValue { $0.agentTypesByRule[AgentWorkflowRetryRule.connection.rawValue] = ["antigravity"] }
            }
        }
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .paused)
        #expect(f.backend.scheduled.count == 1)

        f.backend.beforeScan = nil
        configuration.withValue { $0.agentTypesByRule[AgentWorkflowRetryRule.connection.rawValue] = ["codex"] }
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .running)
        #expect(f.backend.scheduled.count == 2)
    }

    private func startParallelBranches(_ f: Fixture, at now: Date) async throws -> AgentWorkflowRun {
        let root = AgentWorkflowNode(name: "Brief", content: .init(text: "Parallel task"))
        let agents = f.definition.nodes
        let definition = try await f.service.save(.init(
            name: "Parallel", hostID: f.definition.hostID, nodes: [root] + agents,
            edges: agents.map { .init(source: root.id, target: $0.id) }, entryNodeID: root.id
        ), expectedRevision: nil)
        let run = try await f.service.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        return try await f.store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: root.id, now: now)
            for node in agents {
                let instance = try #require(definition.instance(for: node.agentInstanceID, in: run.instances))
                let call = try execution.prepareInvocation(nodeID: node.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: instance, now: now)
                try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: node.id.uuidString)
            }
        }
    }

    @Test(arguments: [false, true])
    func parallelFailuresRequireEveryFailedAgentTypeToMatch(includeReviewer: Bool) async throws {
        let clock = LockIsolated(now)
        let types: Set<String> = includeReviewer ? ["codex", "antigravity"] : ["codex"]
        let configuration = AgentWorkflowRetryConfiguration(agentTypesByRule: [AgentWorkflowRetryRule.connection.rawValue: types])
        let f = try await fixture(clock: { clock.value }, reviewerPluginID: "antigravity", retryConfiguration: { configuration })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await startParallelBranches(f, at: now)
        _ = try await f.store.update(runID: run.id) { execution in
            for call in run.invocations where call.status == .running {
                try execution.fail(invocationID: call.id, instance: #require(call.instance), nativeTurnID: #require(call.nativeTurnID), reason: "Connection failed")
            }
        }
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == (includeReviewer ? .running : .paused))
        #expect(f.backend.scheduled.count == (includeReviewer ? 2 : 1))
    }

    private func deliverRetries(_ f: Fixture, gate: AgentWorkflowInputGate, runID: UUID, count: Int) async throws -> [String] {
        let writes = LockIsolated<[String]>([])
        let delivery = AgentWorkflowTerminalTransport(store: f.store, gate: gate, temporaryDirectory: f.root.appendingPathComponent("input"), inspect: { $0 }, submit: { live, _, _, validate, _ in
            try validate { writes.withValue { $0.append(live.paneID) } }
        }, onFailure: { Issue.record("\($0)") })
        let runner = AgentWorkflowRunner(store: f.store, transport: delivery.transport, onFailure: { Issue.record("\($0)") })
        await runner.schedule(runID: runID)
        for _ in 0..<500 {
            let run = try await f.store.snapshot().runs[0]
            if run.status == .paused || run.invocations.filter({ $0.status == .awaitingAcceptance }).count == count {
                break
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        await runner.shutdown()
        return writes.value.sorted()
    }

    @Test
    func automaticRetryWithoutOriginalInputClaimRequiresManualContinue() async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value }, inputGate: nil)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        _ = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        let paused = try await f.store.snapshot().runs[0]
        #expect(paused.status == .paused && paused.issue?.contains("Continue manually") == true)
        #expect(f.backend.scheduled.count == 1)
        let resumed = try await f.service.resume(runID: run.id, expectedRevision: paused.revision)
        #expect(resumed.status == .running)
    }

    @Test(arguments: ["restart", "restart-and-type", "same-pane", "conversation", "pane-number", "before-pending", "move-room", "unchanged"])
    func automaticRetryKeepsTheFailedBindingUntilSubmission(_ scenario: String) async throws {
        let clock = LockIsolated(Date()), gate = AgentWorkflowInputGate()
        let f = try await fixture(clock: { clock.value }, inputGate: gate)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f, at: clock.value)
        _ = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        try #require(try await f.store.snapshot().runs[0].status == .running)
        if scenario != "before-pending" {
            _ = try await f.store.update(runID: run.id) {
                _ = try $0.prepareInvocation(nodeID: run.definition.entryNodeID, now: clock.value)
            }
        }
        switch scenario {
        case "unchanged": break
        case "move-room": f.backend.observations[0].workspacePane.sessionID = UUID()
        case "conversation": f.backend.observations[0].conversationID = "different"
        case "pane-number": f.backend.observations[0].paneID = "%100"
        case "same-pane": f.backend.observations[0].processRuntimeID = "replacement"
        default:
            f.backend.observations[0].processRuntimeID = "replacement"
            f.backend.observations[0].paneID = "%100"
        }
        _ = try await f.service.refreshInstancesCatalog()
        if scenario == "restart-and-type" {
            try await gate.human(paneID: "%100") { }
        }
        let writes = try await deliverRetries(f, gate: gate, runID: run.id, count: 1)
        let current = try await f.store.snapshot().runs[0]
        let sameAgent = scenario == "unchanged" || scenario == "move-room"
        #expect(writes == (sameAgent ? ["%0"] : []))
        #expect(current.status == (sameAgent ? .running : .paused))
        if ["restart", "pane-number"].contains(scenario), current.status == .paused {
            _ = try await f.service.resume(runID: run.id, expectedRevision: current.revision)
            #expect(try await deliverRetries(f, gate: gate, runID: run.id, count: 1) == ["%100"])
        }
    }

    @Test(arguments: ["unchanged", "human-before", "human-after", "replacement-after"])
    func laterParallelRetryPreservesPendingInputClaim(scenario: String) async throws {
        let clock = LockIsolated(Date()), gate = AgentWorkflowInputGate()
        let f = try await fixture(clock: { clock.value }, inputGate: gate)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await startParallelBranches(f, at: clock.value)
        let branches = run.invocations.filter { $0.status == .running }
        try #require(branches.count == 2)
        for (index, call) in branches.enumerated() {
            let instance = try #require(call.instance)
            _ = try await f.store.update(runID: run.id) {
                try $0.fail(invocationID: call.id, instance: instance, nativeTurnID: #require(call.nativeTurnID), reason: "Connection failed")
            }
            try await f.service.checkActiveRuns()
            clock.withValue { $0 = $0.addingTimeInterval(10) }
            try await f.service.checkActiveRuns()
            if index == 0 {
                _ = try await f.store.update(runID: run.id) {
                    _ = try $0.prepareInvocation(nodeID: call.nodeID, now: clock.value)
                }
                if scenario == "human-before" {
                    try await gate.human(paneID: instance.paneID) { }
                }
            }
        }
        let first = try #require(branches[0].instance)
        if scenario == "human-after" {
            try await gate.human(paneID: first.paneID) { }
        } else if scenario == "replacement-after" {
            f.backend.observations[0].processRuntimeID = "replacement"
            _ = try await f.service.refreshInstancesCatalog()
        }
        let writes = try await deliverRetries(f, gate: gate, runID: run.id, count: 2)
        if scenario != "unchanged" {
            #expect(!writes.contains(first.paneID))
            #expect(try await f.store.snapshot().runs[0].status == .paused)
        } else {
            #expect(writes == ["%0", "%1"])
        }
    }

    @Test(arguments: [
        "Error running remote compact task: Connection failed: error sending request",
        "There was a network issue connecting to the server, please try\nagain.",
        AgentWorkflowRetryPolicyTests.agyEOF,
        AgentWorkflowRetryPolicyTests.streamResponseFailed,
        AgentWorkflowRetryPolicyTests.streamClosedBeforeCompleted,
    ])
    func transientFailuresRetryWithBackoffAndKeepABoundedHistory(reason: String) async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        for (index, delay) in AgentWorkflowRetryPolicy.delays.enumerated() {
            _ = try await failEntry(f, runID: run.id, reason: reason, at: clock.value)
            try await f.service.checkActiveRuns()
            let summary = try #require(try await f.service.handle(.init(.run(run.id))).run?.summary)
            #expect(summary.automaticRetry?.notBefore == clock.value.addingTimeInterval(delay))
            #expect(summary.issue == reason)
            clock.withValue { $0 = $0.addingTimeInterval(delay - 1) }
            try await f.service.checkActiveRuns()
            #expect(try await f.store.snapshot().runs[0].status == .paused)
            clock.withValue { $0 = $0.addingTimeInterval(1) }
            try await f.service.checkActiveRuns()
            let resumed = try await f.store.snapshot().runs[0]
            #expect(resumed.status == .running && resumed.round == 1)
            #expect(resumed.invocations.count == index + 1 && resumed.invocations.allSatisfy { $0.status == .failed })
            #expect(f.backend.scheduled.count == index + 2)
        }
        let exhausted = try await failEntry(f, runID: run.id, reason: reason, at: clock.value)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(300) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0] == exhausted)
        #expect(f.backend.scheduled.count == 4)
        let status = try #require(try await f.service.handle(.init(.run(run.id))).run?.summary.automaticRetry)
        #expect(status.message.contains("limit reached") && status.notBefore == nil)
    }

    @Test(arguments: ["rule-disabled", "agent-excluded"])
    func streamDisconnectReportsDisabledRuleStatusWhenConnectionRuleDoesNotApply(mode: String) async throws {
        let clock = LockIsolated(now)
        var configuration = AgentWorkflowRetryConfiguration()
        if mode == "rule-disabled" {
            configuration.enabledRules.remove(.connection)
        } else {
            configuration.agentTypesByRule[AgentWorkflowRetryRule.connection.rawValue] = ["antigravity"]
        }
        let applied = configuration
        let f = try await fixture(clock: { clock.value }, pluginID: "codex", retryConfiguration: { applied })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        _ = try await failEntry(f, runID: run.id, reason: AgentWorkflowRetryPolicyTests.streamResponseFailed, at: clock.value)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(60) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .paused)
        #expect(f.backend.scheduled.count == 1)
        let status = try #require(try await f.service.handle(.init(.run(run.id))).run?.summary.automaticRetry)
        #expect(status.message == "The matching retry rule is disabled for this Agent on the Host." && status.notBefore == nil)
    }

    @Test(arguments: [1, 5, 0])
    func configuredRetryLimitsCycleDelaysAndPreserveHistory(limit: Int) async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value }, retryConfiguration: { .init(limitsByRule: ["connection": limit]) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        let attempts = limit == 0 ? 8 : limit + 1
        for attempt in 1...attempts {
            _ = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
            try await f.service.checkActiveRuns()
            let status = try #require(try await f.service.handle(.init(.run(run.id))).run?.summary.automaticRetry)
            if limit > 0, attempt > limit {
                #expect(status.message.contains("limit reached") && status.notBefore == nil)
                #expect(f.backend.scheduled.count == limit + 1)
                break
            }
            let delay = AgentWorkflowRetryPolicy.delays[(attempt - 1) % 3]
            #expect(status.notBefore == clock.value.addingTimeInterval(delay))
            #expect(status.message.contains("\(attempt)/\(limit == 0 ? "∞" : String(limit))"))
            clock.withValue { $0 = $0.addingTimeInterval(delay) }
            try await f.service.checkActiveRuns()
            let resumed = try await f.store.snapshot().runs[0]
            #expect(resumed.status == .running && resumed.round == 1)
            #expect(resumed.invocations.count == attempt && resumed.invocations.allSatisfy { $0.status == .failed })
            #expect(f.backend.scheduled.count == attempt + 1)
        }
    }

    @Test
    func differentRulesHaveIndependentCountersInTheSameStep() async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value }, retryConfiguration: { .init(limitsByRule: ["connection": 1, "timeout": 2]) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        for (reason, delay) in [("Connection failed", 10.0), ("HTTP 408", 10.0), ("HTTP 408", 30.0)] {
            _ = try await failEntry(f, runID: run.id, reason: reason, at: clock.value)
            try await f.service.checkActiveRuns()
            let status = try #require(try await f.service.handle(.init(.run(run.id))).run?.summary.automaticRetry)
            #expect(status.notBefore == clock.value.addingTimeInterval(delay))
            clock.withValue { $0 = $0.addingTimeInterval(delay) }
            try await f.service.checkActiveRuns()
            #expect(try await f.store.snapshot().runs[0].status == .running)
        }
        _ = try await failEntry(f, runID: run.id, reason: "HTTP 408", at: clock.value)
        try await f.service.checkActiveRuns()
        let status = try #require(try await f.service.handle(.init(.run(run.id))).run?.summary.automaticRetry)
        #expect(status.message.contains("limit reached for Request timeouts"))
        #expect(f.backend.scheduled.count == 4)
    }

    @Test
    func reducingAnUnlimitedLimitDuringPreflightPreventsResubmission() async throws {
        let clock = LockIsolated(now)
        let configuration = LockIsolated(AgentWorkflowRetryConfiguration(limitsByRule: ["connection": 0]))
        let f = try await fixture(clock: { clock.value }, retryConfiguration: { configuration.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        _ = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        _ = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
        try await f.service.checkActiveRuns()
        let changeAt = f.backend.scans + 2
        f.backend.beforeScan = {
            if f.backend.scans == changeAt {
                configuration.withValue { $0.limitsByRule["connection"] = 1 }
            }
        }
        clock.withValue { $0 = $0.addingTimeInterval(30) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .paused)
        #expect(f.backend.scheduled.count == 2)
        f.backend.beforeScan = nil
        configuration.withValue { $0.limitsByRule["connection"] = 5 }
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(30) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .running)
        #expect(f.backend.scheduled.count == 3)
    }

    @Test
    func parallelRulesKeepTheirOwnLimitsAndReportMixedBudgets() async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value }, retryConfiguration: { .init(limitsByRule: ["connection": 1, "timeout": 0]) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await startParallelBranches(f, at: now)
        _ = try await f.store.update(runID: run.id) { execution in
            for call in run.invocations where call.status == .running {
                let writer = try #require(call.instance)
                try execution.fail(invocationID: call.id, instance: writer, nativeTurnID: #require(call.nativeTurnID), reason: writer == run.instances[0] ? "Connection failed" : "HTTP 408")
            }
        }
        try await f.service.checkActiveRuns()
        let status = try #require(try await f.service.handle(.init(.run(run.id))).run?.summary.automaticRetry)
        #expect(status.message == "Automatic retry · 2 steps")
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .running)
        #expect(f.backend.scheduled.count == 2)
    }

    @Test
    func retryStatusFollowsTheHostWaitAndNeverChangesTheFailure() async throws {
        let clock = LockIsolated(now)
        let rules = LockIsolated(AgentWorkflowRetryRule.defaultEnabled)
        let f = try await fixture(clock: { clock.value }, pluginID: "antigravity", retryConfiguration: { .init(enabledRules: rules.value) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        let failed = try await failEntry(f, runID: run.id, reason: AgentWorkflowRetryPolicyTests.agyEOF, at: now)
        let agent = try #require(failed.invocations.first?.instance)
        try await f.service.checkActiveRuns()
        let list = try #require(try await f.service.handle(.init(.runs(offset: 0))).runs?.items.first)
        let terminal = try #require(try await f.service.handle(.init(.terminal(agent.workspacePane))).run?.summary)
        #expect(list.automaticRetry == terminal.automaticRetry)
        #expect(list.automaticRetry?.notBefore == now.addingTimeInterval(10))
        #expect(list.issue == failed.issue && list.revision == failed.revision)
        let encoded = try JSONEncoder().encode(terminal)
        #expect(try JSONDecoder().decode(AgentWorkflowRunSummary.self, from: encoded) == terminal)
        let legacy = try JSONEncoder().encode(AgentWorkflowRunSummary(failed))
        #expect(try JSONDecoder().decode(AgentWorkflowRunSummary.self, from: legacy).automaticRetry == nil)
        rules.withValue { $0.removeAll() }
        let disabled = try #require(try await f.service.handle(.init(.run(run.id))).run?.summary.automaticRetry)
        #expect(disabled.notBefore == nil && disabled.message.contains("disabled"))
        #expect(try await f.store.snapshot().runs[0] == failed)
    }

    @Test(arguments: ["ready", "still-unavailable", "draft", "human-before", "human-after", "rule-disabled", "lost-ack"])
    func retrySurveysRequireAConfirmedFailureAndFreshReadiness(_ scenario: String) async throws {
        let clock = LockIsolated(Date())
        let gate = AgentWorkflowInputGate()
        let rules = LockIsolated(AgentWorkflowRetryRule.defaultEnabled)
        let writes = LockIsolated(0)
        let f = try await fixture(clock: { clock.value }, pluginID: "antigravity", retryConfiguration: {
            .init(enabledRules: rules.value)
        }, inputGate: gate, skipRetryFeedback: { instance, claim, authorize in
            if scenario == "rule-disabled" {
                _ = rules.withValue { $0.remove(.antigravityNetwork) }
            }
            let authorization = try await authorize()
            try gate.perform(claim) {
                try authorization.perform { writes.withValue { $0 += 1 } }
            }
            if scenario == "lost-ack" {
                throw AgentWorkflowError("No reply")
            }
            if scenario == "human-after" {
                try await gate.human(paneID: instance.paneID) { }
            }
            return true
        })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f, at: clock.value)
        let failed = try await failEntry(f, runID: run.id, reason: AgentWorkflowRetryPolicyTests.agyEOF, at: clock.value)
        let agent = try #require(failed.invocations.first?.instance)
        let index = try #require(f.backend.observations.firstIndex { $0.matchesProcess(agent) })
        f.backend.observations[index].readiness = .unavailable
        f.backend.beforeScan = { [weak backend = f.backend] in
            if writes.value > 0, scenario != "still-unavailable" {
                backend?.observations[index].readiness = scenario == "draft" ? .draft : .ready
            }
        }
        if scenario == "human-before" {
            try await gate.human(paneID: agent.paneID) { }
        }
        try await f.service.checkActiveRuns()
        #expect(writes.value == 0)
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        try await f.service.checkActiveRuns()
        #expect(writes.value == (["human-before", "rule-disabled"].contains(scenario) ? 0 : 1))
        let updated = try await f.store.snapshot().runs[0]
        #expect(updated.status == (scenario == "ready" ? .running : .paused))
        #expect(f.backend.scheduled.count == (scenario == "ready" ? 2 : 1))
        if scenario == "still-unavailable" || scenario == "draft" {
            #expect(updated.issue == failed.issue)
            let status = try #require(try await f.service.handle(.init(.run(run.id))).run?.summary.automaticRetry)
            #expect(status.notBefore == nil)
            #expect(status.message.contains(scenario == "draft" ? "draft" : "accept input"))
        }
        if scenario == "still-unavailable" {
            f.backend.observations[index].readiness = .ready
            try await f.service.checkActiveRuns()
            #expect(try await f.store.snapshot().runs[0].status == .running)
            #expect(writes.value == 1 && f.backend.scheduled.count == 2)
        }
    }

    @Test(arguments: ["stable", "resize", "lost-ack"])
    func retrySurveyReservationSurvivesOnlyBeforeDispatch(_ scenario: String) async throws {
        let clock = LockIsolated(Date()), writes = LockIsolated(0), captures = LockIsolated(0)
        let gate = AgentWorkflowInputGate()
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let f = try await fixture(clock: { clock.value }, pluginID: "antigravity", inputGate: gate, skipRetryFeedback: { instance, claim, authorize in
            try await AgentWorkflowRetryFeedback.skipIfPresent(
                instance: instance, provider: core, gate: gate, claim: claim, capture: {
                    captures.withValue { $0 += 1 }
                    let menu = "Error ID: 01234567-89ab-4cde-8fab-0123456789ab-1390\nHow's the CLI experience so far? Help us improve:\n[1] Good [2] Fine [3] Bad [0] Skip\n? for shortcuts"
                    return .init(
                        ansi: menu + String(repeating: "\n", count: 12), width: scenario == "resize" && captures.value > 1 ? 110 : 100,
                        height: 12, cursorX: 0, cursorY: 1, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "agy"
                    )
                }, inspect: { instance }, authorize: authorize, send: { _, authorization in
                    try gate.perform(claim) { try authorization.perform { writes.withValue { $0 += 1 } } }
                    if scenario == "lost-ack" {
                        throw AgentWorkflowError("Lost acknowledgement")
                    }
                }
            )
        })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f, at: clock.value)
        let failed = try await failEntry(f, runID: run.id, reason: AgentWorkflowRetryPolicyTests.agyEOF, at: clock.value)
        let call = try #require(failed.invocations.first)
        let agent = try #require(call.instance)
        let index = try #require(f.backend.observations.firstIndex { $0.matchesProcess(agent) })
        f.backend.observations[index].readiness = .unavailable
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(writes.value == (scenario == "resize" ? 0 : 1))
        #expect((await f.store.feedbackClaim(for: call.id) != nil) == (scenario == "resize"))
        for _ in 0..<3 {
            clock.withValue { $0 = $0.addingTimeInterval(12) }
            try await f.service.checkActiveRuns()
        }
        #expect(writes.value == 1)
        #expect(await f.store.feedbackClaim(for: call.id) == nil)
    }

    @Test(arguments: ["copy", "rename"], [false, true])
    func retrySurveySurvivesDisplayChangesAcrossCatalogRefresh(_ change: String, lostAcknowledgement: Bool) async throws {
        let clock = LockIsolated(Date()), writes = LockIsolated(0), captures = LockIsolated(0)
        let changed = LockIsolated(false), copyMode = LockIsolated(false)
        let gate = AgentWorkflowInputGate(), core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let frame: @Sendable () -> AgentWorkflowTerminalCapture = {
            let menu = "Error ID: 01234567-89ab-4cde-8fab-0123456789ab-1390\nHow's the CLI experience so far? Help us improve:\n[1] Good [2] Fine [3] Bad [0] Skip\n? for shortcuts"
            return .init(
                ansi: menu + String(repeating: "\n", count: 12), width: change == "rename" && changed.value ? 110 : 100,
                height: 12, cursorX: 0, cursorY: 1, cursorVisible: false, bracketedPaste: true, inCopyMode: copyMode.value, foregroundCommand: "agy"
            )
        }
        let f = try await fixture(clock: { clock.value }, pluginID: "antigravity", inputGate: gate, skipRetryFeedback: { instance, claim, authorize in
            try await AgentWorkflowRetryFeedback.skipIfPresent(
                instance: instance, provider: core, gate: gate, claim: claim, capture: {
                    captures.withValue { $0 += 1 }
                    if captures.value == 2, !lostAcknowledgement {
                        changed.setValue(true)
                        copyMode.setValue(change == "copy")
                    }
                    return frame()
                }, inspect: { instance }, authorize: authorize, send: { _, authorization in
                    try gate.perform(claim) { try authorization.perform { writes.withValue { $0 += 1 } } }
                    if lostAcknowledgement {
                        throw AgentWorkflowError("Lost acknowledgement")
                    }
                }
            )
        })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f, at: clock.value)
        let failed = try await failEntry(f, runID: run.id, reason: AgentWorkflowRetryPolicyTests.agyEOF, at: clock.value)
        let call = try #require(failed.invocations.first), agent = try #require(call.instance)
        let index = try #require(f.backend.observations.firstIndex { $0.matchesProcess(agent) })
        f.backend.beforeScan = { [weak backend = f.backend] in
            guard let backend else { return }
            var live = backend.observations[index].instance(hostID: agent.hostID, id: agent.id)
            AgentWorkflowComposerInspection.apply(frame(), composer: core.workflowComposer, to: &live)
            backend.observations[index].readiness = writes.value > 0 && !lostAcknowledgement ? .ready : live.readiness
            backend.observations[index].inputIssue = live.inputIssue
            if change == "rename", changed.value {
                backend.observations[index].displayName = "Renamed Agent"
            }
        }
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(writes.value == (lostAcknowledgement ? 1 : 0))
        if lostAcknowledgement {
            changed.setValue(true)
            copyMode.setValue(change == "copy")
        }
        try await f.service.checkActiveRuns()
        if change == "copy" {
            #expect(writes.value == (lostAcknowledgement ? 1 : 0))
            #expect((await f.store.feedbackClaim(for: call.id) != nil) == !lostAcknowledgement)
        }
        copyMode.setValue(false)
        for _ in 0..<3 {
            clock.withValue { $0 = $0.addingTimeInterval(12) }
            try await f.service.checkActiveRuns()
        }
        #expect(writes.value == 1)
        #expect(try await f.store.snapshot().runs[0].status == (lostAcknowledgement ? .paused : .running))
        #expect(await f.store.feedbackClaim(for: call.id) == nil)
    }

    @Test(arguments: ["pause", "end", "draft", "process", "conversation", "directory", "capability", "capabilities", "human"])
    func feedbackWriteIsRevokedBeforeLaunch(_ action: String) async throws {
        let timestamp = Date()
        let gate = AgentWorkflowInputGate()
        let f = try await fixture(clock: { timestamp }, pluginID: "antigravity", inputGate: gate)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f, at: timestamp)
        let failed = try await failEntry(f, runID: run.id, reason: AgentWorkflowRetryPolicyTests.agyEOF, at: timestamp)
        let agent = try #require(failed.invocations.first?.instance)
        let index = try #require(f.backend.observations.firstIndex { $0.matchesProcess(agent) })
        f.backend.observations[index].readiness = .unavailable
        _ = try await f.service.refreshInstancesCatalog()
        let current = try await f.store.snapshot().runs[0]
        let candidate = try #require(AgentWorkflowRetryPolicy.candidate(in: current))
        let id = try #require(candidate.invocationIDs.first)
        let authorization = try await f.store.authorizeFeedbackSkip(
            runID: run.id, invocationID: id, candidate: candidate, configuration: .init(), now: timestamp
        )
        let claim = try #require(await f.store.feedbackClaim(for: id))
        if action == "pause" {
            _ = try await f.service.pause(runID: run.id, expectedRevision: current.revision)
        } else if action == "end" {
            _ = try await f.service.end(runID: run.id, expectedRevision: current.revision)
        } else if action == "human" {
            _ = gate.admitEdit(paneID: agent.paneID)
        } else {
            switch action {
            case "process": f.backend.observations[index].processRuntimeID = "replacement"
            case "conversation": f.backend.observations[index].conversationID = UUID().uuidString
            case "directory": f.backend.observations[index].workingDirectory = "/other"
            case "capability": f.backend.observations[index].capabilityIssue = "No longer supported"
            case "capabilities": f.backend.observations[index].capabilities = nil
            default: f.backend.observations[index].readiness = .draft
            }
            _ = try await f.service.refreshInstancesCatalog()
        }
        #expect(throws: AgentWorkflowError.self) {
            try gate.perform(claim) { try authorization.perform { Issue.record("Unexpected key") } }
        }
        await #expect(throws: AgentWorkflowError.self) {
            try await f.store.authorizeFeedbackSkip(runID: run.id, invocationID: id, candidate: candidate, configuration: .init(), now: timestamp)
        }
    }

    @Test(arguments: ["pause", "end", "restart", "uncertain", "permanent", "expired"], [false, true])
    func automaticRetryDoesNotOverrideManualOrUnverifiedStates(scenario: String, unlimited: Bool) async throws {
        let clock = LockIsolated(now)
        let configuration = AgentWorkflowRetryConfiguration(limitsByRule: unlimited ? Dictionary(uniqueKeysWithValues: AgentWorkflowRetryRule.allCases.map { ($0.rawValue, 0) }) : [:])
        let f = try await fixture(clock: { clock.value }, retryConfiguration: { configuration })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        if scenario == "uncertain" {
            let node = try #require(run.definition.nodes.first { $0.id == run.definition.entryNodeID })
            let instance = try #require(run.definition.instance(for: node.agentInstanceID, in: run.instances))
            _ = try await f.store.update(runID: run.id) {
                let call = try $0.prepareInvocation(nodeID: node.id, now: clock.value)
                try $0.beginWriting(invocationID: call.id, instance: instance, now: clock.value)
                try $0.writeUncertain(invocationID: call.id, reason: "Connection failed")
            }
            try await f.service.checkActiveRuns()
            clock.withValue { $0 = $0.addingTimeInterval(300) }
            try await f.service.checkActiveRuns()
            #expect(try await f.store.snapshot().runs[0].invocations[0].status == .uncertain)
            #expect(f.backend.scheduled == [run.id])
            return
        }
        let failed = try await failEntry(f, runID: run.id, reason: scenario == "permanent" ? "HTTP 429: insufficient_quota" : "Connection failed", at: clock.value)
        try await f.service.checkActiveRuns()
        switch scenario {
        case "pause": _ = try await f.service.pause(runID: run.id, expectedRevision: failed.revision)
        case "end": _ = try await f.service.end(runID: run.id, expectedRevision: failed.revision)
        case "expired": clock.withValue { $0 = $0.addingTimeInterval(3_601) }
        case "restart":
            let restarted = AgentWorkflowStore(fileURL: f.store.fileURL, hostID: run.definition.hostID)
            let beforeCheck = try #require(try await restarted.snapshot().runs.first)
            #expect(beforeCheck.status == .paused)
            #expect(beforeCheck.issue == "Connection failed")
            #expect(beforeCheck.restartRecoveryPending == nil)
            let service = AgentWorkflowService(store: restarted, scan: { _ in await f.backend.observations }, schedule: { _ in Issue.record("Restart without inputGate must require manual Continue") }, now: { clock.value }, retryConfiguration: { configuration })
            try await service.checkActiveRuns()
            clock.withValue { $0 = $0.addingTimeInterval(300) }
            try await service.checkActiveRuns()
            #expect(try await restarted.snapshot().runs[0].status == .paused)
            #expect(try await restarted.snapshot().runs[0].automaticRetrySuppressed == true)
            return
        default: break
        }
        clock.withValue { $0 = $0.addingTimeInterval(300) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status != .running)
        #expect(f.backend.scheduled == [run.id])
    }

    @Test
    func operatorPauseDuringAutomaticRecoveryWinsAndConcurrentMonitorsCoalesce() async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        _ = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        defer { entered.continuation.finish()
            release.continuation.finish()
        }
        let recoveries = LockIsolated(0)
        let service = AgentWorkflowService(store: f.store, scan: { _ in await f.backend.observations }, schedule: { _ in Issue.record("Operator pause must prevent scheduling") }, recoverResults: { original in
            recoveries.withValue { $0 += 1 }
            entered.continuation.yield()
            for await _ in release.stream {
                break
            }
            return original
        }, now: { clock.value })
        try await service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        let checking = Task { try await service.checkActiveRuns() }
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()
        try await service.checkActiveRuns()
        let latest = try await f.store.snapshot().runs[0]
        let paused = try await f.service.pause(runID: run.id, expectedRevision: latest.revision)
        release.continuation.yield()
        try await checking.value
        #expect(try await f.store.snapshot().runs[0] == paused)
        #expect(recoveries.value == 1)
        #expect(f.backend.scheduled == [run.id])
    }

    @Test(arguments: [false, true])
    func lateFailurePreservesManualAndRestartPauseUntilManualContinue(restart: Bool) async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        let node = try #require(run.definition.nodes.first { $0.id == run.definition.entryNodeID })
        let instance = try #require(run.definition.instance(for: node.agentInstanceID, in: run.instances))
        let accepted = try await f.store.update(runID: run.id) {
            let call = try $0.prepareInvocation(nodeID: node.id, now: now)
            try $0.beginWriting(invocationID: call.id, instance: instance, now: now)
            try $0.accept(invocationID: call.id, instance: instance, nativeTurnID: "accepted")
        }
        let call = try #require(accepted.invocations.first)
        let store: AgentWorkflowStore
        if restart {
            store = AgentWorkflowStore(fileURL: f.store.fileURL, hostID: run.definition.hostID, inputGate: AgentWorkflowInputGate())
            let restored = try #require(try await store.snapshot().runs.first)
            #expect(restored.restartRecoveryPending == true && restored.automaticRetrySuppressed == nil)
        } else {
            store = f.store
            _ = try await f.service.pause(runID: run.id, expectedRevision: accepted.revision)
        }
        _ = try await store.update(runID: run.id) {
            try $0.fail(invocationID: call.id, instance: instance, nativeTurnID: "accepted", reason: "Connection failed")
        }
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(store: store, scan: { _ in await f.backend.observations }, schedule: { id in scheduled.withValue { $0.append(id) } }, now: { clock.value })
        try await service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(300) }
        try await service.checkActiveRuns()
        if restart {
            // D3: A newly discovered transient failure during restart recovery keeps
            // automatic retry eligibility (separate from temporary recovery isolation).
            let retried = try await store.snapshot().runs[0]
            #expect(retried.status == .running && retried.restartRecoveryPending == nil && retried.automaticRetrySuppressed == nil)
            #expect(scheduled.value == [run.id])
        } else {
            let paused = try await store.snapshot().runs[0]
            #expect(paused.status == .paused && paused.issue == "Connection failed" && paused.automaticRetrySuppressed == true)
            #expect(scheduled.value.isEmpty)
            let resumed = try await service.resume(runID: run.id, expectedRevision: paused.revision)
            #expect(resumed.status == .running && resumed.automaticRetrySuppressed == nil)
            #expect(scheduled.value == [run.id])
        }
    }

    @Test(arguments: ["busy", "draft", "awaitingHuman", "unavailable", "replacement"])
    func automaticRetryWaitsForTheSameAgentToBeReady(scenario: String) async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        let failed = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
        let bound = try #require(failed.invocations.first?.instance)
        let index = try #require(f.backend.observations.firstIndex { $0.matchesProcess(bound) })
        let original = f.backend.observations[index]
        try await f.service.checkActiveRuns()
        if scenario == "replacement" {
            f.backend.observations[index].processRuntimeID = "replacement"
        } else {
            f.backend.observations[index].readiness = try #require(AgentWorkflowReadiness(rawValue: scenario))
        }
        clock.withValue { $0 = $0.addingTimeInterval(300) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .paused)
        #expect(f.backend.scheduled == [run.id])
        if scenario != "replacement" {
            let blocked = try #require(try await f.service.handle(.init(.run(run.id))).run?.summary.automaticRetry)
            #expect(blocked.notBefore == nil && blocked.message.contains(bound.displayName))
            f.backend.observations[index] = original
            try await f.service.checkActiveRuns()
            #expect(try await f.store.snapshot().runs[0].status == .running)
            #expect(f.backend.scheduled == [run.id, run.id])
        }
    }

    @Test
    func automaticRetryAcceptsInspectionProgressButManualResumeKeepsRevisionChecks() async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        let failed = try await failEntry(f, runID: run.id, reason: "Connection failed", at: clock.value)
        let candidate = try #require(AgentWorkflowRetryPolicy.candidate(in: failed))
        let bound = try #require(failed.invocations.first?.instance)
        _ = try await f.store.update(runID: run.id) {
            $0.waitForAgent(bound, reason: "Inspection temporarily unavailable")
        }
        let latest = try await f.store.snapshot().runs[0]
        #expect(latest.revision > failed.revision && AgentWorkflowRetryPolicy.candidate(in: latest) == candidate)
        await #expect(throws: AgentWorkflowError.self) { try await f.service.resume(runID: run.id, expectedRevision: failed.revision) }
        let resumed = try await f.service.resume(runID: run.id, expectedRevision: failed.revision, automaticRetry: candidate)
        #expect(resumed.status == .running)
        #expect(f.backend.scheduled == [run.id, run.id])
    }

    @Test(arguments: ["running-peer", "permanent-peer", "buffered-failure"])
    func automaticRetryPreflightsParallelFailuresWithoutSendingPeerReminders(scenario: String) async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value }, completion: .explicit)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let root = AgentWorkflowNode(name: "Brief", content: .init(text: "Parallel task"))
        let agents = f.definition.nodes
        let definition = try await f.service.save(.init(
            name: "Parallel", hostID: f.definition.hostID, nodes: [root] + agents,
            edges: agents.map { .init(source: root.id, target: $0.id) }, entryNodeID: root.id
        ), expectedRevision: nil)
        let run = try await f.service.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let failed = try await f.store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: root.id, now: now)
            for node in agents {
                let instance = try #require(definition.instance(for: node.agentInstanceID, in: run.instances))
                let call = try execution.prepareInvocation(nodeID: node.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: instance, now: now)
                try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: node.id.uuidString, transcriptPath: "/fixture/\(node.id).jsonl")
            }
            let calls = execution.run.invocations.filter { $0.nodeID != root.id }
            for (index, call) in calls.enumerated() where index == 0 || scenario == "permanent-peer" {
                let instance = try #require(call.instance)
                try execution.fail(invocationID: call.id, instance: instance, nativeTurnID: #require(call.nativeTurnID), reason: index == 0 ? "Connection failed" : "HTTP 401: Unauthorized")
            }
        }
        let peer = try #require(failed.invocations.last)
        let peerInstance = try #require(peer.instance)
        let scheduled = LockIsolated<[UUID]>([])
        let store = f.store
        let service = AgentWorkflowService(store: store, scan: { _ in await f.backend.observations }, schedule: { id in scheduled.withValue { $0.append(id) } }, synchronizeEvents: { id in
            if scenario == "buffered-failure", id == peer.id {
                var archive = try await store.snapshot()
                let turn = try PluginWorkflowTurn(nativeTurnID: #require(peer.nativeTurnID), transcriptPath: #require(peer.nativeTranscriptPath))
                var receipt = AgentWorkflowPendingReceipt(conversationID: peerInstance.conversationID, turn: turn)
                receipt.completion = .init(kind: .failed, nativeTurnID: turn.nativeTurnID, transcriptPath: turn.transcriptPath, text: "HTTP 401: Unauthorized")
                if archive.pendingReceipts == nil {
                    archive.pendingReceipts = [:]
                }
                archive.pendingReceipts?[peer.id] = receipt
                try await store.commit(archive)
            }
        }, resumeStep: { _, _ in Issue.record("Automatic retry must not send Continue to a running peer") }, now: { clock.value })
        try await service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await service.checkActiveRuns()
        let current = try await store.snapshot().runs[0]
        #expect(current.status == (scenario == "running-peer" ? .running : .paused))
        #expect(scheduled.value == (scenario == "running-peer" ? [run.id] : []))
        #expect(current.invocations.count == 3 && current.invocations.last?.result == nil)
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
        let original = try await f.service.start(definitionID: originalDefinition.id, expectedRevision: originalDefinition.revision, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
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
        let started = try await service.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: id, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        #expect(started.id == id && started.status == .running)
        #expect(try await catalog.snapshot().first(where: { $0.matchesProcess(confirmed) })?.readiness == .unavailable)
        let count = scans.value
        #expect(try await service.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: id, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!) == started)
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
            initialInput: input,
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(run.definition.initialInput == input)
        #expect(try await f.store.snapshot().definitions == [f.definition])
        f.backend.failScan = true
        #expect(try await f.service.start(
            definitionID: f.definition.id,
            expectedRevision: f.definition.revision,
            requestID: id,
            authorizationExpiresAt: expires,
            initialInput: input,
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        ) == run)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.service.start(
                definitionID: f.definition.id,
                expectedRevision: f.definition.revision,
                requestID: id,
                authorizationExpiresAt: expires,
                initialInput: .init(text: "A different task"),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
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
            requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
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

    @Test(arguments: [AgentWorkflowReadiness.ready, .busy, .draft, .awaitingHuman, .unavailable], [false, true])
    func staleBackgroundEvidenceCannotHideAVerifiedIdleAfterCompletion(readiness: AgentWorkflowReadiness, explicit: Bool) async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value }, completion: explicit ? .explicit : .replyEnded, pluginID: "antigravity")
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)
        let writer = run.instances[0]
        let accepted = try await f.store.update(runID: run.id) {
            let call = try $0.prepareInvocation(nodeID: run.definition.entryNodeID, now: now)
            try $0.beginWriting(invocationID: call.id, instance: writer, now: now)
            try $0.accept(invocationID: call.id, instance: writer, nativeTurnID: "original", transcriptPath: "/fixture/turn.jsonl")
            if explicit {
                try $0.requestStepCompletion(invocationID: call.id, instance: writer, turnID: "original", now: now)
            }
        }
        let call = try #require(accepted.invocations.first)
        _ = try await f.store.recordCompletionEvidence(.init(
            runID: run.id, invocation: call, instance: writer,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "original", transcriptPath: "/fixture/turn.jsonl", text: "Background task", hasPendingWork: true)
        ))
        f.backend.observations[0].readiness = readiness
        try await f.service.checkActiveRuns()
        clock.setValue(now.addingTimeInterval(59))
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .running)
        clock.setValue(now.addingTimeInterval(60))
        try await f.service.checkActiveRuns()
        let current = try await f.store.snapshot().runs[0]
        #expect(current.status == (readiness == .ready ? .paused : .running))
        #expect(current.invocations[0].status == (readiness == .ready ? .uncertain : .running))
        #expect(current.invocations.count == 1 && current.invocations[0].result == nil)
        #expect(f.backend.scheduled == [run.id])
        #expect(AgentWorkflowRetryPolicy.candidate(in: current) == nil)
        if readiness == .ready {
            #expect(current.issue?.contains("without a verified final Stop") == true)
        }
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

    @Test("AC3 / D2: Antigravity NOT_FOUND (code 404) retries by default with independent per-rule limit and preflight recheck")
    func antigravityNotFoundRetriesByDefaultWithIndependentLimitAndPreflightRecheck() async throws {
        let clock = LockIsolated(now)
        let configuration = LockIsolated(AgentWorkflowRetryConfiguration(limitsByRule: [
            AgentWorkflowRetryRule.antigravityNotFound.rawValue: 1,
            AgentWorkflowRetryRule.antigravityNetwork.rawValue: 1,
        ]))
        let f = try await fixture(clock: { clock.value }, pluginID: "antigravity", retryConfiguration: { configuration.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let run = try await start(f)

        // 1) Target 404 error retries after 10s backoff using default-enabled antigravityNotFound rule.
        let screenshotError = "⚠ NOT_FOUND (code 404): Requested entity was not found.\nError ID: 29945f17-9ab5-4d5c-8886-22bcf8d73299-5099"
        _ = try await failEntry(f, runID: run.id, reason: screenshotError, at: clock.value)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .running)
        #expect(f.backend.scheduled.count == 2)

        // 2) Independent per-rule budget: an antigravityNetwork failure still gets its own retry attempt (1/1).
        _ = try await failEntry(f, runID: run.id, reason: AgentWorkflowRetryPolicyTests.agyEOF, at: clock.value)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(10) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .running)
        #expect(f.backend.scheduled.count == 3)

        // 3) Second antigravityNotFound in the same round exceeds its limit (1) and stays paused with rule title.
        _ = try await failEntry(f, runID: run.id, reason: AgentWorkflowRetryPolicyTests.agyNotFound, at: clock.value)
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(30) }
        try await f.service.checkActiveRuns()
        let pausedAtLimit = try #require(await f.store.snapshot().runs.first { $0.id == run.id })
        #expect(pausedAtLimit.status == .paused)
        #expect(f.backend.scheduled.count == 3)
        if case let .blocked(message) = AgentWorkflowRetryPolicy.decision(in: pausedAtLimit, configuration: configuration.value) {
            #expect(message == "Automatic retry limit reached for Entity not found in this round. Continue manually.")
        } else {
            Issue.record("Expected limit-reached block for Entity not found")
        }

        // 4) Raising limit to 2 schedules a retry, but disabling or narrowing scope during preflight cancels it; restoring retries.
        configuration.withValue { $0.limitsByRule[AgentWorkflowRetryRule.antigravityNotFound.rawValue] = 2 }
        try await f.service.checkActiveRuns()
        let narrowAt = f.backend.scans + 2
        f.backend.beforeScan = {
            if f.backend.scans == narrowAt {
                configuration.withValue { $0.agentTypesByRule[AgentWorkflowRetryRule.antigravityNotFound.rawValue] = ["codex"] }
            }
        }
        clock.withValue { $0 = $0.addingTimeInterval(30) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .paused)
        #expect(f.backend.scheduled.count == 3)

        f.backend.beforeScan = nil
        configuration.withValue { $0.agentTypesByRule[AgentWorkflowRetryRule.antigravityNotFound.rawValue] = ["antigravity"] }
        try await f.service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(30) }
        try await f.service.checkActiveRuns()
        #expect(try await f.store.snapshot().runs[0].status == .running)
        #expect(f.backend.scheduled.count == 4)
    }

    @Test("AC1 / D1 / D6: Idempotent requestID retry survives Room membership changes, and single-Host Room runs stay accessible to legacy Viewers while cross-Host runs remain gated")
    func idempotentRetrySurvivesRoomMembershipDriftAndLegacyViewerGatingUsesActualCrossHost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-wf-room-idemp-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hostID = UUID()
        let roomID = UUID()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let backend = Backend()
        let memberAllowed = LockIsolated(true)
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in try await backend.scan() },
            schedule: { id in await MainActor.run { backend.scheduled.append(id) } },
            verifyLocalRoomMembership: { targetRoom, members in
                guard targetRoom == roomID, memberAllowed.value, !members.isEmpty else {
                    throw AgentWorkflowError("All participating Agents must belong to Room \"ctrlx\".")
                }
                return "ctrlx"
            },
            roomDisplayName: { $0 == roomID ? "ctrlx" : nil },
            now: { now }
        )
        let instances = try await service.refreshInstancesCatalog()
        let nodes = instances.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id) }
        let saved = try await service.save(
            .init(
                name: "Single Host Room Run",
                hostID: hostID,
                nodes: nodes,
                edges: [.init(source: nodes[0].id, target: nodes[1].id)],
                entryNodeID: nodes[0].id
            ),
            expectedRevision: nil
        )

        // Start succeeds with valid Room membership and snapshots roomName.
        let requestID = UUID()
        let started = try await service.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: requestID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: roomID
        )
        #expect(started.roomID == roomID)
        #expect(started.roomName == "ctrlx")
        #expect(!started.isCrossHost)

        // Even after Agent leaves the Room (verifyLocalRoomMembership now fails), retrying with the SAME requestID
        // matches the already-committed run first instead of failing or creating a duplicate!
        memberAllowed.withValue { $0 = false }
        let retried = try await service.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: requestID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: roomID
        )
        #expect(retried.id == started.id)
        #expect(try await store.snapshot().runs.count == 1)

        // A NEW requestID fails because membership is no longer valid (ungrouped / moved-out rejection).
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await service.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: roomID
            )
        }

        // Legacy Viewer (roomWorkflowVersion == nil) CAN inspect and control single-Host Room Runs (isCrossHost == false).
        let legacyRuns = try await service.handle(
            ManageAgentWorkflows(.runs(offset: 0), expectedHostID: hostID, roomWorkflowVersion: nil)
        )
        #expect(legacyRuns.runs?.items.map(\.id) == [started.id])
        let legacyRunDetail = try await service.handle(
            ManageAgentWorkflows(.run(started.id), expectedHostID: hostID, roomWorkflowVersion: nil)
        )
        #expect(legacyRunDetail.run?.summary.roomID == roomID)
        let legacyPaused = try await service.handle(
            ManageAgentWorkflows(.pause(started.id, expectedRevision: started.revision), expectedHostID: hostID, roomWorkflowVersion: nil)
        )
        #expect(legacyPaused.run?.summary.status == .paused)

        // Manual resume rejects when one Agent changes directory while paused (AC3 / D2).
        backend.observations[1].workingDirectory = "/work/.worktrees/other"
        let pausedRev = try #require(legacyPaused.run?.summary.revision)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.resume(runID: started.id, expectedRevision: pausedRev)
        }
    }
}
