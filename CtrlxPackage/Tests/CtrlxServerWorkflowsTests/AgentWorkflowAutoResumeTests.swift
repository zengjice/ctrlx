import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentWorkflowAutoResumeTests {
    private let now = Date()
    private nonisolated static let codexError = "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again."

    @MainActor
    final private class Backend {
        var observations: [AgentWorkflowObservation]
        var restarts = 0
        var scheduled: [AgentWorkflowRun] = []
        var beforeRestart: (@MainActor @Sendable () async throws -> Void)?
        var beforeReturn: (@MainActor @Sendable () async throws -> Void)?
        var confirmFolder: (@MainActor @Sendable (@escaping AgentWorkflowAutoResume.AuthorizeTrust, AgentWorkflowInputGate.Claim) async throws -> Void)?

        init(pluginID: String) {
            self.observations = (0..<2).map { index in
                .init(
                    pluginID: pluginID,
                    processID: Int32(100 + index),
                    processRuntimeID: "old-\(index)",
                    workspacePane: .init(serverID: "42:100", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(index)",
                    conversationID: "conversation-\(index)",
                    displayName: "Agent \(index)",
                    workingDirectory: "/work",
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: .ready
                )
            }
        }
    }

    private struct Fixture {
        let root: URL
        let store: AgentWorkflowStore
        let gate: AgentWorkflowInputGate
        let backend: Backend
        let recovery: AgentWorkflowAutoResume
        let run: AgentWorkflowRun
    }

    private func fixture(pluginID: String = "codex", explicit: Bool = false, clock: (@Sendable () -> Date)? = nil, conversationID: String? = nil) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-auto-resume-\(UUID())")
        let host = UUID(), gate = AgentWorkflowInputGate(), backend = Backend(pluginID: pluginID)
        if let conversationID {
            backend.observations[0].conversationID = conversationID
        }
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: host, inputGate: gate)
        let instances = try await store.reconcile(backend.observations)
        let nodes = instances.map { AgentWorkflowNode(name: $0.displayName, agentInstanceID: $0.id, completion: explicit ? .explicit : .replyEnded) }
        let definition = try await store.saveDefinition(.init(
            name: "Authentication recovery",
            hostID: host,
            nodes: nodes,
            edges: [.init(source: nodes[0].id, target: nodes[1].id, includesResult: true)],
            entryNodeID: nodes[0].id,
            initialInput: .init(text: "Original task")
        ), expectedRevision: nil)
        let run = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let recovery = AgentWorkflowAutoResume(store: store, gate: gate, restart: { call, original, claim, authorizeTrust, validate in
            let saved = try await store.snapshot().runs[0]
            #expect(saved.invocations.first { $0.id == call.id }?.automaticResumeAttempted == true)
            try await validate()
            try gate.validate(claim)
            try await backend.beforeRestart?()
            try await validate()
            try await MainActor.run {
                backend.restarts += 1
                let index = try #require(backend.observations.firstIndex { $0.paneID == original.paneID })
                backend.observations[index].processID += 100
                backend.observations[index].processRuntimeID = "resumed-\(backend.restarts)"
            }
            try await backend.confirmFolder?(authorizeTrust, claim)
            try await backend.beforeReturn?()
            return try await MainActor.run {
                let observation = try #require(backend.observations.first { $0.paneID == original.paneID })
                return observation.instance(hostID: host, id: UUID())
            }
        }, refresh: {
            let observations = await backend.observations
            return try await store.reconcile(observations)
        }, schedule: { run in
            await MainActor.run { backend.scheduled.append(run) }
        }, now: clock ?? { now })
        return .init(root: root, store: store, gate: gate, backend: backend, recovery: recovery, run: run)
    }

    @discardableResult
    private func fail(_ f: Fixture, nodeID: UUID? = nil, reason: String = Self.codexError, asAnswer: Bool = false) async throws -> AgentWorkflowRun {
        let current = try await f.store.snapshot().runs[0]
        let id = nodeID ?? current.definition.entryNodeID
        let node = try #require(current.definition.nodes.first { $0.id == id })
        let instance = try #require(current.definition.instance(for: node.agentInstanceID, in: current.instances))
        return try await f.store.update(runID: current.id) {
            let call = try $0.prepareInvocation(nodeID: id, now: now)
            try $0.beginWriting(invocationID: call.id, instance: instance, now: now)
            try $0.accept(invocationID: call.id, instance: instance, nativeTurnID: "turn-\(call.id)", transcriptPath: "/test/transcript")
            if asAnswer {
                try $0.succeed(.init(invocationID: call.id, nativeTurnID: "turn-\(call.id)", text: reason, completedAt: now), instance: instance, now: now)
            } else {
                try $0.fail(invocationID: call.id, instance: instance, nativeTurnID: "turn-\(call.id)", reason: reason)
            }
        }
    }

    @Test(arguments: [
        ("codex", Self.codexError), ("traex", "Your access token could not be refreshed. Please log out and sign in again."),
        ("claude-code", "OAuth token revoked · Please run /login"),
        ("antigravity", "UNAUTHENTICATED (code 401): Authentication expired. Please log back in."),
    ], [false, true])
    func knownAuthenticationFailuresRestoreOriginalConversationAndRetryOnce(error: (String, String), explicit: Bool) async throws {
        let f = try await fixture(pluginID: error.0, explicit: explicit)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let failed = try await fail(f, reason: error.1, asAnswer: true)
        #expect(failed.status == .paused && failed.invocations[0].result == nil)
        let original = try #require(failed.invocations[0].instance)
        try await f.recovery.check()
        let resumed = try await f.store.snapshot().runs[0]
        #expect(resumed.status == .running && resumed.round == 1)
        #expect(resumed.invocations[0].instance == original)
        #expect(resumed.invocations[0].automaticResumeAttempted == true)
        let live = try #require(resumed.instances.first { $0.agentID == original.agentID })
        #expect(live.matchesConversation(original) && !live.matchesBinding(original))
        #expect(f.backend.restarts == 1 && f.backend.scheduled.count == 1)
        let retry = try await fail(f, reason: error.1)
        #expect(retry.invocations.count == 2 && retry.invocations[0].id != retry.invocations[1].id)
        #expect(retry.invocations[1].delivery.input.text.contains("Original task"))
        #expect(retry.invocations[1].delivery.input.text.contains(retry.invocations[1].id.uuidString))
        try await f.recovery.check()
        #expect(f.backend.restarts == 1 && f.backend.scheduled.count == 1)
        #expect(try await f.store.snapshot().runs[0].status == .paused)
    }

    @Test
    func recoveredStepCanCompleteAndHandOffItsVerifiedOutput() async throws {
        let f = try await fixture(explicit: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await fail(f)
        try await f.recovery.check()
        let run = try await f.store.snapshot().runs[0]
        let instance = try #require(run.definition.instance(for: run.definition.nodes[0].agentInstanceID, in: run.instances))
        let completed = try await f.store.update(runID: run.id) {
            let call = try $0.prepareInvocation(nodeID: run.definition.entryNodeID, now: now)
            try $0.beginWriting(invocationID: call.id, instance: instance, now: now)
            try $0.accept(invocationID: call.id, instance: instance, nativeTurnID: "retry", transcriptPath: "/test/transcript")
            try $0.requestStepCompletion(invocationID: call.id, instance: instance, turnID: "retry", now: now)
            try $0.succeed(.init(invocationID: call.id, nativeTurnID: "retry", text: "Verified output", completedAt: now), instance: instance, now: now)
        }
        let next = try await f.store.update(runID: completed.id) {
            _ = try $0.prepareInvocation(nodeID: completed.definition.nodes[1].id, now: now)
        }
        #expect(next.invocations.last?.delivery.input.text.contains("Verified output") == true)
        #expect(next.invocations.last?.nodeID == next.definition.nodes[1].id)
    }

    @Test(arguments: ["pause", "end", "human", "expired", "draft", "conversation", "directory", "process", "capability"])
    func recoveryStopsWhenItsAuthorizationOrNativeIdentityChanges(scenario: String) async throws {
        let clock = LockIsolated(now)
        let f = try await fixture(clock: { clock.value })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let failed = try await fail(f)
        f.backend.beforeRestart = {
            switch scenario {
            case "pause": _ = try await f.store.update(runID: failed.id) { $0.pause(reason: "Operator paused", operatorInitiated: true) }
            case "end": _ = try await f.store.update(runID: failed.id) { $0.end() }
            case "human": try await f.gate.human(paneID: failed.instances[0].paneID) { }
            case "expired": clock.withValue { $0 = now.addingTimeInterval(3_601) }
            default: break
            }
        }
        f.backend.beforeReturn = {
            switch scenario {
            case "draft": f.backend.observations[0].readiness = .draft
            case "conversation": f.backend.observations[0].conversationID = "different"
            case "directory": f.backend.observations[0].workingDirectory = "/different"
            case "process": f.backend.observations[0].processRuntimeID = "old-0"
            case "capability": f.backend.observations[0].capabilityIssue = "Unsupported version"
            default: break
            }
        }
        try await f.recovery.check()
        #expect(f.backend.scheduled.isEmpty)
        let latest = try await f.store.snapshot().runs[0]
        #expect(latest.status == (scenario == "end" ? .ended : .paused))
        if scenario == "pause" {
            #expect(latest.issue == "Operator paused")
        }
        try await f.recovery.check()
        #expect(f.backend.restarts <= 1)
    }

    @Test(arguments: ["stable", "resize", "lost-ack"])
    func folderTrustReservationSurvivesOnlyBeforeDispatch(_ scenario: String) async throws {
        let f = try await fixture(conversationID: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let failed = try await fail(f)
        let candidate = try #require(AgentWorkflowAutoResume.candidate(in: failed))
        let call = try #require(candidate.calls.first)
        let original = try #require(call.instance)
        let claim = try #require(await f.store.automaticResumeClaim(for: call.id))
        _ = try await f.store.update(runID: failed.id) { try $0.beginAutomaticResume(candidate) }
        let process = try #require(AgentProcessBinding(
            paneID: original.paneID, workspacePane: original.workspacePane,
            detected: .init(path: original.workingDirectory, pluginID: "codex", processIDs: ["200"]), runtimeID: { _ in "resumed" }
        ))
        let captures = LockIsolated(0), writes = LockIsolated(0)
        let menu = """
        Folder access
        /work
        Trust this folder? Codex can read, edit, and run files here, subject to your permission settings. Folder settings can run code automatically, even without a model request. Continue only if you trust these files. Your trust decision will be saved.
        › 1. Trust and continue
        2. Back to Agent Command Center
        enter continue · esc back · ⌃c quit
        """
        try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/codex", arguments: ["resume", original.conversationID, "-C", original.workingDirectory])
            }
        } operation: {
            for attempt in 0..<3 {
                do {
                    let action = try await AgentPromptAction.handleIfPresent(
                        original: original, provider: CodexPluginCore(), pending: [.trustFolder], authorizeFolder: { _ in true }, authorize: { _ in
                            try await f.store.authorizeResumeFolderTrust(call, candidate: candidate, now: now)
                        }, gate: f.gate, claim: claim, validate: { }, capture: {
                            captures.withValue { $0 += 1 }
                            return .init(binding: process, directory: original.workingDirectory, terminal: .init(
                                ansi: menu + String(repeating: "\n", count: 20), width: scenario == "resize" && captures.value > 1 ? 220 : 212,
                                height: 20, cursorX: 0, cursorY: 10, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
                            ))
                        }, send: { _, _, claim, authorization in
                            let permit = try #require(authorization)
                            try f.gate.perform(claim) {
                                try permit.perform {
                                    writes.withValue { $0 += 1 }
                                    if scenario == "lost-ack" {
                                        throw AgentWorkflowError("Lost acknowledgement")
                                    }
                                }
                            }
                        }
                    )
                    if attempt == 0, scenario == "resize" {
                        #expect(action == nil && writes.value == 0)
                    }
                } catch is AgentWorkflowError {
                    #expect(writes.value == 1)
                }
            }
        }
        #expect(writes.value == 1)
        await #expect(throws: AgentWorkflowError.self) {
            try await f.store.authorizeResumeFolderTrust(call, candidate: candidate, now: now)
        }
    }

    @Test(arguments: ["normal", "pause", "end", "human"])
    func workflowTrustIsRevocableUntilTmuxLaunch(scenario: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let failed = try await fail(f)
        let gate = f.gate, store = f.store
        let service = AgentWorkflowService(store: store, scan: { _ in [] }, schedule: { _ in })
        let prepared = LockIsolated(0), writes = LockIsolated(0)
        let original = try #require(failed.invocations.first?.instance)
        let binding = try #require(AgentProcessBinding(
            paneID: original.paneID, workspacePane: original.workspacePane,
            detected: .init(path: original.workingDirectory, pluginID: "codex", processIDs: ["200"]),
            runtimeID: { _ in "resumed-1" }
        ))
        let screen = AgentWorkflowTerminalCapture(ansi: "", width: 80, height: 32, cursorX: 0, cursorY: 0, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex")
        let snapshot = AgentPromptAction.Snapshot(binding: binding, directory: original.workingDirectory, terminal: screen)
        f.backend.confirmFolder = { authorize, claim in
            try await withDependencies {
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in binding.runtimeID }
                $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                    #expect(args.contains { $0.contains("send-keys") && $0.contains("Enter") })
                    prepared.withValue { $0 += 1 }
                    let revision = try await store.snapshot().runs[0].revision
                    switch scenario {
                    case "pause": _ = try await service.pause(runID: failed.id, expectedRevision: revision)
                    case "end": _ = try await service.end(runID: failed.id, expectedRevision: revision)
                    case "human": _ = gate.admitEdit(paneID: binding.paneID)
                    default: break
                    }
                    try await launch { writes.withValue { $0 += 1 } }
                    await #expect(throws: AgentWorkflowError.self) {
                        try await launch { writes.withValue { $0 += 1 } }
                    }
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                try await AgentPromptAction.trustFolder.send(snapshot, tmuxService: TmuxService(), gate: gate, claim: claim, authorization: await authorize())
            }
        }
        try await f.recovery.check()
        #expect(prepared.value == 1)
        #expect(writes.value == (scenario == "normal" ? 1 : 0))
        #expect(f.backend.scheduled.count == (scenario == "normal" ? 1 : 0))
        let run = try await store.snapshot().runs[0]
        #expect(run.status == (scenario == "normal" ? .running : scenario == "end" ? .ended : .paused))
    }

    @Test(arguments: ["quota", "api-key", "network", "quoted", "unsupported", "manual", "question", "uncertain"])
    func unrelatedErrorsAndUnverifiedOrManuallyPausedTasksAreExcluded(scenario: String) async throws {
        let f = try await fixture(pluginID: scenario == "unsupported" ? "pi" : "codex")
        defer { try? FileManager.default.removeItem(at: f.root) }
        let reasons = ["quota": "HTTP 429: insufficient_quota", "api-key": "Invalid API key", "network": "Connection failed", "quoted": "The error was: \(Self.codexError)"]
        let failed = try await fail(f, reason: reasons[scenario] ?? Self.codexError)
        if scenario == "manual" {
            _ = try await f.store.update(runID: failed.id) { $0.pause(reason: "Operator paused", operatorInitiated: true) }
        } else if scenario == "question" || scenario == "uncertain" {
            var run = failed
            // Model another parallel step whose answer/submission is still pending.
            var call = run.invocations[0]
            call = .init(id: UUID(), nodeID: run.definition.nodes[1].id, round: run.round, delivery: call.delivery, createdAt: now)
            call.status = scenario == "question" ? .running : .uncertain
            call.hasAskedQuestion = scenario == "question"
            run.invocations.append(call)
            #expect(AgentWorkflowAutoResume.candidate(in: run) == nil)
            return
        }
        try await f.recovery.check()
        #expect(f.backend.restarts == 0 && f.backend.scheduled.isEmpty)
    }

    @Test
    func interruptedAttemptSurvivesHostRestartWithoutRepeatingExitOrRetry() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let failed = try await fail(f)
        let candidate = try #require(AgentWorkflowAutoResume.candidate(in: failed))
        _ = try await f.store.update(runID: failed.id) { try $0.beginAutomaticResume(candidate) }
        let reloaded = AgentWorkflowStore(fileURL: await f.store.fileURL, hostID: failed.definition.hostID)
        let restored = try await reloaded.snapshot().runs[0]
        #expect(restored.invocations[0].automaticResumeAttempted == true)
        #expect(restored.automaticRetrySuppressed == true)
        #expect(AgentWorkflowAutoResume.candidate(in: restored) == nil)
    }

    @Test
    func hostMonitoringInitiatesRecoveryWithoutAViewer() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await fail(f)
        let service = AgentWorkflowService(store: f.store, scan: { _ in await f.backend.observations }, schedule: { _ in }, now: { now }, automaticResume: f.recovery)
        try await service.checkActiveRuns()
        #expect(f.backend.restarts == 1 && f.backend.scheduled.count == 1)
        #expect(try await f.store.snapshot().runs[0].status == .running)
    }

    @Test
    func inputBetweenFailureAndRecoveryPollPreventsRestartEvenWithAnEmptyComposer() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let failed = try await fail(f)
        try await f.gate.human(paneID: failed.instances[0].paneID) { }
        try await f.recovery.check()
        #expect(f.backend.restarts == 0 && f.backend.scheduled.isEmpty)
        #expect(try await f.store.snapshot().runs[0].status == .paused)
    }

    @Test
    func overlappingChecksDoNotRestartTwiceAndLateReturnCannotOverridePause() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await fail(f)
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        defer { entered.continuation.finish()
            release.continuation.finish()
        }
        f.backend.beforeRestart = {
            entered.continuation.yield()
            for await _ in release.stream {
                break
            }
        }
        let checking = Task { try await f.recovery.check() }
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()
        try await f.recovery.check()
        _ = try await f.store.update(runID: f.run.id) { $0.pause(reason: "New operator pause", operatorInitiated: true) }
        release.continuation.yield()
        try await checking.value
        #expect(f.backend.restarts == 0 && f.backend.scheduled.isEmpty)
        #expect(try await f.store.snapshot().runs[0].issue == "New operator pause")
    }

    @Test(arguments: ["codex", "traex"], ["auth", "stream-response-failed", "stream-closed"])
    func stringEncodedCodexErrorsFeedAuthRecoveryOnlyForLoginExpiry(pluginID: String, kind: String) async throws {
        let f = try await fixture(pluginID: pluginID)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let rawError = switch kind {
        case "auth":
            pluginID == "traex"
                ? "Your access token could not be refreshed. Please log out and sign in again."
                : Self.codexError
        case "stream-response-failed":
            AgentWorkflowRetryPolicyTests.streamResponseFailed
        default:
            AgentWorkflowRetryPolicyTests.streamClosedBeforeCompleted
        }
        var parser = CodexWorkflowTranscript(conversationID: "conversation-0", nativeTurnID: "turn-string")
        let header = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["id": "conversation-0"]])
        let complete = try JSONSerialization.data(withJSONObject: [
            "type": "event_msg",
            "payload": ["type": "task_complete", "turn_id": "turn-string", "last_agent_message": NSNull(), "error": rawError],
        ])
        _ = try parser.consume(header)
        let outcome = try parser.consume(complete)
        guard case let .failed(reason)? = outcome else {
            Issue.record("Expected failed transcript outcome")
            return
        }
        #expect(reason == rawError)
        try await fail(f, reason: reason)
        try await f.recovery.check()
        #expect(f.backend.restarts == (kind == "auth" ? 1 : 0))
        #expect(f.backend.scheduled.count == (kind == "auth" ? 1 : 0))
        #expect(try await f.store.snapshot().runs[0].status == (kind == "auth" ? .running : .paused))
    }
}
