import CtrlxCore
@testable import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import ConcurrencyExtras
import CryptoKit
import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxServerWorkflowsTestSupport
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentWorkflowRestartRecoveryTests {
    private let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
    private let testRoomID = UUID()

    private func makeObservation(
        pluginID: String = "codex",
        pid: Int32 = 301,
        runtimeID: String = "rt-301",
        paneID: String = "%1",
        paneUUID: UUID = UUID(),
        conversationID: String = UUID().uuidString,
        displayName: String = "Developer",
        workingDirectory: String = "/work",
        readiness: AgentWorkflowReadiness = .ready
    ) -> AgentWorkflowObservation {
        AgentWorkflowObservation(
            pluginID: pluginID,
            processID: pid,
            processRuntimeID: runtimeID,
            workspacePane: WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: paneUUID),
            paneID: paneID,
            conversationID: conversationID,
            displayName: displayName,
            workingDirectory: workingDirectory,
            capabilities: AgentWorkflowCapabilities(maximumInputBytes: 100_000),
            readiness: readiness
        )
    }

    private func writeCodexTranscript(
        at url: URL,
        conversationID: String,
        turns: [(id: String, prompt: String, answer: String?, aborted: Bool)]
    ) throws {
        var rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": conversationID]],
        ]
        for (index, turn) in turns.enumerated() {
            let ts = baseNow.addingTimeInterval(Double(index * 10 + 1)).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            rows.append(["type": "event_msg", "timestamp": ts, "payload": ["type": "task_started", "turn_id": turn.id]])
            rows.append(["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": turn.prompt]]]])
            if turn.aborted {
                rows.append(["type": "event_msg", "payload": ["type": "turn_aborted", "turn_id": turn.id]])
            } else if let answer = turn.answer {
                rows.append(["type": "event_msg", "payload": ["type": "task_complete", "turn_id": turn.id, "last_agent_message": answer]])
            }
        }
        let data = try rows.reduce(into: Data()) { acc, row in
            try acc.append(JSONSerialization.data(withJSONObject: row))
            acc.append(10)
        }
        try data.write(to: url, options: .atomic)
    }

    private func writeAGYTranscript(
        root: URL,
        conversationID: String,
        turns: [(prompt: String, answer: String?)],
        status: String = "CASCADE_RUN_STATUS_IDLE",
        notFullyIdle: Int = 0
    ) throws -> URL {
        let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let transcript = logs.appendingPathComponent("transcript.jsonl")
        let dbDir = root.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let dbURL = root.appendingPathComponent("conversation_summaries.db")
        var rows: [[String: Any]] = []
        var step = 0
        for turn in turns {
            rows.append([
                "step_index": step,
                "type": "USER_INPUT",
                "source": "USER_EXPLICIT",
                "content": "<USER_REQUEST>\n\(turn.prompt)\n</USER_REQUEST>",
            ])
            step += 1
            if let answer = turn.answer {
                rows.append([
                    "step_index": step,
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "content": answer,
                    "tool_calls": [],
                ])
                step += 1
            }
        }
        let data = try rows.reduce(into: Data()) { acc, row in
            try acc.append(JSONSerialization.data(withJSONObject: row))
            acc.append(10)
        }
        try data.write(to: transcript, options: .atomic)
        if FileManager.default.fileExists(atPath: dbURL.path) {
            try FileManager.default.removeItem(at: dbURL)
        }
        var db: OpaquePointer?
        try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(
            db,
            "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','\(status)',\(notFullyIdle),\(rows.count),'r\(rows.count)');",
            nil, nil, nil
        ) == SQLITE_OK)
        return transcript
    }

    private func makePlugin(_ pluginID: String) -> any AgentWorkflowProviding {
        switch pluginID {
        case "codex": CodexPluginCore()
        case "claude-code": ClaudeCodePluginCore()
        default: AntigravityPluginCore(sidecar: EchoPluginCore())
        }
    }

    // MARK: - AC1: Active Run Automatic Recovery

    @Test("AC1 + D2: Accepted single-turn live work re-attaches passive monitoring without resending, then settles when transcript finishes")
    func ac1SingleTurnAcceptedLiveTurnReattachesWithoutResend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac1-live-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obsA = makeObservation(pid: 301, runtimeID: "rt-301", paneID: "%1", displayName: "Dev", readiness: .ready)
        let obsB = makeObservation(pid: 302, runtimeID: "rt-302", paneID: "%2", displayName: "Reviewer", readiness: .ready)

        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let instances = try await store.reconcile([obsA, obsB])
        let step1 = AgentWorkflowNode(name: "Implement", agentInstanceID: instances[0].id)
        let step2 = AgentWorkflowNode(name: "Review", agentInstanceID: instances[1].id)
        let def = try await store.saveDefinition(.init(
            name: "SingleTurn",
            hostID: hostID,
            nodes: [step1, step2],
            edges: [.init(source: step1.id, target: step2.id)],
            entryNodeID: step1.id,
            initialInput: .init(text: "Build feature")
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let accepted = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step1.id, now: baseNow)
            try execution.beginWriting(invocationID: call.id, instance: instances[0], now: baseNow)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: instances[0], nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let call = try #require(accepted.invocations.first)
        let prompt = call.submissionText(pluginID: "codex")
        try writeCodexTranscript(at: transcript, conversationID: instances[0].conversationID, turns: [
            (id: "turn-1", prompt: prompt, answer: nil, aborted: false),
        ])

        // Simulate Host restart
        let notifications = LockIsolated(0)
        let restartedStore = AgentWorkflowStore(
            fileURL: ledgerURL,
            hostID: hostID,
            onNotificationPending: { notifications.withValue { $0 += 1 } }
        )
        let restored = try #require(try await restartedStore.snapshot().runs.first)
        #expect(restored.status == .paused)
        #expect(restored.restartRecoveryPending == true)
        #expect(restored.automaticRetrySuppressed == nil)
        #expect(restored.invocations[0].status == .uncertain)
        #expect(notifications.value == 0)

        let recovery = AgentWorkflowResultRecovery(
            store: restartedStore,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let scheduled = LockIsolated<[UUID]>([])
        let reminders = LockIsolated(0)
        let runner = AgentWorkflowRunner(
            store: restartedStore,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            now: { self.baseNow },
            onFailure: { Issue.record("\($0)") }
        )
        let monitor = AgentWorkflowCompletionMonitor(
            store: restartedStore,
            runner: runner,
            inspect: { $0 },
            onFailure: { Issue.record("\($0)") }
        )
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obsA, obsB] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            resumeStep: { _, _ in reminders.withValue { $0 += 1 } },
            resumeMonitoring: { run in try await monitor.resume(run, provider: { self.makePlugin($0) }) },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { self.baseNow }
        )

        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            try await service.checkActiveRuns()
        }
        let recovered = try #require(try await restartedStore.snapshot().runs.first)
        #expect(recovered.status == .running)
        #expect(recovered.restartRecoveryPending == nil)
        #expect(recovered.invocations.count == 1)
        #expect(recovered.invocations[0].status == .running)
        #expect(reminders.value == 0)
        #expect(scheduled.value == [run.id])
        #expect(notifications.value == 0)
        #expect(await monitor.activeCount == 1)

        // Transcript appends task_complete on the same inode after restart, followed by matching Stop hook -> re-attached monitor settles Step 1!
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        let doneLine = try JSONSerialization.data(withJSONObject: [
            "type": "event_msg",
            "payload": ["type": "task_complete", "turn_id": "turn-1", "last_agent_message": "Implemented cleanly"],
        ]) + Data([10])
        try handle.write(contentsOf: doneLine)
        try handle.close()
        await monitor.verify(.init(
            runID: run.id,
            invocation: recovered.invocations[0],
            instance: instances[0],
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "Implemented cleanly")
        ), provider: makePlugin("codex"))
        for _ in 0..<200 {
            if try await restartedStore.snapshot().runs[0].invocations[0].status == .succeeded {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let settled = try #require(try await restartedStore.snapshot().runs.first)
        #expect(settled.invocations[0].status == .succeeded)
        #expect(settled.invocations[0].result?.text == "Implemented cleanly")
        await monitor.shutdown()
        await runner.shutdown()
    }

    @Test("AC1: Settled native result during restart completes step and schedules downstream automatically")
    func ac1SettledResultDuringRestartAdvancesDownstream() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac1-settled-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obsA = makeObservation(pid: 311, runtimeID: "rt-311", paneID: "%1", displayName: "Dev")
        let obsB = makeObservation(pid: 312, runtimeID: "rt-312", paneID: "%2", displayName: "Reviewer")

        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let instances = try await store.reconcile([obsA, obsB])
        let step1 = AgentWorkflowNode(name: "Implement", agentInstanceID: instances[0].id)
        let step2 = AgentWorkflowNode(name: "Review", agentInstanceID: instances[1].id)
        let def = try await store.saveDefinition(.init(
            name: "Settled",
            hostID: hostID,
            nodes: [step1, step2],
            edges: [.init(source: step1.id, target: step2.id)],
            entryNodeID: step1.id,
            initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let accepted = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step1.id, now: baseNow)
            try execution.beginWriting(invocationID: call.id, instance: instances[0], now: baseNow)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: instances[0], nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let prompt = accepted.invocations[0].submissionText(pluginID: "codex")
        try writeCodexTranscript(at: transcript, conversationID: instances[0].conversationID, turns: [
            (id: "turn-1", prompt: prompt, answer: "Finished while Host was down", aborted: false),
        ])

        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let recovery = AgentWorkflowResultRecovery(
            store: restartedStore,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obsA, obsB] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { self.baseNow }
        )

        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            try await service.checkActiveRuns()
        }
        let recovered = try #require(try await restartedStore.snapshot().runs.first)
        #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
        #expect(recovered.invocations[0].status == .succeeded)
        #expect(recovered.invocations[0].result?.text == "Finished while Host was down")
        #expect(try AgentWorkflowExecution(validating: recovered).readyNodeIDs == [step2.id])
        #expect(scheduled.value == [run.id])
    }

    @Test("AC1 + D2: Explicit multi-turn step recovers to running without sending resumeStep reminder or handing off")
    func ac1ExplicitMultiTurnRestoresWithoutReminderOrPrematureHandoff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac1-explicit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obsA = makeObservation(pid: 321, runtimeID: "rt-321", paneID: "%1", displayName: "Designer")
        let obsB = makeObservation(pid: 322, runtimeID: "rt-322", paneID: "%2", displayName: "Reviewer")

        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let instances = try await store.reconcile([obsA, obsB])
        let step1 = AgentWorkflowNode(name: "Design", agentInstanceID: instances[0].id, completion: .explicit)
        let step2 = AgentWorkflowNode(name: "Review", agentInstanceID: instances[1].id)
        let def = try await store.saveDefinition(.init(
            name: "Explicit",
            hostID: hostID,
            nodes: [step1, step2],
            edges: [.init(source: step1.id, target: step2.id)],
            entryNodeID: step1.id,
            initialInput: .init(text: "Design feature")
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let accepted = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step1.id, now: baseNow)
            try execution.beginWriting(invocationID: call.id, instance: instances[0], now: baseNow)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: instances[0], nativeTurnID: "turn-1", transcriptPath: transcript.path)
            try execution.stopStepTurn(invocationID: call.id, turnID: "turn-1")
        }
        let prompt = accepted.invocations[0].submissionText(pluginID: "codex")
        try writeCodexTranscript(at: transcript, conversationID: instances[0].conversationID, turns: [
            (id: "turn-1", prompt: prompt, answer: "Draft proposal awaiting questions", aborted: false),
        ])

        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let recovery = AgentWorkflowResultRecovery(
            store: restartedStore,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let reminders = LockIsolated(0)
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obsA, obsB] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            resumeStep: { _, _ in reminders.withValue { $0 += 1 } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { self.baseNow }
        )

        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            try await service.checkActiveRuns()
        }
        let recovered = try #require(try await restartedStore.snapshot().runs.first)
        #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
        #expect(recovered.invocations[0].status == .running)
        #expect(recovered.invocations[0].stepTurn?.completionRequested == false)
        #expect(recovered.invocations[0].result == nil)
        #expect(reminders.value == 0)
        #expect(scheduled.value == [run.id])
    }

    @Test("AC1: Active Antigravity background work re-attaches passively across restart")
    func ac1BackgroundWorkActiveReattachesPassively() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac1-bg-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let convID = UUID().uuidString.lowercased()
        let obs = makeObservation(pluginID: "antigravity", pid: 331, runtimeID: "rt-331", paneID: "%1", conversationID: convID, displayName: "AGY")

        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let dev = try await store.reconcile([obs])[0]
        let step1 = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store.saveDefinition(.init(
            name: "Background",
            hostID: hostID,
            nodes: [step1],
            edges: [],
            entryNodeID: step1.id,
            initialInput: .init(text: "Run background job")
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let logsDir = root.appendingPathComponent("brain/\(convID)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl")
        let accepted = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step1.id, now: baseNow)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0", transcriptPath: transcriptURL.path)
        }
        let call = try #require(accepted.invocations.first)
        let prompt = call.submissionText(pluginID: "antigravity")
        _ = try writeAGYTranscript(
            root: root,
            conversationID: convID,
            turns: [(prompt: prompt, answer: "Still running in background")],
            status: "CASCADE_RUN_STATUS_RUNNING",
            notFullyIdle: 1
        )
        let pendingStop = PluginWorkflowEvent(
            kind: .stopCandidate,
            nativeTurnID: "step-0",
            transcriptPath: transcriptURL.path,
            text: "Still running in background",
            hasPendingWork: true
        )
        _ = try await store.recordCompletionEvidence(.init(runID: run.id, invocation: call, instance: dev, candidate: pendingStop))

        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let recovery = AgentWorkflowResultRecovery(
            store: restartedStore,
            inspect: { $0 },
            activeSessionCommitGuard: { _ in { true } },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obs] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { self.baseNow }
        )

        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            try await service.checkActiveRuns()
        }
        let recovered = try #require(try await restartedStore.snapshot().runs.first)
        #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
        #expect(recovered.invocations[0].status == .running)
        #expect(scheduled.value == [run.id])
    }

    @Test("AC1: Between steps, content node, finishing, loop exit, auto-create, and back-to-back double restart all recover cleanly", arguments: ["between-steps", "content-node", "finishing", "loop-exit", "auto-create", "double-restart"])
    func ac1LifecycleBoundariesAndDoubleRestartRecover(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac1-\(scenario)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obsA = makeObservation(pid: 341, runtimeID: "rt-341", paneID: "%1", displayName: "Dev")
        let obsB = makeObservation(pid: 342, runtimeID: "rt-342", paneID: "%2", displayName: "Rev")
        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let instances = try await store.reconcile([obsA, obsB])
        let creationID = UUID()
        let autoRoleID = UUID()

        let run: AgentWorkflowRun
        switch scenario {
        case "content-node":
            let content = AgentWorkflowNode(name: "Brief", content: .init(text: "Static brief"))
            let agent = AgentWorkflowNode(name: "Work", agentInstanceID: instances[0].id)
            let def = try await store.saveDefinition(.init(
                name: "ContentFlow", hostID: hostID, nodes: [content, agent],
                edges: [.init(source: content.id, target: agent.id)], entryNodeID: content.id,
                initialInput: .init(text: "Go")
            ), expectedRevision: nil)
            let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: testRoomID)
            run = try await store.update(runID: started.id) { execution in
                _ = try execution.prepareInvocation(nodeID: content.id, now: baseNow)
            }
        case "finishing":
            let step1 = AgentWorkflowNode(name: "Work", agentInstanceID: instances[0].id, allowsFinish: true)
            let step2 = AgentWorkflowNode(name: "Review", agentInstanceID: instances[1].id)
            let def = try await store.saveDefinition(.init(
                name: "FinishFlow", hostID: hostID, nodes: [step1, step2],
                edges: [.init(source: step1.id, target: step2.id)], entryNodeID: step1.id,
                initialInput: .init(text: "Go")
            ), expectedRevision: nil)
            let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: testRoomID)
            run = try await store.update(runID: started.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step1.id, now: baseNow)
                try execution.beginWriting(invocationID: call.id, instance: instances[0], now: baseNow)
                try execution.didWrite(invocationID: call.id)
                try execution.accept(invocationID: call.id, instance: instances[0], nativeTurnID: "turn-fin", transcriptPath: transcript.path)
                try execution.requestFinish(invocationID: call.id, instance: instances[0], reason: "All done", now: baseNow)
            }
            try writeCodexTranscript(at: transcript, conversationID: instances[0].conversationID, turns: [
                (id: "turn-fin", prompt: run.invocations[0].submissionText(pluginID: "codex"), answer: nil, aborted: false),
            ])
        case "loop-exit":
            let dev = AgentWorkflowNode(name: "Dev", agentInstanceID: instances[0].id)
            let rev = AgentWorkflowNode(name: "Rev", agentInstanceID: instances[1].id)
            let commit = AgentWorkflowNode(name: "Commit", agentInstanceID: instances[0].id)
            let def = try await store.saveDefinition(.init(
                name: "LoopFlow", hostID: hostID, nodes: [dev, rev, commit],
                edges: [.init(source: dev.id, target: rev.id), .init(source: rev.id, target: commit.id)],
                entryNodeID: dev.id, initialInput: .init(text: "Iterate"),
                loop: .init(finalNodeID: rev.id, maximumRounds: 3, entryNodeID: dev.id, exitNodeID: commit.id)
            ), expectedRevision: nil)
            let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: testRoomID)
            run = try await store.update(runID: started.id) { execution in
                let c1 = try execution.prepareInvocation(nodeID: dev.id, now: baseNow)
                try execution.beginWriting(invocationID: c1.id, instance: instances[0], now: baseNow)
                try execution.accept(invocationID: c1.id, instance: instances[0], nativeTurnID: "t1", transcriptPath: transcript.path)
                _ = try execution.succeed(.init(invocationID: c1.id, nativeTurnID: "t1", text: "Patch", completedAt: baseNow), instance: instances[0], now: baseNow)
                let c2 = try execution.prepareInvocation(nodeID: rev.id, now: baseNow)
                try execution.beginWriting(invocationID: c2.id, instance: instances[1], now: baseNow)
                try execution.accept(invocationID: c2.id, instance: instances[1], nativeTurnID: "t2", transcriptPath: transcript.path)
                try execution.requestFinish(invocationID: c2.id, instance: instances[1], reason: "LGTM", now: baseNow, exitsLoop: true)
                _ = try execution.succeed(.init(invocationID: c2.id, nativeTurnID: "t2", text: "Approved", completedAt: baseNow), instance: instances[1], now: baseNow)
            }
        case "auto-create":
            let role = AgentWorkflowParticipant(agentInstanceID: autoRoleID, name: "Auto Dev")
            let step = AgentWorkflowNode(name: "Auto", agentInstanceID: autoRoleID)
            var draft = AgentWorkflowDefinition(
                name: "AutoFlow", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Build")
            )
            draft.participants = [role]
            draft.agentLaunchSpecs = [autoRoleID: .init(pluginID: "codex", workingDirectory: "/work")]
            let def = try await store.saveDefinition(draft, expectedRevision: nil)
            let started = try await store.start(
                definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
                now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600),
                roleLaunchSpecs: def.agentLaunchSpecs,
                startRoomID: testRoomID
            )
            run = try await store.update(runID: started.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: autoRoleID, creationID: creationID, pluginID: "codex", workingDirectory: "/work", now: baseNow)
            }
        default: // "between-steps" or "double-restart"
            let step1 = AgentWorkflowNode(name: "Step1", agentInstanceID: instances[0].id)
            let step2 = AgentWorkflowNode(name: "Step2", agentInstanceID: instances[1].id)
            let def = try await store.saveDefinition(.init(
                name: "Between", hostID: hostID, nodes: [step1, step2],
                edges: [.init(source: step1.id, target: step2.id)], entryNodeID: step1.id,
                initialInput: .init(text: "Go")
            ), expectedRevision: nil)
            let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: testRoomID)
            run = try await store.update(runID: started.id) { execution in
                let c1 = try execution.prepareInvocation(nodeID: step1.id, now: baseNow)
                try execution.beginWriting(invocationID: c1.id, instance: instances[0], now: baseNow)
                try execution.accept(invocationID: c1.id, instance: instances[0], nativeTurnID: "t1", transcriptPath: transcript.path)
                _ = try execution.succeed(.init(invocationID: c1.id, nativeTurnID: "t1", text: "Done 1", completedAt: baseNow), instance: instances[0], now: baseNow)
            }
        }

        // First restart
        let restart1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let afterRestart1 = try #require(try await restart1.snapshot().runs.first { $0.id == run.id })
        #expect(afterRestart1.status == .paused && afterRestart1.restartRecoveryPending == true)

        // Double restart before checkActiveRuns runs
        let activeStore: AgentWorkflowStore
        if scenario == "double-restart" {
            activeStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let afterRestart2 = try #require(try await activeStore.snapshot().runs.first { $0.id == run.id })
            #expect(afterRestart2.status == .paused && afterRestart2.restartRecoveryPending == true)
        } else {
            activeStore = restart1
        }

        let recovery = AgentWorkflowResultRecovery(
            store: activeStore,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(
            store: activeStore,
            scan: { _ in [obsA, obsB] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { self.baseNow }
        )
        try await service.checkActiveRuns()
        let recovered = try #require(try await activeStore.snapshot().runs.first { $0.id == run.id })
        #expect(recovered.restartRecoveryPending == nil)
        #expect(scheduled.value == [run.id])
        if scenario == "finishing" {
            #expect(recovered.status == .finishing)
            #expect(recovered.finishRequest != nil)
        } else {
            #expect(recovered.status == .running)
        }
        if scenario == "loop-exit" {
            #expect(recovered.hasExitedLoop)
            #expect(recovered.loopExitRequest != nil)
        }
        if scenario == "auto-create" {
            #expect(recovered.provisionedRoles?[autoRoleID]?.creationID == creationID)
        }
    }

    // MARK: - D1: Startup Readiness Gate, Grace Timeout on Catalog Failure & Operator Priority

    @Test("D1: Readiness gate defers recovery until markHostStartupReady; catalog scan failure expires after 60s grace; operator Pause wins")
    func d1StartupReadinessGateGraceExpiryAndOperatorPriority() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-d1-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let obs1 = makeObservation(pid: 351, runtimeID: "rt-351", paneID: "%1", displayName: "Dev 1")
        let obs2 = makeObservation(pid: 352, runtimeID: "rt-352", paneID: "%2", displayName: "Dev 2")
        let clock = LockIsolated(baseNow)

        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let devs = try await store.reconcile([obs1, obs2])
        let step1 = AgentWorkflowNode(name: "Work 1", agentInstanceID: devs[0].id)
        let def1 = try await store.saveDefinition(.init(
            name: "BootGate 1", hostID: hostID, nodes: [step1], edges: [], entryNodeID: step1.id, initialInput: .init(text: "Task 1")
        ), expectedRevision: nil)
        let step2 = AgentWorkflowNode(name: "Work 2", agentInstanceID: devs[1].id)
        let def2 = try await store.saveDefinition(.init(
            name: "BootGate 2", hostID: hostID, nodes: [step2], edges: [], entryNodeID: step2.id, initialInput: .init(text: "Task 2")
        ), expectedRevision: nil)
        let run1 = try await store.start(definitionID: def1.id, expectedRevision: def1.revision, requestID: UUID(), now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600), startRoomID: testRoomID)
        let run2 = try await store.start(definitionID: def2.id, expectedRevision: def2.revision, requestID: UUID(), now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600), startRoomID: testRoomID)

        let notifications = LockIsolated(0)
        let restartedStore = AgentWorkflowStore(
            fileURL: ledgerURL,
            hostID: hostID,
            onNotificationPending: { notifications.withValue { $0 += 1 } }
        )
        let failScan = LockIsolated(true)
        let scanCalls = LockIsolated(0)
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in
                scanCalls.withValue { $0 += 1 }
                if failScan.value { throw AgentWorkflowError("tmux not ready") }
                return [obs1, obs2]
            },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            now: { clock.value },
            deferRestartRecoveryUntilReady: true,
            startupGraceWindow: 60
        )

        // Before markHostStartupReady: checkActiveRuns must not scan, recover, or start grace timer
        try await service.checkActiveRuns()
        #expect(scanCalls.value == 0)
        #expect(scheduled.value.isEmpty)
        #expect(try await restartedStore.snapshot().runs.allSatisfy { $0.restartRecoveryPending == true })

        // Operator pauses run2 while still recovering -> operator Pause must win immediately!
        let snapBeforePause = try #require(try await restartedStore.snapshot().runs.first { $0.id == run2.id })
        let pausedByOp = try await service.pause(runID: run2.id, expectedRevision: snapBeforePause.revision)
        #expect(pausedByOp.status == .paused && pausedByOp.restartRecoveryPending == nil && pausedByOp.automaticRetrySuppressed == true)

        // Mark startup ready while catalog scan keeps failing -> starts 60s grace clock
        await service.markHostStartupReady()
        #expect(scanCalls.value == 1)
        let stillRecovering = try #require(try await restartedStore.snapshot().runs.first { $0.id == run1.id })
        #expect(stillRecovering.status == .paused && stillRecovering.restartRecoveryPending == true)
        #expect(notifications.value == 0)

        // Past 60s startup grace while catalog still fails -> fails closed & emits attention notification!
        clock.withValue { $0 = $0.addingTimeInterval(61) }
        await #expect(throws: AgentWorkflowError.self) {
            try await service.checkActiveRuns()
        }
        let timedOut = try #require(try await restartedStore.snapshot().runs.first { $0.id == run1.id })
        #expect(timedOut.status == .paused && timedOut.restartRecoveryPending == nil)
        #expect(timedOut.issue?.contains("Agent discovery failed") == true)
        #expect(notifications.value >= 1)
        #expect(scheduled.value.isEmpty)
    }

    // MARK: - AC2: Preserved Pauses, Cross-Restart Retry Claims, Pending Retry Restart & Rating Skip

    @Test("AC2: Existing paused reasons (manual, approval, permanent, Fork guard) stay untouched across restart")
    func ac2PreservesExistingPauseReasonsAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac2-preserve-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let obsA = makeObservation(pid: 361, runtimeID: "rt-361", paneID: "%1", displayName: "Dev A")
        let obsB = makeObservation(pid: 362, runtimeID: "rt-362", paneID: "%2", displayName: "Dev B")
        let obsC = makeObservation(pid: 363, runtimeID: "rt-363", paneID: "%3", displayName: "Dev C")
        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: AgentWorkflowInputGate())
        let devs = try await store.reconcile([obsA, obsB, obsC])

        // Run A: Manual pause
        let stepA = AgentWorkflowNode(name: "Work A", agentInstanceID: devs[0].id)
        let defA = try await store.saveDefinition(.init(
            name: "Preserve A", hostID: hostID, nodes: [stepA], edges: [], entryNodeID: stepA.id, initialInput: .init(text: "Task A")
        ), expectedRevision: nil)
        let runA = try await store.start(definitionID: defA.id, expectedRevision: defA.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: testRoomID)
        _ = try await store.update(runID: runA.id) { $0.pause(reason: "Paused by operator.", operatorInitiated: true) }

        // Run B: Permanent failure
        let stepB = AgentWorkflowNode(name: "Work B", agentInstanceID: devs[1].id)
        let defB = try await store.saveDefinition(.init(
            name: "Preserve B", hostID: hostID, nodes: [stepB], edges: [], entryNodeID: stepB.id, initialInput: .init(text: "Task B")
        ), expectedRevision: nil)
        let runB = try await store.start(definitionID: defB.id, expectedRevision: defB.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: testRoomID)
        _ = try await store.update(runID: runB.id) { execution in
            let call = try execution.prepareInvocation(nodeID: stepB.id, now: baseNow)
            try execution.beginWriting(invocationID: call.id, instance: devs[1], now: baseNow)
            try execution.accept(invocationID: call.id, instance: devs[1], nativeTurnID: "t-perm")
            try execution.fail(invocationID: call.id, instance: devs[1], nativeTurnID: "t-perm", reason: "HTTP 429: insufficient_quota")
        }

        // Run C: Waiting for human approval
        let prepNode = AgentWorkflowNode(name: "Proposal", content: .init(text: "Release notes"))
        let gateNode = AgentWorkflowNode(name: "Approve", approval: "Approve publish")
        var actionNode = AgentWorkflowNode(name: "Publish", agentInstanceID: devs[2].id, input: .init(text: "Execute publish"))
        actionNode.approvalID = gateNode.id
        let approvalDef = try await store.saveDefinition(.init(
            name: "ApprovalFlow", hostID: hostID, nodes: [prepNode, gateNode, actionNode],
            edges: [.init(source: prepNode.id, target: gateNode.id), .init(source: gateNode.id, target: actionNode.id)],
            entryNodeID: prepNode.id, initialInput: .init(text: "Publish")
        ), expectedRevision: nil)
        let runC = try await store.start(definitionID: approvalDef.id, expectedRevision: approvalDef.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: testRoomID)
        _ = try await store.update(runID: runC.id) { execution in
            _ = try execution.prepareInvocation(nodeID: prepNode.id, now: baseNow)
            _ = try execution.prepareInvocation(nodeID: gateNode.id, now: baseNow)
        }

        let clock = LockIsolated(baseNow)
        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: AgentWorkflowInputGate())
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obsA, obsB, obsC] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            now: { clock.value }
        )

        try await service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(120) }
        try await service.checkActiveRuns()

        let runs = try await restartedStore.snapshot().runs
        let afterA = try #require(runs.first { $0.id == runA.id })
        let afterB = try #require(runs.first { $0.id == runB.id })
        let afterC = try #require(runs.first { $0.id == runC.id })
        #expect(afterA.status == .paused && afterA.issue == "Paused by operator." && afterA.automaticRetrySuppressed == true && afterA.restartRecoveryPending == nil)
        #expect(afterB.status == .paused && afterB.issue == "HTTP 429: insufficient_quota" && afterB.restartRecoveryPending == nil)
        #expect(afterC.status == .paused && afterC.pendingApproval != nil && afterC.issue == "Waiting for human approval: Approve" && afterC.restartRecoveryPending == nil)
        #expect(scheduled.value.isEmpty)
    }

    @Test("AC2 + D3: Transient failure reconstructs input claim across restart and blocks when manual turn occurred", arguments: [false, true])
    func ac2TransientRetryClaimReconstructionAndManualContinuation(hadManualTurn: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac2-retry-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obs = makeObservation(pid: 371, runtimeID: "rt-371", paneID: "%1", displayName: "Dev")
        let clock = LockIsolated(baseNow)

        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: AgentWorkflowInputGate())
        let dev = try await store.reconcile([obs])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store.saveDefinition(.init(
            name: "RetryFlow", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600), startRoomID: testRoomID)
        let failed = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "turn-fail", transcriptPath: transcript.path)
            try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: "turn-fail", reason: "Connection failed")
        }
        let prompt = failed.invocations[0].submissionText(pluginID: "codex")
        var turns: [(id: String, prompt: String, answer: String?, aborted: Bool)] = [
            (id: "turn-fail", prompt: prompt, answer: nil, aborted: true),
        ]
        if hadManualTurn {
            turns.append((id: "turn-human", prompt: "Human took over manually", answer: "Sure", aborted: false))
        }
        try writeCodexTranscript(at: transcript, conversationID: dev.conversationID, turns: turns)

        // Restart Host with fresh InputGate (in-memory claims wiped)
        let restartedGate = AgentWorkflowInputGate()
        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: restartedGate)
        let recovery = AgentWorkflowResultRecovery(
            store: restartedStore,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obs] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        // First poll arms backoff wait
        try await service.checkActiveRuns()
        #expect(try await restartedStore.snapshot().runs[0].issue == "Connection failed")
        // Second poll after 10s backoff
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service.checkActiveRuns()
        let after = try #require(try await restartedStore.snapshot().runs.first)
        if hadManualTurn {
            #expect(after.status == .paused && after.automaticRetrySuppressed == true)
            #expect(scheduled.value.isEmpty)
        } else {
            #expect(after.status == .running && after.pendingAutomaticRetrySources?[step.id] == failed.invocations[0].id)
            #expect(scheduled.value == [run.id])
        }
    }

    @Test("AC2 + D3: Pending automatic retry invocation survives a second Host restart and reconstructs Runner write authority", arguments: [false, true])
    func ac2PendingAutomaticRetrySurvivesRestartAndReconstructsAuthority(hadManualTurn: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac2-pending-retry-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obs = makeObservation(pid: 381, runtimeID: "rt-381", paneID: "%1", displayName: "Dev")
        let clock = LockIsolated(baseNow)

        let gate1 = AgentWorkflowInputGate()
        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate1)
        let dev = try await store1.reconcile([obs])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store1.saveDefinition(.init(
            name: "PendingRetry", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store1.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600), startRoomID: testRoomID)
        let failed = try await store1.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "turn-fail", transcriptPath: transcript.path)
            try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: "turn-fail", reason: "Connection failed")
        }
        let prompt = failed.invocations[0].submissionText(pluginID: "codex")
        try writeCodexTranscript(at: transcript, conversationID: dev.conversationID, turns: [
            (id: "turn-fail", prompt: prompt, answer: nil, aborted: true),
        ])

        // Automatic retry resumes and prepares the `.pending` retry invocation (zero writes yet!)
        let service1 = AgentWorkflowService(store: store1, scan: { _ in [obs] }, schedule: { _ in }, now: { clock.value })
        try await service1.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service1.checkActiveRuns()
        let pendingRetryRun = try await store1.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
        }
        #expect(pendingRetryRun.status == .running)
        #expect(pendingRetryRun.invocations.last?.status == .pending)
        #expect(pendingRetryRun.pendingAutomaticRetrySources?[step.id] == failed.invocations[0].id)

        if hadManualTurn {
            try writeCodexTranscript(at: transcript, conversationID: dev.conversationID, turns: [
                (id: "turn-fail", prompt: prompt, answer: nil, aborted: true),
                (id: "turn-human", prompt: "Human intervened", answer: "Ok", aborted: false),
            ])
        }

        // Host restarts while the retry invocation is still `.pending`!
        let gate2 = AgentWorkflowInputGate()
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate2)
        let recovery = AgentWorkflowResultRecovery(
            store: store2,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let writes = LockIsolated(0)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store2,
                gate: gate2,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { $0 },
                submit: { _, _, _, validate, _ in
                    try validate { writes.withValue { $0 += 1 } }
                },
                onFailure: { Issue.record("\($0)") }
            ).transport
        }
        let runner = AgentWorkflowRunner(store: store2, transport: transport, now: { clock.value }, onFailure: { Issue.record("\($0)") })
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obs] },
            schedule: { id in await runner.schedule(runID: id) },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        try await service2.checkActiveRuns()
        if hadManualTurn {
            let blocked = try #require(try await store2.snapshot().runs.first)
            #expect(blocked.status == .paused && blocked.restartRecoveryPending == nil && blocked.automaticRetrySuppressed == true)
            #expect(writes.value == 0)
        } else {
            for _ in 0..<200 {
                if try await store2.snapshot().runs.first?.invocations.last?.status == .awaitingAcceptance { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(writes.value == 1)
            let delivered = try #require(try await store2.snapshot().runs.first)
            #expect(delivered.status == .running && delivered.invocations.last?.status == .awaitingAcceptance && delivered.pendingAutomaticRetrySources == nil)
        }
        await runner.shutdown()
    }

    @Test("AC2 + Supplemental Ruling #2: Rating skip persists write-ahead .attempted across restart; legacy nil and post-attempt refuse second '0'", arguments: ["new-notAttempted", "after-attempted-restart", "legacy-nil"])
    func ac2AntigravityRatingSkipWriteAheadAndLegacySafety(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac2-skip-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let convID = UUID().uuidString.lowercased()
        let obs = makeObservation(pluginID: "antigravity", pid: 391, runtimeID: "rt-391", paneID: "%1", conversationID: convID, displayName: "AGY", readiness: .unavailable)
        let clock = LockIsolated(baseNow)

        let gate1 = AgentWorkflowInputGate()
        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate1)
        var readyObs = obs
        readyObs.readiness = .ready
        let dev = try await store1.reconcile([readyObs])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store1.saveDefinition(.init(
            name: "RatingSkip", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store1.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600), startRoomID: testRoomID)
        let failed = try await store1.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0")
            try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: "step-0", reason: "Connection failed")
        }
        let callID = try #require(failed.invocations.first?.id)
        #expect(failed.invocations[0].retryFeedbackSkipState == .notAttempted)

        if mode == "after-attempted-restart" {
            _ = try await store1.reconcile([obs])
            let current = try await store1.snapshot().runs[0]
            let candidate = try #require(AgentWorkflowRetryPolicy.candidate(in: current))
            // Authorize once (simulating write-ahead before crash / lost ack)
            _ = try await store1.authorizeFeedbackSkip(runID: run.id, invocationID: callID, candidate: candidate, configuration: .init(), now: clock.value)
            #expect(try await store1.snapshot().runs[0].invocations[0].retryFeedbackSkipState == .attempted)
        } else if mode == "legacy-nil" {
            // Strip `retryFeedbackSkipState` from persisted JSON to simulate legacy ledger
            let raw = try Data(contentsOf: ledgerURL)
            var json = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            var runs = try #require(json["runs"] as? [[String: Any]])
            var calls = try #require(runs[0]["invocations"] as? [[String: Any]])
            calls[0].removeValue(forKey: "retryFeedbackSkipState")
            runs[0]["invocations"] = calls
            json["runs"] = runs
            try JSONSerialization.data(withJSONObject: json).write(to: ledgerURL, options: .atomic)
        }

        // Restart Host
        let gate2 = AgentWorkflowInputGate()
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate2)
        let skipWrites = LockIsolated(0)
        let readyAfterSkip = LockIsolated(false)
        let scheduled = LockIsolated<[UUID]>([])
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in
                var current = obs
                current.readiness = readyAfterSkip.value ? .ready : .unavailable
                return [current]
            },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            now: { clock.value },
            skipRetryFeedback: { _, claim, authorize in
                let auth = try await authorize()
                try gate2.perform(claim) {
                    try auth.perform {
                        skipWrites.withValue { $0 += 1 }
                    }
                }
                readyAfterSkip.setValue(true)
                return true
            }
        )

        try await service2.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service2.checkActiveRuns()

        if mode == "new-notAttempted" {
            #expect(skipWrites.value == 1)
            #expect(try await store2.snapshot().runs[0].status == .running)
            #expect(try await store2.snapshot().runs[0].invocations[0].retryFeedbackSkipState == .attempted)
            #expect(scheduled.value == [run.id])
        } else {
            #expect(skipWrites.value == 0)
            #expect(try await store2.snapshot().runs[0].status == .paused)
            #expect(scheduled.value.isEmpty)
        }
    }

    // MARK: - AC3: Zero Blind Resends, Replacement/Session Switch, Parallel All-or-Nothing & Approvals

    @Test("AC3: Unconfirmed write, process replacement, active session switch, and parallel partial failure all fail closed with zero resend", arguments: ["unconfirmed-write", "discovered-submission", "process-replaced", "session-switched", "parallel-partial-fail"])
    func ac3FailClosedDeliveryAndIdentityGuards(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac3-\(scenario)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcriptA = root.appendingPathComponent("codex-a.jsonl")
        let transcriptB = root.appendingPathComponent("codex-b.jsonl")
        let hostID = UUID()
        let obsA = makeObservation(pid: 401, runtimeID: "rt-401", paneID: "%1", displayName: "Dev A")
        let obsB = makeObservation(pid: 402, runtimeID: "rt-402", paneID: "%2", displayName: "Dev B")

        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let instances = try await store.reconcile([obsA, obsB])
        let rootContent = AgentWorkflowNode(name: "Fanout", content: .init(text: "Start both branches"))
        let stepA = AgentWorkflowNode(name: "Branch A", agentInstanceID: instances[0].id)
        let stepB = AgentWorkflowNode(name: "Branch B", agentInstanceID: instances[1].id)
        let nodes = scenario == "parallel-partial-fail" ? [rootContent, stepA, stepB] : [stepA]
        let edges = scenario == "parallel-partial-fail" ? [
            AgentWorkflowEdge(source: rootContent.id, target: stepA.id),
            AgentWorkflowEdge(source: rootContent.id, target: stepB.id),
        ] : []
        let entryNodeID = scenario == "parallel-partial-fail" ? rootContent.id : stepA.id
        let def = try await store.saveDefinition(.init(
            name: "Safety", hostID: hostID, nodes: nodes, edges: edges, entryNodeID: entryNodeID, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: testRoomID)

        let prepared = try await store.update(runID: run.id) { execution in
            if scenario == "parallel-partial-fail" {
                _ = try execution.prepareInvocation(nodeID: rootContent.id, now: baseNow)
            }
            let callA = try execution.prepareInvocation(nodeID: stepA.id, now: baseNow)
            try execution.beginWriting(invocationID: callA.id, instance: instances[0], now: baseNow)
            try execution.didWrite(invocationID: callA.id)
            if scenario != "unconfirmed-write" && scenario != "discovered-submission" {
                try execution.accept(invocationID: callA.id, instance: instances[0], nativeTurnID: "turn-a", transcriptPath: transcriptA.path)
            }
            if scenario == "parallel-partial-fail" {
                let callB = try execution.prepareInvocation(nodeID: stepB.id, now: baseNow)
                try execution.beginWriting(invocationID: callB.id, instance: instances[1], now: baseNow)
                try execution.didWrite(invocationID: callB.id)
                try execution.accept(invocationID: callB.id, instance: instances[1], nativeTurnID: "turn-b", transcriptPath: transcriptB.path)
            }
        }
        let callA = try #require(prepared.invocations.first { $0.nodeID == stepA.id })
        let promptA = callA.submissionText(pluginID: "codex")
        if scenario == "unconfirmed-write" {
            // Transcript has only an unrelated earlier turn — original prompt NEVER reached agent
            try writeCodexTranscript(at: transcriptA, conversationID: instances[0].conversationID, turns: [
                (id: "earlier", prompt: "Something else", answer: "Old", aborted: false),
            ])
        } else {
            try writeCodexTranscript(at: transcriptA, conversationID: instances[0].conversationID, turns: [
                (id: "turn-a", prompt: promptA, answer: nil, aborted: false),
            ])
        }
        if scenario == "parallel-partial-fail" {
            let callB = try #require(prepared.invocations.first { $0.nodeID == stepB.id })
            try writeCodexTranscript(at: transcriptB, conversationID: instances[1].conversationID, turns: [
                (id: "turn-b", prompt: callB.submissionText(pluginID: "codex"), answer: nil, aborted: false),
            ])
        }

        var postRestartObsA = obsA
        var postRestartObsB = obsB
        if scenario == "process-replaced" {
            postRestartObsA.processRuntimeID = "rt-401-replaced"
        }
        if scenario == "parallel-partial-fail" {
            postRestartObsB.processRuntimeID = "rt-402-replaced"
        }
        let scanObsA = postRestartObsA
        let scanObsB = postRestartObsB

        let notifications = LockIsolated(0)
        let restartedStore = AgentWorkflowStore(
            fileURL: ledgerURL,
            hostID: hostID,
            onNotificationPending: { notifications.withValue { $0 += 1 } }
        )
        let recovery = AgentWorkflowResultRecovery(
            store: restartedStore,
            inspect: { $0 },
            inspectActiveSession: { candidate in
                if scenario == "session-switched", candidate.agentID == instances[0].agentID {
                    var switched = candidate
                    switched.conversationID = UUID().uuidString
                    return switched
                }
                return candidate
            },
            provider: { self.makePlugin($0) },
            transcriptPath: { _ in transcriptA.path },
            originalProcessHasExited: { instance in
                (scenario == "process-replaced" && instance.agentID == instances[0].agentID)
                    || (scenario == "parallel-partial-fail" && instance.agentID == instances[1].agentID)
            }
        )
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [scanObsA, scanObsB] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { self.baseNow }
        )

        try await service.checkActiveRuns()
        let finalRun = try #require(try await restartedStore.snapshot().runs.first)
        if scenario == "discovered-submission" {
            // Submission strictly confirmed in native transcript -> accepted & passively re-attached without resending!
            #expect(finalRun.status == .running && finalRun.restartRecoveryPending == nil)
            #expect(finalRun.invocations.count == 1)
            #expect(finalRun.invocations[0].status == .running && finalRun.invocations[0].nativeTurnID == "turn-a")
            #expect(scheduled.value == [run.id])
            #expect(notifications.value == 0)
        } else {
            // Every other failure mode MUST fail closed with zero resend & attention notification!
            #expect(finalRun.status == .paused && finalRun.restartRecoveryPending == nil)
            #expect(finalRun.invocations.first(where: { $0.nodeID == stepA.id })?.status == .uncertain)
            #expect(scheduled.value.isEmpty)
            #expect(notifications.value >= 1)
        }
    }

    @Test("AC3 + Supplemental Ruling #1: Approved action pre-write sends when valid, pauses on target/expiry mismatch; accepted approval re-attaches passively", arguments: ["prewrite-valid", "prewrite-target-changed", "prewrite-expired", "accepted-live", "writing-crash"])
    func ac3ProtectedApprovalPreWriteAndPostWriteRecovery(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac3-approval-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obs = makeObservation(pid: 411, runtimeID: "rt-411", paneID: "%1", displayName: "Publisher")
        let clock = LockIsolated(baseNow)

        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let pub = try await store.reconcile([obs])[0]
        let prepNode = AgentWorkflowNode(name: "Proposal", content: .init(text: "Release v2 manifest"))
        let gateNode = AgentWorkflowNode(name: "Approve Publish", approval: "Approve release publish")
        var actionNode = AgentWorkflowNode(name: "Publish", agentInstanceID: pub.id, input: .init(text: "Publish the approved release"))
        actionNode.approvalID = gateNode.id
        let actionNodeID = actionNode.id
        let def = try await store.saveDefinition(.init(
            name: "Protected", hostID: hostID, nodes: [prepNode, gateNode, actionNode],
            edges: [.init(source: prepNode.id, target: gateNode.id), .init(source: gateNode.id, target: actionNodeID)],
            entryNodeID: prepNode.id, initialInput: .init(text: "Release v2")
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(600),
            startRoomID: testRoomID
        )
        let approvedRun = try await store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: prepNode.id, now: clock.value)
            let gateCall = try execution.prepareInvocation(nodeID: gateNode.id, now: clock.value)
            try execution.decideApproval(id: gateCall.id, approve: true, live: pub, now: clock.value)
            let actionCall = try execution.prepareInvocation(nodeID: actionNodeID, now: clock.value)
            if mode == "writing-crash" {
                try execution.beginWriting(invocationID: actionCall.id, instance: pub, now: clock.value)
            } else if mode == "accepted-live" {
                try execution.beginWriting(invocationID: actionCall.id, instance: pub, now: clock.value)
                try execution.didWrite(invocationID: actionCall.id)
                try execution.accept(invocationID: actionCall.id, instance: pub, nativeTurnID: "turn-pub", transcriptPath: transcript.path)
            }
        }
        if mode == "accepted-live" {
            let actionCall = try #require(approvedRun.invocations.last)
            try writeCodexTranscript(at: transcript, conversationID: pub.conversationID, turns: [
                (id: "turn-pub", prompt: actionCall.submissionText(pluginID: "codex"), answer: nil, aborted: false),
            ])
        } else if mode == "writing-crash" {
            try writeCodexTranscript(at: transcript, conversationID: pub.conversationID, turns: [])
        }

        var postObs = obs
        if mode == "prewrite-target-changed" {
            postObs.workingDirectory = "/work/different-repo"
        }
        if mode == "prewrite-expired" {
            clock.withValue { $0 = $0.addingTimeInterval(700) }
        }
        let scanObs = postObs

        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let recovery = AgentWorkflowResultRecovery(
            store: restartedStore,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            transcriptPath: { _ in transcript.path },
            originalProcessHasExited: { _ in false }
        )
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [scanObs] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        try await service.checkActiveRuns()
        let finalRun = try #require(try await restartedStore.snapshot().runs.first)
        switch mode {
        case "prewrite-valid":
            #expect(finalRun.status == .running && finalRun.restartRecoveryPending == nil)
            #expect(finalRun.invocations.last?.status == .pending)
            #expect(Set(scheduled.value) == [run.id])
        case "accepted-live":
            #expect(finalRun.status == .running && finalRun.restartRecoveryPending == nil)
            #expect(finalRun.invocations.last?.status == .running)
            #expect(Set(scheduled.value) == [run.id])
        default:
            #expect(finalRun.status == .paused && finalRun.restartRecoveryPending == nil)
            #expect(scheduled.value.isEmpty)
        }
    }

    // MARK: - AC5: Legacy Ledger Compatibility

    @Test("AC5: Legacy ledger JSON omitting new optional restart fields decodes and recovers cleanly")
    func ac5LegacyLedgerWithoutNewFieldsDecodesCleanly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac5-legacy-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let obs = makeObservation(pid: 421, runtimeID: "rt-421", paneID: "%1", displayName: "Dev")

        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let dev = try await store.reconcile([obs])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store.saveDefinition(.init(
            name: "Legacy", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Go")
        ), expectedRevision: nil)
        _ = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: testRoomID)

        // Remove all new optional fields from persisted JSON
        let raw = try Data(contentsOf: ledgerURL)
        var json = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        var runs = try #require(json["runs"] as? [[String: Any]])
        runs[0].removeValue(forKey: "restartRecoveryPending")
        runs[0].removeValue(forKey: "pendingAutomaticRetrySources")
        json["runs"] = runs
        try JSONSerialization.data(withJSONObject: json).write(to: ledgerURL, options: .atomic)

        let reopened = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let restored = try #require(try await reopened.snapshot().runs.first)
        #expect(restored.status == .paused)
        #expect(restored.restartRecoveryPending == true)
        #expect(restored.pendingAutomaticRetrySources == nil)
        #expect(AgentWorkflowRunSummary(restored).isRestartRecovering == true)
    }

    // MARK: - Review Round 1 Regressions (R2, R3, R5, R6, R7, R8, R9, R10, R12, AC3 Runner Delivery)

    @Test("R2: Human admitEdit during post-restart backoff blocks both ordinary automatic retry and Antigravity rating skip, including restart before backoff expiry", arguments: ["ordinary-retry", "rating-skip", "ordinary-retry-restart-before-backoff", "rating-skip-restart-before-backoff"])
    func r2HumanEditDuringBackoffAfterRestartBlocksAutomaticWrites(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let convID = UUID().uuidString.lowercased()
        let isRatingSkip = mode.hasPrefix("rating-skip")
        let restartBeforeBackoff = mode.hasSuffix("restart-before-backoff")
        let pluginID = isRatingSkip ? "antigravity" : "codex"
        let obsReady = makeObservation(pluginID: pluginID, pid: 501, runtimeID: "rt-501", paneID: "%1", conversationID: convID, displayName: "Dev", readiness: .ready)
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: AgentWorkflowInputGate())
        let dev = try await store1.reconcile([obsReady])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store1.saveDefinition(.init(
            name: "R2Backoff", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let transcriptURL: URL = isRatingSkip
            ? root.appendingPathComponent("brain/\(convID)/.system_generated/logs/transcript.jsonl")
            : root.appendingPathComponent("codex.jsonl")
        let turnID = isRatingSkip ? "step-0" : "turn-1"
        let failed = try await store1.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: turnID, transcriptPath: transcriptURL.path)
            try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: turnID, reason: "Connection failed")
        }
        if isRatingSkip {
            _ = try writeAGYTranscript(
                root: root,
                conversationID: convID,
                turns: [(prompt: failed.invocations[0].submissionText(pluginID: "antigravity"), answer: nil)]
            )
        } else {
            try writeCodexTranscript(at: transcriptURL, conversationID: dev.conversationID, turns: [
                (id: "turn-1", prompt: failed.invocations[0].submissionText(pluginID: "codex"), answer: nil, aborted: true),
            ])
        }

        // Restart Host
        let gate2 = AgentWorkflowInputGate()
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate2)
        let recovery = AgentWorkflowResultRecovery(
            store: store2,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let scheduled = LockIsolated<[UUID]>([])
        let skipCalls = LockIsolated(0)
        var scanObs = obsReady
        if isRatingSkip {
            scanObs.readiness = .unavailable
        }
        let finalScanObs = scanObs
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [finalScanObs] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value },
            skipRetryFeedback: { _, claim, authorize in
                skipCalls.withValue { $0 += 1 }
                _ = try await authorize()
                try gate2.validate(claim)
                return true
            }
        )

        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            // Poll 1 at t=0 starts backoff timer.
            try await service2.checkActiveRuns()
            // User types and deletes in the terminal during the 10s backoff (empty draft, unchanged transcript).
            #expect(gate2.admitEdit(paneID: dev.paneID))
            if restartBeforeBackoff {
                // R2 round 3: Host restarts BEFORE the 10s backoff expires!
                await service2.shutdown()
            } else {
                // Advance past backoff -> MUST NOT install claim, skip rating, or resume!
                clock.withValue { $0 = $0.addingTimeInterval(15) }
                try await service2.checkActiveRuns()
            }
        }
        let after = try #require(try await store2.snapshot().runs.first)
        #expect(after.status == .paused)
        #expect(after.automaticRetrySuppressed == true)
        #expect(after.invocations.count == 1)
        #expect(scheduled.value.isEmpty)
        #expect(skipCalls.value == 0)

        // R2 round 2/3: A second Host restart (whether before or after backoff expiry) keeps automatic retry suppressed with zero writes.
        let gate3 = AgentWorkflowInputGate()
        let store3 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate3)
        let recovery3 = AgentWorkflowResultRecovery(
            store: store3,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let scheduled3 = LockIsolated<[UUID]>([])
        let skipCalls3 = LockIsolated(0)
        let service3 = AgentWorkflowService(
            store: store3,
            scan: { _ in [finalScanObs] },
            schedule: { id in scheduled3.withValue { $0.append(id) } },
            recoverResults: { try await recovery3.recover($0) },
            backgroundRecovery: recovery3,
            now: { clock.value },
            skipRetryFeedback: { _, claim, authorize in
                skipCalls3.withValue { $0 += 1 }
                _ = try await authorize()
                try gate3.validate(claim)
                return true
            }
        )
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            try await service3.checkActiveRuns()
            clock.withValue { $0 = $0.addingTimeInterval(20) }
            try await service3.checkActiveRuns()
        }
        let afterSecondRestart = try #require(try await store3.snapshot().runs.first)
        #expect(afterSecondRestart.status == .paused)
        #expect(afterSecondRestart.automaticRetrySuppressed == true)
        #expect(afterSecondRestart.invocations.count == 1)
        #expect(scheduled3.value.isEmpty)
        #expect(skipCalls3.value == 0)
    }

    @Test("R2 preserved + round 5: Human edit before a failure (even when its async observer runs after failure commit or failed receipt) does not suppress automatic retry", arguments: ["immediate-before-fail", "delayed-observer-after-fail", "delayed-observer-after-failed-receipt"])
    func r2HumanEditBeforeFailureDoesNotSuppressLaterAutomaticRetry(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-preserved-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obs = makeObservation(pid: 506, runtimeID: "rt-506", paneID: "%1", displayName: "Dev")
        let clock = LockIsolated(baseNow)

        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate)
        let dev = try await store.reconcile([obs])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store.saveDefinition(.init(
            name: "R2Preserved", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let running = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let call = running.invocations[0]
        try writeCodexTranscript(at: transcript, conversationID: dev.conversationID, turns: [
            (id: "turn-1", prompt: call.submissionText(pluginID: "codex"), answer: nil, aborted: true),
        ])

        switch mode {
        case "delayed-observer-after-fail":
            // Run `admitEdit` synchronously inside `store.update` right before `execution.fail` so
            // the spawned human-edit observer Task can ONLY execute on `store` AFTER failure commits!
            _ = try await store.update(runID: run.id) { execution in
                #expect(gate.admitEdit(paneID: dev.paneID))
                try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: "turn-1", reason: "Connection failed")
            }
            try await store.flushPendingHumanEdits()
        case "delayed-observer-after-failed-receipt":
            // Human edit happens right before `.failed` receipt is recorded; observer executes afterward with pre-receipt generation!
            #expect(gate.admitEdit(paneID: dev.paneID))
            let editGen = gate.claim(paneID: dev.paneID).generation
            _ = try await store.recordCompletionEvidence(.init(
                runID: run.id,
                invocation: call,
                instance: dev,
                candidate: .init(kind: .failed, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "Connection failed"),
                hookStartedAt: clock.value
            ))
            try await store.suppressAutomaticRetryForHumanEdit(paneID: dev.paneID, editGeneration: editGen)
            try await store.flushPendingHumanEdits()
            _ = try await store.update(runID: run.id) { execution in
                try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: "turn-1", reason: "Connection failed")
            }
        default:
            #expect(gate.admitEdit(paneID: dev.paneID))
            try await store.flushPendingHumanEdits()
            let stillRunning = try #require(try await store.snapshot().runs.first)
            #expect(stillRunning.automaticRetrySuppressed == nil)
            _ = try await store.update(runID: run.id) { execution in
                try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: "turn-1", reason: "Connection failed")
            }
        }

        // Original failure's input claim MUST still be valid and `automaticRetrySuppressed` MUST NOT be set!
        #expect(await store.hasAutomaticResumeClaim(for: call.id))
        #expect(await store.isAutomaticResumeClaimValid(for: call.id))
        let failedRun = try #require(try await store.snapshot().runs.first)
        #expect(failedRun.status == .paused && failedRun.automaticRetrySuppressed != true)

        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(store: store, scan: { _ in [obs] }, schedule: { id in scheduled.withValue { $0.append(id) } }, now: { clock.value })
        try await service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service.checkActiveRuns()
        let retried = try #require(try await store.snapshot().runs.first)
        #expect(retried.status == .running && scheduled.value == [run.id])
    }

    @Test("R2 round 4: Human edit after automatic retry resume commits but before Runner prepares .pending persists across restart")
    func r2HumanEditAfterRetryResumeBeforePreparePersistsAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-pre-prepare-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obs = makeObservation(pid: 507, runtimeID: "rt-507", paneID: "%1", displayName: "Dev")
        let clock = LockIsolated(baseNow)

        let gate1 = AgentWorkflowInputGate()
        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate1)
        let dev = try await store1.reconcile([obs])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store1.saveDefinition(.init(
            name: "R2PrePrepare", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let failed = try await store1.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "turn-fail", transcriptPath: transcript.path)
            try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: "turn-fail", reason: "Connection failed")
        }
        try writeCodexTranscript(at: transcript, conversationID: dev.conversationID, turns: [
            (id: "turn-fail", prompt: failed.invocations[0].submissionText(pluginID: "codex"), answer: nil, aborted: true),
        ])

        // Automatic retry commits `store.resume`, leaving Run `.running` with `pendingAutomaticRetrySources`,
        // BEFORE Runner prepares the new `.pending` invocation (latest invocation is still `.failed`).
        let service1 = AgentWorkflowService(store: store1, scan: { _ in [obs] }, schedule: { _ in }, now: { clock.value })
        try await service1.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service1.checkActiveRuns()
        let resumedBeforePrepare = try #require(try await store1.snapshot().runs.first)
        #expect(resumedBeforePrepare.status == .running)
        #expect(resumedBeforePrepare.invocations.count == 1 && resumedBeforePrepare.invocations[0].status == .failed)
        #expect(resumedBeforePrepare.pendingAutomaticRetrySources?[step.id] == failed.invocations[0].id)

        // Human edits terminal before Runner calls `prepareInvocation`, then Host restarts!
        #expect(gate1.admitEdit(paneID: dev.paneID))
        await service1.shutdown()

        let gate2 = AgentWorkflowInputGate()
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate2)
        let recovery2 = AgentWorkflowResultRecovery(store: store2, inspect: { $0 }, provider: { self.makePlugin($0) }, originalProcessHasExited: { _ in false })
        let scheduled2 = LockIsolated<[UUID]>([])
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obs] },
            schedule: { id in scheduled2.withValue { $0.append(id) } },
            recoverResults: { try await recovery2.recover($0) },
            backgroundRecovery: recovery2,
            now: { clock.value }
        )
        try await service2.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(20) }
        try await service2.checkActiveRuns()
        let afterRestart = try #require(try await store2.snapshot().runs.first)
        #expect(afterRestart.status == .paused && afterRestart.restartRecoveryPending == nil)
        #expect(afterRestart.automaticRetrySuppressed == true)
        #expect(afterRestart.invocations.count == 1)
        #expect(scheduled2.value.isEmpty)
    }

    @Test("R2/R8 round 4: Transient disk-write failure on human edit is retained and retried on graceful shutdown before restart", arguments: ["ordinary-retry", "rating-skip"])
    func r2HumanEditWriteFailureRetriesOnGracefulShutdown(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-flush-retry-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let convID = UUID().uuidString.lowercased()
        let isRatingSkip = mode == "rating-skip"
        let pluginID = isRatingSkip ? "antigravity" : "codex"
        let obsReady = makeObservation(pluginID: pluginID, pid: 508, runtimeID: "rt-508", paneID: "%1", conversationID: convID, displayName: "Dev", readiness: .ready)
        let finalScanObs = isRatingSkip
            ? makeObservation(pluginID: pluginID, pid: 508, runtimeID: "rt-508", paneID: "%1", paneUUID: obsReady.workspacePane.paneID, conversationID: convID, displayName: "Dev", readiness: .unavailable)
            : obsReady
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: AgentWorkflowInputGate())
        let dev = try await store1.reconcile([obsReady])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store1.saveDefinition(.init(
            name: "R2FlushRetry", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let transcriptURL: URL = isRatingSkip
            ? root.appendingPathComponent("brain/\(convID)/.system_generated/logs/transcript.jsonl")
            : root.appendingPathComponent("codex.jsonl")
        let turnID = isRatingSkip ? "step-0" : "turn-1"
        let failed = try await store1.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: turnID, transcriptPath: transcriptURL.path)
            try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: turnID, reason: "Connection failed")
        }
        if isRatingSkip {
            _ = try writeAGYTranscript(root: root, conversationID: convID, turns: [(prompt: failed.invocations[0].submissionText(pluginID: "antigravity"), answer: nil)])
        } else {
            try writeCodexTranscript(at: transcriptURL, conversationID: dev.conversationID, turns: [(id: "turn-1", prompt: failed.invocations[0].submissionText(pluginID: "codex"), answer: nil, aborted: true)])
        }

        let gate2 = AgentWorkflowInputGate()
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate2)
        let recovery2 = AgentWorkflowResultRecovery(store: store2, inspect: { $0 }, provider: { self.makePlugin($0) }, originalProcessHasExited: { _ in false })
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [finalScanObs] },
            schedule: { _ in },
            recoverResults: { try await recovery2.recover($0) },
            backgroundRecovery: recovery2,
            now: { clock.value }
        )

        // Poll 1 starts backoff timer.
        try await service2.checkActiveRuns()
        // Make directory read-only so the immediate human-edit suppression write fails!
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        #expect(gate2.admitEdit(paneID: dev.paneID))
        await #expect(throws: Error.self) {
            try await store2.flushPendingHumanEdits()
        }
        // Restore write permission and gracefully shut down WITHOUT another poll!
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        await service2.shutdown()

        // Restart Host: suppression MUST have been retried and persisted during shutdown!
        let gate3 = AgentWorkflowInputGate()
        let store3 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate3)
        let recovery3 = AgentWorkflowResultRecovery(store: store3, inspect: { $0 }, provider: { self.makePlugin($0) }, originalProcessHasExited: { _ in false })
        let scheduled3 = LockIsolated<[UUID]>([])
        let skipCalls3 = LockIsolated(0)
        let service3 = AgentWorkflowService(
            store: store3,
            scan: { _ in [finalScanObs] },
            schedule: { id in scheduled3.withValue { $0.append(id) } },
            recoverResults: { try await recovery3.recover($0) },
            backgroundRecovery: recovery3,
            now: { clock.value },
            skipRetryFeedback: { _, claim, authorize in
                skipCalls3.withValue { $0 += 1 }
                _ = try await authorize()
                try gate3.validate(claim)
                return true
            }
        )
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            try await service3.checkActiveRuns()
            clock.withValue { $0 = $0.addingTimeInterval(20) }
            try await service3.checkActiveRuns()
        }
        let afterRestart = try #require(try await store3.snapshot().runs.first)
        #expect(afterRestart.status == .paused && afterRestart.automaticRetrySuppressed == true)
        #expect(afterRestart.invocations.count == 1)
        #expect(scheduled3.value.isEmpty && skipCalls3.value == 0)
    }

    @Test("R2 round 4: Parallel in-process retry checks existing resumedInputs claim instead of boot baseline, preserving pre-failure edits while blocking post-claim edits", arguments: [false, true])
    func r2ParallelInProcessPreFailureEditRespectsExistingResumedInputClaim(editBranchAAfterRetryClaim: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-parallel-claim-\(editBranchAAfterRetryClaim)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcriptA = root.appendingPathComponent("a.jsonl")
        let transcriptB = root.appendingPathComponent("b.jsonl")
        let hostID = UUID()
        let obsA = makeObservation(pid: 509, runtimeID: "rt-509", paneID: "%1", displayName: "Branch A")
        let obsB = makeObservation(pid: 510, runtimeID: "rt-510", paneID: "%2", displayName: "Branch B")
        let clock = LockIsolated(baseNow)

        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate)
        let instances = try await store.reconcile([obsA, obsB])
        let agentA = instances[0], agentB = instances[1]
        let rootContent = AgentWorkflowNode(name: "Kickoff", content: .init(text: "Start"))
        let stepA = AgentWorkflowNode(name: "Step A", agentInstanceID: agentA.id)
        let stepB = AgentWorkflowNode(name: "Step B", agentInstanceID: agentB.id)
        let def = try await store.saveDefinition(.init(
            name: "R2ParallelClaim", hostID: hostID, nodes: [rootContent, stepA, stepB],
            edges: [.init(source: rootContent.id, target: stepA.id), .init(source: rootContent.id, target: stepB.id)],
            entryNodeID: rootContent.id, initialInput: .init(text: "Parallel task")
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let running = try await store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: rootContent.id, now: clock.value)
            let callA = try execution.prepareInvocation(nodeID: stepA.id, now: clock.value)
            try execution.beginWriting(invocationID: callA.id, instance: agentA, now: clock.value)
            try execution.accept(invocationID: callA.id, instance: agentA, nativeTurnID: "turn-a", transcriptPath: transcriptA.path)
            let callB = try execution.prepareInvocation(nodeID: stepB.id, now: clock.value)
            try execution.beginWriting(invocationID: callB.id, instance: agentB, now: clock.value)
            try execution.accept(invocationID: callB.id, instance: agentB, nativeTurnID: "turn-b", transcriptPath: transcriptB.path)
        }
        let callA = try #require(running.invocations.first { $0.nodeID == stepA.id })
        let callB = try #require(running.invocations.first { $0.nodeID == stepB.id })

        // Human edits & clears Branch A's terminal BEFORE Branch A fails (generation > boot generation)!
        #expect(gate.admitEdit(paneID: agentA.paneID))
        try await store.flushPendingHumanEdits()

        // Branch A fails transiently and auto-retries into `.pending` (holding valid in-process `resumedInputs` claim!).
        try writeCodexTranscript(at: transcriptA, conversationID: agentA.conversationID, turns: [
            (id: "turn-a", prompt: callA.submissionText(pluginID: "codex"), answer: nil, aborted: true),
        ])
        try writeCodexTranscript(at: transcriptB, conversationID: agentB.conversationID, turns: [
            (id: "turn-b", prompt: callB.submissionText(pluginID: "codex"), answer: nil, aborted: true),
        ])
        _ = try await store.update(runID: run.id) { execution in
            try execution.fail(invocationID: callA.id, instance: agentA, nativeTurnID: "turn-a", reason: "Connection failed")
        }
        let scheduled = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(store: store, scan: { _ in [obsA, obsB] }, schedule: { id in scheduled.withValue { $0.append(id) } }, now: { clock.value })
        try await service.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service.checkActiveRuns()
        _ = try await store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: stepA.id, now: clock.value)
            try execution.fail(invocationID: callB.id, instance: agentB, nativeTurnID: "turn-b", reason: "Connection failed")
        }
        scheduled.setValue([])

        if editBranchAAfterRetryClaim {
            // Post-claim human edit on Branch A MUST suppress automatic retry cleanly!
            #expect(gate.admitEdit(paneID: agentA.paneID))
            try await store.flushPendingHumanEdits()
        }

        // Next poll arms backoff for B (no restart): pre-failure edit on A MUST NOT suppress!
        try await service.checkActiveRuns()
        if editBranchAAfterRetryClaim {
            let suppressed = try #require(try await store.snapshot().runs.first)
            #expect(suppressed.status == .paused && suppressed.automaticRetrySuppressed == true)
            #expect(scheduled.value.isEmpty)
        } else {
            let waitingB = try #require(try await store.snapshot().runs.first)
            #expect(waitingB.status == .paused && waitingB.automaticRetrySuppressed == nil)

            clock.withValue { $0 = $0.addingTimeInterval(15) }
            try await service.checkActiveRuns()
            let resumed = try #require(try await store.snapshot().runs.first)
            #expect(resumed.status == .running && resumed.automaticRetrySuppressed == nil)
            #expect(await store.hasResumedInput(runID: run.id, round: resumed.round, nodeID: stepA.id))
            #expect(await store.hasResumedInput(runID: run.id, round: resumed.round, nodeID: stepB.id))
            #expect(Set(scheduled.value) == [run.id])
        }
    }

    @Test("R3: Legacy ledger omitting pendingAutomaticRetrySources still reconstructs retry authority and blocks manual continuation", arguments: [true, false])
    func r3LegacyLedgerPendingRetryWithoutSourcesEnforcesAuthority(hadManualTurn: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r3-legacy-\(hadManualTurn)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obs = makeObservation(pid: 515, runtimeID: "rt-515", paneID: "%1", displayName: "Dev")
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: AgentWorkflowInputGate())
        let dev = try await store1.reconcile([obs])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store1.saveDefinition(.init(
            name: "R3Legacy", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let failed = try await store1.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "turn-fail", transcriptPath: transcript.path)
            try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: "turn-fail", reason: "Connection failed")
        }
        let prompt = failed.invocations[0].submissionText(pluginID: "codex")
        try writeCodexTranscript(at: transcript, conversationID: dev.conversationID, turns: [
            (id: "turn-fail", prompt: prompt, answer: nil, aborted: true),
        ])

        let service1 = AgentWorkflowService(store: store1, scan: { _ in [obs] }, schedule: { _ in }, now: { clock.value })
        try await service1.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service1.checkActiveRuns()
        _ = try await store1.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
        }

        // Strip `pendingAutomaticRetrySources` from disk JSON to simulate a legacy ledger.
        let rawData = try Data(contentsOf: ledgerURL)
        var rootObject = try #require(try JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        var runsArray = try #require(rootObject["runs"] as? [[String: Any]])
        runsArray[0].removeValue(forKey: "pendingAutomaticRetrySources")
        rootObject["runs"] = runsArray
        try JSONSerialization.data(withJSONObject: rootObject).write(to: ledgerURL, options: .atomic)

        if hadManualTurn {
            try writeCodexTranscript(at: transcript, conversationID: dev.conversationID, turns: [
                (id: "turn-fail", prompt: prompt, answer: nil, aborted: true),
                (id: "turn-human", prompt: "User continued manually", answer: "Done", aborted: false),
            ])
        }

        let gate2 = AgentWorkflowInputGate()
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate2)
        let restored = try #require(try await store2.snapshot().runs.first)
        #expect(restored.pendingAutomaticRetrySources?[step.id] == failed.invocations[0].id)

        let recovery = AgentWorkflowResultRecovery(
            store: store2,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let writes = LockIsolated(0)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store2,
                gate: gate2,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { $0 },
                submit: { _, _, _, validate, _ in
                    try validate { writes.withValue { $0 += 1 } }
                },
                onFailure: { Issue.record("\($0)") }
            ).transport
        }
        let runner = AgentWorkflowRunner(store: store2, transport: transport, now: { clock.value }, onFailure: { Issue.record("\($0)") })
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obs] },
            schedule: { id in await runner.schedule(runID: id) },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        try await service2.checkActiveRuns()
        if hadManualTurn {
            let paused = try #require(try await store2.snapshot().runs.first)
            #expect(paused.status == .paused && paused.restartRecoveryPending == nil && paused.automaticRetrySuppressed == true)
            #expect(writes.value == 0)
        } else {
            for _ in 0..<200 {
                if writes.value == 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(writes.value == 1)
        }
        await runner.shutdown()
    }

    @Test("R3: Parallel branch pending automatic retry cannot bypass reconstructed authority across Host restart", arguments: [true, false])
    func r3ParallelPendingRetryAcrossRestartEnforcesAuthority(branchAHadManualTurn: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r3-\(branchAHadManualTurn)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcriptA = root.appendingPathComponent("a.jsonl")
        let transcriptB = root.appendingPathComponent("b.jsonl")
        let hostID = UUID()
        let obsA = makeObservation(pid: 511, runtimeID: "rt-511", paneID: "%1", displayName: "Branch A")
        let obsB = makeObservation(pid: 512, runtimeID: "rt-512", paneID: "%2", displayName: "Branch B")
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: AgentWorkflowInputGate())
        let instances = try await store1.reconcile([obsA, obsB])
        let agentA = instances[0], agentB = instances[1]
        let rootContent = AgentWorkflowNode(name: "Kickoff", content: .init(text: "Start"))
        let stepA = AgentWorkflowNode(name: "Step A", agentInstanceID: agentA.id)
        let stepB = AgentWorkflowNode(name: "Step B", agentInstanceID: agentB.id)
        let def = try await store1.saveDefinition(.init(
            name: "R3Parallel", hostID: hostID, nodes: [rootContent, stepA, stepB],
            edges: [.init(source: rootContent.id, target: stepA.id), .init(source: rootContent.id, target: stepB.id)],
            entryNodeID: rootContent.id, initialInput: .init(text: "Parallel task")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        // Step A fails first and enters automatic retry (`.pending`); Step B is running then fails transiently, pausing the run.
        let afterAFail = try await store1.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: rootContent.id, now: clock.value)
            let callA = try execution.prepareInvocation(nodeID: stepA.id, now: clock.value)
            try execution.beginWriting(invocationID: callA.id, instance: agentA, now: clock.value)
            try execution.accept(invocationID: callA.id, instance: agentA, nativeTurnID: "turn-a", transcriptPath: transcriptA.path)
            let callB = try execution.prepareInvocation(nodeID: stepB.id, now: clock.value)
            try execution.beginWriting(invocationID: callB.id, instance: agentB, now: clock.value)
            try execution.accept(invocationID: callB.id, instance: agentB, nativeTurnID: "turn-b", transcriptPath: transcriptB.path)
            try execution.fail(invocationID: callA.id, instance: agentA, nativeTurnID: "turn-a", reason: "Connection failed")
        }
        let callA = try #require(afterAFail.invocations.first { $0.nodeID == stepA.id })
        let callB = try #require(afterAFail.invocations.first { $0.nodeID == stepB.id })
        try writeCodexTranscript(at: transcriptA, conversationID: agentA.conversationID, turns: [
            (id: "turn-a", prompt: callA.submissionText(pluginID: "codex"), answer: nil, aborted: true),
        ])
        try writeCodexTranscript(at: transcriptB, conversationID: agentB.conversationID, turns: [
            (id: "turn-b", prompt: callB.submissionText(pluginID: "codex"), answer: nil, aborted: true),
        ])

        // Automatic retry resumes A and prepares A's `.pending` retry invocation, then B fails transiently (pausing run).
        let service1 = AgentWorkflowService(store: store1, scan: { _ in [obsA, obsB] }, schedule: { _ in }, now: { clock.value })
        try await service1.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service1.checkActiveRuns()
        let beforeRestart = try await store1.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: stepA.id, now: clock.value)
            try execution.fail(invocationID: callB.id, instance: agentB, nativeTurnID: "turn-b", reason: "Connection failed")
        }
        #expect(beforeRestart.status == .paused)
        #expect(beforeRestart.pendingAutomaticRetrySources?[stepA.id] == callA.id)
        #expect(beforeRestart.invocations.last(where: { $0.nodeID == stepA.id })?.status == .pending)

        if branchAHadManualTurn {
            try writeCodexTranscript(at: transcriptA, conversationID: agentA.conversationID, turns: [
                (id: "turn-a", prompt: callA.submissionText(pluginID: "codex"), answer: nil, aborted: true),
                (id: "turn-human-a", prompt: "User took over A", answer: "Sure", aborted: false),
            ])
        }

        // Restart Host while run is `.paused` (so it bypasses `restartRecoveryPending` and enters `retryFailedRuns` for B!).
        let gate2 = AgentWorkflowInputGate()
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate2)
        let recovery = AgentWorkflowResultRecovery(
            store: store2,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let writesA = LockIsolated(0)
        let writesB = LockIsolated(0)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store2,
                gate: gate2,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { $0 },
                submit: { instance, _, _, validate, _ in
                    try validate {
                        if instance.agentID == agentA.agentID {
                            writesA.withValue { $0 += 1 }
                        } else {
                            writesB.withValue { $0 += 1 }
                        }
                    }
                },
                onFailure: { Issue.record("\($0)") }
            ).transport
        }
        let runner = AgentWorkflowRunner(store: store2, transport: transport, now: { clock.value }, onFailure: { Issue.record("\($0)") })
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obsA, obsB] },
            schedule: { id in await runner.schedule(runID: id) },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        // Sibling check: direct `store2.resume(..., automaticInputs: ...)` (AutoResume path) MUST reject when A's pending source lacks reconstructed authority!
        let snapshotBeforeRetry = try #require(try await store2.snapshot().runs.first)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await store2.resume(
                runID: run.id,
                expectedRevision: snapshotBeforeRetry.revision,
                roundLimit: nil,
                now: clock.value,
                automaticInputs: [stepB.id: .init(instance: agentB, claim: gate2.claim(paneID: agentB.paneID))]
            )
        }

        // Now run normal post-restart automatic retry backoff for B.
        try await service2.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service2.checkActiveRuns()
        if branchAHadManualTurn {
            let suppressed = try #require(try await store2.snapshot().runs.first)
            #expect(suppressed.status == .paused && suppressed.automaticRetrySuppressed == true)
            #expect(writesA.value == 0 && writesB.value == 0)
        } else {
            for _ in 0..<200 {
                if writesA.value == 1 && writesB.value == 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(writesA.value == 1 && writesB.value == 1)
        }
        await runner.shutdown()
    }

    @Test("R5: Multi-turn explicit step with real saved ordinary Stop receipt recovers across restart past 60s grace")
    func r5ExplicitStepWithRealSavedStopReceiptRecoversWithoutTimeout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r5-explicit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obs = makeObservation(pid: 521, runtimeID: "rt-521", paneID: "%1", displayName: "Designer")
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let dev = try await store1.reconcile([obs])[0]
        let step1 = AgentWorkflowNode(name: "Design", agentInstanceID: dev.id, completion: .explicit)
        let def = try await store1.saveDefinition(.init(
            name: "R5ExplicitStop", hostID: hostID, nodes: [step1], edges: [], entryNodeID: step1.id, initialInput: .init(text: "Design")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let accepted = try await store1.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step1.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let call = accepted.invocations[0]
        try writeCodexTranscript(at: transcript, conversationID: dev.conversationID, turns: [
            (id: "turn-1", prompt: call.submissionText(pluginID: "codex"), answer: "Which option do you prefer?", aborted: false),
        ])
        // Record a REAL ordinary `.stopCandidate` completion receipt (which sets `stepTurn.stopped = true` AND persists `receipt.completion`).
        let recorded = try await store1.recordCompletionEvidence(.init(
            runID: run.id,
            invocation: call,
            instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "Which option do you prefer?"),
            hookStartedAt: clock.value
        ))
        if case .ignored = recorded { Issue.record("Expected stop receipt to be recorded") }

        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let recovery = AgentWorkflowResultRecovery(
            store: store2,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let reminders = LockIsolated(0)
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obs] },
            schedule: { _ in },
            resumeStep: { _, _ in reminders.withValue { $0 += 1 } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        try await service2.checkActiveRuns()
        clock.withValue { $0 = $0.addingTimeInterval(65) }
        try await service2.checkActiveRuns()
        let recovered = try #require(try await store2.snapshot().runs.first)
        #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
        #expect(recovered.invocations[0].status == .running && recovered.invocations[0].stepTurn?.stopped == true)
        #expect(reminders.value == 0)
    }

    @Test("R6: Recovery commit accepts verified .running calls for both explicit background work and late single-turn accept", arguments: ["explicit-bg", "single-late-accept"])
    func r6RecoveryCommitAcceptsVerifiedRunningInvocations(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r6-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let convID = UUID().uuidString.lowercased()
        let isExplicitBG = mode == "explicit-bg"
        let obs = makeObservation(
            pluginID: isExplicitBG ? "antigravity" : "codex",
            pid: 531, runtimeID: "rt-531", paneID: "%1", conversationID: convID, displayName: "Worker"
        )

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let dev = try await store1.reconcile([obs])[0]
        let step = AgentWorkflowNode(name: "Step", agentInstanceID: dev.id, completion: isExplicitBG ? .explicit : .replyEnded)
        let def = try await store1.saveDefinition(.init(
            name: "R6", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Run")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let transcriptURL: URL
        let callID: UUID
        if isExplicitBG {
            let started = try await store1.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: baseNow)
                try execution.beginWriting(invocationID: call.id, instance: dev, now: baseNow)
                try execution.didWrite(invocationID: call.id)
                let path = root.appendingPathComponent("brain/\(convID)/.system_generated/logs/transcript.jsonl").path
                try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0", transcriptPath: path)
            }
            let call = started.invocations[0]
            callID = call.id
            transcriptURL = try writeAGYTranscript(
                root: root, conversationID: convID,
                turns: [(prompt: call.submissionText(pluginID: "antigravity"), answer: "Running background task")],
                status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1
            )
            _ = try await store1.recordCompletionEvidence(.init(
                runID: run.id, invocation: call, instance: dev,
                candidate: .init(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcriptURL.path, text: "Running background task", hasPendingWork: true),
                hookStartedAt: baseNow
            ))
        } else {
            transcriptURL = root.appendingPathComponent("codex.jsonl")
            let started = try await store1.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: baseNow)
                try execution.beginWriting(invocationID: call.id, instance: dev, now: baseNow)
                try execution.didWrite(invocationID: call.id)
            }
            callID = started.invocations[0].id
            try writeCodexTranscript(at: transcriptURL, conversationID: dev.conversationID, turns: [
                (id: "turn-late", prompt: started.invocations[0].submissionText(pluginID: "codex"), answer: nil, aborted: false),
            ])
        }

        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        if !isExplicitBG {
            // Simulate a real `.submitted` event arriving and calling `accept` during startup before recovery commits!
            _ = try await store2.reconcile([obs])
            try await store2.accept(runID: run.id, invocationID: callID, instance: dev, nativeTurnID: "turn-late", transcriptPath: transcriptURL.path, bindFirstConversation: false)
            let pre = try #require(try await store2.snapshot().runs.first)
            #expect(pre.restartRecoveryPending == true && pre.invocations[0].status == .running)
        } else {
            let pre = try #require(try await store2.snapshot().runs.first)
            #expect(pre.restartRecoveryPending == true && pre.invocations[0].status == .running)
        }

        let recovery = AgentWorkflowResultRecovery(
            store: store2,
            inspect: { $0 },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obs] },
            schedule: { _ in },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { self.baseNow }
        )
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            try await service2.checkActiveRuns()
        }
        let recovered = try #require(try await store2.snapshot().runs.first)
        #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
        #expect(recovered.invocations[0].status == .running)
    }

    @Test("R7: synchronizeEvents throwing on one recovering run never blocks recovery of sibling runs")
    func r7PerRunSynchronizeEventsFailureIsIsolated() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r7-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let t1 = root.appendingPathComponent("t1.jsonl")
        let t2 = root.appendingPathComponent("t2.jsonl")
        let hostID = UUID()
        let obs1 = makeObservation(pid: 541, runtimeID: "rt-541", paneID: "%1", displayName: "A1")
        let obs2 = makeObservation(pid: 542, runtimeID: "rt-542", paneID: "%2", displayName: "A2")
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let instances = try await store1.reconcile([obs1, obs2])
        let s1 = AgentWorkflowNode(name: "S1", agentInstanceID: instances[0].id)
        let s2 = AgentWorkflowNode(name: "S2", agentInstanceID: instances[1].id)
        let d1 = try await store1.saveDefinition(.init(name: "Run1", hostID: hostID, nodes: [s1], edges: [], entryNodeID: s1.id, initialInput: .init(text: "One")), expectedRevision: nil)
        let d2 = try await store1.saveDefinition(.init(name: "Run2", hostID: hostID, nodes: [s2], edges: [], entryNodeID: s2.id, initialInput: .init(text: "Two")), expectedRevision: nil)
        let r1 = try await store1.start(definitionID: d1.id, expectedRevision: d1.revision, requestID: UUID(), now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600), startRoomID: testRoomID)
        let r2 = try await store1.start(definitionID: d2.id, expectedRevision: d2.revision, requestID: UUID(), now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600), startRoomID: testRoomID)
        let accepted1 = try await store1.update(runID: r1.id) { execution in
            let c = try execution.prepareInvocation(nodeID: s1.id, now: clock.value)
            try execution.beginWriting(invocationID: c.id, instance: instances[0], now: clock.value)
            try execution.accept(invocationID: c.id, instance: instances[0], nativeTurnID: "t-1", transcriptPath: t1.path)
        }
        let accepted2 = try await store1.update(runID: r2.id) { execution in
            let c = try execution.prepareInvocation(nodeID: s2.id, now: clock.value)
            try execution.beginWriting(invocationID: c.id, instance: instances[1], now: clock.value)
            try execution.accept(invocationID: c.id, instance: instances[1], nativeTurnID: "t-2", transcriptPath: t2.path)
        }
        try writeCodexTranscript(at: t1, conversationID: instances[0].conversationID, turns: [(id: "t-1", prompt: accepted1.invocations[0].submissionText(pluginID: "codex"), answer: nil, aborted: false)])
        try writeCodexTranscript(at: t2, conversationID: instances[1].conversationID, turns: [(id: "t-2", prompt: accepted2.invocations[0].submissionText(pluginID: "codex"), answer: nil, aborted: false)])

        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let recovery = AgentWorkflowResultRecovery(store: store2, inspect: { $0 }, provider: { self.makePlugin($0) }, originalProcessHasExited: { _ in false })
        let blockedCallID = accepted1.invocations[0].id
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obs1, obs2] },
            schedule: { _ in },
            synchronizeEvents: { id in
                if id == blockedCallID {
                    throw AgentWorkflowError("Pending continuation receipt awaiting verification.")
                }
            },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        try await service2.checkActiveRuns()
        let midRuns = try await store2.snapshot().runs
        let mid1 = try #require(midRuns.first { $0.id == r1.id })
        let mid2 = try #require(midRuns.first { $0.id == r2.id })
        // Run 2 recovered cleanly despite Run 1's synchronizeEvents error!
        #expect(mid2.status == .running && mid2.restartRecoveryPending == nil)
        #expect(mid1.status == .paused && mid1.restartRecoveryPending == true)

        // After 60s grace, Run 1 fails closed on its own without disturbing Run 2.
        clock.withValue { $0 = $0.addingTimeInterval(61) }
        try await service2.checkActiveRuns()
        let end1 = try #require(try await store2.snapshot().runs.first { $0.id == r1.id })
        #expect(end1.status == .paused && end1.restartRecoveryPending == nil)
    }

    @Test("R7: Failed failRestartRecovery disk write preserves grace expiry and still pauses on next poll even if blocker clears")
    func r7FailedFailRestartRecoveryWritePreservesExpiryAndLatchesPause() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r7-persist-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let t1 = root.appendingPathComponent("t1.jsonl")
        let hostID = UUID()
        let obs1 = makeObservation(pid: 545, runtimeID: "rt-545", paneID: "%1", displayName: "A1")
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let dev = try await store1.reconcile([obs1])[0]
        let s1 = AgentWorkflowNode(name: "S1", agentInstanceID: dev.id)
        let d1 = try await store1.saveDefinition(.init(name: "Run1", hostID: hostID, nodes: [s1], edges: [], entryNodeID: s1.id, initialInput: .init(text: "One")), expectedRevision: nil)
        let r1 = try await store1.start(definitionID: d1.id, expectedRevision: d1.revision, requestID: UUID(), now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600), startRoomID: testRoomID)
        let accepted = try await store1.update(runID: r1.id) { execution in
            let c = try execution.prepareInvocation(nodeID: s1.id, now: clock.value)
            try execution.beginWriting(invocationID: c.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: c.id, instance: dev, nativeTurnID: "t-1", transcriptPath: t1.path)
        }
        try writeCodexTranscript(at: t1, conversationID: dev.conversationID, turns: [(id: "t-1", prompt: accepted.invocations[0].submissionText(pluginID: "codex"), answer: nil, aborted: false)])

        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let recovery = AgentWorkflowResultRecovery(store: store2, inspect: { $0 }, provider: { self.makePlugin($0) }, originalProcessHasExited: { _ in false })
        let blockSync = LockIsolated(true)
        let scheduled = LockIsolated<[UUID]>([])
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obs1] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            synchronizeEvents: { _ in
                if blockSync.value {
                    throw AgentWorkflowError("Pending continuation receipt awaiting verification.")
                }
            },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        // Poll 1: starts 60s grace window.
        try await service2.checkActiveRuns()
        let mid1 = try #require(try await store2.snapshot().runs.first { $0.id == r1.id })
        #expect(mid1.status == .paused && mid1.restartRecoveryPending == true)

        // Poll 2 at t = 61s: make directory read-only so `store2.failRestartRecovery` fails to persist!
        clock.withValue { $0 = $0.addingTimeInterval(61) }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        try await service2.checkActiveRuns()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let afterFailedWrite = try #require(try await store2.snapshot().runs.first { $0.id == r1.id })
        #expect(afterFailedWrite.status == .paused && afterFailedWrite.restartRecoveryPending == true)

        // Poll 3 at t = 62s: even though disk is writable AND sync blocker cleared, the latched pause MUST commit!
        blockSync.setValue(false)
        clock.withValue { $0 = $0.addingTimeInterval(1) }
        try await service2.checkActiveRuns()
        let final1 = try #require(try await store2.snapshot().runs.first { $0.id == r1.id })
        #expect(final1.status == .paused && final1.restartRecoveryPending == nil)
        #expect(scheduled.value.isEmpty)
    }

    @Test("R8: Saved .failed receipt left unsettled across crash respects pre-scan and pre-backoff human admitEdit across restarts, and auto-retries when untouched", arguments: ["untouched", "edit-before-scan", "edit-after-settle-before-backoff-restart"])
    func r8UnsettledFailedReceiptAcrossRestartSettlesAndAutoRetries(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r8-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transcript = root.appendingPathComponent("codex.jsonl")
        let hostID = UUID()
        let obs = makeObservation(pid: 551, runtimeID: "rt-551", paneID: "%1", displayName: "Worker")
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let dev = try await store1.reconcile([obs])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store1.saveDefinition(.init(
            name: "R8", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let accepted = try await store1.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "turn-fail", transcriptPath: transcript.path)
        }
        let call = accepted.invocations[0]
        try writeCodexTranscript(at: transcript, conversationID: dev.conversationID, turns: [
            (id: "turn-fail", prompt: call.submissionText(pluginID: "codex"), answer: nil, aborted: true),
        ])
        // Persist `.failed` completion receipt and crash BEFORE `runner.failed` runs!
        _ = try await store1.recordCompletionEvidence(.init(
            runID: run.id, invocation: call, instance: dev,
            candidate: .init(kind: .failed, nativeTurnID: "turn-fail", transcriptPath: transcript.path, text: "Connection failed"),
            hookStartedAt: clock.value
        ))

        let gate2 = AgentWorkflowInputGate()
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate2)
        if mode == "edit-before-scan" {
            // User edits pane BEFORE the first post-restart recovery scan settles the `.failed` receipt!
            #expect(gate2.admitEdit(paneID: dev.paneID))
            try await store2.flushPendingHumanEdits()
        }
        let recovery = AgentWorkflowResultRecovery(store: store2, inspect: { $0 }, provider: { self.makePlugin($0) }, originalProcessHasExited: { _ in false })
        let scheduled = LockIsolated<[UUID]>([])
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obs] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        // Poll 1: settles `.failed` receipt and clears `pendingFailure` + starts backoff timer!
        try await service2.checkActiveRuns()
        let settledArchive = try await store2.snapshot()
        let settled = try #require(settledArchive.runs.first)
        #expect(settled.status == .paused && settled.restartRecoveryPending == nil)
        #expect(settled.invocations[0].status == .failed)
        #expect(settledArchive.pendingFailure(in: settled) == nil)

        if mode == "edit-after-settle-before-backoff-restart" {
            // R8 round 3: User edits during backoff AND Host restarts BEFORE 10s backoff expires!
            #expect(gate2.admitEdit(paneID: dev.paneID))
            await service2.shutdown()

            let gate3 = AgentWorkflowInputGate()
            let store3 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate3)
            let recovery3 = AgentWorkflowResultRecovery(store: store3, inspect: { $0 }, provider: { self.makePlugin($0) }, originalProcessHasExited: { _ in false })
            let scheduled3 = LockIsolated<[UUID]>([])
            let service3 = AgentWorkflowService(
                store: store3,
                scan: { _ in [obs] },
                schedule: { id in scheduled3.withValue { $0.append(id) } },
                recoverResults: { try await recovery3.recover($0) },
                backgroundRecovery: recovery3,
                now: { clock.value }
            )
            try await service3.checkActiveRuns()
            clock.withValue { $0 = $0.addingTimeInterval(15) }
            try await service3.checkActiveRuns()
            let afterRestart = try #require(try await store3.snapshot().runs.first)
            #expect(afterRestart.status == .paused && afterRestart.automaticRetrySuppressed == true)
            #expect(afterRestart.invocations.count == 1)
            #expect(scheduled3.value.isEmpty)
            return
        }

        // Poll 2 after backoff:
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service2.checkActiveRuns()
        let afterBackoff = try #require(try await store2.snapshot().runs.first)
        if mode == "edit-before-scan" {
            #expect(afterBackoff.status == .paused && afterBackoff.automaticRetrySuppressed == true)
            #expect(scheduled.value.isEmpty)
        } else {
            #expect(afterBackoff.status == .running && scheduled.value.contains(run.id))
        }
    }

    @Test("R9: Historical automaticResumeAttempted on an already-succeeded upstream step does not suppress downstream transient retry")
    func r9UpstreamAutoResumeHistoryDoesNotSuppressDownstreamTransientRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r9-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let obsA = makeObservation(pid: 561, runtimeID: "rt-561", paneID: "%1", displayName: "A")
        let obsB = makeObservation(pid: 562, runtimeID: "rt-562", paneID: "%2", displayName: "B")

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let instances = try await store1.reconcile([obsA, obsB])
        let stepA = AgentWorkflowNode(name: "A", agentInstanceID: instances[0].id)
        let stepB = AgentWorkflowNode(name: "B", agentInstanceID: instances[1].id)
        let def = try await store1.saveDefinition(.init(
            name: "R9", hostID: hostID, nodes: [stepA, stepB],
            edges: [.init(source: stepA.id, target: stepB.id)],
            entryNodeID: stepA.id, initialInput: .init(text: "Chain")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        _ = try await store1.update(runID: run.id) { execution in
            // Step A failed with auth error, attempted automatic login resume, then retried and SUCCEEDED.
            let a1 = try execution.prepareInvocation(nodeID: stepA.id, now: baseNow)
            try execution.beginWriting(invocationID: a1.id, instance: instances[0], now: baseNow)
            try execution.accept(invocationID: a1.id, instance: instances[0], nativeTurnID: "a-1", transcriptPath: "/tmp/a.jsonl")
            try execution.fail(invocationID: a1.id, instance: instances[0], nativeTurnID: "a-1", reason: "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again.")
            let candidate = try #require(AgentWorkflowAutoResume.candidate(in: execution.run))
            try execution.beginAutomaticResume(candidate)
            try execution.resume(instances: instances, roundLimit: nil, now: baseNow)
            let a2 = try execution.prepareInvocation(nodeID: stepA.id, now: baseNow)
            try execution.beginWriting(invocationID: a2.id, instance: instances[0], now: baseNow)
            try execution.accept(invocationID: a2.id, instance: instances[0], nativeTurnID: "a-2", transcriptPath: "/tmp/a.jsonl")
            _ = try execution.succeed(.init(invocationID: a2.id, nativeTurnID: "a-2", text: "A done", completedAt: baseNow), instance: instances[0], now: baseNow)
            // Step B then failed transiently with Connection failed.
            let b1 = try execution.prepareInvocation(nodeID: stepB.id, now: baseNow)
            try execution.beginWriting(invocationID: b1.id, instance: instances[1], now: baseNow)
            try execution.accept(invocationID: b1.id, instance: instances[1], nativeTurnID: "b-1", transcriptPath: "/tmp/b.jsonl")
            try execution.fail(invocationID: b1.id, instance: instances[1], nativeTurnID: "b-1", reason: "Connection failed")
        }

        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let restored = try #require(try await store2.snapshot().runs.first)
        #expect(restored.status == .paused)
        #expect(restored.automaticRetrySuppressed == nil)
        #expect(AgentWorkflowRetryPolicy.candidate(in: restored, configuration: .init()) != nil)
    }

    @Test("R10: Ingress startup failure blocks dispatch during 60s grace and fails closed on expiry")
    func r10IngressStartupFailureBlocksDispatchUntilReadyOrGraceExpiry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r10-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let obs = makeObservation(pid: 571, runtimeID: "rt-571", paneID: "%1", displayName: "Dev")
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let dev = try await store1.reconcile([obs])[0]
        let step = AgentWorkflowNode(name: "IdleStep", agentInstanceID: dev.id)
        let def = try await store1.saveDefinition(.init(
            name: "R10", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Start")
        ), expectedRevision: nil)
        // Run is `.running` with NO local active invocation yet (pending first dispatch).
        _ = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )

        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let scheduled = LockIsolated<[UUID]>([])
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obs] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            now: { clock.value },
            isIngressReady: { false }
        )

        // Within 60s grace: stays Recovering with zero dispatch!
        try await service2.checkActiveRuns()
        let waiting = try #require(try await store2.snapshot().runs.first)
        #expect(waiting.status == .paused && waiting.restartRecoveryPending == true)
        #expect(scheduled.value.isEmpty)

        // Past 60s grace: fails closed cleanly with zero dispatch!
        clock.withValue { $0 = $0.addingTimeInterval(61) }
        try await service2.checkActiveRuns()
        let failed = try #require(try await store2.snapshot().runs.first)
        #expect(failed.status == .paused && failed.restartRecoveryPending == nil)
        #expect(failed.issue?.contains("ingress") == true)
        #expect(scheduled.value.isEmpty)
    }

    @Test("R10: Already-paused retryable Antigravity failure waits for ingress readiness before rating skip or resume")
    func r10IngressNotReadyBlocksPausedAutomaticRetryAndRatingSkip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r10-paused-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let convID = UUID().uuidString.lowercased()
        let obsReady = makeObservation(pluginID: "antigravity", pid: 575, runtimeID: "rt-575", paneID: "%1", conversationID: convID, displayName: "AGY", readiness: .ready)
        let obsUnavailable = makeObservation(pluginID: "antigravity", pid: 575, runtimeID: "rt-575", paneID: "%1", paneUUID: obsReady.workspacePane.paneID, conversationID: convID, displayName: "AGY", readiness: .unavailable)
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: AgentWorkflowInputGate())
        let dev = try await store1.reconcile([obsReady])[0]
        let step = AgentWorkflowNode(name: "Work", agentInstanceID: dev.id)
        let def = try await store1.saveDefinition(.init(
            name: "R10Paused", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Task")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let transcriptURL = root.appendingPathComponent("brain/\(convID)/.system_generated/logs/transcript.jsonl")
        let failed = try await store1.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0", transcriptPath: transcriptURL.path)
            try execution.fail(invocationID: call.id, instance: dev, nativeTurnID: "step-0", reason: "Connection failed")
        }
        _ = try writeAGYTranscript(
            root: root, conversationID: convID,
            turns: [(prompt: failed.invocations[0].submissionText(pluginID: "antigravity"), answer: nil)]
        )

        let gate2 = AgentWorkflowInputGate()
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate2)
        let recovery = AgentWorkflowResultRecovery(store: store2, inspect: { $0 }, provider: { self.makePlugin($0) }, originalProcessHasExited: { _ in false })
        let ingressReady = LockIsolated(false)
        let skipCalls = LockIsolated(0)
        let scheduled = LockIsolated<[UUID]>([])
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [skipCalls.value > 0 ? obsReady : obsUnavailable] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value },
            skipRetryFeedback: { _, claim, authorize in
                skipCalls.withValue { $0 += 1 }
                _ = try await authorize()
                try gate2.validate(claim)
                return true
            },
            isIngressReady: { ingressReady.value }
        )

        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            // While ingress is NOT ready, even past backoff: zero rating skip, `.notAttempted` preserved, zero resume!
            try await service2.checkActiveRuns()
            clock.withValue { $0 = $0.addingTimeInterval(15) }
            try await service2.checkActiveRuns()
            let blocked = try #require(try await store2.snapshot().runs.first)
            #expect(blocked.status == .paused)
            #expect(blocked.invocations[0].retryFeedbackSkipState == .notAttempted)
            #expect(skipCalls.value == 0 && scheduled.value.isEmpty)

            // Once ingress becomes ready: backoff arms and then skips rating once & resumes!
            ingressReady.setValue(true)
            try await service2.checkActiveRuns()
            clock.withValue { $0 = $0.addingTimeInterval(15) }
            try await service2.checkActiveRuns()
            let resumed = try #require(try await store2.snapshot().runs.first)
            #expect(resumed.status == .running)
            #expect(resumed.invocations[0].retryFeedbackSkipState == .attempted)
            #expect(skipCalls.value == 1 && scheduled.value == [run.id])
        }
    }

    @Test("R12: Active background task survives transient inspection or empty initial catalog during startup grace, but switched process pauses immediately", arguments: ["inspection-unavailable", "empty-catalog", "process-switched"])
    func r12ActiveBackgroundWorkSurvivesTransientInspectionUnavailable(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r12-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let convID = UUID().uuidString.lowercased()
        let obs = makeObservation(pluginID: "antigravity", pid: 581, runtimeID: "rt-581", paneID: "%1", conversationID: convID, displayName: "AGY")
        let switchedObs = makeObservation(pluginID: "antigravity", pid: 589, runtimeID: "rt-589", paneID: "%1", paneUUID: obs.workspacePane.paneID, conversationID: convID, displayName: "AGY")
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let dev = try await store1.reconcile([obs])[0]
        let step = AgentWorkflowNode(name: "Build", agentInstanceID: dev.id)
        let def = try await store1.saveDefinition(.init(
            name: "R12", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Build")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: testRoomID
        )
        let started = try await store1.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: clock.value)
            try execution.didWrite(invocationID: call.id)
            let path = root.appendingPathComponent("brain/\(convID)/.system_generated/logs/transcript.jsonl").path
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0", transcriptPath: path)
        }
        let transcriptURL = try writeAGYTranscript(
            root: root, conversationID: convID,
            turns: [(prompt: started.invocations[0].submissionText(pluginID: "antigravity"), answer: "Working in background")],
            status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1
        )
        _ = try await store1.recordCompletionEvidence(.init(
            runID: run.id, invocation: started.invocations[0], instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcriptURL.path, text: "Working in background", hasPendingWork: true),
            hookStartedAt: clock.value
        ))

        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let transientActive = LockIsolated(true)
        let recovery = AgentWorkflowResultRecovery(
            store: store2,
            inspect: { $0 },
            inspectActiveSession: { instance in
                if mode == "inspection-unavailable", transientActive.value {
                    throw AgentWorkflowInspectionUnavailable()
                }
                return instance
            },
            provider: { self.makePlugin($0) },
            originalProcessHasExited: { _ in false }
        )
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in
                switch mode {
                case "empty-catalog":
                    return transientActive.value ? [] : [obs]
                case "process-switched":
                    return [switchedObs]
                default:
                    return [obs]
                }
            },
            schedule: { _ in },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            try await service2.checkActiveRuns()
            if mode == "process-switched" {
                // Switched process on same agentID fails closed immediately without waiting 60s!
                let paused = try #require(try await store2.snapshot().runs.first)
                #expect(paused.status == .paused && paused.restartRecoveryPending == nil)
            } else {
                // Poll 1: transient inspection unavailable OR empty initial catalog -> stays Recovering!
                let waiting = try #require(try await store2.snapshot().runs.first)
                #expect(waiting.status == .paused && waiting.restartRecoveryPending == true)

                // Poll 2: scan/inspection recovers -> restores `.running` cleanly!
                transientActive.setValue(false)
                clock.withValue { $0 = $0.addingTimeInterval(10) }
                try await service2.checkActiveRuns()
                let recovered = try #require(try await store2.snapshot().runs.first)
                #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
                #expect(recovered.invocations[0].status == .running)
            }
        }
    }

    @Test("AC3 + Supplemental Ruling #1: Approved pre-write action with artifacts delivers once via Runner when valid and blocks with zero writes when tampered", arguments: [false, true])
    func ac3ApprovedPreWriteWithArtifactsVerifiesAtSendBoundary(tamperArtifact: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac3-runner-\(tamperArtifact)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repoDir = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        let artifactFile = repoDir.appendingPathComponent("release.bin")
        let payload = Data("release-v2".utf8)
        try payload.write(to: artifactFile)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let commit = String(repeating: "a", count: 40)
        let manifest = AgentWorkflowCandidate(
            target: "prod", commit: commit, evidence: "tests passed", risk: "low", rollback: "revert tag",
            artifacts: [.init(path: "release.bin", sha256: digest)]
        )
        let manifestText = try #require(String(bytes: JSONEncoder().encode(manifest), encoding: .utf8))

        let ledgerURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let obsVerifier = makeObservation(pid: 590, runtimeID: "rt-590", paneID: "%0", displayName: "Verifier", workingDirectory: repoDir.path)
        let obs = makeObservation(pid: 591, runtimeID: "rt-591", paneID: "%1", displayName: "Publisher", workingDirectory: repoDir.path)
        let clock = LockIsolated(baseNow)

        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let reconciled = try await store1.reconcile([obsVerifier, obs])
        let verifier = reconciled[0]
        let pub = reconciled[1]
        let prepNode = AgentWorkflowNode(name: "Verifier", agentInstanceID: verifier.id)
        let gateNode = AgentWorkflowNode(name: "Approve Publish", approval: "Approve release publish", requiresArtifacts: true)
        var actionNode = AgentWorkflowNode(name: "Publish", agentInstanceID: pub.id, input: .init(text: "Publish now"))
        actionNode.approvalID = gateNode.id
        let actionNodeID = actionNode.id
        let def = try await store1.saveDefinition(.init(
            name: "ProtectedArtifacts", hostID: hostID, nodes: [prepNode, gateNode, actionNode],
            edges: [.init(source: prepNode.id, target: gateNode.id), .init(source: gateNode.id, target: actionNodeID)],
            entryNodeID: prepNode.id, initialInput: .init(text: "Release")
        ), expectedRevision: nil)
        let run = try await store1.start(
            definitionID: def.id, expectedRevision: def.revision, requestID: UUID(),
            now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(600),
            startRoomID: testRoomID
        )
        _ = try await store1.update(runID: run.id) { execution in
            let prepCall = try execution.prepareInvocation(nodeID: prepNode.id, now: clock.value)
            try execution.beginWriting(invocationID: prepCall.id, instance: verifier, now: clock.value)
            try execution.didWrite(invocationID: prepCall.id)
            try execution.accept(invocationID: prepCall.id, instance: verifier, nativeTurnID: "turn-prep", transcriptPath: "/tmp/prep.jsonl")
            _ = try execution.succeed(
                .init(invocationID: prepCall.id, nativeTurnID: "turn-prep", text: manifestText, completedAt: clock.value, candidateVerified: true),
                instance: verifier, now: clock.value
            )
            let gateCall = try execution.prepareInvocation(nodeID: gateNode.id, now: clock.value)
            try execution.decideApproval(id: gateCall.id, approve: true, live: pub, now: clock.value)
            _ = try execution.prepareInvocation(nodeID: actionNodeID, now: clock.value)
        }

        if tamperArtifact {
            try Data("tampered!".utf8).write(to: artifactFile)
        }

        let gate2 = AgentWorkflowInputGate()
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate2)
        let recovery = AgentWorkflowResultRecovery(store: store2, inspect: { $0 }, provider: { self.makePlugin($0) }, originalProcessHasExited: { _ in false })
        let writes = LockIsolated(0)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store2,
                gate: gate2,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { $0 },
                submit: { _, _, _, validate, _ in
                    try validate { writes.withValue { $0 += 1 } }
                },
                onFailure: { Issue.record("\($0)") }
            ).transport
        }
        let runner = AgentWorkflowRunner(store: store2, transport: transport, now: { clock.value }, onFailure: { Issue.record("\($0)") })
        let service2 = AgentWorkflowService(
            store: store2,
            scan: { _ in [obsVerifier, obs] },
            schedule: { id in await runner.schedule(runID: id) },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { clock.value }
        )

        try await withDependencies {
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("rev-parse") {
                    return .init(exitCode: 0, stdout: Data((commit + "\n").utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            try await service2.checkActiveRuns()
            if tamperArtifact {
                let paused = try #require(try await store2.snapshot().runs.first)
                #expect(paused.status == .paused && paused.restartRecoveryPending == nil)
                #expect(writes.value == 0)
            } else {
                for _ in 0..<200 {
                    if try await store2.snapshot().runs.first?.invocations.last?.status == .awaitingAcceptance { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let sent = try #require(try await store2.snapshot().runs.first)
                #expect(sent.status == .running && sent.invocations.last?.status == .awaitingAcceptance)
                #expect(writes.value == 1)
            }
        }
        await runner.shutdown()
    }
}
