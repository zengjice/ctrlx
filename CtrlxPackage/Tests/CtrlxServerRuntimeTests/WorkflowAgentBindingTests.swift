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
}
