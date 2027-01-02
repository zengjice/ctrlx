import Clocks
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct WorkflowAgentBindingTests {
    private struct UnexpectedProcessFailure: Error {}

    private func waitUntil(
        timeout: Duration = .seconds(5),
        _ condition: () async throws -> Bool
    ) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await condition() {
                return true
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try await condition()
    }

    private final class ManualWakeClock: Clock, Sendable {
        struct Instant: InstantProtocol {
            var offset: Duration
            func advanced(by duration: Duration) -> Self { Self(offset: offset + duration) }
            func duration(to other: Self) -> Duration { other.offset - offset }
            static func < (lhs: Self, rhs: Self) -> Bool { lhs.offset < rhs.offset }
        }

        private struct Waiter: Sendable {
            let id: UUID
            let deadline: Instant
            let continuation: CheckedContinuation<Void, any Error>
        }

        private struct State: Sendable {
            var now = Instant(offset: .zero)
            var waiters: [Waiter] = []
            var cancelledCount = 0
        }

        private enum SleepAction {
            case resume
            case cancel
            case wait
        }

        private let state = LockIsolated(State())
        var minimumResolution: Duration { .zero }
        var now: Instant { state.value.now }
        var cancelledCount: Int { state.value.cancelledCount }
        var waiterCount: Int { state.value.waiters.count }

        func advanceWithoutWaking(by duration: Duration) {
            state.withValue { $0.now = $0.now.advanced(by: duration) }
        }

        func wakeExpiredSleepers() {
            let ready: [CheckedContinuation<Void, any Error>] = state.withValue { state in
                let current = state.now
                var toWake: [CheckedContinuation<Void, any Error>] = []
                state.waiters.removeAll { waiter in
                    if waiter.deadline <= current {
                        toWake.append(waiter.continuation)
                        return true
                    }
                    return false
                }
                return toWake
            }
            for continuation in ready {
                continuation.resume()
            }
        }

        func sleep(until deadline: Instant, tolerance _: Duration?) async throws {
            if state.value.now >= deadline {
                return
            }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let action: SleepAction = state.withValue { state in
                        if Task.isCancelled {
                            state.cancelledCount += 1
                            return .cancel
                        }
                        if state.now >= deadline {
                            return .resume
                        }
                        state.waiters.append(Waiter(id: id, deadline: deadline, continuation: continuation))
                        return .wait
                    }
                    switch action {
                    case .resume:
                        continuation.resume()
                    case .cancel:
                        continuation.resume(throwing: CancellationError())
                    case .wait:
                        break
                    }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<Void, any Error>? = state.withValue { state in
                    guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    state.cancelledCount += 1
                    return state.waiters.remove(at: index).continuation
                }
                cancelled?.resume(throwing: CancellationError())
            }
        }
    }

    @Test("TmuxError.invalidPane distinguishes panes, windows, and sessions")
    func invalidPaneErrorDescription() {
        #expect(TmuxError.invalidPane(target: "%37").errorDescription == "Pane '%37' not found")
        #expect(TmuxError.invalidPane(target: "@7").errorDescription == "Window '@7' not found")
        #expect(TmuxError.invalidPane(target: "work").errorDescription == "Session 'work' not found")
        #expect(TmuxError.invalidPane(target: "%bad").errorDescription == "Session '%bad' not found")
        #expect(TmuxError.sessionNotFound(name: "%37").errorDescription == "Session '%37' not found")
        #expect(TmuxError.sessionNotFound(name: "@7").errorDescription == "Session '@7' not found")
        #expect(TmuxError.sessionNotFound(name: "%37").indicatesMissingOrChangedPane)
    }

    @Test("renameSession reports missing numeric session names as sessions, not panes or windows", arguments: ["%37", "@7", "work"])
    func renameMissingNumericSessionReportsSessionNotFound(sessionName: String) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-sessions") {
                    return .init(exitCode: 0, stdout: Data("other\n".utf8), stderr: Data())
                }
                Issue.record("Unexpected tmux command: \(arguments)")
                return .init(exitCode: 1, stdout: Data(), stderr: Data())
            }
        } operation: {
            let tmux = TmuxService()
            do {
                try await tmux.renameSession(from: sessionName, to: "renamed")
                Issue.record("Expected missing session '\(sessionName)' to throw")
            } catch let error as TmuxError {
                #expect(error.errorDescription == "Session '\(sessionName)' not found")
                #expect(error.indicatesMissingOrChangedPane)
            }
        }
    }

    @Test("Process snapshot races and transient tmux failures are retryable without bypassing identity checks", arguments: [
        "stable",
        "missing",
        "vanished",
        "replaced",
        "ambiguous",
        "empty-display-message",
        "invalid-pane",
        "tmux-command-failed",
        "tmux-socket-busy",
        "unexpected-error",
        "cancelled",
    ])
    func snapshotRace(scenario: String) async throws {
        let reads = LockIsolated(0)
        let commands = LockIsolated<[[String]]>([])
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let row = [
            "%5", "work", "0", "0", "codex", "/repo", "80", "24", "1",
            "", "", "dev", "1", "", "", "", "@7", workspace.serverID,
            workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString,
        ].joined(separator: String(PaneInfo.fieldSeparator))
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in
                let count = reads.withValue { $0 += 1
                    return $0
                }
                if scenario == "missing" || (scenario == "vanished" && count > 1) {
                    return nil
                }
                return scenario == "replaced" && count > 1 ? "new-start" : "start"
            }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                commands.withValue { $0.append(arguments) }
                try #require(arguments.contains("display-message"))
                switch scenario {
                case "empty-display-message":
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                case "invalid-pane":
                    throw TmuxError.invalidPane(target: "%5")
                case "tmux-command-failed":
                    return .init(exitCode: 1, stdout: Data(), stderr: Data("can't find pane: %5\n".utf8))
                case "tmux-socket-busy":
                    return .init(exitCode: 1, stdout: Data(), stderr: Data("error connecting to /tmp/tmux-501/default (Resource temporarily unavailable)\n".utf8))
                case "unexpected-error":
                    throw UnexpectedProcessFailure()
                case "cancelled":
                    throw CancellationError()
                default:
                    return .init(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
            }
        } operation: {
            let coordinator = AppCoordinator()
            let detected = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "codex", processIDs: scenario == "ambiguous" ? ["101", "102"] : ["101"])
            if scenario == "stable" {
                let captured = try await coordinator.captureWorkflowAgentBinding(paneID: "%5", detected: detected)
                #expect(captured.binding.processID == "101" && captured.binding.runtimeID == "start")
                #expect(captured.binding.workspacePane == workspace)
            } else if scenario == "unexpected-error" {
                await #expect(throws: UnexpectedProcessFailure.self) {
                    try await coordinator.captureWorkflowAgentBinding(paneID: "%5", detected: detected)
                }
            } else if scenario == "cancelled" {
                await #expect(throws: CancellationError.self) {
                    try await coordinator.captureWorkflowAgentBinding(paneID: "%5", detected: detected)
                }
            } else {
                await #expect(throws: AgentWorkflowInspectionUnavailable.self) {
                    try await coordinator.captureWorkflowAgentBinding(paneID: "%5", detected: detected)
                }
            }
            #expect(commands.value.allSatisfy { $0.contains("display-message") })
            #expect(commands.value.isEmpty == ["missing", "ambiguous"].contains(scenario))
        }
    }

    @Test("AgentReplyMonitor retries transient empty tmux display-message output without pausing, and fails closed on persistent outage", arguments: [false, true])
    func replyMonitorRetriesTransientTmuxGlitch(persistentFailure: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-reply-monitor-tmux-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let transcriptURL = root.appendingPathComponent("session.jsonl")
        let transcript = [
            #"{"type":"session_meta","payload":{"id":"conv-1"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-1"}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"Fix it"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"Done","phase":"final_answer"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1","last_agent_message":"Done"}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(transcript.utf8).write(to: transcriptURL)

        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let row = [
            "%37", "ctrlx", "8", "1", "codex", root.path, "80", "24", "1",
            "", "", "main dev", "1", "", "", "", "@37", workspace.serverID,
            workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString,
        ].joined(separator: String(PaneInfo.fieldSeparator))
        let attempts = LockIsolated(0)
        let temporaryWaits = LockIsolated<[String]>([])
        let pauseReasons = LockIsolated<[String]>([])
        let completedAnswer = LockIsolated<String?>(nil)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "start" }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                try #require(arguments.contains("display-message"))
                let attempt = attempts.withValue {
                    $0 += 1
                    return $0
                }
                if persistentFailure || attempt == 1 {
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let instance = AgentWorkflowInstance(
                hostID: UUID(),
                pluginID: CodexPluginCore.pluginID,
                processID: 101,
                processRuntimeID: "start",
                workspacePane: workspace,
                paneID: "%37",
                conversationID: "conv-1",
                displayName: "ctrlx · main dev",
                workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let detected = TmuxService.DetectedAgentPane(path: root.path, pluginID: CodexPluginCore.pluginID, processIDs: ["101"])
            let monitor = AgentReplyMonitor(
                state: { _ in .init(isPending: true, instance: instance) },
                completed: { _, _, outcome, _, _ in
                    if case let .succeeded(answer) = outcome {
                        completedAnswer.setValue(answer)
                    }
                },
                waiting: { _, reason, temporary in
                    if temporary {
                        temporaryWaits.withValue { $0.append(reason) }
                    } else {
                        pauseReasons.withValue { $0.append(reason) }
                    }
                },
                inspect: { current in
                    let captured = try await coordinator.captureWorkflowAgentBinding(paneID: current.paneID, detected: detected)
                    guard captured.binding.matches(current) else {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    return current
                },
                verificationTimeout: persistentFailure ? .milliseconds(350) : .seconds(5),
                verifyFinalTranscript: true,
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            let context = AgentReplyContext(
                id: UUID(),
                instance: instance,
                prompt: "Fix it",
                candidate: .init(
                    kind: .stopCandidate,
                    nativeTurnID: "turn-1",
                    transcriptPath: transcriptURL.path,
                    text: "Done",
                    hasPendingWork: false
                )
            )
            await monitor.verify(context, provider: CodexPluginCore())
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if persistentFailure, !pauseReasons.value.isEmpty {
                    break
                }
                if !persistentFailure, completedAnswer.value != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            await monitor.shutdown()

            #expect(attempts.value >= 2)
            #expect(!temporaryWaits.value.isEmpty)
            if persistentFailure {
                #expect(completedAnswer.value == nil)
                #expect(pauseReasons.value.count == 1)
                #expect(pauseReasons.value.first?.contains("did not recover in time") == true)
                #expect(pauseReasons.value.first?.contains("Session '%37'") != true)
            } else {
                #expect(pauseReasons.value.isEmpty)
                #expect(completedAnswer.value == "Done")
            }
        }
    }

    @Test("Workflow delivery defers transient pre-write and model-prepare tmux glitches and submits once after recovery", arguments: ["pre-write", "prepare-models", "configure-model"])
    func runnerDefersTransientTmuxGlitchDuringPrepareOrPreWrite(phase: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-runner-transient-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let row = [
            "%37", "ctrlx", "8", "1", "codex", root.path, "80", "24", "1",
            "", "", "main dev", "1", "", "", "", "@37", workspace.serverID,
            workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString,
        ].joined(separator: String(PaneInfo.fieldSeparator))
        let now = Date()
        let shouldGlitchNextDisplay = LockIsolated(false)
        let preWriteInspectCount = LockIsolated(0)
        let loadModelsCalls = LockIsolated(0)
        let configureModelCalls = LockIsolated(0)
        let submissions = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "start" }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                try #require(arguments.contains("display-message"))
                let glitch = shouldGlitchNextDisplay.withValue { flag -> Bool in
                    defer { flag = false }
                    return flag
                }
                if glitch {
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let gate = AgentWorkflowInputGate()
            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
            let observation = AgentWorkflowObservation(
                pluginID: CodexPluginCore.pluginID,
                processID: 101,
                processRuntimeID: "start",
                workspacePane: workspace,
                paneID: "%37",
                conversationID: "conv-1",
                displayName: "ctrlx · main dev",
                workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let instances = try await store.reconcile([observation])
            let instance = try #require(instances.first)
            let selection = phase == "pre-write" ? nil : AgentModelSelection(model: "gpt-5", effort: "high")
            let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id, modelSelection: selection)
            let definition = try await store.saveDefinition(.init(
                name: "Transient delivery recovery",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id
            ), expectedRevision: nil)
            let run = try await store.start(
                definitionID: definition.id,
                expectedRevision: definition.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            let detected = TmuxService.DetectedAgentPane(path: root.path, pluginID: CodexPluginCore.pluginID, processIDs: ["101"])
            let transport = AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { current in
                    let callNumber = preWriteInspectCount.withValue {
                        $0 += 1
                        return $0
                    }
                    // Runner preflight is call #1; pre-write inspect inside writer.write is call #2.
                    if phase == "pre-write", callNumber == 2 {
                        shouldGlitchNextDisplay.setValue(true)
                    }
                    let captured = try await coordinator.captureWorkflowAgentBinding(paneID: current.paneID, detected: detected)
                    guard captured.binding.matches(current) else {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    return current
                },
                loadModels: { current in
                    let callNumber = loadModelsCalls.withValue {
                        $0 += 1
                        return $0
                    }
                    if phase == "prepare-models", callNumber == 1 {
                        shouldGlitchNextDisplay.setValue(true)
                    }
                    _ = try await coordinator.captureWorkflowAgentBinding(paneID: current.paneID, detected: detected)
                    return AgentModelSnapshot(
                        runtimeID: current.processRuntimeID,
                        models: [],
                        selection: selection,
                        unavailableReason: nil,
                        conversationID: current.conversationID
                    )
                },
                configureModel: { current, _, _ in
                    let callNumber = configureModelCalls.withValue {
                        $0 += 1
                        return $0
                    }
                    if phase == "configure-model", callNumber == 1 {
                        shouldGlitchNextDisplay.setValue(true)
                    }
                    _ = try await coordinator.captureWorkflowAgentBinding(paneID: current.paneID, detected: detected)
                },
                submit: { _, _, _, beforeWrite, _ in
                    try beforeWrite {
                        submissions.withValue { $0 += 1 }
                    }
                },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            let runner = AgentWorkflowRunner(
                store: store,
                transport: transport.transport,
                clock: AnyClock(TestClock()),
                now: { now },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            defer { Task { await runner.shutdown() } }

            await runner.schedule(runID: run.id)
            let waitDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < waitDeadline {
                let currentRun = try await store.snapshot().runs[0]
                if currentRun.instances.first?.readiness == .unavailable {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }

            let deferred = try await store.snapshot().runs[0]
            #expect(deferred.status == .running)
            #expect(deferred.invocations.first?.status == .pending)
            #expect(deferred.instances.first?.readiness == .unavailable)
            #expect(submissions.value == 0)

            // Next healthy scan marks the instance ready again and schedules delivery once.
            _ = try await store.reconcile([observation])
            await runner.schedule(runID: run.id)
            let doneDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < doneDeadline {
                let currentRun = try await store.snapshot().runs[0]
                if currentRun.invocations.first?.status == .awaitingAcceptance {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }

            let finalRun = try await store.snapshot().runs[0]
            #expect(finalRun.status == .running)
            #expect(finalRun.invocations.first?.status == .awaitingAcceptance)
            #expect(submissions.value == 1)
        }
    }

    @Test("Human takeover, changed identity, post-commit errors, and AgentMessageService preserve fail-closed behavior", arguments: ["human-takeover", "identity-changed", "post-commit-uncertain", "message-service-failed"])
    func safetyGuardsPreservedForWorkflowAndMessageService(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-safety-guards-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let observation = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 101,
            processRuntimeID: "start",
            workspacePane: workspace,
            paneID: "%37",
            conversationID: "conv-1",
            displayName: "ctrlx · main dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )

        if scenario == "message-service-failed" {
            let writer = AgentInputWriter(
                gate: gate,
                inspect: { _ in throw AgentWorkflowInspectionUnavailable() },
                submit: { _, _, _, _, _ in Issue.record("submit must not run when inspection is unavailable") }
            )
            let messageStore = AgentMessageStore(directory: root.appendingPathComponent("messages"))
            let catalog = AgentRuntimeCatalog(hostID: hostID, scan: { _ in [observation] })
            _ = try await catalog.snapshot(refresh: true)
            let service = AgentMessageService(
                store: messageStore,
                catalog: catalog,
                writer: writer,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { $0 },
                occupied: { _ in nil },
                provider: { _ in nil },
                onFailure: { _ in }
            )
            defer { Task { await service.shutdown() } }
            let instance = try #require(await catalog.snapshot().first)
            let message = AgentMessage(instance: instance, text: "Hello")
            try await service.send(message)
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if let current = try await messageStore.message(message.id), current.status != .pending, current.status != .writing {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let finished = try #require(try await messageStore.message(message.id))
            #expect(finished.status == .failed)
            return
        }

        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let instance = try #require(try await store.reconcile([observation]).first)
        let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id)
        let definition = try await store.saveDefinition(.init(
            name: "Safety guards",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let inspectCalls = LockIsolated(0)
        let submissions = LockIsolated(0)
        let transport = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                let call = inspectCalls.withValue {
                    $0 += 1
                    return $0
                }
                if call == 2 {
                    if scenario == "human-takeover" {
                        _ = gate.admitEdit(paneID: current.paneID)
                    } else if scenario == "identity-changed" {
                        var changed = current
                        changed.conversationID = "conv-other"
                        return changed
                    }
                }
                return current
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
                if scenario == "post-commit-uncertain" {
                    throw TmuxError.commandFailed(message: "socket disconnected after paste")
                }
            },
            onFailure: { _ in }
        )
        let runner = AgentWorkflowRunner(
            store: store,
            transport: transport.transport,
            clock: AnyClock(TestClock()),
            now: { now },
            onFailure: { _ in }
        )
        defer { Task { await runner.shutdown() } }

        await runner.schedule(runID: run.id)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try await store.snapshot().runs[0].status == .paused {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let paused = try await store.snapshot().runs[0]
        #expect(paused.status == .paused)
        if scenario == "post-commit-uncertain" {
            #expect(submissions.value == 1)
            #expect(paused.invocations.first?.status == .uncertain)
        } else {
            #expect(submissions.value == 0)
            #expect(paused.invocations.first?.status == .pending)
        }
    }

    @Test("Concurrent human takeover and transient tmux failure pauses without later auto-submission", arguments: ["pre-write", "prepare-models", "configure-model"])
    func runnerPausesWhenHumanTakeoverConcursWithTransientTmuxFailure(phase: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-human-takeover-glitch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let row = [
            "%37", "ctrlx", "8", "1", "codex", root.path, "80", "24", "1",
            "", "", "main dev", "1", "", "", "", "@37", workspace.serverID,
            workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString,
        ].joined(separator: String(PaneInfo.fieldSeparator))
        let now = Date()
        let shouldGlitchNextDisplay = LockIsolated(false)
        let inspectCalls = LockIsolated(0)
        let loadModelsCalls = LockIsolated(0)
        let configureModelCalls = LockIsolated(0)
        let submissions = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "start" }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                try #require(arguments.contains("display-message"))
                let glitch = shouldGlitchNextDisplay.withValue { flag -> Bool in
                    defer { flag = false }
                    return flag
                }
                if glitch {
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let gate = AgentWorkflowInputGate()
            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
            let observation = AgentWorkflowObservation(
                pluginID: CodexPluginCore.pluginID,
                processID: 101,
                processRuntimeID: "start",
                workspacePane: workspace,
                paneID: "%37",
                conversationID: "conv-1",
                displayName: "ctrlx · main dev",
                workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let instance = try #require(try await store.reconcile([observation]).first)
            let selection = phase == "pre-write" ? nil : AgentModelSelection(model: "gpt-5", effort: "high")
            let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id, modelSelection: selection)
            let definition = try await store.saveDefinition(.init(
                name: "Human takeover concurrency",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id
            ), expectedRevision: nil)
            let run = try await store.start(
                definitionID: definition.id,
                expectedRevision: definition.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            let detected = TmuxService.DetectedAgentPane(path: root.path, pluginID: CodexPluginCore.pluginID, processIDs: ["101"])
            let transport = AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { current in
                    let callNumber = inspectCalls.withValue {
                        $0 += 1
                        return $0
                    }
                    if phase == "pre-write", callNumber == 2 {
                        _ = gate.admitEdit(paneID: current.paneID)
                        shouldGlitchNextDisplay.setValue(true)
                    }
                    let captured = try await coordinator.captureWorkflowAgentBinding(paneID: current.paneID, detected: detected)
                    guard captured.binding.matches(current) else {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    return current
                },
                loadModels: { current in
                    let callNumber = loadModelsCalls.withValue {
                        $0 += 1
                        return $0
                    }
                    if phase == "prepare-models", callNumber == 1 {
                        _ = gate.admitEdit(paneID: current.paneID)
                        shouldGlitchNextDisplay.setValue(true)
                    }
                    _ = try await coordinator.captureWorkflowAgentBinding(paneID: current.paneID, detected: detected)
                    return AgentModelSnapshot(
                        runtimeID: current.processRuntimeID,
                        models: [],
                        selection: selection,
                        unavailableReason: nil,
                        conversationID: current.conversationID
                    )
                },
                configureModel: { current, _, _ in
                    let callNumber = configureModelCalls.withValue {
                        $0 += 1
                        return $0
                    }
                    if phase == "configure-model", callNumber == 1 {
                        _ = gate.admitEdit(paneID: current.paneID)
                        shouldGlitchNextDisplay.setValue(true)
                    }
                    _ = try await coordinator.captureWorkflowAgentBinding(paneID: current.paneID, detected: detected)
                },
                submit: { _, _, _, beforeWrite, _ in
                    try beforeWrite {
                        submissions.withValue { $0 += 1 }
                    }
                },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            let runner = AgentWorkflowRunner(
                store: store,
                transport: transport.transport,
                clock: AnyClock(TestClock()),
                now: { now },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            defer { Task { await runner.shutdown() } }

            await runner.schedule(runID: run.id)
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if try await store.snapshot().runs[0].status == .paused {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }

            let paused = try await store.snapshot().runs[0]
            #expect(paused.status == .paused)
            #expect(paused.invocations.first?.status == .pending)
            #expect(submissions.value == 0)

            // Even after a healthy scan, the paused run must NOT auto-submit.
            _ = try await store.reconcile([observation])
            await runner.schedule(runID: run.id)
            try await Task.sleep(for: .milliseconds(50))
            let afterRecoveryScan = try await store.snapshot().runs[0]
            #expect(afterRecoveryScan.status == .paused)
            #expect(submissions.value == 0)
        }
    }

    @Test("Persistent preflight, pre-write, or model-prepare inspection failure pauses after 60s and requires operator Continue", arguments: ["preflight", "pre-write", "prepare-models"])
    func runnerPausesPersistentDeferredInspectionFailureAfterSixtySeconds(phase: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-deferred-timeout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let row = [
            "%37", "ctrlx", "8", "1", "codex", root.path, "80", "24", "1",
            "", "", "main dev", "1", "", "", "", "@37", workspace.serverID,
            workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString,
        ].joined(separator: String(PaneInfo.fieldSeparator))
        let now = Date()
        let injectFailure = LockIsolated(true)
        let preflightInspects = LockIsolated(0)
        let submissions = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "start" }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                try #require(arguments.contains("display-message"))
                return .init(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let gate = AgentWorkflowInputGate()
            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
            let observation = AgentWorkflowObservation(
                pluginID: CodexPluginCore.pluginID,
                processID: 101,
                processRuntimeID: "start",
                workspacePane: workspace,
                paneID: "%37",
                conversationID: "conv-1",
                displayName: "ctrlx · main dev",
                workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let instance = try #require(try await store.reconcile([observation]).first)
            let selection = phase == "prepare-models" ? AgentModelSelection(model: "gpt-5", effort: "high") : nil
            let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id, modelSelection: selection)
            let definition = try await store.saveDefinition(.init(
                name: "Bounded deferred retry",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id
            ), expectedRevision: nil)
            let run = try await store.start(
                definitionID: definition.id,
                expectedRevision: definition.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            let detected = TmuxService.DetectedAgentPane(path: root.path, pluginID: CodexPluginCore.pluginID, processIDs: ["101"])
            let transport = AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { current in
                    let callNumber = preflightInspects.withValue {
                        $0 += 1
                        return $0
                    }
                    if phase == "preflight", injectFailure.value {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    // Odd calls are Runner preflight (healthy); even calls are pre-write inspect inside writer.write.
                    if phase == "pre-write", injectFailure.value, callNumber.isMultiple(of: 2) {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    let captured = try await coordinator.captureWorkflowAgentBinding(paneID: current.paneID, detected: detected)
                    guard captured.binding.matches(current) else {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    return current
                },
                loadModels: { current in
                    if phase == "prepare-models", injectFailure.value {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    return AgentModelSnapshot(
                        runtimeID: current.processRuntimeID,
                        models: [],
                        selection: selection,
                        unavailableReason: nil,
                        conversationID: current.conversationID
                    )
                },
                configureModel: { _, _, _ in },
                submit: { _, _, _, beforeWrite, _ in
                    try beforeWrite {
                        submissions.withValue { $0 += 1 }
                    }
                },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            let clock = TestClock()
            let runner = AgentWorkflowRunner(
                store: store,
                transport: transport.transport,
                clock: AnyClock(clock),
                now: { now },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            defer { Task { await runner.shutdown() } }

            // Initial failure at t = 0s defers without pausing.
            await runner.schedule(runID: run.id)
            let firstDeferDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < firstDeferDeadline {
                if try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let firstState = try await store.snapshot().runs[0]
            #expect(firstState.status == .running)
            #expect(firstState.invocations.first?.status == .pending)
            #expect(submissions.value == 0)

            // Another failure at t = 30s stays within the 60s budget and does not reset the deadline.
            await clock.advance(by: .seconds(30))
            _ = try await store.reconcile([observation])
            await runner.schedule(runID: run.id)
            let secondDeferDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < secondDeferDeadline {
                if try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try await store.snapshot().runs[0].status == .running)
            #expect(submissions.value == 0)

            // Advancing past 60s (to t = 70s) pauses the run fail-closed.
            await clock.advance(by: .seconds(40))
            let pauseDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < pauseDeadline {
                if try await store.snapshot().runs[0].status == .paused {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let paused = try await store.snapshot().runs[0]
            #expect(paused.status == .paused)
            #expect(paused.issue?.contains("did not recover in time") == true)
            #expect(submissions.value == 0)

            // Recovery after 70s must NOT auto-submit until operator explicitly clicks Continue.
            injectFailure.setValue(false)
            _ = try await store.reconcile([observation])
            await runner.schedule(runID: run.id)
            try await Task.sleep(for: .milliseconds(50))
            let stillPaused = try await store.snapshot().runs[0]
            #expect(stillPaused.status == .paused)
            #expect(submissions.value == 0)

            // Operator Continue increments controlRevision, refreshes budget, and submits once.
            _ = try await store.resume(runID: run.id, expectedRevision: stillPaused.revision, roundLimit: nil, now: Date())
            await runner.schedule(runID: run.id)
            let resumeDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < resumeDeadline {
                if try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let resumed = try await store.snapshot().runs[0]
            #expect(resumed.status == .running)
            #expect(resumed.invocations.first?.status == .awaitingAcceptance)
            #expect(submissions.value == 1)
        }
    }

    @Test("In-flight check that crosses the 60s deferred deadline and then succeeds still pauses without submitting", arguments: ["pre-write", "prepare-models"])
    func runnerPausesWhenInFlightCheckRecoversAfterDeferredDeadline(phase: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-deferred-cross-deadline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let observation = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 101,
            processRuntimeID: "start",
            workspacePane: workspace,
            paneID: "%37",
            conversationID: "conv-1",
            displayName: "ctrlx · main dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let instance = try #require(try await store.reconcile([observation]).first)
        let selection = phase == "prepare-models" ? AgentModelSelection(model: "gpt-5", effort: "high") : nil
        let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id, modelSelection: selection)
        let definition = try await store.saveDefinition(.init(
            name: "Cross-deadline recovery",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let inspectCalls = LockIsolated(0)
        let loadModelsCalls = LockIsolated(0)
        let submissions = LockIsolated(0)
        let entered = LockIsolated(false)
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
        defer {
            releaseContinuation.finish()
        }

        let transport = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                let callNumber = inspectCalls.withValue {
                    $0 += 1
                    return $0
                }
                if phase == "pre-write" {
                    // Call 1: attempt 1 preflight (ready); Call 2: attempt 1 pre-write (transient failure).
                    if callNumber == 2 {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    // Call 3: attempt 2 preflight (ready); Call 4: attempt 2 pre-write (hangs across 60s then succeeds).
                    if callNumber == 4 {
                        entered.setValue(true)
                        for await _ in releaseStream {
                            break
                        }
                    }
                }
                return current
            },
            loadModels: { current in
                let callNumber = loadModelsCalls.withValue {
                    $0 += 1
                    return $0
                }
                if phase == "prepare-models" {
                    if callNumber == 1 {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    if callNumber == 2 {
                        entered.setValue(true)
                        for await _ in releaseStream {
                            break
                        }
                    }
                }
                return AgentModelSnapshot(
                    runtimeID: current.processRuntimeID,
                    models: [],
                    selection: selection,
                    unavailableReason: nil,
                    conversationID: current.conversationID
                )
            },
            configureModel: { _, _, _ in },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let clock = TestClock()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: transport.transport,
            clock: AnyClock(clock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await runner.shutdown() } }

        // t = 0s: first transient failure arms the 60s deadline.
        await runner.schedule(runID: run.id)
        let firstDeferDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < firstDeferDeadline {
            if try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(submissions.value == 0)

        // t = 59s: second attempt enters slow check right before the 60s deadline.
        await clock.advance(by: .seconds(59))
        _ = try await store.reconcile([observation])
        await runner.schedule(runID: run.id)
        try #require(await waitUntil { entered.value })
        if phase == "pre-write" {
            #expect(try await store.snapshot().runs[0].invocations.first?.status == .writing)
        }

        // Advance past the 60s deadline (to t = 70s), then let the check succeed.
        await clock.advance(by: .seconds(11))
        releaseContinuation.yield(())

        let pauseDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < pauseDeadline {
            let current = try await store.snapshot().runs[0]
            if current.status == .paused, current.invocations.first?.status == .pending {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let paused = try await store.snapshot().runs[0]
        #expect(paused.status == .paused)
        #expect(paused.invocations.first?.status == .pending)
        #expect(paused.issue?.contains("did not recover in time") == true)
        #expect(submissions.value == 0)
    }

    @Test("Recovering from a transient inspection failure into busy wait clears the 60s timer and delivers once ready")
    func runnerClearsDeferredTimeoutWhenInspectionRecoversIntoBusyWait() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-deferred-to-busy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let observation = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 101,
            processRuntimeID: "start",
            workspacePane: workspace,
            paneID: "%37",
            conversationID: "conv-1",
            displayName: "ctrlx · main dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let instance = try #require(try await store.reconcile([observation]).first)
        let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id)
        let definition = try await store.saveDefinition(.init(
            name: "Transient then busy",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        enum InspectMode: Sendable {
            case unavailableError
            case busy
            case ready
        }
        let mode = LockIsolated<InspectMode>(.unavailableError)
        let submissions = LockIsolated(0)
        let transport = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                switch mode.value {
                case .unavailableError:
                    throw AgentWorkflowInspectionUnavailable()
                case .busy:
                    var busy = current
                    busy.readiness = .busy
                    return busy
                case .ready:
                    return current
                }
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let clock = TestClock()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: transport.transport,
            clock: AnyClock(clock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await runner.shutdown() } }

        // t = 0s: preflight throws transient inspection failure and arms 60s timer.
        await runner.schedule(runID: run.id)
        let deferDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deferDeadline {
            if try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.snapshot().runs[0].status == .running)

        // t = 10s: inspection recovers and observes a legitimately busy Agent.
        await clock.advance(by: .seconds(10))
        mode.setValue(.busy)
        _ = try await store.reconcile([observation])
        await runner.schedule(runID: run.id)
        let busyDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < busyDeadline {
            if try await store.snapshot().runs[0].instances.first?.readiness == .busy, await runner.busyWaitRunIDs.contains(run.id) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Advance well past 60s (to t = 75s): normal busy wait must NOT be falsely paused.
        await clock.advance(by: .seconds(65))
        try await Task.sleep(for: .milliseconds(40))
        let stillBusy = try await store.snapshot().runs[0]
        #expect(stillBusy.status == .running)
        #expect(stillBusy.instances.first?.readiness == .busy)
        #expect(stillBusy.issue?.contains("still working") == true)
        #expect(submissions.value == 0)

        // Once the Agent finishes working and becomes ready, delivery proceeds normally.
        mode.setValue(.ready)
        _ = try await store.reconcile([observation])
        await runner.schedule(runID: run.id)
        let readyDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < readyDeadline {
            if try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let delivered = try await store.snapshot().runs[0]
        #expect(delivered.status == .running)
        #expect(delivered.invocations.first?.status == .awaitingAcceptance)
        #expect(submissions.value == 1)
    }

    @Test("Service polling observing busy clears the 60s deferred timer without extra schedules", arguments: [false, true])
    func servicePollingBusyClearsDeferredRetryWithoutExtraSchedule(withSubsequentGlitch: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-service-busy-deferred-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let readyObservation = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 101,
            processRuntimeID: "start",
            workspacePane: workspace,
            paneID: "%37",
            conversationID: "conv-1",
            displayName: "ctrlx · main dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let instance = try #require(try await store.reconcile([readyObservation]).first)
        let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id)
        let definition = try await store.saveDefinition(.init(
            name: "Service polling busy clears deferred timer",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let scanReadiness = LockIsolated<AgentWorkflowReadiness>(.busy)
        let failInspect = LockIsolated(true)
        let submissions = LockIsolated(0)
        let scheduledByService = LockIsolated<[UUID]>([])
        let transport = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                if failInspect.value {
                    throw AgentWorkflowInspectionUnavailable()
                }
                return current
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let clock = TestClock()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: transport.transport,
            clock: AnyClock(clock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var observed = readyObservation
                observed.readiness = scanReadiness.value
                return [observed]
            },
            schedule: { id in
                scheduledByService.withValue { $0.append(id) }
                await runner.schedule(runID: id)
            },
            onRunEnded: { await runner.clearBusyWaits(for: $0) },
            onBusyPending: { await runner.clearDeferredRetries(for: $0) },
            now: { now }
        )
        defer {
            Task {
                await service.shutdown()
                await runner.shutdown()
            }
        }

        // t = 0s: first preflight fails transiently and arms the 60s timer.
        await runner.schedule(runID: run.id)
        let firstDeferDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < firstDeferDeadline {
            if try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(submissions.value == 0)

        // t = 10s: production Service poll observes `.busy` (and must skip `schedule`).
        await clock.advance(by: .seconds(10))
        scanReadiness.setValue(.busy)
        try await service.checkActiveRuns()
        #expect(scheduledByService.value.isEmpty)
        #expect(try await store.snapshot().runs[0].instances.first?.readiness == .busy)

        if withSubsequentGlitch {
            // t = 55s: a brand-new transient failure must receive a fresh 60s budget
            // instead of inheriting the cleared t = 0s deadline.
            await clock.advance(by: .seconds(45))
            scanReadiness.setValue(.ready)
            try await service.checkActiveRuns()
            let secondDeferDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < secondDeferDeadline {
                if try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            // t = 75s (15s past original 60s deadline, 20s into fresh budget): still running!
            await clock.advance(by: .seconds(20))
            try await Task.sleep(for: .milliseconds(30))
            #expect(try await store.snapshot().runs[0].status == .running)
            #expect(submissions.value == 0)
        } else {
            // Poll busy past t = 60s through t = 75s without extra schedules or false pause.
            await clock.advance(by: .seconds(65))
            try await service.checkActiveRuns()
            try await Task.sleep(for: .milliseconds(30))
            let stillBusy = try await store.snapshot().runs[0]
            #expect(stillBusy.status == .running)
            #expect(stillBusy.instances.first?.readiness == .busy)
            #expect(scheduledByService.value.isEmpty)
            #expect(submissions.value == 0)
        }

        // Recovering to `.ready` via Service polling submits exactly once.
        failInspect.setValue(false)
        scanReadiness.setValue(.ready)
        try await service.checkActiveRuns()
        let readyDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < readyDeadline {
            if try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let delivered = try await store.snapshot().runs[0]
        #expect(delivered.status == .running)
        #expect(delivered.invocations.first?.status == .awaitingAcceptance)
        #expect(submissions.value == 1)
    }

    @Test("Model configuration write crossing the 60s deferred deadline is blocked before side effects")
    func runnerBlocksModelConfigurationWriteAfterDeferredDeadline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-deferred-model-write-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let observation = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 101,
            processRuntimeID: "start",
            workspacePane: workspace,
            paneID: "%37",
            conversationID: "conv-1",
            displayName: "ctrlx · main dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let instance = try #require(try await store.reconcile([observation]).first)
        let selection = AgentModelSelection(model: "gpt-5", effort: "high")
        let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id, modelSelection: selection)
        let definition = try await store.saveDefinition(.init(
            name: "Model config deadline guard",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let configureCalls = LockIsolated(0)
        let modelSwitchWrites = LockIsolated(0)
        let submissions = LockIsolated(0)
        let entered = LockIsolated(false)
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
        defer {
            releaseContinuation.finish()
        }

        let transport = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { $0 },
            loadModels: { current in
                AgentModelSnapshot(
                    runtimeID: current.processRuntimeID,
                    models: [],
                    selection: nil,
                    unavailableReason: nil,
                    conversationID: current.conversationID
                )
            },
            configureModel: { _, _, input in
                let call = configureCalls.withValue {
                    $0 += 1
                    return $0
                }
                if call == 1 {
                    throw AgentWorkflowInspectionUnavailable()
                }
                // Simulate async instance inspection delaying model write across the 60s deadline.
                entered.setValue(true)
                for await _ in releaseStream {
                    break
                }
                try input.authorization.performConfiguration {
                    modelSwitchWrites.withValue { $0 += 1 }
                }
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let clock = TestClock()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: transport.transport,
            clock: AnyClock(clock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await runner.shutdown() } }

        // t = 0s: first configureModel fails transiently and arms the 60s deadline.
        await runner.schedule(runID: run.id)
        let firstDeferDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < firstDeferDeadline {
            if try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(modelSwitchWrites.value == 0)
        #expect(submissions.value == 0)

        // t = 59s: second attempt enters configureModel and stalls before actual model write.
        await clock.advance(by: .seconds(59))
        _ = try await store.reconcile([observation])
        await runner.schedule(runID: run.id)
        try #require(await waitUntil { entered.value })
        #expect(try await store.snapshot().runs[0].invocations.first?.status == .writing)

        // Cross the 60s deadline (to t = 61s), then let configureModel attempt its write.
        await clock.advance(by: .seconds(2))
        releaseContinuation.yield(())

        let pauseDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < pauseDeadline {
            let current = try await store.snapshot().runs[0]
            if current.status == .paused, current.invocations.first?.status == .pending {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let paused = try await store.snapshot().runs[0]
        #expect(paused.status == .paused)
        #expect(paused.invocations.first?.status == .pending)
        #expect(paused.issue?.contains("did not recover in time") == true)
        #expect(modelSwitchWrites.value == 0)
        #expect(submissions.value == 0)
    }

    @Test("In-flight preflight cleared by Service busy does not pause after old 60s deadline")
    func inFlightPreflightClearedByServiceBusyDoesNotPauseAfterOldDeadline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-inflight-busy-cleared-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let readyObservation = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 101,
            processRuntimeID: "start",
            workspacePane: workspace,
            paneID: "%37",
            conversationID: "conv-1",
            displayName: "ctrlx · main dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let instance = try #require(try await store.reconcile([readyObservation]).first)
        let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id)
        let definition = try await store.saveDefinition(.init(
            name: "In-flight preflight busy recovery",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let inspectCalls = LockIsolated(0)
        let scanReadiness = LockIsolated<AgentWorkflowReadiness>(.busy)
        let submissions = LockIsolated(0)
        let scheduledByService = LockIsolated<[UUID]>([])
        let entered = LockIsolated(false)
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
        defer {
            releaseContinuation.finish()
        }

        let transport = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                let call = inspectCalls.withValue {
                    $0 += 1
                    return $0
                }
                if call == 1 {
                    throw AgentWorkflowInspectionUnavailable()
                }
                if call == 2 {
                    entered.setValue(true)
                    for await _ in releaseStream {
                        break
                    }
                    var busy = current
                    busy.readiness = .busy
                    return busy
                }
                return current
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let clock = TestClock()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: transport.transport,
            clock: AnyClock(clock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var observed = readyObservation
                observed.readiness = scanReadiness.value
                return [observed]
            },
            schedule: { id in
                scheduledByService.withValue { $0.append(id) }
                await runner.schedule(runID: id)
            },
            onRunEnded: { await runner.clearBusyWaits(for: $0) },
            onBusyPending: { await runner.clearDeferredRetries(for: $0) },
            now: { now }
        )
        defer {
            Task {
                await service.shutdown()
                await runner.shutdown()
            }
        }

        // t = 0s: first preflight fails transiently and arms the 60s timer.
        await runner.schedule(runID: run.id)
        let firstDeferDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < firstDeferDeadline {
            if try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.snapshot().runs[0].status == .running)

        // t = 49s: retry starts and suspends inside preflight inspect.
        await clock.advance(by: .seconds(49))
        _ = try await store.reconcile([readyObservation])
        await runner.schedule(runID: run.id)
        try #require(await waitUntil { entered.value })

        // t = 59s: Service polling observes `.busy` and clears the deferred retry timer.
        await clock.advance(by: .seconds(10))
        scanReadiness.setValue(.busy)
        try await service.checkActiveRuns()
        #expect(scheduledByService.value.isEmpty)

        // t = 61s: release the hung preflight returning `.busy`; must stay `.running`, not pause.
        await clock.advance(by: .seconds(2))
        releaseContinuation.yield(())
        try await Task.sleep(for: .milliseconds(50))
        let waitingBusy = try await store.snapshot().runs[0]
        #expect(waitingBusy.status == .running)
        #expect(waitingBusy.instances.first?.readiness == .busy)
        #expect(submissions.value == 0)

        // Later recovery to `.ready` via Service polling submits exactly once.
        scanReadiness.setValue(.ready)
        try await service.checkActiveRuns()
        let readyDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < readyDeadline {
            if try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let delivered = try await store.snapshot().runs[0]
        #expect(delivered.status == .running)
        #expect(delivered.invocations.first?.status == .awaitingAcceptance)
        #expect(submissions.value == 1)
    }

    @Test("Catalog refresh observing busy clears old deferred retry so a later glitch gets a fresh 60s budget")
    func catalogRefreshObservingBusyClearsDeferredRetryAndResetsBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-catalog-busy-reset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let readyObservation = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 101,
            processRuntimeID: "start",
            workspacePane: workspace,
            paneID: "%37",
            conversationID: "conv-1",
            displayName: "ctrlx · main dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let instance = try #require(try await store.reconcile([readyObservation]).first)
        let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id)
        let definition = try await store.saveDefinition(.init(
            name: "Catalog refresh clears deferred timer",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let scanReadiness = LockIsolated<AgentWorkflowReadiness>(.busy)
        let submissions = LockIsolated(0)
        let scheduledByService = LockIsolated<[UUID]>([])
        let transport = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { _ in
                throw AgentWorkflowInspectionUnavailable()
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let clock = TestClock()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: transport.transport,
            clock: AnyClock(clock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var observed = readyObservation
                observed.readiness = scanReadiness.value
                return [observed]
            },
            schedule: { id in
                scheduledByService.withValue { $0.append(id) }
                await runner.schedule(runID: id)
            },
            onRunEnded: { await runner.clearBusyWaits(for: $0) },
            onBusyPending: { await runner.clearDeferredRetries(for: $0) },
            now: { now }
        )
        defer {
            Task {
                await service.shutdown()
                await runner.shutdown()
            }
        }

        // t = 0s: first preflight fails transiently and arms the original 60s timer (deadline = 60s).
        await runner.schedule(runID: run.id)
        let firstDeferDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < firstDeferDeadline {
            if try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.snapshot().runs[0].status == .running)

        // t = 5s: non-polling `.catalog(offset: 0)` refresh observes `.busy`, clearing the old timer
        // without triggering extra schedules.
        await clock.advance(by: .seconds(5))
        scanReadiness.setValue(.busy)
        _ = try await service.handle(ManageAgentWorkflows(.catalog(offset: 0)))
        #expect(scheduledByService.value.isEmpty)
        #expect(try await store.snapshot().runs[0].instances.first?.readiness == .busy)

        // t = 10s: Service poll observes `.ready` and hits a new transient failure -> fresh 60s budget (deadline = 70s).
        await clock.advance(by: .seconds(5))
        scanReadiness.setValue(.ready)
        try await service.checkActiveRuns()
        let secondDeferDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < secondDeferDeadline {
            if try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        // t = 65s (past old 60s deadline, inside fresh 70s budget): must still be running.
        await clock.advance(by: .seconds(55))
        try await Task.sleep(for: .milliseconds(40))
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(submissions.value == 0)

        // t = 75s (past fresh 70s budget): pauses safely with zero submissions.
        await clock.advance(by: .seconds(10))
        let pauseDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < pauseDeadline {
            if try await store.snapshot().runs[0].status == .paused {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let paused = try await store.snapshot().runs[0]
        #expect(paused.status == .paused)
        #expect(paused.issue?.contains("did not recover in time") == true)
        #expect(submissions.value == 0)
    }

    @Test("Delivery discard completing after 60s does not cancel an unexecuted timeout pause")
    func deliveryDiscardFinishingPastDeadlineDoesNotCancelPendingTimeoutTask() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-discard-timeout-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let observation = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 101,
            processRuntimeID: "start",
            workspacePane: workspace,
            paneID: "%37",
            conversationID: "conv-1",
            displayName: "ctrlx · main dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let instance = try #require(try await store.reconcile([observation]).first)
        let node = AgentWorkflowNode(name: "Repair", agentInstanceID: instance.id)
        let definition = try await store.saveDefinition(.init(
            name: "Discard past deadline race",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let inspectCalls = LockIsolated(0)
        let injectFailure = LockIsolated(true)
        let submissions = LockIsolated(0)
        let discardCalls = LockIsolated(0)
        let discardEntered = LockIsolated(false)
        let discardFinished = LockIsolated(false)
        let (releaseDiscardStream, releaseDiscardContinuation) = AsyncStream<Void>.makeStream()
        defer { releaseDiscardContinuation.finish() }

        let terminalTransport = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                let call = inspectCalls.withValue {
                    $0 += 1
                    return $0
                }
                // Odd calls: preflight ready; even calls: pre-write transient failure while injectFailure is true.
                if injectFailure.value, call.isMultiple(of: 2) {
                    throw AgentWorkflowInspectionUnavailable()
                }
                return current
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        var transport = terminalTransport.transport
        let baseDiscard = transport.discard
        transport.discard = { id in
            let call = discardCalls.withValue {
                $0 += 1
                return $0
            }
            if call == 2 {
                discardEntered.setValue(true)
                for await _ in releaseDiscardStream {
                    break
                }
            }
            await baseDiscard(id)
            if call == 2 {
                discardFinished.setValue(true)
            }
        }

        let clock = ManualWakeClock()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: transport,
            clock: AnyClock(clock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await runner.shutdown() } }

        // t = 0s: first pre-write failure arms the 60s timeout task.
        await runner.schedule(runID: run.id)
        try #require(await waitUntil {
            try await store.snapshot().runs[0].instances.first?.readiness == .unavailable && clock.waiterCount == 1
        })

        // t = 59s: second pre-write failure reverts to `.pending` and suspends inside `discard`.
        clock.advanceWithoutWaking(by: .seconds(59))
        _ = try await store.reconcile([observation])
        await runner.schedule(runID: run.id)
        try #require(await waitUntil { discardEntered.value })

        // t = 61s: advance past deadline WITHOUT waking the timeout task yet, then release `discard` first.
        clock.advanceWithoutWaking(by: .seconds(2))
        releaseDiscardContinuation.yield(())
        try #require(await waitUntil { discardFinished.value })
        try await Task.sleep(for: .milliseconds(30))
        #expect(clock.cancelledCount == 0)
        #expect(submissions.value == 0)

        // Now allow the timeout task to wake and pause the run.
        clock.wakeExpiredSleepers()
        try #require(await waitUntil { try await store.snapshot().runs[0].status == .paused })
        let paused = try await store.snapshot().runs[0]
        #expect(paused.status == .paused)
        #expect(paused.issue?.contains("did not recover in time") == true)
        #expect(submissions.value == 0)

        // Recovering the Agent and rescheduling must NOT auto-submit until explicit Continue.
        injectFailure.setValue(false)
        _ = try await store.reconcile([observation])
        await runner.schedule(runID: run.id)
        try await Task.sleep(for: .milliseconds(40))
        let stillPaused = try await store.snapshot().runs[0]
        #expect(stillPaused.status == .paused)
        #expect(submissions.value == 0)

        // Explicit Continue refreshes controlRevision and submits once.
        _ = try await store.resume(runID: run.id, expectedRevision: stillPaused.revision, roundLimit: nil, now: Date())
        await runner.schedule(runID: run.id)
        try #require(await waitUntil { try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance })
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(submissions.value == 1)
    }

    // MARK: - Codex 0.180+ auto-created QA & pre-write transient readiness regressions (TC1, TC5, TC6, TC7)

    @Test("TC1: Two-step Bugfix handoff to auto-created Codex QA survives F1-F5 pre-bootstrap and pre-write redraw without Continue")
    func reproduceToAutoCreatedCodexQAHandOffSurvivesPreWriteRedrawWithoutContinue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-tc1-qa-handoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let qaRoleID = UUID()
        let devWorkspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let qaWorkspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)

        let devObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 101,
            processRuntimeID: "rt-dev",
            workspacePane: devWorkspace,
            paneID: "%43",
            conversationID: "conv-dev",
            displayName: "ctrlx · bugfix dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let dev = try #require(try await store.reconcile([devObs]).first)

        let reproduceNode = AgentWorkflowNode(
            name: "Reproduce",
            agentInstanceID: dev.id,
            input: .init(text: "Reproduce the failure")
        )
        let qaNode = AgentWorkflowNode(
            name: "Design test cases",
            agentInstanceID: qaRoleID,
            input: .init(text: "Design executable test cases"),
            modelSelection: nil
        )
        var definition = AgentWorkflowDefinition(
            name: "Bugfix",
            hostID: hostID,
            nodes: [reproduceNode, qaNode],
            edges: [.init(source: reproduceNode.id, target: qaNode.id)],
            entryNodeID: reproduceNode.id,
            participants: [
                .init(agentInstanceID: dev.id, name: "Dev"),
                .init(agentInstanceID: qaRoleID, name: "QA"),
            ]
        )
        definition.usesRoles = true
        definition.bind(dev.target, to: dev.id)
        definition.agentLaunchSpecs = [
            qaRoleID: .init(
                pluginID: CodexPluginCore.pluginID,
                destination: .followBoundRole,
                autoRecycle: true
            ),
        ]
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let qaObs = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 35640,
            processRuntimeID: "rt-qa-35640",
            workspacePane: qaWorkspace,
            paneID: "%148",
            conversationID: "",
            displayName: "Bugfix · codex",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let qaInspectCalls = LockIsolated(0)
        let qaSubmissions = LockIsolated<[String]>([])
        let devSubmissions = LockIsolated(0)
        let qaRecovered = LockIsolated(false)

        let delivery = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                if current.paneID == "%148" {
                    let n = qaInspectCalls.withValue { v -> Int in
                        v += 1
                        return v
                    }
                    // Call 1: Runner preflight sees F1/ready; Call 2: write-boundary sees F3/F4 redraw (.unavailable return value).
                    if n == 2, !qaRecovered.value {
                        var redraw = current
                        redraw.readiness = .unavailable
                        redraw.inputIssue = "The Agent's input prompt was not recognized. Open its tab to finish login, setup or any open dialog."
                        return redraw
                    }
                }
                return current
            },
            submit: { instance, file, _, beforeWrite, _ in
                let text = try String(contentsOf: file, encoding: .utf8)
                try beforeWrite {
                    if instance.paneID == "%148" {
                        qaSubmissions.withValue { $0.append(text) }
                    } else {
                        devSubmissions.withValue { $0 += 1 }
                    }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        let runner = AgentWorkflowRunner(
            store: store,
            transport: delivery.transport,
            provisionRole: { _, _, _, _, verifyBeforeLaunch, onPaneCreated in
                try await verifyBeforeLaunch()
                try await onPaneCreated("%148", "srv", root.path)
                let instances = try await store.reconcile([devObs, qaObs])
                let qa = try #require(instances.first(where: { $0.paneID == "%148" }))
                return .init(instance: qa, launchedModelSelection: nil)
            },
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await runner.shutdown() } }

        // Step 1: Reproduce executes and succeeds.
        await runner.schedule(runID: run.id)
        try #require(await waitUntil { devSubmissions.value == 1 })
        let inv1 = try #require(try await store.snapshot().runs[0].invocations.first)
        try await runner.accepted(runID: run.id, invocationID: inv1.id, instance: dev, nativeTurnID: "turn-dev-1")
        try await runner.succeeded(
            runID: run.id,
            result: .init(invocationID: inv1.id, nativeTurnID: "turn-dev-1", text: "Root cause reproduced in bugfix", completedAt: now),
            instance: dev
        )

        // Wait for QA provisioning + first delivery attempt hitting F3/F4 pre-write redraw.
        try #require(await waitUntil { qaInspectCalls.value >= 2 })
        try #require(await waitUntil {
            let latest = try await store.snapshot().runs[0]
            return latest.invocations.first(where: { $0.nodeID == qaNode.id })?.status == .pending
        })
        let afterRedraw = try await store.snapshot().runs[0]
        #expect(afterRedraw.status == .running)
        #expect(afterRedraw.controlRevision == nil || afterRedraw.controlRevision == 0)
        #expect(qaSubmissions.value.isEmpty)

        // F5 stabilizes -> reconcile & schedule delivers ONCE with full upstream result, without Continue!
        qaRecovered.setValue(true)
        _ = try await store.reconcile([devObs, qaObs])
        await runner.schedule(runID: run.id)
        try #require(await waitUntil {
            try await store.snapshot().runs[0].invocations.first(where: { $0.nodeID == qaNode.id })?.status == .awaitingAcceptance
        })
        let qaInv = try #require(try await store.snapshot().runs[0].invocations.first(where: { $0.nodeID == qaNode.id }))
        #expect(qaSubmissions.value.count == 1)
        #expect(qaSubmissions.value[0].contains("Root cause reproduced in bugfix"))

        // First-conversation receipt binds and completes cleanly.
        var boundQA = try #require(try await store.snapshot().runs[0].instances.first(where: { $0.paneID == "%148" }))
        boundQA.conversationID = UUID().uuidString
        try await runner.accepted(runID: run.id, invocationID: qaInv.id, instance: boundQA, nativeTurnID: "turn-qa-1", bindFirstConversation: true)
        try await runner.succeeded(
            runID: run.id,
            result: .init(invocationID: qaInv.id, nativeTurnID: "turn-qa-1", text: "TC1..TC12 plan ready", completedAt: now),
            instance: boundQA
        )
        let finalRun = try await store.snapshot().runs[0]
        #expect(finalRun.status == .completed)
        #expect(qaSubmissions.value.count == 1)
    }

    @Test(
        "TC5: Pre-write return-value .unavailable (F3 cursor on rule / F4 hidden cursor) reverts to .pending without pausing and delivers once on recovery",
        arguments: [
            ("F3-cursor-on-rule", "The Agent's input prompt was not recognized. Open its tab to finish login, setup or any open dialog."),
            ("F4-hidden-cursor", "The Agent's input cursor is not visible. Check its tab for startup or an open dialog."),
        ] as [(String, String)]
    )
    func preWriteReturnValueUnavailableDefersAndDeliversOnceOnRecovery(scenario: String, issue: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-tc5-\(scenario)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let obs = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 201,
            processRuntimeID: "rt-201",
            workspacePane: workspace,
            paneID: "%50",
            conversationID: "",
            displayName: "Bugfix · codex",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let instance = try #require(try await store.reconcile([obs]).first)
        let node = AgentWorkflowNode(name: "Design test cases", agentInstanceID: instance.id)
        let definition = try await store.saveDefinition(.init(
            name: "TC5 \(scenario)",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let inspectCalls = LockIsolated(0)
        let injectUnavailable = LockIsolated(true)
        let submissions = LockIsolated(0)
        let delivery = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                let call = inspectCalls.withValue { v -> Int in
                    v += 1
                    return v
                }
                if injectUnavailable.value, call == 2 {
                    var transient = current
                    transient.readiness = .unavailable
                    transient.inputIssue = issue
                    return transient
                }
                return current
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let runner = AgentWorkflowRunner(
            store: store,
            transport: delivery.transport,
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await runner.shutdown() } }

        await runner.schedule(runID: run.id)
        try #require(await waitUntil { inspectCalls.value >= 2 })
        try #require(await waitUntil {
            let latest = try await store.snapshot().runs[0]
            return latest.invocations.first?.status == .pending && latest.instances.first?.readiness == .unavailable
        })
        let deferredRun = try await store.snapshot().runs[0]
        #expect(deferredRun.status == .running)
        #expect(deferredRun.invocations.first?.status == .pending)
        #expect(deferredRun.issue?.contains(issue) == true)
        #expect(submissions.value == 0)

        injectUnavailable.setValue(false)
        _ = try await store.reconcile([obs])
        await runner.schedule(runID: run.id)
        try #require(await waitUntil {
            try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance
        })
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(submissions.value == 1)
    }

    @Test("TC6: Pre-write .busy waits without pausing, delivers once when idle, and sustains busy without duplicate attempts")
    func preWriteBusyWaitsWithoutPausingAndDeliversOnceWhenIdle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-tc6-busy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let readyObs = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 202,
            processRuntimeID: "rt-202",
            workspacePane: workspace,
            paneID: "%51",
            conversationID: "conv-202",
            displayName: "Bugfix · codex",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        var busyObs = readyObs
        busyObs.readiness = .busy
        let instance = try #require(try await store.reconcile([readyObs]).first)
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: instance.id)
        let definition = try await store.saveDefinition(.init(
            name: "TC6 busy",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let inspectCalls = LockIsolated(0)
        let injectBusy = LockIsolated(true)
        let submissions = LockIsolated(0)
        let delivery = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                let call = inspectCalls.withValue { v -> Int in
                    v += 1
                    return v
                }
                if injectBusy.value, call >= 2 {
                    var busy = current
                    busy.readiness = .busy
                    return busy
                }
                return current
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let clock = TestClock()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: delivery.transport,
            clock: AnyClock(clock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await runner.shutdown() } }

        // First attempt hits pre-write .busy -> enters busy-wait without pausing.
        await runner.schedule(runID: run.id)
        try #require(await waitUntil { await runner.busyWaitRunIDs.contains(run.id) })
        let waitingRun = try await store.snapshot().runs[0]
        #expect(waitingRun.status == .running)
        #expect(waitingRun.invocations.first?.status == .pending)
        #expect(waitingRun.instances.first?.readiness == .busy)
        #expect(submissions.value == 0)

        // Sustained working: even past 60s and repeated busy reconciles/schedules, stays running with zero extra writes or loops.
        let callsAfterBusyWait = inspectCalls.value
        await clock.advance(by: .seconds(90))
        _ = try await store.reconcile([busyObs])
        await runner.schedule(runID: run.id)
        try await Task.sleep(for: .milliseconds(30))
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(inspectCalls.value == callsAfterBusyWait)
        #expect(submissions.value == 0)

        // Agent finishes working -> auto-delivers ONCE.
        injectBusy.setValue(false)
        _ = try await store.reconcile([readyObs])
        await runner.schedule(runID: run.id)
        try #require(await waitUntil {
            try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance
        })
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(submissions.value == 1)
    }

    @Test("TC7: Persistent pre-write return-value .unavailable keeps original 60s budget at 30s/59s, pauses at 60s, and requires Continue")
    func preWriteReturnValueUnavailableRespectsSingle60sBudgetAndRequiresContinue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-tc7-budget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let now = Date()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let obs = AgentWorkflowObservation(
            pluginID: CodexPluginCore.pluginID,
            processID: 203,
            processRuntimeID: "rt-203",
            workspacePane: workspace,
            paneID: "%52",
            conversationID: "conv-203",
            displayName: "Bugfix · codex",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let instance = try #require(try await store.reconcile([obs]).first)
        let node = AgentWorkflowNode(name: "Design test cases", agentInstanceID: instance.id)
        let definition = try await store.saveDefinition(.init(
            name: "TC7 budget",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let inspectCalls = LockIsolated(0)
        let injectUnavailable = LockIsolated(true)
        let submissions = LockIsolated(0)
        let delivery = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                let call = inspectCalls.withValue { v -> Int in
                    v += 1
                    return v
                }
                if injectUnavailable.value, call.isMultiple(of: 2) {
                    var redraw = current
                    redraw.readiness = .unavailable
                    redraw.inputIssue = "The Agent's input cursor is not visible."
                    return redraw
                }
                return current
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let clock = TestClock()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: delivery.transport,
            clock: AnyClock(clock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await runner.shutdown() } }

        // t = 0s: first pre-write return-value .unavailable arms original 60s timer.
        await runner.schedule(runID: run.id)
        try #require(await waitUntil {
            try await store.snapshot().runs[0].instances.first?.readiness == .unavailable
        })
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(submissions.value == 0)

        // t = 30s: retry fails again, must NOT reset original 60s deadline.
        await clock.advance(by: .seconds(30))
        _ = try await store.reconcile([obs])
        await runner.schedule(runID: run.id)
        try #require(await waitUntil {
            guard inspectCalls.value >= 4 else { return false }
            return try await store.snapshot().runs[0].instances.first?.readiness == .unavailable
        })
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(submissions.value == 0)

        // t = 59s: retry fails again, still inside original 60s budget.
        await clock.advance(by: .seconds(29))
        _ = try await store.reconcile([obs])
        await runner.schedule(runID: run.id)
        try #require(await waitUntil {
            guard inspectCalls.value >= 6 else { return false }
            return try await store.snapshot().runs[0].instances.first?.readiness == .unavailable
        })
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(submissions.value == 0)

        // t = 60s: original deadline expires -> pauses run with .pending invocation and zero submissions.
        await clock.advance(by: .seconds(1))
        try #require(await waitUntil { try await store.snapshot().runs[0].status == .paused })
        let paused = try await store.snapshot().runs[0]
        #expect(paused.status == .paused)
        #expect(paused.invocations.first?.status == .pending)
        #expect(paused.issue?.contains("did not recover in time") == true)
        #expect(submissions.value == 0)

        // Recovery without Continue stays paused.
        injectUnavailable.setValue(false)
        _ = try await store.reconcile([obs])
        await runner.schedule(runID: run.id)
        try await Task.sleep(for: .milliseconds(30))
        #expect(try await store.snapshot().runs[0].status == .paused)
        #expect(submissions.value == 0)

        // Explicit Continue resumes and submits ONCE.
        let latestPaused = try await store.snapshot().runs[0]
        _ = try await store.resume(runID: run.id, expectedRevision: latestPaused.revision, roundLimit: nil, now: Date())
        await runner.schedule(runID: run.id)
        try #require(await waitUntil { try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance })
        #expect(try await store.snapshot().runs[0].status == .running)
        #expect(submissions.value == 1)
    }

    @Test("TC7 (#1): Alternating pre-write and preflight .unavailable preserves original 60s budget while initial preflight .unavailable stays preserved")
    func tc7AlternatingPreWriteAndPreflightUnavailablePreservesOriginal60SecondBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-tc7-alt-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let roomID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let gate = AgentWorkflowInputGate()
        let now = Date()
        let obs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 8_803,
            processRuntimeID: "8803:1:0",
            workspacePane: .init(serverID: "tc7-alt", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%82",
            conversationID: "",
            displayName: "Codex QA",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let inst = try #require(try await store.reconcile([obs]).first)
        let node = AgentWorkflowNode(name: "QA", agentInstanceID: inst.id, input: .init(text: "Design tests"))
        let def = try await store.saveDefinition(
            .init(name: "TC7 Alternating", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Go")),
            expectedRevision: nil
        )
        let run = try await store.start(
            definitionID: def.id,
            expectedRevision: def.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: roomID
        )

        // Attempt 1: call 1 (preflight) = .ready, call 2 (pre-write) = .unavailable -> arms 60s timer.
        // Attempt 2 at t=30s: call 3 (preflight) = .unavailable -> MUST keep the original 60s timer!
        let inspectCalls = LockIsolated(0)
        let forceReady = LockIsolated(false)
        let submissions = LockIsolated(0)
        let delivery = AgentWorkflowTerminalTransport(
            store: store,
            gate: gate,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { current in
                let call = inspectCalls.withValue { v -> Int in
                    v += 1
                    return v
                }
                if !forceReady.value, call >= 2 {
                    var redraw = current
                    redraw.readiness = .unavailable
                    redraw.inputIssue = "The Agent's input cursor is not visible."
                    return redraw
                }
                return current
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    submissions.withValue { $0 += 1 }
                }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let clock = TestClock()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: delivery.transport,
            clock: AnyClock(clock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await runner.shutdown() } }

        // t = 0s: call 1 (.ready) + call 2 (.unavailable) arms the 60s timer.
        await runner.schedule(runID: run.id)
        try #require(await waitUntil {
            guard inspectCalls.value >= 2 else { return false }
            return try await store.snapshot().runs.first(where: { $0.id == run.id })?.instances.first?.readiness == .unavailable
        })
        #expect(try await store.snapshot().runs.first(where: { $0.id == run.id })?.status == .running)
        #expect(submissions.value == 0)

        // t = 30s: refresh reports .ready, Runner runs preflight call 3 -> .unavailable.
        // Must NOT cancel the original 60s timer.
        await clock.advance(by: .seconds(30))
        _ = try await store.reconcile([obs])
        await runner.schedule(runID: run.id)
        try #require(await waitUntil {
            guard inspectCalls.value >= 3 else { return false }
            return try await store.snapshot().runs.first(where: { $0.id == run.id })?.instances.first?.readiness == .unavailable
        })
        #expect(try await store.snapshot().runs.first(where: { $0.id == run.id })?.status == .running)
        #expect(submissions.value == 0)

        // t = 59s: still inside original 60s budget.
        await clock.advance(by: .seconds(29))
        #expect(try await store.snapshot().runs.first(where: { $0.id == run.id })?.status == .running)
        #expect(submissions.value == 0)

        // t = 60s: original 60s deadline expires and pauses the run with zero submissions.
        await clock.advance(by: .seconds(1))
        try #require(await waitUntil {
            try await store.snapshot().runs.first(where: { $0.id == run.id })?.status == .paused
        })
        let paused = try #require(try await store.snapshot().runs.first(where: { $0.id == run.id }))
        #expect(paused.invocations.first?.status == .pending)
        #expect(paused.issue?.contains("did not recover in time") == true)
        #expect(submissions.value == 0)

        // Recovery after deadline without Continue must remain paused with zero submissions.
        forceReady.setValue(true)
        _ = try await store.reconcile([obs])
        await runner.schedule(runID: run.id)
        try await Task.sleep(for: .milliseconds(30))
        #expect(try await store.snapshot().runs.first(where: { $0.id == run.id })?.status == .paused)
        #expect(submissions.value == 0)

        // Explicit Continue resumes and submits ONCE.
        let latestPaused = try #require(try await store.snapshot().runs.first(where: { $0.id == run.id }))
        _ = try await store.resume(runID: run.id, expectedRevision: latestPaused.revision, roundLimit: nil, now: Date())
        await runner.schedule(runID: run.id)
        try #require(await waitUntil {
            try await store.snapshot().runs.first(where: { $0.id == run.id })?.invocations.first?.status == .awaitingAcceptance
        })
        #expect(submissions.value == 1)

        // Preserved path: initial preflight .unavailable (no active deferred timer) keeps waiting past 60s.
        let preservedStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("preserved.json"), hostID: hostID)
        let preservedInst = try #require(try await preservedStore.reconcile([obs]).first)
        let preservedNode = AgentWorkflowNode(name: "QA", agentInstanceID: preservedInst.id, input: .init(text: "Wait"))
        let preservedDef = try await preservedStore.saveDefinition(
            .init(name: "Preserved Preflight Wait", hostID: hostID, nodes: [preservedNode], edges: [], entryNodeID: preservedNode.id, initialInput: .init(text: "Go")),
            expectedRevision: nil
        )
        let preservedRun = try await preservedStore.start(
            definitionID: preservedDef.id,
            expectedRevision: preservedDef.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: roomID
        )
        let preservedReady = LockIsolated(false)
        let preservedSubmissions = LockIsolated(0)
        let preservedDelivery = AgentWorkflowTerminalTransport(
            store: preservedStore,
            gate: AgentWorkflowInputGate(),
            temporaryDirectory: root.appendingPathComponent("preserved-input"),
            inspect: { current in
                var updated = current
                if !preservedReady.value {
                    updated.readiness = .unavailable
                    updated.inputIssue = "Waiting for pane startup."
                }
                return updated
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite { preservedSubmissions.withValue { $0 += 1 } }
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let preservedClock = TestClock()
        let preservedRunner = AgentWorkflowRunner(
            store: preservedStore,
            transport: preservedDelivery.transport,
            clock: AnyClock(preservedClock),
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await preservedRunner.shutdown() } }

        await preservedRunner.schedule(runID: preservedRun.id)
        try #require(await waitUntil {
            try await preservedStore.snapshot().runs.first?.instances.first?.readiness == .unavailable
        })
        await preservedClock.advance(by: .seconds(90))
        try await Task.sleep(for: .milliseconds(20))
        #expect(try await preservedStore.snapshot().runs.first?.status == .running)
        #expect(preservedSubmissions.value == 0)

        preservedReady.setValue(true)
        _ = try await preservedStore.reconcile([obs])
        await preservedRunner.schedule(runID: preservedRun.id)
        try #require(await waitUntil {
            try await preservedStore.snapshot().runs.first?.invocations.first?.status == .awaitingAcceptance
        })
        #expect(preservedSubmissions.value == 1)
    }
}
