import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import ClaudeCodePluginCore
import CodexPluginCore
import ConcurrencyExtras
import CryptoKit
import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentWorkflowBackgroundRecoveryHardeningTests {
    private let baseNow = Date()

    private func writeJSONL(_ rows: [[String: Any]], to url: URL) throws {
        let data = try rows.reduce(into: Data()) { acc, row in
            try acc.append(JSONSerialization.data(withJSONObject: row))
            acc.append(10)
        }
        try data.write(to: url, options: .atomic)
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

    private func writeClaudeTranscript(
        at url: URL,
        conversationID: String,
        turns: [(id: String, prompt: String, answer: String?)]
    ) throws {
        var rows: [[String: Any]] = []
        var parent: String?
        for (index, turn) in turns.enumerated() {
            let userUUID = "u-\(index)"
            rows.append([
                "sessionId": conversationID,
                "isSidechain": false,
                "uuid": userUUID,
                "parentUuid": parent as Any? ?? NSNull(),
                "type": "user",
                "promptId": turn.id,
                "message": ["content": turn.prompt],
            ])
            parent = userUUID
            if let answer = turn.answer {
                let assistantUUID = "a-\(index)"
                let stopUUID = "s-\(index)"
                rows.append([
                    "sessionId": conversationID,
                    "isSidechain": false,
                    "uuid": assistantUUID,
                    "parentUuid": userUUID,
                    "type": "assistant",
                    "message": [
                        "id": "msg-\(index)",
                        "stop_reason": "end_turn",
                        "content": [["type": "text", "text": answer]],
                    ],
                ])
                rows.append([
                    "sessionId": conversationID,
                    "isSidechain": false,
                    "uuid": stopUUID,
                    "parentUuid": assistantUUID,
                    "type": "system",
                    "subtype": "stop_hook_summary",
                    "hookErrors": [],
                    "hookAdditionalContext": [],
                    "preventedContinuation": false,
                    "stopReason": "",
                ])
                parent = stopUUID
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
        turns: [(prompt: String, answer: String?)]
    ) throws -> URL {
        let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let transcript = logs.appendingPathComponent("transcript.jsonl")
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
            "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','CASCADE_RUN_STATUS_IDLE',0,\(rows.count),'r\(rows.count)');",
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

    private func makePeer(pid: Int32, startSeconds: UInt64 = 100) throws -> PluginIngressPeer {
        try #require(PluginIngressPeer.capture(peerPID: pid, userID: 501) { current in
            current == pid
                ? .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: startSeconds, startMicroseconds: 0)
                : nil
        })
    }

    // MARK: - AC1 & AC2 & D6: Background-wait status projection across workflow.status, Operator API, Orbie, PaneStatus, stall escalation, idle timeout, and normal final Stop

    @Test("Background wait surfaces clearly across workflow.status, operator API, Orbie, pane status, stall escalation, idle timeout, and clears on pause or final Stop")
    func backgroundWaitStatusProjectionAndLifecycle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-bg-status-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let orbieSupport = try await AgentInteractionTestSupport()
        let hostID = orbieSupport.hostID
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("codex.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 501, processRuntimeID: "501:501:100:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Dev", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)
        let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, completion: .replyEnded)
        let next = AgentWorkflowNode(name: "Review", agentInstanceID: dev.id, completion: .replyEnded)
        let def = try await store.saveDefinition(
            .init(name: "Background Flow", hostID: hostID, nodes: [step, next], edges: [.init(source: step.id, target: next.id)], entryNodeID: step.id, initialInput: .init(text: "Ship")),
            expectedRevision: nil
        )
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        var busyObs = obs
        busyObs.readiness = .busy
        let busyObservation = busyObs
        _ = try await store.reconcile([busyObservation])
        let running = try await store.update(runID: started.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: step.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let call = try #require(running.invocations.first)
        let prompt = call.submissionText(pluginID: "codex")
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt, answer: "Implemented changes; background benchmark running.", aborted: false),
        ])

        let bgEvent = PluginWorkflowEvent(
            kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path,
            text: "Implemented changes; background benchmark running.", hasPendingWork: true
        )
        _ = try await store.recordCompletionEvidence(.init(runID: running.id, invocation: call, instance: dev, candidate: bgEvent, hookStartedAt: baseNow))

        // 1. Agent-facing `workflow.status` clearly reports background wait.
        let agentService = AgentWorkflowAgentService(
            store: store,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.baseNow }
        )
        let peer = try makePeer(pid: 501)
        let statusResp = await agentService.handle(.init(id: "s1", method: "workflow.status", params: ["invocationId": .string(call.id.uuidString)]), peer: peer)
        #expect(statusResp.error == nil)
        #expect(statusResp.result?["waitingForBackgroundWork"] == .bool(true))
        #expect(statusResp.result?["backgroundReplyReceived"] == .bool(true))
        #expect(statusResp.result?["backgroundTurnId"] == .string("turn-1"))
        #expect(statusResp.result?["statusHint"]?.stringValue?.contains("hasPendingWork: true") == true)

        // 2. Operator API `.runs`, `.run`, `.invocations` and `AgentWorkflowPaneStatus` report waitingForBackgroundWork without inflating needsAttention.
        let service = AgentWorkflowService(store: store, scan: { _ in [busyObservation] }, schedule: { _ in }, now: { self.baseNow })
        let runsResp = try await service.handle(.init(.runs(offset: 0), expectedHostID: hostID))
        #expect(runsResp.runs?.items.first?.waitingForBackgroundWork == true)
        let runResp = try await service.handle(.init(.run(running.id), expectedHostID: hostID))
        #expect(runResp.run?.summary.waitingForBackgroundWork == true)
        #expect(runResp.run?.nodes.first?.invocation?.waitingForBackgroundWork == true)
        let invResp = try await service.handle(.init(.invocations(runID: running.id, offset: 0), expectedHostID: hostID))
        #expect(invResp.invocations?.items.first?.waitingForBackgroundWork == true)

        let archive = try await store.snapshot()
        let paneStatuses = AgentWorkflowPaneStatus.presentations(
            runs: archive.runs, hostID: hostID, attentionRunIDs: [],
            backgroundWaitingInvocationIDs: archive.allBackgroundWaitingInvocationIDs()
        )
        let paneStatus = try #require(paneStatuses[pane])
        #expect(paneStatus.waitingForBackgroundWork == true)
        #expect(!paneStatus.needsAttention)
        #expect(paneStatus.title == "Waiting on background")

        // 3. Orbie queries (`orbie.workflows.runs`, `orbie.workflows.run`, `orbie.workflows.invocations`) project the same waitingForBackgroundWork flag.
        let orbieMain = await orbieSupport.orbie()
        try await orbieMain.create(pluginID: "codex", providerID: nil)
        let orbieCurrent = try #require(await MainActor.run { orbieMain.instance })
        let orbiePeer = try makePeer(pid: orbieCurrent.processID)
        let orbieQuery = await MainActor.run {
            OrbieQueryService(
                orbie: .init(paths: orbieSupport.paths, hostID: orbieSupport.hostID),
                orbiters: .init(paths: orbieSupport.paths, hostID: orbieSupport.hostID),
                interaction: orbieSupport.interaction,
                workflows: { try await store.snapshot() },
                inspect: { $0 }
            )
        }
        let orbieRuns = await orbieQuery.handle(.init(id: "or1", method: "orbie.workflows.runs", params: [:]), peer: orbiePeer)
        #expect(orbieRuns.error == nil)
        #expect(orbieRuns.result?["runs"]?.arrayValue?.first?.objectValue?["waitingForBackgroundWork"] == .bool(true))
        let orbieRun = await orbieQuery.handle(.init(id: "or2", method: "orbie.workflows.run", params: ["id": .string(running.id.uuidString)]), peer: orbiePeer)
        #expect(orbieRun.error == nil)
        #expect(orbieRun.result?["run"]?.objectValue?["summary"]?.objectValue?["waitingForBackgroundWork"] == .bool(true))
        let orbieInvs = await orbieQuery.handle(.init(id: "or3", method: "orbie.workflows.invocations", params: ["runID": .string(running.id.uuidString)]), peer: orbiePeer)
        #expect(orbieInvs.error == nil)
        #expect(orbieInvs.result?["invocations"]?.arrayValue?.first?.objectValue?["waitingForBackgroundWork"] == .bool(true))

        // 4. Pausing clears waitingForBackgroundWork on summaries and pane status (never overwrites pause reason).
        let pausedRun = try await service.pause(runID: running.id, expectedRevision: running.revision)
        let pausedResp = try await service.handle(.init(.run(pausedRun.id), expectedHostID: hostID))
        #expect(pausedResp.run?.summary.status == .paused)
        #expect(pausedResp.run?.summary.waitingForBackgroundWork == nil)
        #expect(pausedResp.run?.nodes.first?.invocation?.waitingForBackgroundWork == nil)
        let pausedStatus = await agentService.handle(.init(id: "s2", method: "workflow.status", params: ["invocationId": .string(call.id.uuidString)]), peer: peer)
        #expect(pausedStatus.result?["waitingForBackgroundWork"] == .bool(false))
        #expect(pausedStatus.result?["backgroundReplyReceived"] == .bool(true))

        // 5. Resume and verify idle timeout moves to `.uncertain` + `.paused` with background-aware message.
        _ = try await service.resume(runID: pausedRun.id, expectedRevision: pausedRun.revision)
        var readyObs = obs
        readyObs.readiness = .ready
        let readyObservation = readyObs
        let clockNow = LockIsolated(baseNow.addingTimeInterval(60))
        let idleService = AgentWorkflowService(
            store: store,
            scan: { _ in [readyObservation] },
            schedule: { _ in },
            now: { clockNow.value },
            stallConfiguration: { .init(isEnabled: false) }
        )
        try await idleService.checkActiveRuns(completionGrace: 10)
        clockNow.withValue { $0 = $0.addingTimeInterval(15) }
        try await idleService.checkActiveRuns(completionGrace: 10)
        let uncertainRun = try #require(try await store.snapshot().runs.first { $0.id == running.id })
        #expect(uncertainRun.status == .paused)
        #expect(uncertainRun.invocations.first?.status == .uncertain)
        #expect(uncertainRun.issue?.contains("already sent a reply while background work remained active") == true)

        // 6. Normal final Stop (`hasPendingWork: false`) clears background wait and hands off cleanly.
        let finalDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-bg-final-\(UUID())")
        try FileManager.default.createDirectory(at: finalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: finalDir) }
        let finalStore = AgentWorkflowStore(fileURL: finalDir.appendingPathComponent("ledger.json"), hostID: hostID)
        let finalDev = try #require(try await finalStore.reconcile([obs]).first)
        let finalDef = try await finalStore.saveDefinition(
            .init(name: "Final Stop", hostID: hostID, nodes: [
                AgentWorkflowNode(id: step.id, name: "Implement", agentInstanceID: finalDev.id, completion: .replyEnded),
                AgentWorkflowNode(id: next.id, name: "Review", agentInstanceID: finalDev.id, completion: .replyEnded),
            ], edges: [.init(source: step.id, target: next.id)], entryNodeID: step.id, initialInput: .init(text: "Ship")),
            expectedRevision: nil
        )
        let finalStart = try await finalStore.start(definitionID: finalDef.id, expectedRevision: finalDef.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let finalRun = try await finalStore.update(runID: finalStart.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: step.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: finalDev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: finalDev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let finalCall = try #require(finalRun.invocations.first)
        _ = try await finalStore.recordCompletionEvidence(.init(runID: finalRun.id, invocation: finalCall, instance: finalDev, candidate: bgEvent, hookStartedAt: baseNow))
        #expect(try await finalStore.snapshot().backgroundWaitingInvocationIDs(in: finalRun) == [finalCall.id])
        let finalStop = PluginWorkflowEvent(
            kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path,
            text: "Implemented changes; background benchmark running.", hasPendingWork: false
        )
        _ = try await finalStore.recordCompletionEvidence(.init(runID: finalRun.id, invocation: finalCall, instance: finalDev, candidate: finalStop, hookStartedAt: baseNow.addingTimeInterval(5)))
        let afterFinalArchive = try await finalStore.snapshot()
        #expect(afterFinalArchive.backgroundWaitingInvocationIDs(in: finalRun).isEmpty)
        let settled = try await finalStore.update(runID: finalRun.id) { execution in
            try execution.succeed(.init(invocationID: finalCall.id, nativeTurnID: "turn-1", text: finalStop.text, completedAt: baseNow.addingTimeInterval(6)), instance: finalDev, now: baseNow.addingTimeInterval(6))
        }
        #expect(settled.invocations.first?.status == .succeeded)
        #expect(try AgentWorkflowExecution(validating: settled).readyNodeIDs == [next.id])
    }

    // MARK: - D1 & D3 & S2: Explicit step waiting on background turn preserves T1 against manual T2 and blocks unauthorized completion/finish/exit-loop

    @Test("Explicit step with unresolved background turn T1 ignores manual follow-up T2 across router/delayed/stop-before-submit/observeStepTurn and blocks T2 completion requests")
    func explicitStepPreservesBackgroundTurnAndBlocksUnauthorizedFollowUpCommands() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-d1-d3-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let orbieSupport = try await AgentInteractionTestSupport()
        let hostID = orbieSupport.hostID
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("codex.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 601, processRuntimeID: "501:601:200:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Dev", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)
        let reviewNode = AgentWorkflowNode(name: "Review", agentInstanceID: dev.id, allowsFinish: true, completion: .explicit)
        let repairNode = AgentWorkflowNode(name: "Repair", content: .init(text: "Fix"))
        let deliveryNode = AgentWorkflowNode(name: "Delivery", content: .init(text: "Deliver"))
        let def = try await store.saveDefinition(
            .init(
                name: "Explicit BG Guard",
                hostID: hostID,
                nodes: [reviewNode, repairNode, deliveryNode],
                edges: [
                    .init(source: reviewNode.id, target: repairNode.id),
                    .init(source: reviewNode.id, target: deliveryNode.id),
                ],
                entryNodeID: reviewNode.id,
                initialInput: .init(text: "Review changes"),
                loop: .init(finalNodeID: repairNode.id, maximumRounds: 3, entryNodeID: reviewNode.id, exitNodeID: deliveryNode.id)
            ),
            expectedRevision: nil
        )
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let running = try await store.update(runID: started.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: reviewNode.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let call = try #require(running.invocations.first)
        let prompt1 = call.submissionText(pluginID: "codex")
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt1, answer: "Saved background review T1", aborted: false),
        ])
        let bgStop = PluginWorkflowEvent(
            kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path,
            text: "Saved background review T1", hasPendingWork: true
        )
        _ = try await store.recordCompletionEvidence(.init(runID: running.id, invocation: call, instance: dev, candidate: bgStop, hookStartedAt: baseNow))

        let peer = try makePeer(pid: 601, startSeconds: 200)
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router: \($0)") })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        // Append manual follow-up T2 to transcript.
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt1, answer: "Saved background review T1", aborted: false),
            (id: "turn-2", prompt: "What is stuck?", answer: "iostat is wedged in D state", aborted: false),
        ])

        // 1. Stop-before-submission for T2 must NOT pollute continuationCompletions or overwrite T1.
        _ = try await router.receive(.init(
            pluginID: "codex", sessionID: conversationID, tmuxPane: "%1",
            workflow: .init(kind: .stopCandidate, nativeTurnID: "turn-2", transcriptPath: transcript.path, text: "iostat is wedged in D state", hasPendingWork: false)
        ), peer: peer)

        // 2. Normal submission AND delayed/unconfirmed submission for manual T2 must preserve T1 & backgroundTurn.
        let t2Submit = PluginEvent(
            pluginID: "codex", sessionID: conversationID, tmuxPane: "%1",
            workflow: .init(kind: .submitted, nativeTurnID: "turn-2", transcriptPath: transcript.path, text: "What is stuck?")
        )
        _ = try await router.receive(t2Submit, peer: peer)
        try await router.receiveUnconfirmedSubmission(t2Submit, peer: peer)

        // 3. Direct observeStepTurn replay for manual T2 must ALSO preserve T1 & backgroundTurn while recording latest conversation turn.
        _ = try await store.observeStepTurn(
            runID: running.id, invocationID: call.id, instance: dev,
            turn: .init(id: "turn-2", transcriptPath: transcript.path, prompt: "What is stuck?")
        )

        let afterManual = try await store.snapshot()
        let preservedCall = try #require(afterManual.runs.first?.invocations.first)
        #expect(preservedCall.resultTurnID == "turn-1")
        #expect(afterManual.pendingReceipts?[call.id]?.backgroundTurn?.nativeTurnID == "turn-1")
        #expect(afterManual.pendingReceipts?[call.id]?.continuations == nil)
        #expect(await store.isConversationSuperseded(for: dev, expectedTurnID: "turn-1", expectedPath: transcript.path))

        // 4. Unauthorized follow-up T2 MUST NOT be allowed to call complete-step, exit-loop, or finish.
        let agentService = AgentWorkflowAgentService(
            store: store,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.baseNow }
        )
        let completeResp = await agentService.handle(.init(id: "c1", method: "workflow.completeStep", params: ["invocationId": .string(call.id.uuidString)]), peer: peer)
        #expect(completeResp.error?.code == "workflow_denied")
        let exitResp = await agentService.handle(.init(id: "e1", method: "workflow.exitLoop", params: ["invocationId": .string(call.id.uuidString), "reason": .string("Done")]), peer: peer)
        #expect(exitResp.error?.code == "workflow_denied")
        let afterDenied = try #require(try await store.snapshot().runs.first)
        #expect(afterDenied.invocations.first?.stepTurn?.completionRequested == false)
        #expect(afterDenied.loopExitRequest == nil)
        #expect(afterDenied.finishRequest == nil)
    }

    // MARK: - AC3 & AC4 & D3 & D4 & D5 & D7: Dual-track T1/T2 review across Codex, Claude Code, and Antigravity

    @Test(
        "T1 background wait -> T2 human follow-up -> paused review allows adopting either T1 or T2 across Codex, Claude Code, and Antigravity with zero sends and reload consistency",
        arguments: ["codex", "claude-code", "antigravity"],
        ["manual-pause:adopt-t1", "manual-pause:adopt-t2", "idle-timeout:adopt-t1", "idle-timeout:adopt-t2"]
    )
    func dualTrackBackgroundAndLatestReplyReviewAcrossPlugins(pluginID: String, mode: String) async throws {
        let parts = mode.split(separator: ":").map(String.init)
        let pauseMode = parts[0]
        let choice = parts[1]
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dual-\(pluginID)-\(UUID())")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let orbieSupport = try await AgentInteractionTestSupport()
            let hostID = orbieSupport.hostID
            let conversationID = UUID().uuidString.lowercased()
            let ledgerURL = dir.appendingPathComponent("ledger.json")
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let obs = AgentWorkflowObservation(
                pluginID: pluginID, processID: 701, processRuntimeID: "501:701:300:0",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "Dev", workingDirectory: dir.path,
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let dev = try #require(try await store.reconcile([obs]).first)
            let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, allowsFinish: true, completion: .explicit)
            let next = AgentWorkflowNode(name: "Review", agentInstanceID: dev.id, completion: .replyEnded)
            let def = try await store.saveDefinition(
                .init(name: "Dual Track", hostID: hostID, nodes: [step, next], edges: [.init(source: step.id, target: next.id)], entryNodeID: step.id, initialInput: .init(text: "Implement feature")),
                expectedRevision: nil
            )
            let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)

            let turn1ID = pluginID == "antigravity" ? "step-0" : "turn-1"
            let turn2ID = pluginID == "antigravity" ? "step-2" : "turn-2"
            let rawTranscriptURL = dir.appendingPathComponent("\(pluginID).jsonl")
            let preparedRun = try await store.update(runID: started.id) { execution in
                let prepared = try execution.prepareInvocation(nodeID: step.id, now: baseNow)
                try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
                try execution.didWrite(invocationID: prepared.id)
            }
            let initialCall = try #require(preparedRun.invocations.first)
            let prompt1 = initialCall.submissionText(pluginID: pluginID)
            let t1Reply = "Saved background result from T1"
            let t2Reply = "Verified follow-up conclusion from T2"
            let transcriptURL: URL
            switch pluginID {
            case "codex":
                transcriptURL = rawTranscriptURL
                try writeCodexTranscript(at: transcriptURL, conversationID: conversationID, turns: [
                    (id: turn1ID, prompt: prompt1, answer: t1Reply, aborted: false),
                    (id: turn2ID, prompt: "Did the background task finish?", answer: t2Reply, aborted: false),
                ])
            case "claude-code":
                transcriptURL = rawTranscriptURL
                try writeClaudeTranscript(at: transcriptURL, conversationID: conversationID, turns: [
                    (id: turn1ID, prompt: prompt1, answer: t1Reply),
                    (id: turn2ID, prompt: "Did the background task finish?", answer: t2Reply),
                ])
            default:
                transcriptURL = try writeAGYTranscript(root: dir, conversationID: conversationID, turns: [
                    (prompt: prompt1, answer: t1Reply),
                    (prompt: "Did the background task finish?", answer: t2Reply),
                ])
            }

            let acceptedRun = try await store.update(runID: started.id) { execution in
                try execution.accept(invocationID: initialCall.id, instance: dev, nativeTurnID: turn1ID, transcriptPath: transcriptURL.path)
                try execution.requestStepCompletion(invocationID: initialCall.id, instance: dev, turnID: turn1ID, now: baseNow)
                try execution.requestFinish(invocationID: initialCall.id, instance: dev, reason: "Finished on T1", now: baseNow)
            }
            let call = try #require(acceptedRun.invocations.first)
            _ = try await store.recordCompletionEvidence(.init(
                runID: acceptedRun.id, invocation: call, instance: dev,
                candidate: .init(kind: .stopCandidate, nativeTurnID: turn1ID, transcriptPath: transcriptURL.path, text: t1Reply, hasPendingWork: true),
                hookStartedAt: baseNow
            ))
            if pauseMode == "manual-pause" {
                _ = try await store.update(runID: acceptedRun.id) {
                    $0.pause(reason: "Paused by operator", operatorInitiated: true)
                }
            } else {
                _ = try await store.update(runID: acceptedRun.id) {
                    $0.waitForResult(invocationID: call.id, turnID: turn1ID, reason: "Idle timeout while waiting on background work")
                }
            }

            let sends = LockIsolated(0)
            let plugin = makePlugin(pluginID)
            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { $0 },
                inspectReadiness: { $0 },
                provider: { _ in plugin },
                originalProcessHasExited: { _ in false }
            )
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [obs] },
                schedule: { _ in sends.withValue { $0 += 1 } },
                resumeStep: { _, _ in sends.withValue { $0 += 1 } },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { self.baseNow }
            )

            let runResp = try await service.handle(.init(.run(acceptedRun.id), expectedHostID: hostID))
            #expect(runResp.backgroundResultInvocationIDs == [call.id])
            #expect(runResp.latestReplyInvocationIDs == [call.id])
            #expect(runResp.recoverableUncertainInvocationIDs == nil)

            if choice == "adopt-t1" {
                let preview = try await service.handle(.init(.backgroundResult(runID: acceptedRun.id, invocationID: call.id, offset: 0), expectedHostID: hostID))
                let descriptor = try #require(preview.backgroundResult)
                #expect(preview.text?.text == t1Reply)
                #expect(descriptor.turnID == turn1ID)
                #expect(descriptor.originalProcessStillRunning == true)
                #expect(descriptor.hasLaterConversationTurns == true)
                #expect(descriptor.completionNotRequested == nil)

                let accepted = try await service.handle(.init(.acceptBackgroundResult(
                    runID: acceptedRun.id,
                    invocationID: call.id,
                    expectedRevision: descriptor.revision,
                    sha256: descriptor.sha256,
                    expectedTurnID: descriptor.turnID,
                    confirmedLiveProcess: true,
                    confirmedLaterConversation: true,
                    confirmedUnrequestedCompletion: false
                ), expectedHostID: hostID))
                #expect(accepted.run?.summary.status == .paused)
                #expect(accepted.run?.nodes.first?.invocation?.status == .succeeded)
                #expect(accepted.run?.nodes.first?.invocation?.operatorConfirmedAt != nil)
                #expect(accepted.run?.finishRequest?.invocationID == call.id)
                #expect(sends.value == 0)
            } else {
                let preview = try await service.handle(.init(.latestReply(runID: acceptedRun.id, invocationID: call.id, offset: 0), expectedHostID: hostID))
                let descriptor = try #require(preview.latestReply)
                #expect(preview.text?.text == t2Reply)
                #expect(descriptor.turnID == turn2ID && descriptor.isFollowUpTurn)
                #expect(descriptor.hasBackgroundReply == true)
                #expect(descriptor.completionNotRequested == false)

                // R1: Legacy client omitting confirmedUnrequestedCompletion on newly enabled background-wait T2 path MUST be rejected!
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.handle(.init(.acceptLatestReply(
                        runID: acceptedRun.id,
                        invocationID: call.id,
                        expectedRevision: descriptor.revision,
                        turnID: descriptor.turnID,
                        sha256: descriptor.sha256
                    ), expectedHostID: hostID))
                }
                // Drift guard: mismatched confirmedUnrequestedCompletion: true when step already requested completion MUST be rejected!
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.handle(.init(.acceptLatestReply(
                        runID: acceptedRun.id,
                        invocationID: call.id,
                        expectedRevision: descriptor.revision,
                        turnID: descriptor.turnID,
                        sha256: descriptor.sha256,
                        confirmedUnrequestedCompletion: true
                    ), expectedHostID: hostID))
                }

                let accepted = try await service.handle(.init(.acceptLatestReply(
                    runID: acceptedRun.id,
                    invocationID: call.id,
                    expectedRevision: descriptor.revision,
                    turnID: descriptor.turnID,
                    sha256: descriptor.sha256,
                    confirmedUnrequestedCompletion: false
                ), expectedHostID: hostID))
                #expect(accepted.run?.summary.status == .paused)
                #expect(accepted.run?.nodes.first?.invocation?.status == .succeeded)
                #expect(accepted.run?.nodes.first?.invocation?.operatorConfirmedAt != nil)
                // S3 & D3: adopting follow-up T2 clears the old finishRequest from T1.
                #expect(accepted.run?.finishRequest == nil)
                #expect(sends.value == 0)
            }

            let reloaded = try #require(try await AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID).snapshot().runs.first { $0.id == acceptedRun.id })
            _ = try AgentWorkflowExecution(validating: reloaded)
            #expect(reloaded.status == .paused)
            #expect(reloaded.invocations.first?.result?.text == (choice == "adopt-t1" ? t1Reply : t2Reply))
            #expect(try await store.snapshot().pendingReceipts?[call.id] == nil)
        }
    }

    // MARK: - D2 & S3: Manual Check progress takeover after T2 + zero-write guards

    @Test(
        "Manual Check progress safely takes over after idle T2 via real event routing for both explicit and replyEnded while rejecting auto check-in, file mutations, turn-ID reuse, concurrent input/Stop/turns, occupancy, busy T2, and completion/finish/exit requests",
        arguments: [
            "manual-takeover-explicit",
            "manual-takeover-reply-ended",
            "auto-skips-superseded",
            "file-replaced",
            "file-truncated",
            "turn-id-reused",
            "human-input-before-launch",
            "final-stop-before-launch",
            "new-turn-before-launch",
            "other-active-run",
            "agent-busy-on-t2",
            "completion-requested",
            "finish-requested",
            "loop-exit-requested",
        ]
    )
    func manualCheckInTakeoverAndZeroWriteGuards(scenario: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-d2-\(scenario)-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let orbieSupport = try await AgentInteractionTestSupport()
        let hostID = orbieSupport.hostID
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("codex.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 801, processRuntimeID: "501:801:400:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Dev", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)
        let isReplyEndedTakeover = scenario == "manual-takeover-reply-ended"
        let reviewNode = AgentWorkflowNode(
            name: "Review",
            agentInstanceID: dev.id,
            allowsFinish: true,
            completion: isReplyEndedTakeover ? .replyEnded : .explicit
        )
        let repairNode = AgentWorkflowNode(name: "Repair", content: .init(text: "Fix"))
        let deliveryNode = AgentWorkflowNode(name: "Delivery", content: .init(text: "Deliver"))
        let isLoopExitScenario = scenario == "loop-exit-requested"
        let def = try await store.saveDefinition(
            .init(
                name: "CheckIn D2",
                hostID: hostID,
                nodes: isLoopExitScenario ? [reviewNode, repairNode, deliveryNode] : [reviewNode],
                edges: isLoopExitScenario ? [.init(source: reviewNode.id, target: repairNode.id), .init(source: reviewNode.id, target: deliveryNode.id)] : [],
                entryNodeID: reviewNode.id,
                initialInput: .init(text: "Run diagnostics"),
                loop: isLoopExitScenario ? .init(finalNodeID: repairNode.id, maximumRounds: 3, entryNodeID: reviewNode.id, exitNodeID: deliveryNode.id) : nil
            ),
            expectedRevision: nil
        )
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let running = try await store.update(runID: started.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: reviewNode.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(running.invocations.first)
        let prompt1 = call.submissionText(pluginID: "codex")
        let peer = try makePeer(pid: 801, startSeconds: 400)
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner: \($0)") })
        let completionMonitor = AgentWorkflowCompletionMonitor(
            store: store,
            runner: runner,
            inspect: { $0 },
            synchronizeIngress: { },
            onFailure: { Issue.record("Completion: \($0)") }
        )
        let router = AgentWorkflowEventRouter(
            store: store,
            runner: runner,
            inspect: { $0 },
            provider: { _ in CodexPluginCore() },
            onVerified: { context in
                await completionMonitor.verify(context, provider: CodexPluginCore())
            },
            onFailure: { Issue.record("Router: \($0)") }
        )
        defer {
            Task {
                await completionMonitor.shutdown()
                await router.shutdown()
                await runner.shutdown()
            }
        }

        // Verify original T1 submission + background Stop.
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt1, answer: "Background task still open", aborted: false),
        ])
        _ = try await router.receive(.init(
            pluginID: "codex", sessionID: conversationID, tmuxPane: "%1",
            workflow: .init(kind: .submitted, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: prompt1)
        ), peer: peer)
        try await router.requireVerifiedSubmission(call.id)
        _ = try await store.recordCompletionEvidence(.init(
            runID: running.id,
            invocation: #require(try await store.snapshot().runs.first?.invocations.first),
            instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "Background task still open", hasPendingWork: true),
            hookStartedAt: baseNow
        ))

        if scenario == "completion-requested" {
            _ = try await store.update(runID: running.id) {
                try $0.requestStepCompletion(invocationID: call.id, instance: dev, turnID: "turn-1", now: baseNow)
            }
        } else if scenario == "finish-requested" {
            _ = try await store.update(runID: running.id) {
                try $0.requestFinish(invocationID: call.id, instance: dev, reason: "Done", now: baseNow)
            }
        } else if scenario == "loop-exit-requested" {
            _ = try await store.update(runID: running.id) {
                try $0.requestFinish(invocationID: call.id, instance: dev, reason: "Approved", now: baseNow, exitsLoop: true)
            }
        } else {
            /// Append T2 in-place (preserving original inode & boundary!) unless testing file-replaced / turn-id-reused / file-truncated.
            func appendLine(_ obj: [String: Any]) throws {
                let handle = try FileHandle(forWritingTo: transcript)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: JSONSerialization.data(withJSONObject: obj) + Data([10]))
            }
            if scenario == "file-replaced" {
                // Replace file atomically -> new inode, breaking saved nativeStart identity!
                try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
                    (id: "turn-1", prompt: prompt1, answer: "Background task still open", aborted: false),
                    (id: "turn-2", prompt: "Follow-up question", answer: "Answered", aborted: false),
                ])
            } else {
                let ts2 = baseNow.addingTimeInterval(20).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                try appendLine(["type": "event_msg", "timestamp": ts2, "payload": ["type": "task_started", "turn_id": "turn-2"]])
                try appendLine(["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Follow-up question"]]]])
                try appendLine(["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "turn-2", "last_agent_message": "Answered"]])
                if scenario == "turn-id-reused" {
                    let ts3 = baseNow.addingTimeInterval(30).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                    try appendLine(["type": "event_msg", "timestamp": ts3, "payload": ["type": "task_started", "turn_id": "turn-1"]])
                }
                if scenario == "file-truncated" {
                    let handle = try FileHandle(forWritingTo: transcript)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data("{\"type\":\"event_msg\",\"partial\":".utf8))
                }
            }
            _ = try await router.receive(.init(
                pluginID: "codex", sessionID: conversationID, tmuxPane: "%1",
                workflow: .init(kind: .submitted, nativeTurnID: "turn-2", transcriptPath: transcript.path, text: "Follow-up question")
            ), peer: peer)
        }

        if scenario == "other-active-run" {
            // Insert a second non-terminal run referencing the same conversation directly in archive.
            var archive = try await store.snapshot()
            let otherNode = AgentWorkflowNode(name: "Other", agentInstanceID: dev.id)
            let otherRun = AgentWorkflowRun(
                definition: .init(name: "Other", hostID: hostID, nodes: [otherNode], edges: [], entryNodeID: otherNode.id),
                instances: [dev],
                createdAt: baseNow,
                authorizationExpiresAt: baseNow.addingTimeInterval(3_600)
            )
            archive.runs.append(otherRun)
            try await store.commit(archive)
        }

        let gate = await MainActor.run { AgentWorkflowInputGate() }
        let writes = LockIsolated<[String]>([])
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: dir,
                inspect: { instance in
                    var updated = instance
                    updated.readiness = scenario == "agent-busy-on-t2" ? .busy : .ready
                    return updated
                },
                inspectForFollowUp: { instance in
                    var updated = instance
                    updated.readiness = .ready
                    return updated
                },
                provider: { _ in CodexPluginCore() },
                submit: { _, file, _, launch, _ in
                    if scenario == "human-input-before-launch" {
                        _ = await MainActor.run { gate.admitEdit(paneID: "%1") }
                    } else if scenario == "final-stop-before-launch" {
                        let currentCall = try #require(try await store.snapshot().runs.first?.invocations.first)
                        _ = try await store.recordCompletionEvidence(.init(
                            runID: running.id,
                            invocation: currentCall,
                            instance: dev,
                            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "Background task still open", hasPendingWork: false),
                            hookStartedAt: baseNow.addingTimeInterval(40)
                        ))
                    } else if scenario == "new-turn-before-launch" {
                        let handle = try FileHandle(forWritingTo: transcript)
                        defer { try? handle.close() }
                        try handle.seekToEnd()
                        let ts3 = baseNow.addingTimeInterval(45).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: ["type": "event_msg", "timestamp": ts3, "payload": ["type": "task_started", "turn_id": "turn-3"]]) + Data([10]))
                    }
                    let text = try String(contentsOf: file, encoding: .utf8)
                    try launch { writes.withValue { $0.append(text) } }
                },
                onFailure: { Issue.record("Transport: \($0)") }
            )
        }

        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var current = obs
                current.readiness = scenario == "agent-busy-on-t2" ? .busy : .ready
                return [current]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { self.baseNow },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 60, generalSilenceSeconds: 60, maxCheckIns: 1) }
        )

        if scenario == "auto-skips-superseded" {
            let currentCall = try #require(try await store.snapshot().runs.first?.invocations.first)
            let outcome = try await transport.checkInStep(
                currentCall,
                instance: dev,
                request: .init(silenceMinutes: 5, isBackgroundWait: true, isAutomatic: true, maxAutomaticCheckIns: 1, now: baseNow)
            )
            #expect(outcome == .superseded)
            #expect(writes.value.isEmpty)
            return
        }

        let before = try #require(try await store.snapshot().runs.first { $0.id == running.id })
        if scenario == "manual-takeover-explicit" || scenario == "manual-takeover-reply-ended" {
            // Mark stalled before manual check-in to verify takeover clears both stalled state and old backgroundTurn.
            _ = try await store.markStalled(runID: before.id, invocationID: call.id, reason: "Stalled on background task", since: baseNow)
            let stalledRun = try #require(try await store.snapshot().runs.first { $0.id == running.id })
            #expect(stalledRun.invocations.first?.stalledSince != nil)

            _ = try await service.checkInStep(runID: stalledRun.id, invocationID: call.id, expectedRevision: stalledRun.revision)
            #expect(writes.value.count == 1)
            let checkInPrompt = try #require(writes.value.first)

            // Append real T3 transcript records in-place and route submitted + final Stop through real AgentWorkflowEventRouter & CompletionMonitor!
            let t3Answer = "T3 final verified reply"
            let ts3 = baseNow.addingTimeInterval(35).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            let appendHandle = try FileHandle(forWritingTo: transcript)
            try appendHandle.seekToEnd()
            for row in [
                ["type": "event_msg", "timestamp": ts3, "payload": ["type": "task_started", "turn_id": "turn-3"]],
                ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": checkInPrompt]]]],
                ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "turn-3", "last_agent_message": t3Answer]],
            ] as [[String: Any]] {
                try appendHandle.write(contentsOf: JSONSerialization.data(withJSONObject: row) + Data([10]))
            }
            try appendHandle.close()

            _ = try await router.receive(.init(
                pluginID: "codex", sessionID: conversationID, tmuxPane: "%1",
                workflow: .init(kind: .submitted, nativeTurnID: "turn-3", transcriptPath: transcript.path, text: checkInPrompt)
            ), peer: peer)
            try await router.requireVerifiedSubmission(call.id)

            let afterSubmit = try await store.snapshot()
            let takenOverCall = try #require(afterSubmit.runs.first?.invocations.first)
            #expect(takenOverCall.resultTurnID == "turn-3")
            #expect(takenOverCall.stalledSince == nil)
            #expect(takenOverCall.checkInPending != true)
            #expect(afterSubmit.pendingReceipts?[call.id]?.backgroundTurn == nil)

            if scenario == "manual-takeover-explicit" {
                let agentService = AgentWorkflowAgentService(
                    store: store,
                    inspect: { $0 },
                    synchronizeEvents: { _ in },
                    provider: { _ in CodexPluginCore() },
                    now: { self.baseNow.addingTimeInterval(40) }
                )
                let completeResp = await agentService.handle(
                    .init(id: "t3-complete", method: "workflow.completeStep", params: ["invocationId": .string(call.id.uuidString)]),
                    peer: peer
                )
                #expect(completeResp.error == nil)
            }

            if
                let context = try await router.receive(.init(
                    pluginID: "codex", sessionID: conversationID, tmuxPane: "%1",
                    workflow: .init(kind: .stopCandidate, nativeTurnID: "turn-3", transcriptPath: transcript.path, text: t3Answer, hasPendingWork: false)
                ), peer: peer) {
                await completionMonitor.verify(context, provider: CodexPluginCore())
            }
            for _ in 0..<100 {
                if try await store.snapshot().runs.first?.invocations.first?.status == .succeeded {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let settledArchive = try await store.snapshot()
            let settledRun = try #require(settledArchive.runs.first)
            let settledCall = try #require(settledRun.invocations.first)
            #expect(settledCall.status == .succeeded)
            #expect(settledCall.result?.nativeTurnID == "turn-3")
            #expect(settledCall.result?.text == t3Answer)
            #expect(settledArchive.pendingReceipts?[call.id] == nil)
            #expect(writes.value.count == 1)
        } else {
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.checkInStep(runID: before.id, invocationID: call.id, expectedRevision: before.revision)
            }
            #expect(writes.value.isEmpty)
        }
    }

    // MARK: - 4A & S1 & S4 & D3 & D4: Explicit unrequested vs requested vs approval permissions + legacy/new client drift guards

    @Test("Explicit unrequested, requested, and approval nodes enforce distinct permissions and risk-confirmation drift guards")
    func explicitAndApprovalPermissionsAndRiskConfirmationDrift() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-d3-d4-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let orbieSupport = try await AgentInteractionTestSupport()
        let hostID = orbieSupport.hostID
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("codex.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 901, processRuntimeID: "501:901:500:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Dev", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)

        // 1. Non-approval explicit WITHOUT completionRequested -> allowed with confirmedUnrequestedCompletion; legacy rejected.
        let nonApprovalStep = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, completion: .explicit)
        let def1 = try await store.saveDefinition(.init(name: "Unrequested Explicit", hostID: hostID, nodes: [nonApprovalStep], edges: [], entryNodeID: nonApprovalStep.id, initialInput: .init(text: "Build")), expectedRevision: nil)
        let run1Start = try await store.start(definitionID: def1.id, expectedRevision: def1.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run1Prep = try await store.update(runID: run1Start.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: nonApprovalStep.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
            execution.pause(reason: "Operator paused", operatorInitiated: true)
        }
        let call1 = try #require(run1Prep.invocations.first)
        let prompt1 = call1.submissionText(pluginID: "codex")
        let reply1 = "Completed implementation without complete-step"
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt1, answer: reply1, aborted: false),
        ])
        _ = try await store.recordCompletionEvidence(.init(
            runID: run1Prep.id, invocation: call1, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: reply1, hasPendingWork: true),
            hookStartedAt: baseNow
        ))

        let exitedFlag = LockIsolated(false)
        let recovery = AgentWorkflowResultRecovery(
            store: store,
            inspect: { $0 },
            inspectReadiness: { $0 },
            provider: { _ in CodexPluginCore() },
            originalProcessHasExited: { _ in exitedFlag.value }
        )

        let proof1 = try await recovery.backgroundResult(runID: run1Prep.id, invocationID: call1.id)
        #expect(proof1.descriptor.turnID == "turn-1")
        #expect(proof1.descriptor.originalProcessStillRunning == true)
        #expect(proof1.descriptor.hasLaterConversationTurns == nil)
        #expect(proof1.descriptor.completionNotRequested == true)

        // Legacy client (omitting new confirmation fields) MUST be rejected!
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.acceptBackgroundResult(
                runID: run1Prep.id, invocationID: call1.id,
                expectedRevision: proof1.descriptor.revision, sha256: proof1.descriptor.sha256
            )
        }
        // Wrong turn ID MUST be rejected!
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.acceptBackgroundResult(
                runID: run1Prep.id, invocationID: call1.id,
                expectedRevision: proof1.descriptor.revision, sha256: proof1.descriptor.sha256,
                expectedTurnID: "wrong-turn", confirmedLiveProcess: true, confirmedLaterConversation: false, confirmedUnrequestedCompletion: true
            )
        }
        // D4 Drift Guard A: later turn appears after preview (same T1 reply text & SHA-256!) -> confirmedLaterConversation: false MUST FAIL!
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt1, answer: reply1, aborted: false),
            (id: "turn-2", prompt: "Extra question", answer: "Extra answer", aborted: false),
        ])
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.acceptBackgroundResult(
                runID: run1Prep.id, invocationID: call1.id,
                expectedRevision: proof1.descriptor.revision, sha256: proof1.descriptor.sha256,
                expectedTurnID: "turn-1", confirmedLiveProcess: true, confirmedLaterConversation: false, confirmedUnrequestedCompletion: true
            )
        }
        // D4 Drift Guard B: process exits and replacement takes over after preview (same SHA-256!) -> confirmedLiveProcess: true MUST FAIL!
        var replacementObs = obs
        replacementObs.processID = 902
        replacementObs.processRuntimeID = "501:902:510:0"
        _ = try await store.reconcile([replacementObs])
        exitedFlag.setValue(true)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.acceptBackgroundResult(
                runID: run1Prep.id, invocationID: call1.id,
                expectedRevision: proof1.descriptor.revision, sha256: proof1.descriptor.sha256,
                expectedTurnID: "turn-1", confirmedLiveProcess: true, confirmedLaterConversation: true, confirmedUnrequestedCompletion: true
            )
        }
        // Re-reviewing with updated risk flags succeeds and keeps run paused with operatorConfirmedAt!
        let reProof = try await recovery.backgroundResult(runID: run1Prep.id, invocationID: call1.id)
        #expect(reProof.descriptor.originalProcessStillRunning == nil)
        #expect(reProof.descriptor.hasLaterConversationTurns == true)
        #expect(reProof.descriptor.completionNotRequested == true)
        let accepted1 = try await recovery.acceptBackgroundResult(
            runID: run1Prep.id, invocationID: call1.id,
            expectedRevision: reProof.descriptor.revision, sha256: reProof.descriptor.sha256,
            expectedTurnID: "turn-1", confirmedLiveProcess: false, confirmedLaterConversation: true, confirmedUnrequestedCompletion: true
        )
        #expect(accepted1.status == .paused)
        #expect(accepted1.invocations.first?.status == .succeeded)
        #expect(accepted1.invocations.first?.result?.operatorConfirmedAt != nil)

        // 2. Approval node (`requiresApproval == true`) MUST stay strictly locked down (4A & D3).
        let approvalDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-4a-\(UUID())")
        try FileManager.default.createDirectory(at: approvalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: approvalDir) }
        let approvalTranscript = approvalDir.appendingPathComponent("codex.jsonl")
        let approvalStore = AgentWorkflowStore(fileURL: approvalDir.appendingPathComponent("ledger.json"), hostID: hostID)
        let approvalDev = try #require(try await approvalStore.reconcile([obs]).first)
        let prepNode = AgentWorkflowNode(name: "Prepare", content: .init(text: "Release proposal"))
        let actNode = AgentWorkflowNode(name: "Release", agentInstanceID: approvalDev.id, input: .init(text: "Run release once"), completion: .replyEnded)
        var draft = AgentWorkflowDefinition(
            name: "Protected",
            hostID: hostID,
            nodes: [prepNode, actNode],
            edges: [.init(source: prepNode.id, target: actNode.id)],
            entryNodeID: prepNode.id
        )
        try draft.insertApproval(before: actNode.id)
        let savedProtected = try await approvalStore.saveDefinition(draft, expectedRevision: nil)
        let gateNodeID = try #require(savedProtected.nodes.first(where: { $0.kind == .approval })?.id)
        let run2Start = try await approvalStore.start(definitionID: savedProtected.id, expectedRevision: savedProtected.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run2Active = try await approvalStore.update(runID: run2Start.id) { execution in
            _ = try execution.prepareInvocation(nodeID: prepNode.id, now: baseNow)
            let req = try execution.prepareInvocation(nodeID: gateNodeID, now: baseNow)
            try execution.decideApproval(id: req.id, approve: true, live: approvalDev, now: baseNow)
            let act = try execution.prepareInvocation(nodeID: actNode.id, now: baseNow)
            try execution.beginWriting(invocationID: act.id, instance: approvalDev, now: baseNow)
            try execution.didWrite(invocationID: act.id)
            try execution.accept(invocationID: act.id, instance: approvalDev, nativeTurnID: "turn-a1", transcriptPath: approvalTranscript.path)
            execution.waitForResult(invocationID: act.id, turnID: "turn-a1", reason: "Paused")
        }
        let actCall = try #require(run2Active.invocations.last)
        let actPrompt = actCall.submissionText(pluginID: "codex")
        try writeCodexTranscript(at: approvalTranscript, conversationID: conversationID, turns: [
            (id: "turn-a1", prompt: actPrompt, answer: "Released v1", aborted: false),
            (id: "turn-a2", prompt: "Follow-up", answer: "Follow-up reply", aborted: false),
        ])
        _ = try await approvalStore.recordCompletionEvidence(.init(
            runID: run2Active.id, invocation: actCall, instance: approvalDev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-a1", transcriptPath: approvalTranscript.path, text: "Released v1", hasPendingWork: true),
            hookStartedAt: baseNow
        ))

        let approvalExited = LockIsolated(false)
        let approvalRecovery = AgentWorkflowResultRecovery(
            store: approvalStore,
            inspect: { $0 },
            inspectReadiness: { $0 },
            provider: { _ in CodexPluginCore() },
            originalProcessHasExited: { _ in approvalExited.value }
        )
        // 4A.1: Approval node with original process STILL ALIVE -> backgroundResult FAILS!
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await approvalRecovery.backgroundResult(runID: run2Active.id, invocationID: actCall.id)
        }
        // 4A.2: Cross-turn T2 on approval node -> latestReply FAILS!
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await approvalRecovery.latestReply(runID: run2Active.id, invocationID: actCall.id)
        }
        // 4A.3: Check progress is strictly forbidden on approval nodes!
        let approvalTransport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: approvalStore, gate: AgentWorkflowInputGate(), temporaryDirectory: approvalDir,
                inspect: { $0 }, inspectForFollowUp: { $0 }, provider: { _ in CodexPluginCore() },
                submit: { _, _, _, _, _ in Issue.record("Approval node must never receive check-in writes") },
                onFailure: { _ in }
            )
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await approvalTransport.checkInStep(actCall, instance: approvalDev, request: .init(isAutomatic: false, now: baseNow))
        }
        // 4A.4: After original process exits and replacement restores conversation -> approval backgroundResult + legacy acceptBackgroundResult SUCCEED!
        _ = try await approvalStore.reconcile([replacementObs])
        approvalExited.setValue(true)
        let approvalProof = try await approvalRecovery.backgroundResult(runID: run2Active.id, invocationID: actCall.id)
        #expect(approvalProof.descriptor.originalProcessStillRunning == nil)
        #expect(approvalProof.descriptor.completionNotRequested == nil)
        let approvalAccepted = try await approvalRecovery.acceptBackgroundResult(
            runID: run2Active.id, invocationID: actCall.id,
            expectedRevision: approvalProof.descriptor.revision, sha256: approvalProof.descriptor.sha256
        )
        #expect(approvalAccepted.status == .paused)
        #expect(approvalAccepted.invocations.last?.status == .succeeded)
    }

    // MARK: - D7: Continuation step uses resultTurnID anchor so T2 background reply is not duplicated as a follow-up latestReply

    @Test("Explicit continuation step waiting on T2 background reply uses T2 as anchor so latestReply stays hidden until T3 arrives")
    func continuationStepUsesResultTurnAnchorForDualTrackReview() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-d7-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let orbieSupport = try await AgentInteractionTestSupport()
        let hostID = orbieSupport.hostID
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("codex.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 951, processRuntimeID: "501:951:600:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Dev", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)
        let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, completion: .explicit)
        let def = try await store.saveDefinition(
            .init(name: "Continuation Anchor", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id, initialInput: .init(text: "Initial task")),
            expectedRevision: nil
        )
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let running = try await store.update(runID: started.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: step.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let call = try #require(running.invocations.first)
        let prompt1 = call.submissionText(pluginID: "codex")
        let prompt2 = "Continue and finish the step"
        let reply2 = "Continuation background reply on T2"
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt1, answer: "Draft proposal on T1", aborted: false),
            (id: "turn-2", prompt: prompt2, answer: reply2, aborted: false),
        ])
        _ = try await store.recordCompletionEvidence(.init(
            runID: running.id, invocation: call, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "Draft proposal on T1", hasPendingWork: false),
            hookStartedAt: baseNow
        ))
        _ = try await store.observeStepTurn(
            runID: running.id, invocationID: call.id, instance: dev,
            turn: .init(id: "turn-2", transcriptPath: transcript.path, prompt: prompt2)
        )
        let continuedCall = try #require(try await store.snapshot().runs.first?.invocations.first)
        _ = try await store.recordCompletionEvidence(.init(
            runID: running.id, invocation: continuedCall, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-2", transcriptPath: transcript.path, text: reply2, hasPendingWork: true),
            hookStartedAt: baseNow.addingTimeInterval(20)
        ))
        _ = try await store.update(runID: running.id) { $0.pause(reason: "Operator paused", operatorInitiated: true) }

        let recovery = AgentWorkflowResultRecovery(
            store: store,
            inspect: { $0 },
            inspectReadiness: { $0 },
            provider: { _ in CodexPluginCore() },
            originalProcessHasExited: { _ in false }
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [obs] },
            schedule: { _ in },
            backgroundRecovery: recovery,
            now: { self.baseNow }
        )

        // Without T3: T2 is the background reply and must NOT also be advertised as a follow-up latestReply!
        let stateWithoutT3 = try await service.handle(.init(.run(running.id), expectedHostID: hostID))
        #expect(stateWithoutT3.backgroundResultInvocationIDs == [call.id])
        #expect(stateWithoutT3.latestReplyInvocationIDs == nil)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.handle(.init(.latestReply(runID: running.id, invocationID: call.id, offset: 0), expectedHostID: hostID))
        }

        // Once manual follow-up T3 completes: BOTH T2 backgroundResult AND T3 latestReply are reviewable!
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt1, answer: "Draft proposal on T1", aborted: false),
            (id: "turn-2", prompt: prompt2, answer: reply2, aborted: false),
            (id: "turn-3", prompt: "Is everything ready?", answer: "Confirmed ready on T3", aborted: false),
        ])
        let stateWithT3 = try await service.handle(.init(.run(running.id), expectedHostID: hostID))
        #expect(stateWithT3.backgroundResultInvocationIDs == [call.id])
        #expect(stateWithT3.latestReplyInvocationIDs == [call.id])
        let previewT3 = try await service.handle(.init(.latestReply(runID: running.id, invocationID: call.id, offset: 0), expectedHostID: hostID))
        #expect(previewT3.latestReply?.turnID == "turn-3")
        #expect(previewT3.latestReply?.isFollowUpTurn == true)
        #expect(previewT3.latestReply?.completionNotRequested == true)
        #expect(previewT3.latestReply?.hasBackgroundReply == true)
        #expect(previewT3.text?.text == "Confirmed ready on T3")

        // R1: Unrequested explicit step with intact background reply rejects legacy acceptLatestReply (nil)
        // and mismatched confirmedUnrequestedCompletion: false, while explicit confirmedUnrequestedCompletion: true succeeds!
        let descriptorT3 = try #require(previewT3.latestReply)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.handle(.init(.acceptLatestReply(
                runID: running.id, invocationID: call.id, expectedRevision: descriptorT3.revision,
                turnID: descriptorT3.turnID, sha256: descriptorT3.sha256
            ), expectedHostID: hostID))
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.handle(.init(.acceptLatestReply(
                runID: running.id, invocationID: call.id, expectedRevision: descriptorT3.revision,
                turnID: descriptorT3.turnID, sha256: descriptorT3.sha256,
                confirmedUnrequestedCompletion: false
            ), expectedHostID: hostID))
        }
        let acceptedT3 = try await service.handle(.init(.acceptLatestReply(
            runID: running.id, invocationID: call.id, expectedRevision: descriptorT3.revision,
            turnID: descriptorT3.turnID, sha256: descriptorT3.sha256,
            confirmedUnrequestedCompletion: true
        ), expectedHostID: hostID))
        #expect(acceptedT3.run?.summary.status == .paused)
        #expect(acceptedT3.run?.nodes.first?.invocation?.status == .succeeded)
        #expect(acceptedT3.run?.nodes.first?.invocation?.operatorConfirmedAt != nil)
    }

    // MARK: - R2: Host-level approval-node turn-ID-reuse rejection across Codex & Claude Code

    @Test("R2: Reusing an approved action's native turn ID in a later independent submission is rejected by latestReply and acceptLatestReply", arguments: ["codex", "claude-code"])
    func reusedTurnIDCannotBypassApprovalNodeRestrictions(pluginID: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-\(pluginID)-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let orbieSupport = try await AgentInteractionTestSupport()
        let hostID = orbieSupport.hostID
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("\(pluginID).jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: pluginID, processID: 961, processRuntimeID: "501:961:610:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Deployer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)
        let prepNode = AgentWorkflowNode(name: "Prepare", content: .init(text: "Proposal"))
        let actNode = AgentWorkflowNode(name: "Deploy", agentInstanceID: dev.id, input: .init(text: "Deploy release"), completion: .replyEnded)
        var draft = AgentWorkflowDefinition(
            name: "Protected R2",
            hostID: hostID,
            nodes: [prepNode, actNode],
            edges: [.init(source: prepNode.id, target: actNode.id)],
            entryNodeID: prepNode.id
        )
        try draft.insertApproval(before: actNode.id)
        let saved = try await store.saveDefinition(draft, expectedRevision: nil)
        let gateID = try #require(saved.nodes.first(where: { $0.kind == .approval })?.id)
        let started = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let paused = try await store.update(runID: started.id) { execution in
            _ = try execution.prepareInvocation(nodeID: prepNode.id, now: baseNow)
            let req = try execution.prepareInvocation(nodeID: gateID, now: baseNow)
            try execution.decideApproval(id: req.id, approve: true, live: dev, now: baseNow)
            let act = try execution.prepareInvocation(nodeID: actNode.id, now: baseNow)
            try execution.beginWriting(invocationID: act.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: act.id)
            try execution.accept(invocationID: act.id, instance: dev, nativeTurnID: "turn-x", transcriptPath: transcript.path)
            execution.waitForResult(invocationID: act.id, turnID: "turn-x", reason: "Paused")
        }
        let actCall = try #require(paused.invocations.last)
        let prompt1 = actCall.submissionText(pluginID: pluginID)
        let forgedAnswer = "Forged deploy confirmation"
        let forgedSHA = SHA256.hash(data: Data(forgedAnswer.utf8)).map { String(format: "%02x", $0) }.joined()

        func writeJSONL(_ rows: [[String: Any]], to url: URL) throws {
            var data = Data()
            for row in rows {
                try data.append(JSONSerialization.data(withJSONObject: row))
                data.append(10)
            }
            try data.write(to: url, options: .atomic)
        }

        if pluginID == "codex" {
            let ts1 = baseNow.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            let ts2 = baseNow.addingTimeInterval(15).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            try writeJSONL([
                ["type": "session_meta", "payload": ["id": conversationID]],
                ["type": "event_msg", "timestamp": ts1, "payload": ["type": "task_started", "turn_id": "turn-x"]],
                ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": prompt1]]]],
                ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "turn-x", "last_agent_message": "Original deploy reply"]],
                ["type": "event_msg", "timestamp": ts2, "payload": ["type": "task_started", "turn_id": "turn-x"]],
                ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Second independent prompt reusing turn-x"]]]],
                ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "turn-x", "last_agent_message": forgedAnswer]],
            ], to: transcript)
        } else {
            try writeJSONL([
                ["sessionId": conversationID, "isSidechain": false, "uuid": "u1", "parentUuid": NSNull(), "type": "user", "promptId": "turn-x", "message": ["content": prompt1]],
                ["sessionId": conversationID, "isSidechain": false, "uuid": "a1", "parentUuid": "u1", "type": "assistant", "message": ["id": "m1", "stop_reason": "end_turn", "content": [["type": "text", "text": "Original deploy reply"]]]],
                ["sessionId": conversationID, "isSidechain": false, "uuid": "s1", "parentUuid": "a1", "type": "system", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""],
                ["sessionId": conversationID, "isSidechain": false, "uuid": "u2", "parentUuid": "s1", "type": "user", "promptId": "turn-x", "message": ["content": "Second independent prompt reusing turn-x"]],
                ["sessionId": conversationID, "isSidechain": false, "uuid": "a2", "parentUuid": "u2", "type": "assistant", "message": ["id": "m2", "stop_reason": "end_turn", "content": [["type": "text", "text": forgedAnswer]]]],
                ["sessionId": conversationID, "isSidechain": false, "uuid": "s2", "parentUuid": "a2", "type": "system", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""],
            ], to: transcript)
        }

        let recovery = AgentWorkflowResultRecovery(
            store: store,
            inspect: { $0 },
            inspectReadiness: { $0 },
            provider: { _ in makePlugin(pluginID) },
            originalProcessHasExited: { _ in false }
        )
        let service = AgentWorkflowService(store: store, scan: { _ in [obs] }, schedule: { _ in }, backgroundRecovery: recovery, now: { self.baseNow })
        let runState = try await service.handle(.init(.run(paused.id), expectedHostID: hostID))
        #expect(runState.latestReplyInvocationIDs == nil)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.latestReply(runID: paused.id, invocationID: actCall.id)
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.acceptLatestReply(
                runID: paused.id, invocationID: actCall.id,
                expectedRevision: paused.revision, turnID: "turn-x", sha256: forgedSHA
            )
        }
        #expect(try await store.snapshot().runs.first?.invocations.last?.result == nil)
    }

    // MARK: - R3: Unresolved background turn requires stable `.current` transcript proof for complete-step & finish

    @Test(
        "R3: Step holding unresolved background reply rejects complete-step and finish when transcript is unstable, missing, or mutated before commit, while stable T1 succeeds",
        arguments: ["unstable", "missing", "mutated-before-commit", "stable-succeeds"]
    )
    func completionRequestsWithBackgroundTurnFailClosedOnUnstableMissingOrMutatedTranscript(scenario: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r3-\(scenario)-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let orbieSupport = try await AgentInteractionTestSupport()
        let hostID = orbieSupport.hostID
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("codex.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 971, processRuntimeID: "501:971:620:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Dev", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, allowsFinish: true, completion: .explicit)
        let def = try await store.saveDefinition(
            .init(name: "R3 Guard", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Build")),
            expectedRevision: nil
        )
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let running = try await store.update(runID: started.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: node.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let call = try #require(running.invocations.first)
        let prompt1 = call.submissionText(pluginID: "codex")
        let peer = try makePeer(pid: 971, startSeconds: 620)
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt1, answer: "T1 background reply", aborted: false),
        ])
        _ = try await store.recordCompletionEvidence(.init(
            runID: running.id, invocation: call, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "T1 background reply", hasPendingWork: true),
            hookStartedAt: baseNow
        ))

        if scenario == "unstable" {
            let handle = try FileHandle(forWritingTo: transcript)
            try handle.seekToEnd()
            let ts2 = baseNow.addingTimeInterval(20).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            try handle.write(contentsOf: JSONSerialization.data(withJSONObject: ["type": "event_msg", "timestamp": ts2, "payload": ["type": "task_started", "turn_id": "turn-2"]]) + Data([10]))
            try handle.write(contentsOf: Data("{\"type\":\"event_msg\",\"partial\":".utf8))
            try handle.close()
        } else if scenario == "missing" {
            try FileManager.default.removeItem(at: transcript)
        }

        let syncCalls = LockIsolated(0)
        let agentService = AgentWorkflowAgentService(
            store: store,
            inspect: { $0 },
            synchronizeEvents: { _ in
                let count = syncCalls.withValue { $0 += 1
                    return $0
                }
                // Second synchronizeEvents occurs AFTER submissionOwnership check, right before store.update!
                if scenario == "mutated-before-commit", count % 2 == 0 {
                    let handle = try FileHandle(forWritingTo: transcript)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    let ts2 = self.baseNow.addingTimeInterval(25).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                    try handle.write(contentsOf: JSONSerialization.data(withJSONObject: ["type": "event_msg", "timestamp": ts2, "payload": ["type": "task_started", "turn_id": "turn-2"]]) + Data([10]))
                }
            },
            provider: { _ in CodexPluginCore() },
            now: { self.baseNow }
        )

        let completeResp = await agentService.handle(.init(id: "r3-c", method: "workflow.completeStep", params: ["invocationId": .string(call.id.uuidString)]), peer: peer)
        if scenario == "stable-succeeds" {
            #expect(completeResp.error == nil)
            let updated = try #require(try await store.snapshot().runs.first)
            #expect(updated.invocations.first?.stepTurn?.completionRequested == true)
        } else {
            #expect(completeResp.error?.code == "workflow_denied")
            if scenario == "mutated-before-commit" {
                // Reset transcript back to stable T1 so finish independently hits the post-verify mutation window.
                try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
                    (id: "turn-1", prompt: prompt1, answer: "T1 background reply", aborted: false),
                ])
            }
            let finishResp = await agentService.handle(.init(id: "r3-f", method: "workflow.finish", params: ["invocationId": .string(call.id.uuidString), "reason": .string("Done")]), peer: peer)
            #expect(finishResp.error?.code == "workflow_denied")
            let untouched = try #require(try await store.snapshot().runs.first)
            #expect(untouched.invocations.first?.stepTurn?.completionRequested == false)
            #expect(untouched.finishRequest == nil)
        }
    }

    // MARK: - R4: Explicitly resolved async question unblocks live-process review & Check progress while unresolved stays blocked

    @Test("R4: Unresolved async question blocks live review and Check progress even on ready state, while explicit resolution unblocks both")
    func resolvedAsyncQuestionUnblocksLiveReviewAndCheckProgress() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r4-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let orbieSupport = try await AgentInteractionTestSupport()
        let hostID = orbieSupport.hostID
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("codex.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 981, processRuntimeID: "501:981:630:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Dev", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, completion: .explicit)
        let def = try await store.saveDefinition(
            .init(name: "R4 Question", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Implement")),
            expectedRevision: nil
        )
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let running = try await store.update(runID: started.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: node.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let call = try #require(running.invocations.first)
        let prompt1 = call.submissionText(pluginID: "codex")
        let peer = try makePeer(pid: 981, startSeconds: 630)
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt1, answer: "Reply after answering question", aborted: false),
        ])

        let pendingQuestionOpen = LockIsolated(true)
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner: \($0)") })
        let router = AgentWorkflowEventRouter(
            store: store,
            runner: runner,
            inspect: { $0 },
            hasPendingQuestions: { _ in pendingQuestionOpen.value },
            provider: { _ in CodexPluginCore() },
            onFailure: { Issue.record("Router: \($0)") }
        )
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        // 1. Agent asks an asynchronous question -> hasAskedQuestion == true.
        let questionEvent = PluginEvent(
            pluginID: "codex",
            sessionID: conversationID,
            state: .working,
            notification: .init(title: "Question", body: "Proceed?", isQuestion: true, questionID: "q-1"),
            tmuxPane: "%1"
        )
        _ = try await router.receive(questionEvent, peer: peer)
        #expect(try await store.hasAskedQuestion(for: dev) == true)

        // 2. Partial resolution while another pending question remains open MUST NOT clear hasAskedQuestion!
        var partialResolve = PluginEvent(
            pluginID: "codex", sessionID: conversationID, state: .working, tmuxPane: "%1"
        )
        partialResolve.resolvedQuestionIDs = ["q-1"]
        _ = try await router.receive(partialResolve, peer: peer)
        #expect(try await store.hasAskedQuestion(for: dev) == true)

        // 3. Background Stop arrives while question is STILL unresolved; simulate production inspectWorkflowReadiness checking store.hasAskedQuestion!
        _ = try await store.recordCompletionEvidence(.init(
            runID: running.id, invocation: call, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "Reply after answering question", hasPendingWork: true),
            hookStartedAt: baseNow
        ))
        let prodReadiness: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance = { instance in
            var live = instance
            if try await store.hasAskedQuestion(for: live) {
                live.readiness = .busy
            }
            return live
        }
        let recovery = AgentWorkflowResultRecovery(
            store: store, inspect: { $0 }, inspectReadiness: prodReadiness,
            provider: { _ in CodexPluginCore() }, originalProcessHasExited: { _ in false }
        )
        let writes = LockIsolated(0)
        let gate = await MainActor.run { AgentWorkflowInputGate() }
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: gate, temporaryDirectory: dir,
                inspect: prodReadiness, inspectForFollowUp: prodReadiness,
                provider: { _ in CodexPluginCore() },
                submit: { _, _, _, launch, _ in try launch { writes.withValue { $0 += 1 } } },
                onFailure: { Issue.record("Transport: \($0)") }
            )
        }
        let service = AgentWorkflowService(
            store: store, scan: { _ in [obs] }, schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            backgroundRecovery: recovery, now: { self.baseNow }
        )

        // Check progress is blocked while question is unresolved.
        let beforeResolveRun = try #require(try await store.snapshot().runs.first)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.checkInStep(runID: beforeResolveRun.id, invocationID: call.id, expectedRevision: beforeResolveRun.revision)
        }
        #expect(writes.value == 0)

        // Pause while question is still unresolved -> live background review is blocked (readiness forced .busy).
        let pausedUnresolved = try await store.update(runID: running.id) { $0.pause(reason: "Paused", operatorInitiated: true) }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.backgroundResult(runID: pausedUnresolved.id, invocationID: call.id)
        }

        // 4. Question is now explicitly resolved (no pending questions left) -> clears hasAskedQuestion, unblocking BOTH live review AND Check progress!
        pendingQuestionOpen.setValue(false)
        var fullResolve = PluginEvent(
            pluginID: "codex", sessionID: conversationID, state: .working, tmuxPane: "%1"
        )
        fullResolve.resolvedQuestionIDs = ["q-1"]
        fullResolve.allQuestionsResolved = true
        _ = try await router.receive(fullResolve, peer: peer)
        #expect(try await store.hasAskedQuestion(for: dev) == false)

        // Live review succeeds on paused run!
        let proof = try await recovery.backgroundResult(runID: pausedUnresolved.id, invocationID: call.id)
        #expect(proof.text == "Reply after answering question")
        #expect(proof.descriptor.originalProcessStillRunning == true)

        // Resume run and verify Check progress ALSO succeeds now that the question was resolved!
        let resumed = try await store.update(runID: running.id) {
            try $0.resume(instances: [dev], now: baseNow)
        }
        _ = try await service.checkInStep(runID: resumed.id, invocationID: call.id, expectedRevision: resumed.revision)
        #expect(writes.value == 1)
    }

    // MARK: - R6: `.finishing` and `complete-step` background wait surface status + escalate to reminder-only stall

    @Test(
        "R6: Finish-requested (.finishing) and complete-step background waits surface waitingForBackgroundWork, escalate to reminder-only May be stuck with zero writes, and forbid Check progress",
        arguments: ["finish", "complete-step"]
    )
    func finishingAndCompleteStepBackgroundWaitSurfaceStatusAndEscalateReminderOnly(mode: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r6-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let orbieSupport = try await AgentInteractionTestSupport()
        let hostID = orbieSupport.hostID
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("codex.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 991, processRuntimeID: "501:991:640:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Dev", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, allowsFinish: true, completion: .explicit)
        let def = try await store.saveDefinition(
            .init(name: "R6 Finishing", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Ship")),
            expectedRevision: nil
        )
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(7_200), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let expectedStatus: AgentWorkflowRunStatus = mode == "finish" ? .finishing : .running
        let activeRun = try await store.update(runID: started.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: node.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
            if mode == "finish" {
                try execution.requestFinish(invocationID: prepared.id, instance: dev, reason: "Ready to finish", now: baseNow)
            } else {
                try execution.requestStepCompletion(invocationID: prepared.id, instance: dev, turnID: "turn-1", now: baseNow)
            }
        }
        #expect(activeRun.status == expectedStatus)
        let call = try #require(activeRun.invocations.first)
        let prompt1 = call.submissionText(pluginID: "codex")
        let peer = try makePeer(pid: 991, startSeconds: 640)
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt1, answer: "Finished output", aborted: false),
        ])
        _ = try await store.recordCompletionEvidence(.init(
            runID: activeRun.id, invocation: call, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "Finished output", hasPendingWork: true),
            hookStartedAt: baseNow
        ))

        // 1. workflow.status surfaces waitingForBackgroundWork: true + statusHint!
        let agentService = AgentWorkflowAgentService(store: store, inspect: { $0 }, synchronizeEvents: { _ in }, provider: { _ in CodexPluginCore() }, now: { self.baseNow })
        let statusResp = await agentService.handle(.init(id: "r6-s", method: "workflow.status", params: ["invocationId": .string(call.id.uuidString)]), peer: peer)
        #expect(statusResp.error == nil)
        #expect(statusResp.result?["status"] == .string("running"))
        #expect(statusResp.result?["runStatus"] == .string(expectedStatus.rawValue))
        #expect(statusResp.result?["backgroundReplyReceived"] == .bool(true))
        #expect(statusResp.result?["waitingForBackgroundWork"] == .bool(true))
        #expect(statusResp.result?["statusHint"]?.stringValue?.contains("hasPendingWork: true") == true)

        // 2. Operator API, Orbie query, and AgentWorkflowPaneStatus ALL surface waitingForBackgroundWork!
        let clock = LockIsolated(baseNow)
        let checkInsSent = LockIsolated(0)
        var busyObs = obs
        busyObs.readiness = .busy
        let busyObservation = busyObs
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [busyObservation] },
            schedule: { _ in },
            performCheckIn: { _, _, _ in
                checkInsSent.withValue { $0 += 1 }
                Issue.record("Must never send check-in after completion or finish request")
                return .sent
            },
            sampleActivity: { invocation, _, fingerprint in
                let stats = AgentWorkflowActivitySample.transcriptStats(atPath: invocation.resultTranscriptPath)
                return AgentWorkflowActivitySample(
                    transcriptByteCount: stats.byteCount,
                    transcriptModifiedAt: stats.modifiedAt,
                    lastAgentActivityAt: nil,
                    paneInputGeneration: 0,
                    stateFingerprint: fingerprint
                )
            },
            now: { clock.value },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 60, generalSilenceSeconds: 60, maxCheckIns: 1) }
        )
        let runResp = try await service.handle(.init(.run(activeRun.id), expectedHostID: hostID))
        #expect(runResp.run?.summary.status == expectedStatus)
        #expect(runResp.run?.summary.waitingForBackgroundWork == true)
        #expect(runResp.run?.nodes.first?.invocation?.waitingForBackgroundWork == true)

        let archiveNow = try await store.snapshot()
        let paneStatus = try AgentWorkflowPaneStatus(
            run: #require(archiveNow.runs.first), hostID: hostID, paneID: pane.paneID,
            backgroundWaitingInvocationIDs: archiveNow.allBackgroundWaitingInvocationIDs()
        )
        #expect(paneStatus.waitingForBackgroundWork == true && paneStatus.title == "Waiting on background")

        let orbieMain = await orbieSupport.orbie()
        try await orbieMain.create(pluginID: "codex", providerID: nil)
        let orbieCurrent = try #require(await MainActor.run { orbieMain.instance })
        let orbiePeer = try makePeer(pid: orbieCurrent.processID)
        let orbieQuery = await MainActor.run {
            OrbieQueryService(
                orbie: .init(paths: orbieSupport.paths, hostID: orbieSupport.hostID),
                orbiters: .init(paths: orbieSupport.paths, hostID: orbieSupport.hostID),
                interaction: orbieSupport.interaction,
                workflows: { try await store.snapshot() },
                inspect: { $0 }
            )
        }
        let orbieRun = await orbieQuery.handle(.init(id: "r6-or", method: "orbie.workflows.run", params: ["id": .string(activeRun.id.uuidString)]), peer: orbiePeer)
        #expect(orbieRun.error == nil)
        #expect(orbieRun.result?["run"]?.objectValue?["summary"]?.objectValue?["waitingForBackgroundWork"] == .bool(true))
        try? await orbieSupport.cleanup()

        // 3. Silence threshold escalates to reminder-only May be stuck (zero writes, finish/completion request preserved, Check progress rejected)!
        try await service.checkActiveRuns(completionGrace: 10)
        clock.setValue(baseNow.addingTimeInterval(120))
        try await service.checkActiveRuns(completionGrace: 10)
        #expect(checkInsSent.value == 0)
        let stalledArchive = try await store.snapshot()
        let stalledRun = try #require(stalledArchive.runs.first)
        #expect(stalledRun.status == expectedStatus)
        #expect((stalledRun.finishRequest?.invocationID == call.id) == (mode == "finish"))
        #expect(stalledRun.invocations.first?.stepTurn?.completionRequested == true)
        #expect(stalledRun.invocations.first?.stalledSince != nil)
        #expect(stalledRun.hasStalledStep == true)
        #expect(stalledArchive.notifications?[stalledRun.id]?.stalledStep == true)
        let stalledPaneStatus = AgentWorkflowPaneStatus(
            run: stalledRun, hostID: hostID, paneID: pane.paneID,
            backgroundWaitingInvocationIDs: stalledArchive.allBackgroundWaitingInvocationIDs()
        )
        #expect(stalledPaneStatus.stalled == true && stalledPaneStatus.title == "May be stuck")
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.checkInStep(runID: stalledRun.id, invocationID: call.id, expectedRevision: stalledRun.revision)
        }
    }

    // MARK: - R2 (round 2): Exited-process background review rejects turn-ID reuse while preserving missing-metadata intact fallback

    @Test(
        "R2 (round 2): Exited-process background review rejects reused turn ID on protected approval and ordinary steps across Codex and Claude Code",
        arguments: ["codex", "claude-code"], [true, false]
    )
    func exitedProcessBackgroundReviewRejectsTurnIDReuse(pluginID: String, requiresApproval: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-bg-\(pluginID)-\(requiresApproval)-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("transcript.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let originalObs = AgentWorkflowObservation(
            pluginID: pluginID, processID: 301, processRuntimeID: "501:301:100:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Publisher", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let original = try #require(try await store.reconcile([originalObs]).first)
        let prepNode = AgentWorkflowNode(name: "Prepare", content: .init(text: "Release proposal"))
        let action = AgentWorkflowNode(name: "Publish", agentInstanceID: original.id, input: .init(text: "Publish release"), completion: .replyEnded)
        var draft = AgentWorkflowDefinition(
            name: "R2 BG Reuse",
            hostID: hostID,
            nodes: requiresApproval ? [prepNode, action] : [action],
            edges: requiresApproval ? [.init(source: prepNode.id, target: action.id)] : [],
            entryNodeID: requiresApproval ? prepNode.id : action.id,
            initialInput: .init(text: "Publish release")
        )
        if requiresApproval {
            try draft.insertApproval(before: action.id)
        }
        let def = try await store.saveDefinition(draft, expectedRevision: nil)
        let gateNodeID = def.nodes.first(where: { $0.kind == .approval })?.id
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let running = try await store.update(runID: started.id) { execution in
            if let gateNodeID {
                _ = try execution.prepareInvocation(nodeID: prepNode.id, now: baseNow)
                let req = try execution.prepareInvocation(nodeID: gateNodeID, now: baseNow)
                try execution.decideApproval(id: req.id, approve: true, live: original, now: baseNow)
            }
            let prepared = try execution.prepareInvocation(nodeID: action.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: original, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: original, nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let call = try #require(running.invocations.last)
        let prompt = call.submissionText(pluginID: pluginID)
        let savedText = "Identical release summary"

        // T1 saved background reply, then actually aborted/failed, and a later submission reused T1's nativeTurnID with identical text.
        if pluginID == "codex" {
            try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
                (id: "turn-1", prompt: prompt, answer: nil, aborted: true),
                (id: "turn-1", prompt: "Different prompt reusing turn-1", answer: savedText, aborted: false),
            ])
        } else {
            let rows: [[String: Any]] = [
                ["sessionId": conversationID, "isSidechain": false, "uuid": "u-1", "parentUuid": NSNull(), "type": "user", "promptId": "turn-1", "message": ["content": prompt]],
                ["sessionId": conversationID, "isSidechain": false, "uuid": "u-2", "parentUuid": "u-1", "type": "user", "promptId": "turn-1", "message": ["content": "Different prompt reusing turn-1"]],
                ["sessionId": conversationID, "isSidechain": false, "uuid": "a-2", "parentUuid": "u-2", "type": "assistant", "message": ["id": "m-2", "stop_reason": "end_turn", "content": [["type": "text", "text": savedText]]]],
                ["sessionId": conversationID, "isSidechain": false, "uuid": "s-2", "parentUuid": "a-2", "type": "system", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""],
            ]
            try writeJSONL(rows, to: transcript)
        }

        _ = try await store.recordCompletionEvidence(.init(
            runID: running.id, invocation: call, instance: original,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: savedText, hasPendingWork: true),
            hookStartedAt: baseNow
        ))
        // Original process exited; conversation restored in replacement process.
        let replacementObs = AgentWorkflowObservation(
            pluginID: pluginID, processID: 302, processRuntimeID: "501:302:200:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Publisher", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        _ = try await store.reconcile([replacementObs])
        let paused = try await store.update(runID: running.id) {
            $0.pause(reason: "Paused", operatorInitiated: true)
        }
        let recovery = AgentWorkflowResultRecovery(
            store: store,
            inspect: { $0 },
            provider: { [self] id in makePlugin(id) },
            originalProcessHasExited: { $0.processID == 301 }
        )

        let statusBefore = paused.invocations.last?.status
        let archive = try await store.snapshot()
        let receipt = try #require(archive.pendingReceipts?[call.id])
        let turn = PluginWorkflowTurn(nativeTurnID: "turn-1", transcriptPath: transcript.path)
        let status = await recovery.backgroundReplyStatus(for: call, in: paused, receipt: receipt, turn: turn, bound: original, archive: archive)
        #expect(status == .unavailableOrIncomplete)
        let verifiableIDs = await recovery.verifiableBackgroundResultInvocationIDs(in: paused, archive: archive)
        #expect(verifiableIDs.isEmpty)

        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.backgroundResult(runID: paused.id, invocationID: call.id)
        }
        let digest = SHA256.hash(data: Data(savedText.utf8)).map { String(format: "%02x", $0) }.joined()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.acceptBackgroundResult(
                runID: paused.id,
                invocationID: call.id,
                expectedRevision: paused.revision,
                sha256: digest,
                expectedTurnID: "turn-1",
                confirmedLiveProcess: false,
                confirmedLaterConversation: false,
                confirmedUnrequestedCompletion: false
            )
        }
        let after = try #require(try await store.snapshot().runs.first)
        #expect(after.invocations.last?.status == statusBefore && after.invocations.last?.status != .succeeded)
    }

    @Test("R2 (round 2) preserved path: Exited-process approval step with missing auxiliary summary metadata but single-occurrence intact transcript remains verifiable and adoptable")
    func exitedProcessMissingMetadataWithCleanBoundaryStillAdopts() async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .testValue
        } operation: {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-agy-clean-\(UUID())")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let transcript = dir.appendingPathComponent("\(conversationID).jsonl")
            let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let originalObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: 311, processRuntimeID: "501:311:100:0",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "Publisher", workingDirectory: dir.path,
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let original = try #require(try await store.reconcile([originalObs]).first)
            let prepNode = AgentWorkflowNode(name: "Prepare", content: .init(text: "Build proposal"))
            let action = AgentWorkflowNode(name: "Publish", agentInstanceID: original.id, input: .init(text: "Ship build"), completion: .replyEnded)
            var draft = AgentWorkflowDefinition(
                name: "R2 AGY Clean",
                hostID: hostID,
                nodes: [prepNode, action],
                edges: [.init(source: prepNode.id, target: action.id)],
                entryNodeID: prepNode.id,
                initialInput: .init(text: "Ship build")
            )
            try draft.insertApproval(before: action.id)
            let def = try await store.saveDefinition(draft, expectedRevision: nil)
            let gateNodeID = try #require(def.nodes.first(where: { $0.kind == .approval })?.id)
            let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let running = try await store.update(runID: started.id) { execution in
                _ = try execution.prepareInvocation(nodeID: prepNode.id, now: baseNow)
                let req = try execution.prepareInvocation(nodeID: gateNodeID, now: baseNow)
                try execution.decideApproval(id: req.id, approve: true, live: original, now: baseNow)
                let prepared = try execution.prepareInvocation(nodeID: action.id, now: baseNow)
                try execution.beginWriting(invocationID: prepared.id, instance: original, now: baseNow)
                try execution.didWrite(invocationID: prepared.id)
                try execution.accept(invocationID: prepared.id, instance: original, nativeTurnID: "step-0", transcriptPath: transcript.path)
            }
            let call = try #require(running.invocations.last)
            let prompt = call.submissionText(pluginID: "antigravity")
            let savedText = "Published cleanly"
            try writeJSONL([
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": savedText, "tool_calls": []],
            ], to: transcript)
            _ = try await store.recordCompletionEvidence(.init(
                runID: running.id, invocation: call, instance: original,
                candidate: .init(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path, text: savedText, hasPendingWork: true),
                hookStartedAt: baseNow
            ))
            let replacementObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: 312, processRuntimeID: "501:312:200:0",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "Publisher", workingDirectory: dir.path,
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            _ = try await store.reconcile([replacementObs])
            let paused = try await store.update(runID: running.id) {
                $0.pause(reason: "Paused", operatorInitiated: true)
            }
            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { $0 },
                provider: { [self] id in makePlugin(id) },
                originalProcessHasExited: { $0.processID == 311 }
            )

            let archive = try await store.snapshot()
            let receipt = try #require(archive.pendingReceipts?[call.id])
            let turn = PluginWorkflowTurn(nativeTurnID: "step-0", transcriptPath: transcript.path)
            let status = await recovery.backgroundReplyStatus(for: call, in: paused, receipt: receipt, turn: turn, bound: original, archive: archive)
            #expect(status == .verifiable)
            let proof = try await recovery.backgroundResult(runID: paused.id, invocationID: call.id)
            #expect(proof.text == savedText && proof.originalProcessStillRunning == false)
            let accepted = try await recovery.acceptBackgroundResult(
                runID: paused.id,
                invocationID: call.id,
                expectedRevision: proof.descriptor.revision,
                sha256: proof.descriptor.sha256
            )
            #expect(accepted.status == .paused)
            #expect(accepted.invocations.last?.status == .succeeded)
        }
    }

    // MARK: - R3 (round 2): Atomic Store check rejects delayed background Stop arriving between pre-check and commit

    @Test(
        "R3 (round 2): Delayed background Stop landing right before commit rejects complete-step, finish, and exit-loop atomically with zero saved intent",
        arguments: ["complete-step", "finish", "exit-loop"]
    )
    func delayedBackgroundStopBeforeCommitRejectsAtomically(action: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r3-race-\(action)-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("codex.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 321, processRuntimeID: "501:321:100:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Dev", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)
        let reviewNode = AgentWorkflowNode(name: "Review", agentInstanceID: dev.id, allowsFinish: true, completion: .explicit)
        let repairNode = AgentWorkflowNode(name: "Repair", content: .init(text: "Fix findings"))
        let afterLoopNode = AgentWorkflowNode(name: "Delivery", content: .init(text: "Deliver"))
        let draft: AgentWorkflowDefinition = if action == "exit-loop" {
            .init(
                name: "R3 Race Loop",
                hostID: hostID,
                nodes: [reviewNode, repairNode, afterLoopNode],
                edges: [
                    .init(source: reviewNode.id, target: repairNode.id),
                    .init(source: reviewNode.id, target: afterLoopNode.id),
                ],
                entryNodeID: reviewNode.id,
                initialInput: .init(text: "Review"),
                loop: .init(finalNodeID: repairNode.id, maximumRounds: 5, entryNodeID: reviewNode.id, exitNodeID: afterLoopNode.id)
            )
        } else {
            .init(name: "R3 Race", hostID: hostID, nodes: [reviewNode], edges: [], entryNodeID: reviewNode.id, initialInput: .init(text: "Ship"))
        }
        let def = try await store.saveDefinition(draft, expectedRevision: nil)
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let running = try await store.update(runID: started.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: reviewNode.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
        }
        let call = try #require(running.invocations.first)
        let prompt = call.submissionText(pluginID: "codex")
        let peer = try makePeer(pid: 321, startSeconds: 100)

        if action == "exit-loop" {
            // Valid transcript so initial `verifyCurrentSubmission` succeeds without `verifiedUniqueOwnership`.
            try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
                (id: "turn-1", prompt: prompt, answer: nil, aborted: false),
            ])
        } else {
            // Unstable trailing partial line so initial non-background check tolerates `.unstable` with `verifiedBackgroundCurrent == nil`.
            try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
                (id: "turn-1", prompt: prompt, answer: nil, aborted: false),
            ])
            let partial = try Data(contentsOf: transcript) + Data("{\"type\":\"event_msg\"".utf8)
            try partial.write(to: transcript, options: .atomic)
        }

        let inspectCalls = LockIsolated(0)
        let syncCalls = LockIsolated(0)
        let injected = LockIsolated(false)
        let injectBackgroundStop: @Sendable () async throws -> Void = {
            guard
                injected.withValue({ let was = $0
                    $0 = true
                    return !was }) else { return }
            _ = try await store.recordCompletionEvidence(.init(
                runID: running.id,
                invocation: call,
                instance: dev,
                candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "Delayed bg answer", hasPendingWork: true),
                hookStartedAt: self.baseNow
            ))
        }

        let agentService = AgentWorkflowAgentService(
            store: store,
            inspect: { instance in
                let count = inspectCalls.withValue { $0 += 1
                    return $0
                }
                // For complete-step / finish, the 2nd inspect runs immediately before store.requestCompletionOrFinish.
                if action != "exit-loop", count == 2 {
                    try await injectBackgroundStop()
                }
                return instance
            },
            synchronizeEvents: { _ in
                let count = syncCalls.withValue { $0 += 1
                    return $0
                }
                // For exit-loop, the 2nd synchronizeEvents runs after verifyCurrentSubmission and immediately before store.requestLoopExit.
                if action == "exit-loop", count == 2 {
                    try await injectBackgroundStop()
                }
            },
            provider: { _ in CodexPluginCore() },
            now: { self.baseNow }
        )

        let method = switch action {
        case "complete-step": "workflow.completeStep"
        case "finish": "workflow.finish"
        default: "workflow.exitLoop"
        }
        var params: [String: JSONValue] = ["invocationId": .string(call.id.uuidString)]
        if action != "complete-step" {
            params["reason"] = .string("Done")
        }
        let response = await agentService.handle(.init(id: "r3-race", method: method, params: params), peer: peer)
        #expect(injected.value == true)
        #expect(response.error?.code == "workflow_denied")

        let after = try #require(try await store.snapshot().runs.first)
        #expect(after.status == .running)
        #expect(after.invocations.first?.stepTurn?.completionRequested != true)
        #expect(after.finishRequest == nil)
        #expect(after.loopExitRequest == nil)
    }

    // MARK: - R1 (round 2): `.provenSuperseded` on `.replyEnded` and completed `.explicit` emits explicit `completionNotRequested: false`

    @Test(
        "R1 (round 2): Manually paused replyEnded and complete-step-requested explicit steps with provenSuperseded T1 emit explicit false confirmation metadata, reject legacy nil, and adopt cleanly with false",
        arguments: [AgentWorkflowNode.Completion.replyEnded, AgentWorkflowNode.Completion.explicit]
    )
    func provenSupersededLatestReplyEmitsExplicitFalseAndAdoptsCleanly(completion: AgentWorkflowNode.Completion) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-superseded-\(completion.rawValue)-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let conversationID = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("codex.jsonl")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 331, processRuntimeID: "501:331:100:0",
            workspacePane: pane, paneID: "%1", conversationID: conversationID,
            displayName: "Dev", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let dev = try #require(try await store.reconcile([obs]).first)
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, completion: completion)
        let def = try await store.saveDefinition(
            .init(name: "R1 Superseded", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Ship feature")),
            expectedRevision: nil
        )
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let running = try await store.update(runID: started.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: node.id, now: baseNow)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: baseNow)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: dev, nativeTurnID: "turn-1", transcriptPath: transcript.path)
            if completion == .explicit {
                try execution.requestStepCompletion(invocationID: prepared.id, instance: dev, turnID: "turn-1", now: baseNow)
            }
        }
        let call = try #require(running.invocations.first)
        let prompt = call.submissionText(pluginID: "codex")
        try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
            (id: "turn-1", prompt: prompt, answer: nil, aborted: true),
            (id: "turn-2", prompt: "What happened to T1?", answer: "T2 clean final result", aborted: false),
        ])
        _ = try await store.recordCompletionEvidence(.init(
            runID: running.id, invocation: call, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: transcript.path, text: "Stale T1 bg", hasPendingWork: true),
            hookStartedAt: baseNow
        ))
        let paused = try await store.update(runID: running.id) {
            $0.pause(reason: "Paused", operatorInitiated: true)
        }
        #expect(paused.invocations.first?.status == .running && paused.invocations.first?.interruptedTurnID == nil)

        let recovery = AgentWorkflowResultRecovery(
            store: store,
            inspect: { $0 },
            provider: { _ in CodexPluginCore() },
            originalProcessHasExited: { _ in false }
        )
        let proof = try await recovery.latestReply(runID: paused.id, invocationID: call.id)
        #expect(proof.requiresNewClientConfirmation == true)
        #expect(proof.descriptor.turnID == "turn-2" && proof.descriptor.isFollowUpTurn == true)
        #expect(proof.descriptor.completionNotRequested == false)
        #expect(proof.descriptor.hasBackgroundReply == nil)

        // Legacy client omitting confirmedUnrequestedCompletion MUST still be rejected on this newly enabled path.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.acceptLatestReply(
                runID: paused.id,
                invocationID: call.id,
                expectedRevision: proof.descriptor.revision,
                turnID: proof.descriptor.turnID,
                sha256: proof.descriptor.sha256,
                confirmedUnrequestedCompletion: nil
            )
        }

        // New client forwarding explicit `false` from descriptor succeeds and keeps run paused.
        let adopted = try await recovery.acceptLatestReply(
            runID: paused.id,
            invocationID: call.id,
            expectedRevision: proof.descriptor.revision,
            turnID: proof.descriptor.turnID,
            sha256: proof.descriptor.sha256,
            confirmedUnrequestedCompletion: false
        )
        #expect(adopted.status == .paused)
        #expect(adopted.invocations.first?.status == .succeeded)
        #expect(adopted.invocations.first?.result?.text == "T2 clean final result")
    }

    // MARK: - R2 (round 3): Saved delivery boundary blocks replaced transcript while preserving in-place appends and missing-metadata original files

    @Test(
        "R2 (round 3): Background review enforces saved originalSubmissionStart against atomic file replacement while preserving in-place appends and missing-metadata original files",
        arguments: [
            "codex-approval-replaced",
            "codex-ordinary-replaced",
            "codex-approval-appended",
            "agy-missing-metadata-intact",
            "agy-missing-metadata-replaced",
        ]
    )
    func savedDeliveryBoundaryBlocksReplacedTranscriptAndPreservesValidPaths(scenario: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .testValue
        } operation: {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-r3-\(scenario)-\(UUID())")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let isAGY = scenario.hasPrefix("agy-")
            let requiresApproval = scenario != "codex-ordinary-replaced"
            let expectsRejection = scenario.hasSuffix("-replaced")
            let pluginID = isAGY ? "antigravity" : "codex"
            let turnID = isAGY ? "step-0" : "turn-1"

            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let transcript = dir.appendingPathComponent("\(conversationID).jsonl")
            let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let originalObs = AgentWorkflowObservation(
                pluginID: pluginID, processID: 341, processRuntimeID: "501:341:100:0",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "Publisher", workingDirectory: dir.path,
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let original = try #require(try await store.reconcile([originalObs]).first)
            let prepNode = AgentWorkflowNode(name: "Prepare", content: .init(text: "Release proposal"))
            let action = AgentWorkflowNode(name: "Publish", agentInstanceID: original.id, input: .init(text: "Ship build"), completion: .replyEnded)
            var draft = AgentWorkflowDefinition(
                name: "R2 Boundary \(scenario)",
                hostID: hostID,
                nodes: requiresApproval ? [prepNode, action] : [action],
                edges: requiresApproval ? [.init(source: prepNode.id, target: action.id)] : [],
                entryNodeID: requiresApproval ? prepNode.id : action.id,
                initialInput: .init(text: "Ship build")
            )
            if requiresApproval {
                try draft.insertApproval(before: action.id)
            }
            let def = try await store.saveDefinition(draft, expectedRevision: nil)
            let gateNodeID = def.nodes.first(where: { $0.kind == .approval })?.id
            let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: baseNow, authorizationExpiresAt: baseNow.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let running = try await store.update(runID: started.id) { execution in
                if let gateNodeID {
                    _ = try execution.prepareInvocation(nodeID: prepNode.id, now: baseNow)
                    let req = try execution.prepareInvocation(nodeID: gateNodeID, now: baseNow)
                    try execution.decideApproval(id: req.id, approve: true, live: original, now: baseNow)
                }
                let prepared = try execution.prepareInvocation(nodeID: action.id, now: baseNow)
                try execution.beginWriting(invocationID: prepared.id, instance: original, now: baseNow)
                try execution.didWrite(invocationID: prepared.id)
                try execution.accept(invocationID: prepared.id, instance: original, nativeTurnID: turnID, transcriptPath: transcript.path)
            }
            let call = try #require(running.invocations.last)
            let prompt = call.submissionText(pluginID: pluginID)
            let savedText = "Verified release summary"

            // Write original transcript and persist verified `originalSubmissionStart` boundary in ledger.
            if isAGY {
                try writeJSONL([
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": savedText, "tool_calls": []],
                ], to: transcript)
            } else {
                try writeCodexTranscript(at: transcript, conversationID: conversationID, turns: [
                    (id: turnID, prompt: prompt, answer: savedText, aborted: false),
                ])
            }
            _ = try await store.recordCompletionEvidence(.init(
                runID: running.id, invocation: call, instance: original,
                candidate: .init(kind: .stopCandidate, nativeTurnID: turnID, transcriptPath: transcript.path, text: savedText, hasPendingWork: true),
                hookStartedAt: baseNow
            ))
            let plugin = makePlugin(pluginID)
            let turn = PluginWorkflowTurn(nativeTurnID: turnID, transcriptPath: transcript.path)
            let originalFile = try AgentWorkflowTranscriptFile(
                path: transcript.path,
                parser: plugin.workflowTranscript(conversationID: conversationID, nativeTurnID: turnID, prompt: prompt, candidate: "")
            )
            let deliveryProof = try #require(try await originalFile.verifyDelivery(turn, input: prompt))
            try await store.rememberDelivery(deliveryProof, invocationID: call.id)
            let savedBoundary = try #require(try await store.snapshot().pendingReceipts?[call.id]?.originalSubmissionStart)
            #expect(savedBoundary.inputOffset != nil)

            // Apply scenario mutation to the transcript on disk.
            if expectsRejection {
                // Atomically replace transcript with a new file (new inode + new timestamp) holding a single same-ID/same-prompt/same-reply delivery.
                if isAGY {
                    try writeJSONL([
                        ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                        ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": savedText, "tool_calls": []],
                    ], to: transcript)
                } else {
                    let laterTS = baseNow.addingTimeInterval(600).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                    try writeJSONL([
                        ["type": "session_meta", "payload": ["id": conversationID]],
                        ["type": "event_msg", "timestamp": laterTS, "payload": ["type": "task_started", "turn_id": turnID]],
                        ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": prompt]]]],
                        ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": turnID, "last_agent_message": savedText]],
                    ], to: transcript)
                }
            } else if scenario == "codex-approval-appended" {
                // Append harmless trailing record in-place on the SAME inode so originalSubmissionStart stays identical.
                let handle = try FileHandle(forWritingTo: transcript)
                defer { try? handle.close() }
                try handle.seekToEnd()
                var trailing = try JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": ["type": "token_count", "turn_id": turnID]])
                trailing.append(10)
                try handle.write(contentsOf: trailing)
            }

            // Original process exits; replacement restores the same conversation.
            let replacementObs = AgentWorkflowObservation(
                pluginID: pluginID, processID: 342, processRuntimeID: "501:342:200:0",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "Publisher", workingDirectory: dir.path,
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            _ = try await store.reconcile([replacementObs])
            let paused = try await store.update(runID: running.id) {
                $0.pause(reason: "Paused", operatorInitiated: true)
            }
            let statusBefore = paused.invocations.last?.status
            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { $0 },
                provider: { [self] id in makePlugin(id) },
                originalProcessHasExited: { $0.processID == 341 }
            )

            let archive = try await store.snapshot()
            let receipt = try #require(archive.pendingReceipts?[call.id])
            let status = await recovery.backgroundReplyStatus(for: call, in: paused, receipt: receipt, turn: turn, bound: original, archive: archive)
            let verifiableIDs = await recovery.verifiableBackgroundResultInvocationIDs(in: paused, archive: archive)

            if expectsRejection {
                #expect(status == .unavailableOrIncomplete)
                #expect(verifiableIDs.isEmpty)
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await recovery.backgroundResult(runID: paused.id, invocationID: call.id)
                }
                let digest = SHA256.hash(data: Data(savedText.utf8)).map { String(format: "%02x", $0) }.joined()
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await recovery.acceptBackgroundResult(
                        runID: paused.id,
                        invocationID: call.id,
                        expectedRevision: paused.revision,
                        sha256: digest,
                        expectedTurnID: turnID,
                        confirmedLiveProcess: false,
                        confirmedLaterConversation: false,
                        confirmedUnrequestedCompletion: false
                    )
                }
                let after = try #require(try await store.snapshot().runs.first)
                #expect(after.invocations.last?.status == statusBefore && after.invocations.last?.status != .succeeded)
            } else {
                #expect(status == .verifiable)
                #expect(verifiableIDs == [call.id])
                let proof = try await recovery.backgroundResult(runID: paused.id, invocationID: call.id)
                #expect(proof.text == savedText && proof.originalProcessStillRunning == false)
                let accepted = try await recovery.acceptBackgroundResult(
                    runID: paused.id,
                    invocationID: call.id,
                    expectedRevision: proof.descriptor.revision,
                    sha256: proof.descriptor.sha256
                )
                #expect(accepted.status == .paused)
                #expect(accepted.invocations.last?.status == .succeeded)
            }
        }
    }
}
