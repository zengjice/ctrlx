import ConcurrencyExtras
import CryptoKit
import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore
@testable import CtrlxServerFeature

struct AgentWorkflowOperatorRecoveryTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private struct AGYFixture {
        let root: URL
        let hostID: UUID
        let conversationID: String
        let transcript: URL
        let dbURL: URL
        let store: AgentWorkflowStore
        let instance: AgentWorkflowInstance
        let definition: AgentWorkflowDefinition
        let run: AgentWorkflowRun
        let call: AgentWorkflowInvocation
        let downstreamNodeID: UUID
    }

    private func makeAGYFixture(
        explicit: Bool = false,
        requiresApproval: Bool = false,
        requiresArtifacts: Bool = false,
        allowsFinish: Bool = false,
        backgroundReply: String? = nil,
        interrupted: Bool = false
    ) async throws -> AGYFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-op-recovery-\(UUID())")
        let hostID = UUID()
        let conversationID = UUID().uuidString.lowercased()
        let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let transcript = logs.appendingPathComponent("transcript.jsonl")
        let dbURL = root.appendingPathComponent("conversation_summaries.db")
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)

        let devInstance = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "antigravity",
            processID: 100,
            processRuntimeID: "orig-runtime",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: conversationID,
            displayName: "AGY Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let revInstance = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "antigravity",
            processID: 101,
            processRuntimeID: "rev-runtime",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%2",
            conversationID: UUID().uuidString.lowercased(),
            displayName: "AGY Reviewer",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        _ = try await store.reconcile([.init(devInstance), .init(revInstance)])
        let catalog = try await store.snapshot().instances
        let dev = try #require(catalog.first { $0.agentID == devInstance.agentID })
        let rev = try #require(catalog.first { $0.agentID == revInstance.agentID })

        let definition: AgentWorkflowDefinition
        let targetNodeID: UUID
        let downstreamNodeID: UUID
        if requiresApproval {
            let prep = AgentWorkflowNode(name: "Prepare", content: .init(text: "Proposal ready"))
            let action = AgentWorkflowNode(name: "Publish", agentInstanceID: dev.id, input: .init(text: "Publish candidate"))
            var draft = AgentWorkflowDefinition(
                name: "Approval workflow",
                hostID: hostID,
                nodes: [prep, action],
                edges: [.init(source: prep.id, target: action.id)],
                entryNodeID: prep.id
            )
            try draft.insertApproval(before: action.id)
            definition = draft
            targetNodeID = action.id
            downstreamNodeID = action.id
        } else if requiresArtifacts {
            let verify = AgentWorkflowNode(
                name: "Verify",
                agentInstanceID: dev.id,
                input: .init(text: "Produce release manifest"),
                completion: explicit ? .explicit : .replyEnded
            )
            let publish = AgentWorkflowNode(name: "Publish", agentInstanceID: rev.id, input: .init(text: "Publish release"))
            var draft = AgentWorkflowDefinition(
                name: "Artifact workflow",
                hostID: hostID,
                nodes: [verify, publish],
                edges: [.init(source: verify.id, target: publish.id)],
                entryNodeID: verify.id
            )
            try draft.insertApproval(before: publish.id)
            let gateID = try #require(draft.nodes.first(where: { $0.kind == .approval })?.id)
            draft.setRequiresArtifacts(true, for: gateID)
            definition = draft
            targetNodeID = verify.id
            downstreamNodeID = gateID
        } else {
            let devNode = AgentWorkflowNode(
                name: "Implement",
                agentInstanceID: dev.id,
                input: .init(text: "Implement feature"),
                allowsFinish: allowsFinish,
                completion: explicit ? .explicit : .replyEnded
            )
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: rev.id, input: .init(text: "Review feature"))
            definition = AgentWorkflowDefinition(
                name: "AGY workflow",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id
            )
            targetNodeID = devNode.id
            downstreamNodeID = revNode.id
        }

        let savedDef = try await store.saveDefinition(definition, expectedRevision: nil)
        var run = try await store.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        if requiresApproval {
            let prepID = try #require(definition.nodes.first(where: { $0.kind == .content })?.id)
            let gateID = try #require(definition.nodes.first(where: { $0.kind == .approval })?.id)
            run = try await store.update(runID: run.id) { execution in
                _ = try execution.prepareInvocation(nodeID: prepID, now: now)
                let gateCall = try execution.prepareInvocation(nodeID: gateID, now: now)
                try execution.decideApproval(id: gateCall.id, approve: true, live: dev, now: now)
            }
        }
        run = try await store.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: targetNodeID, now: now)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0", transcriptPath: transcript.path)
            if allowsFinish {
                try execution.requestFinish(invocationID: call.id, instance: dev, reason: "Ready to finish", now: now)
            }
        }
        let call = try #require(run.invocations.last { $0.nodeID == targetNodeID })
        if let backgroundReply {
            let stop = PluginWorkflowEvent(
                kind: .stopCandidate,
                nativeTurnID: "step-0",
                transcriptPath: transcript.path,
                text: backgroundReply,
                hasPendingWork: true
            )
            _ = try await store.recordCompletionEvidence(.init(runID: run.id, invocation: call, instance: dev, candidate: stop))
        }
        run = try await store.update(runID: run.id) { execution in
            if interrupted {
                try execution.interrupt(invocationID: call.id, instance: dev, nativeTurnID: "step-0", reason: "Interrupted")
            } else {
                execution.waitForResult(invocationID: call.id, turnID: "step-0", reason: "Host restarted. Verify the native turn before continuing; do not resend.")
            }
        }
        let updatedCall = try #require(run.invocations.first { $0.id == call.id })
        return .init(
            root: root,
            hostID: hostID,
            conversationID: conversationID,
            transcript: transcript,
            dbURL: dbURL,
            store: store,
            instance: dev,
            definition: savedDef,
            run: run,
            call: updatedCall,
            downstreamNodeID: downstreamNodeID
        )
    }

    private func writeAGYState(
        _ f: AGYFixture,
        rows: [[String: Any]],
        status: String = "CASCADE_RUN_STATUS_IDLE",
        notFullyIdle: Int = 0,
        stepCount: Int? = nil,
        truncated: Bool = false,
        writeDB: Bool = true
    ) throws {
        var bytes = try rows.reduce(into: Data()) { data, row in
            try data.append(JSONSerialization.data(withJSONObject: row))
            data.append(10)
        }
        if truncated, !bytes.isEmpty {
            bytes.removeLast()
        }
        try bytes.write(to: f.transcript)
        if writeDB {
            var db: OpaquePointer?
            try #require(sqlite3_open(f.dbURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            let count = stepCount ?? rows.count
            let sql = """
            DROP TABLE IF EXISTS conversation_summaries;
            CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time);
            INSERT INTO conversation_summaries VALUES('\(f.conversationID)','\(status)',\(notFullyIdle),\(count),'rev-1');
            """
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
    }

    @Test("Wire v15 requests are explicitly rejected and hostID / revision checks apply to v16 operator actions")
    func wireV15RejectedAndHostRevisionEnforced() async throws {
        let f = try await makeAGYFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = AgentWorkflowService(
            store: f.store,
            scan: { _ in [.init(f.instance)] },
            schedule: { _ in },
            now: { now }
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.handle(.init(.run(f.run.id), expectedHostID: f.hostID, version: 15))
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.handle(.init(.retryUncertainStep(runID: f.run.id, invocationID: f.call.id, expectedRevision: f.run.revision), expectedHostID: UUID()))
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.handle(.init(.retryUncertainStep(runID: f.run.id, invocationID: f.call.id, expectedRevision: f.run.revision + 1), expectedHostID: f.hostID))
        }
    }

    @Test("Stale AGY background reply unblocks on both Continue and Renew & Continue with zero sends, while intact or unreadable evidence fails closed", arguments: ["superseded-resume", "superseded-renew", "intact", "missing-db", "missing-transcript", "truncated", "not-idle"])
    func backgroundReplyDeadlockResolutionAndFailClosedGuards(scenario: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let f = try await makeAGYFixture(backgroundReply: "Interim progress")
            defer { try? FileManager.default.removeItem(at: f.root) }
            let prompt = f.call.submissionText(pluginID: "antigravity")
            let superseded = scenario.hasPrefix("superseded")
            if scenario != "missing-transcript" {
                let rows: [[String: Any]] = if superseded {
                    [
                        ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                        ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Interim progress", "tool_calls": []],
                        ["step_index": 2, "type": "USER_INPUT", "source": "SYSTEM_SDK", "content": "Background output"],
                        ["step_index": 3, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nFollow up\n</USER_REQUEST>"],
                        ["step_index": 4, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Final follow-up answer", "tool_calls": []],
                    ]
                } else {
                    [
                        ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                        ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Interim progress", "tool_calls": []],
                    ]
                }
                try writeAGYState(
                    f,
                    rows: rows,
                    notFullyIdle: scenario == "not-idle" ? 1 : 0,
                    truncated: scenario == "truncated",
                    writeDB: scenario != "missing-db"
                )
            }
            var replacement = AgentWorkflowObservation(f.instance)
            replacement.processID = 200
            replacement.processRuntimeID = "replacement-runtime"
            let replacementObs = replacement
            _ = try await f.store.reconcile([replacementObs])
            let recovery = AgentWorkflowResultRecovery(
                store: f.store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in true }
            )
            let sends = LockIsolated(0)
            let service = AgentWorkflowService(
                store: f.store,
                scan: { _ in [replacementObs] },
                schedule: { _ in sends.withValue { $0 += 1 } },
                resumeStep: { _, _ in sends.withValue { $0 += 1 } },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )
            let runResponse = try await service.handle(.init(.run(f.run.id), expectedHostID: f.hostID))
            if superseded {
                #expect(runResponse.backgroundResultInvocationIDs == [])
                #expect(runResponse.latestReplyInvocationIDs == [f.call.id])
                #expect(runResponse.recoverableUncertainInvocationIDs == [f.call.id])
                let rev = try #require(runResponse.run?.summary.revision)
                let continued: AgentWorkflowResponse
                if scenario == "superseded-renew" {
                    continued = try await service.handle(.init(
                        .renewAndResume(f.run.id, expectedRevision: rev, roundLimit: nil, authorizationExpiresAt: now.addingTimeInterval(7_200)),
                        expectedHostID: f.hostID
                    ))
                } else {
                    continued = try await service.handle(.init(.resume(f.run.id, expectedRevision: rev, roundLimit: nil), expectedHostID: f.hostID))
                }
                #expect(continued.run?.summary.status == .paused)
                #expect(sends.value == 0)
                let savedCall = try #require(await f.store.snapshot().runs[0].invocations.first { $0.id == f.call.id })
                #expect(savedCall.status == .running && savedCall.interruptedTurnID == "step-0")
                #expect(try await f.store.snapshot().pendingReceipts?[f.call.id]?.backgroundTurn == nil)
            } else {
                let expectedReviewable = scenario != "missing-transcript" && scenario != "truncated"
                #expect(runResponse.backgroundResultInvocationIDs == (expectedReviewable ? [f.call.id] : []))
                #expect(runResponse.recoverableUncertainInvocationIDs == nil)
                #expect(runResponse.latestReplyInvocationIDs == nil)
                let rev = try #require(runResponse.run?.summary.revision)
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.handle(.init(.resume(f.run.id, expectedRevision: rev, roundLimit: nil), expectedHostID: f.hostID))
                }
                #expect(sends.value == 0)
                #expect(try await f.store.snapshot().pendingReceipts?[f.call.id]?.backgroundTurn != nil)
            }
        }
    }

    @Test("Explicit AGY step without completionRequested detects interruption independently, never auto-succeeds without Stop, and rebinds restarted AGY on second Continue")
    func explicitStepInterruptionNoAutoSucceedAndRestartRebind() async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let f = try await makeAGYFixture(explicit: true)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let prompt = f.call.submissionText(pluginID: "antigravity")

            // 1. Even if original turn has an idle PLANNER_RESPONSE, without a Stop hook it must NEVER auto-succeed.
            try writeAGYState(f, rows: [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Unverified answer without Stop", "tool_calls": []],
            ])
            let recovery = AgentWorkflowResultRecovery(
                store: f.store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in true }
            )
            let before = try await f.store.snapshot().runs[0]
            let unchanged = try await recovery.recover(before)
            #expect(unchanged.invocations[0].status == .uncertain && unchanged.invocations[0].result == nil)

            // 2. When a follow-up explicit input closed the unanswered turn, explicit step detects .interrupted with 0 sends on first Continue.
            try writeAGYState(f, rows: [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Working", "tool_calls": [["name": "run_command"]]],
                ["step_index": 2, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nContinue manually\n</USER_REQUEST>"],
                ["step_index": 3, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Done after follow-up", "tool_calls": []],
            ])
            var replacement = AgentWorkflowObservation(f.instance)
            replacement.processID = 300
            replacement.processRuntimeID = "restarted-agy"
            let replacementObs = replacement
            _ = try await f.store.reconcile([replacementObs])

            let resumedSteps = LockIsolated<[Int32]>([])
            let service = AgentWorkflowService(
                store: f.store,
                scan: { _ in [replacementObs] },
                schedule: { _ in },
                resumeStep: { call, agent in
                    let permit = try #require(await f.store.authorizeContinuation(call, instance: agent))
                    try permit.perform { resumedSteps.withValue { $0.append(agent.processID) } }
                    try await f.store.finishContinuation(call, authorization: permit, written: true)
                },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )

            // First Continue: discovers interruption and stays paused with 0 sends.
            let first = try await service.resume(runID: f.run.id, expectedRevision: before.revision)
            #expect(first.status == .paused)
            #expect(first.invocations[0].status == .running && first.invocations[0].interruptedTurnID == "step-0")
            #expect(resumedSteps.value.isEmpty)

            // Second Continue: verifies original exited + replacement process on same conversation + ready, rebinds and continues!
            let second = try await service.resume(runID: f.run.id, expectedRevision: first.revision)
            #expect(second.status == .running)
            #expect(second.invocations[0].instance?.processID == 300)
            #expect(resumedSteps.value == [300])
        }
    }

    @Test("Retry step cleans stepTurn/interruptedTurnID/finishRequest, keeps v17 ledger reloadable, rejects busy/late Stop, and skips already-succeeded parallel branches")
    func retryStepCleansV17LedgerAndRespectsGuards() async throws {
        let f = try await makeAGYFixture(explicit: false, allowsFinish: true, interrupted: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(f.call.stepTurn != nil && f.call.interruptedTurnID == "step-0")

        // Busy agent is rejected before mutation.
        var busyObs = AgentWorkflowObservation(f.instance)
        busyObs.readiness = .busy
        let busyObservation = busyObs
        let busyService = AgentWorkflowService(
            store: f.store,
            scan: { _ in [busyObservation] },
            schedule: { _ in },
            now: { now }
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await busyService.retryUncertainStep(runID: f.run.id, invocationID: f.call.id, expectedRevision: f.run.revision)
        }

        // Ready agent succeeds, clears stepTurn/interruptedTurnID/finishRequest, and reloads cleanly from disk as v17.
        let readyObs = AgentWorkflowObservation(f.instance)
        let service = AgentWorkflowService(
            store: f.store,
            scan: { _ in [readyObs] },
            schedule: { _ in },
            now: { now }
        )
        let retried = try await service.retryUncertainStep(runID: f.run.id, invocationID: f.call.id, expectedRevision: f.run.revision)
        #expect(retried.status == .paused && retried.finishRequest == nil)
        let failedCall = try #require(retried.invocations.first { $0.id == f.call.id })
        #expect(failedCall.status == .failed && failedCall.stepTurn == nil && failedCall.interruptedTurnID == nil)

        // Reload fresh from disk to prove v17 ledger validation succeeds.
        let reopened = AgentWorkflowStore(fileURL: await f.store.fileURL, hostID: f.hostID)
        let loaded = try #require(await reopened.snapshot().runs.first { $0.id == f.run.id })
        #expect(loaded.invocations.count == 1 && loaded.invocations[0].status == .failed && loaded.invocations[0].stepTurn == nil)
        _ = try AgentWorkflowExecution(validating: loaded)
    }

    @Test("Late final Stop arriving before retry commit rejects Mark for retry without discarding completion evidence")
    func lateStopRejectsRetryUncertainStep() async throws {
        let f = try await makeAGYFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let stop = PluginWorkflowEvent(
            kind: .stopCandidate,
            nativeTurnID: "step-0",
            transcriptPath: f.transcript.path,
            text: "Finished just in time",
            hasPendingWork: false
        )
        _ = try await f.store.recordCompletionEvidence(.init(runID: f.run.id, invocation: f.call, instance: f.instance, candidate: stop))
        let service = AgentWorkflowService(
            store: f.store,
            scan: { _ in [.init(f.instance)] },
            schedule: { _ in },
            now: { now }
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.retryUncertainStep(runID: f.run.id, invocationID: f.call.id, expectedRevision: f.run.revision)
        }
        let stillUncertain = try #require(await f.store.snapshot().runs.first { $0.id == f.run.id }?.invocations.first { $0.id == f.call.id })
        #expect(stillUncertain.status == .uncertain)
    }

    @Test("Parallel workflow Continue retries all failed branches without rerunning already succeeded branches")
    func parallelContinueRetriesOnlyFailedSteps() throws {
        let hostID = UUID()
        let agents = (0..<4).map { index in
            AgentWorkflowInstance(
                hostID: hostID, pluginID: "antigravity", processID: Int32(10 + index), processRuntimeID: "rt-\(index)",
                workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index)", conversationID: UUID().uuidString, displayName: "Agent \(index)",
                workingDirectory: "/work", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        }
        let impl = AgentWorkflowNode(name: "Implement", agentInstanceID: agents[0].id)
        let revA = AgentWorkflowNode(name: "Reviewer A", agentInstanceID: agents[1].id)
        let revB = AgentWorkflowNode(name: "Reviewer B", agentInstanceID: agents[2].id)
        let revC = AgentWorkflowNode(name: "Reviewer C", agentInstanceID: agents[3].id)
        let definition = AgentWorkflowDefinition(
            name: "Parallel",
            hostID: hostID,
            nodes: [impl, revA, revB, revC],
            edges: [
                .init(source: impl.id, target: revA.id),
                .init(source: impl.id, target: revB.id),
                .init(source: impl.id, target: revC.id),
            ],
            entryNodeID: impl.id
        )
        var execution = try AgentWorkflowExecution(definition: definition, instances: agents, now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        let implCall = try execution.prepareInvocation(nodeID: impl.id, now: now)
        try execution.beginWriting(invocationID: implCall.id, instance: agents[0], now: now)
        try execution.didWrite(invocationID: implCall.id)
        try execution.accept(invocationID: implCall.id, instance: agents[0], nativeTurnID: "t0", transcriptPath: "/t0")
        try execution.succeed(.init(invocationID: implCall.id, nativeTurnID: "t0", text: "Done", completedAt: now), instance: agents[0], now: now)

        let revACall = try execution.prepareInvocation(nodeID: revA.id, now: now)
        let revBCall = try execution.prepareInvocation(nodeID: revB.id, now: now)
        let revCCall = try execution.prepareInvocation(nodeID: revC.id, now: now)
        try execution.beginWriting(invocationID: revACall.id, instance: agents[1], now: now)
        try execution.didWrite(invocationID: revACall.id)
        try execution.accept(invocationID: revACall.id, instance: agents[1], nativeTurnID: "t1", transcriptPath: "/t1")
        try execution.succeed(.init(invocationID: revACall.id, nativeTurnID: "t1", text: "LGTM", completedAt: now), instance: agents[1], now: now)

        try execution.beginWriting(invocationID: revBCall.id, instance: agents[2], now: now)
        try execution.didWrite(invocationID: revBCall.id)
        try execution.accept(invocationID: revBCall.id, instance: agents[2], nativeTurnID: "t2", transcriptPath: "/t2")

        try execution.beginWriting(invocationID: revCCall.id, instance: agents[3], now: now)
        try execution.didWrite(invocationID: revCCall.id)
        try execution.accept(invocationID: revCCall.id, instance: agents[3], nativeTurnID: "t3", transcriptPath: "/t3")

        execution.waitForResult(invocationID: revBCall.id, turnID: "t2", reason: "Uncertain B")
        execution.waitForResult(invocationID: revCCall.id, turnID: "t3", reason: "Uncertain C")
        try execution.operatorMarkStepFailedForRetry(invocationID: revBCall.id, reason: "Marked B for retry")
        try execution.operatorMarkStepFailedForRetry(invocationID: revCCall.id, reason: "Marked C for retry")

        try execution.resume(instances: agents, now: now)
        #expect(Set(execution.readyNodeIDs) == Set([revB.id, revC.id]))
        #expect(!execution.readyNodeIDs.contains(impl.id) && !execution.readyNodeIDs.contains(revA.id))
    }

    @Test("Cross-turn latest reply adoption works for replyEnded and explicit steps, clears old finishRequest, and reloads cleanly as v17", arguments: [false, true])
    func crossTurnLatestReplyAdoptionAndV17Reload(explicit: Bool) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let f = try await makeAGYFixture(explicit: explicit, allowsFinish: true)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let prompt = f.call.submissionText(pluginID: "antigravity")
            try writeAGYState(f, rows: [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Working", "tool_calls": [["name": "run_command"]]],
                ["step_index": 2, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nPlease finish up\n</USER_REQUEST>"],
                ["step_index": 3, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Final cross-turn answer", "tool_calls": []],
            ])
            let recovery = AgentWorkflowResultRecovery(
                store: f.store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in true }
            )
            let service = AgentWorkflowService(
                store: f.store,
                scan: { _ in [.init(f.instance)] },
                schedule: { _ in },
                backgroundRecovery: recovery,
                now: { now }
            )
            let preview = try await service.handle(.init(.latestReply(runID: f.run.id, invocationID: f.call.id, offset: 0), expectedHostID: f.hostID))
            let descriptor = try #require(preview.latestReply)
            #expect(descriptor.turnID == "step-2" && descriptor.isFollowUpTurn)
            #expect(preview.text?.text == "Final cross-turn answer")

            // Mismatched turnID or digest is rejected.
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.handle(.init(.acceptLatestReply(runID: f.run.id, invocationID: f.call.id, expectedRevision: descriptor.revision, turnID: "step-0", sha256: descriptor.sha256), expectedHostID: f.hostID))
            }
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.handle(.init(.acceptLatestReply(runID: f.run.id, invocationID: f.call.id, expectedRevision: descriptor.revision, turnID: descriptor.turnID, sha256: "bad"), expectedHostID: f.hostID))
            }

            let accepted = try await service.handle(.init(.acceptLatestReply(
                runID: f.run.id, invocationID: f.call.id, expectedRevision: descriptor.revision, turnID: descriptor.turnID, sha256: descriptor.sha256
            ), expectedHostID: f.hostID))
            #expect(accepted.run?.summary.status == .paused)
            #expect(accepted.run?.finishRequest == nil)
            let savedRun = try #require(await f.store.snapshot().runs.first { $0.id == f.run.id })
            #expect(savedRun.invocations[0].status == .succeeded)
            #expect(savedRun.invocations[0].result?.nativeTurnID == "step-2")
            #expect(savedRun.invocations[0].result?.operatorConfirmedAt != nil)
            #expect(savedRun.finishRequest == nil)

            // Reload fresh from disk to prove v17 ledger validation succeeds.
            let reopened = AgentWorkflowStore(fileURL: await f.store.fileURL, hostID: f.hostID)
            let reloaded = try #require(await reopened.snapshot().runs.first { $0.id == f.run.id })
            #expect(reloaded.invocations[0].result == savedRun.invocations[0].result)
            _ = try AgentWorkflowExecution(validating: reloaded)
        }
    }

    @Test("Protected approved actions allow only original-turn verification and forbid retry, cross-turn adoption, and continuation takeover")
    func protectedApprovedActionRestrictions() async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let f = try await makeAGYFixture(requiresApproval: true)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let prompt = f.call.submissionText(pluginID: "antigravity")
            let recovery = AgentWorkflowResultRecovery(
                store: f.store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in true }
            )
            let service = AgentWorkflowService(
                store: f.store,
                scan: { _ in [.init(f.instance)] },
                schedule: { _ in },
                backgroundRecovery: recovery,
                now: { now }
            )

            // 1. Mark for retry is forbidden.
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.handle(.init(.retryUncertainStep(runID: f.run.id, invocationID: f.call.id, expectedRevision: f.run.revision), expectedHostID: f.hostID))
            }

            // 2. Cross-turn latest reply is forbidden in preview, advertising, and commit.
            try writeAGYState(f, rows: [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Working", "tool_calls": [["name": "run_command"]]],
                ["step_index": 2, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nRetry publish\n</USER_REQUEST>"],
                ["step_index": 3, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Published on follow-up", "tool_calls": []],
            ])
            let stateWithFollowUp = try await service.handle(.init(.run(f.run.id), expectedHostID: f.hostID))
            #expect(stateWithFollowUp.recoverableUncertainInvocationIDs == nil)
            #expect(stateWithFollowUp.latestReplyInvocationIDs == nil)
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.handle(.init(.latestReply(runID: f.run.id, invocationID: f.call.id, offset: 0), expectedHostID: f.hostID))
            }

            // 3. Continuation takeover (observeStepTurn / failContinuation) is rejected on protected action.
            var execution = try AgentWorkflowExecution(validating: f.run)
            try execution.observeStepTurn(
                invocationID: f.call.id,
                instance: f.instance,
                turn: .init(id: "step-2", transcriptPath: f.transcript.path, prompt: "Retry publish")
            )
            #expect(execution.run.invocations.first(where: { $0.id == f.call.id })?.stepTurn == nil)
            #expect(throws: AgentWorkflowError.self) {
                try execution.failContinuation(
                    invocationID: f.call.id,
                    instance: f.instance,
                    turn: .init(id: "step-2", transcriptPath: f.transcript.path, prompt: "Retry publish"),
                    reason: "Failed"
                )
            }

            // 3.5. Transcript missing step-2 between step-0 and step-3 must fail closed and never bypass original-turn restriction.
            try writeAGYState(
                f,
                rows: [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Working", "tool_calls": [["name": "run_command"]]],
                    ["step_index": 3, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Cross-turn publish answer", "tool_calls": []],
                ],
                stepCount: 4
            )
            let stateWithGap = try await service.handle(.init(.run(f.run.id), expectedHostID: f.hostID))
            #expect(stateWithGap.latestReplyInvocationIDs == nil)
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.handle(.init(.latestReply(runID: f.run.id, invocationID: f.call.id, offset: 0), expectedHostID: f.hostID))
            }

            // 3.6. Contiguous indices (0..3) where step-2 has missing/invalid/mislabeled type must fail closed in entry, preview, AND direct commit.
            let forgedAnswer = "Cross-turn publish answer"
            let forgedSHA = SHA256.hash(data: Data(forgedAnswer.utf8)).map { String(format: "%02x", $0) }.joined()
            let corruptedStep2Rows: [[String: Any]] = [
                ["step_index": 2, "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nRetry publish\n</USER_REQUEST>"],
                ["step_index": 2, "type": "CORRUPTED_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nRetry publish\n</USER_REQUEST>"],
                ["step_index": 2, "type": "GENERIC", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nRetry publish\n</USER_REQUEST>"],
            ]
            for badStep2 in corruptedStep2Rows {
                try writeAGYState(
                    f,
                    rows: [
                        ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                        ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Working", "tool_calls": [["name": "run_command"]]],
                        badStep2,
                        ["step_index": 3, "type": "PLANNER_RESPONSE", "status": "DONE", "content": forgedAnswer, "tool_calls": []],
                    ],
                    stepCount: 4
                )
                let stateCorrupted = try await service.handle(.init(.run(f.run.id), expectedHostID: f.hostID))
                #expect(stateCorrupted.latestReplyInvocationIDs == nil)
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.handle(.init(.latestReply(runID: f.run.id, invocationID: f.call.id, offset: 0), expectedHostID: f.hostID))
                }
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.handle(.init(.acceptLatestReply(
                        runID: f.run.id,
                        invocationID: f.call.id,
                        expectedRevision: f.run.revision,
                        turnID: "step-0",
                        sha256: forgedSHA
                    ), expectedHostID: f.hostID))
                }
            }

            // 4. Original-turn verification IS allowed.
            try writeAGYState(f, rows: [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Published on original turn", "tool_calls": []],
            ])
            let stateOriginal = try await service.handle(.init(.run(f.run.id), expectedHostID: f.hostID))
            #expect(stateOriginal.latestReplyInvocationIDs == [f.call.id])
            let preview = try await service.handle(.init(.latestReply(runID: f.run.id, invocationID: f.call.id, offset: 0), expectedHostID: f.hostID))
            let descriptor = try #require(preview.latestReply)
            #expect(!descriptor.isFollowUpTurn && descriptor.turnID == "step-0")
            let accepted = try await service.handle(.init(.acceptLatestReply(
                runID: f.run.id, invocationID: f.call.id, expectedRevision: descriptor.revision, turnID: descriptor.turnID, sha256: descriptor.sha256
            ), expectedHostID: f.hostID))
            #expect(accepted.run?.summary.status == .paused)
            #expect(accepted.run?.nodes.first(where: { $0.id == f.call.nodeID })?.invocation?.status == .succeeded)
        }
    }

    @Test("Explicit step feeding an artifact-verified approval gate still validates the release manifest on latest-reply adoption and fails on invalid manifest")
    func explicitStepManifestVerificationNotBypassedOnLatestReplyAdoption() async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let f = try await makeAGYFixture(explicit: true, requiresArtifacts: true)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let prompt = f.call.submissionText(pluginID: "antigravity")
            try writeAGYState(f, rows: [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Not a valid JSON manifest", "tool_calls": []],
            ])
            let recovery = AgentWorkflowResultRecovery(
                store: f.store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in true }
            )
            let preview = try await recovery.latestReply(runID: f.run.id, invocationID: f.call.id)
            let settled = try await recovery.acceptLatestReply(
                runID: f.run.id,
                invocationID: f.call.id,
                expectedRevision: preview.descriptor.revision,
                turnID: preview.descriptor.turnID,
                sha256: preview.descriptor.sha256
            )
            #expect(settled.status == .paused)
            #expect(settled.invocations[0].status == .failed)
            #expect(settled.invocations[0].issue?.contains("release manifest") == true)
            #expect(settled.invocations[0].result == nil)
            let reopened = AgentWorkflowStore(fileURL: await f.store.fileURL, hostID: f.hostID)
            let reloaded = try #require(await reopened.snapshot().runs.first { $0.id == f.run.id })
            #expect(reloaded.invocations[0].status == .failed)
            _ = try AgentWorkflowExecution(validating: reloaded)
        }
    }

    @Test("Latest reply review and entry advertising enforce original conversation binding, original task delivery, readiness, capability, and post-verify rechecks", arguments: ["switched-conversation", "missing-restored-tab", "mismatched-original-input", "awaiting-human", "busy", "capability-issue", "changed-during-verify"])
    func latestReplyStrictBindingDeliveryAndPostVerifyGuards(scenario: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let f = try await makeAGYFixture(explicit: scenario == "changed-during-verify", requiresArtifacts: scenario == "changed-during-verify")
            defer { try? FileManager.default.removeItem(at: f.root) }
            let prompt = scenario == "mismatched-original-input"
                ? "Unrelated prompt that does not match workflow delivery"
                : f.call.submissionText(pluginID: "antigravity")
            try writeAGYState(f, rows: [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Candidate output", "tool_calls": []],
            ])
            var liveObs = AgentWorkflowObservation(f.instance)
            var instancesForCatalog: [AgentWorkflowObservation] = [liveObs]
            switch scenario {
            case "switched-conversation":
                liveObs.processID = 400
                liveObs.processRuntimeID = "switched-runtime"
                liveObs.conversationID = UUID().uuidString.lowercased()
                instancesForCatalog = [liveObs]
            case "missing-restored-tab":
                instancesForCatalog = []
            case "awaiting-human":
                liveObs.readiness = .awaitingHuman
                instancesForCatalog = [liveObs]
            case "busy":
                liveObs.readiness = .busy
                instancesForCatalog = [liveObs]
            case "capability-issue":
                liveObs.capabilityIssue = "Unsupported CLI version"
                instancesForCatalog = [liveObs]
            default:
                break
            }
            let catalogObs = instancesForCatalog
            _ = try await f.store.reconcile(catalogObs)

            let readinessCalls = LockIsolated(0)
            let recovery = AgentWorkflowResultRecovery(
                store: f.store,
                inspect: { $0 },
                inspectReadiness: { instance in
                    let callNumber = readinessCalls.withValue { count -> Int in
                        count += 1
                        return count
                    }
                    if scenario == "changed-during-verify", callNumber >= 3 {
                        var busy = instance
                        busy.readiness = .busy
                        return busy
                    }
                    return instance
                },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in !["awaiting-human", "busy", "capability-issue"].contains(scenario) }
            )
            let service = AgentWorkflowService(
                store: f.store,
                scan: { _ in catalogObs },
                schedule: { _ in },
                backgroundRecovery: recovery,
                now: { now }
            )

            if scenario != "changed-during-verify" {
                let runResponse = try await service.handle(.init(.run(f.run.id), expectedHostID: f.hostID))
                #expect(runResponse.latestReplyInvocationIDs == nil)
            }
            if scenario == "changed-during-verify" {
                let preview = try await recovery.latestReply(runID: f.run.id, invocationID: f.call.id)
                readinessCalls.setValue(0)
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await recovery.acceptLatestReply(
                        runID: f.run.id,
                        invocationID: f.call.id,
                        expectedRevision: preview.descriptor.revision,
                        turnID: preview.descriptor.turnID,
                        sha256: preview.descriptor.sha256
                    )
                }
                let unchanged = try #require(await f.store.snapshot().runs.first { $0.id == f.run.id }?.invocations.first { $0.id == f.call.id })
                #expect(unchanged.status == .uncertain && unchanged.result == nil)
            } else {
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.handle(.init(.latestReply(runID: f.run.id, invocationID: f.call.id, offset: 0), expectedHostID: f.hostID))
                }
            }
        }
    }

    @Test("Live original process with backgroundTurn unblocks on explicit interruption when idle and stays fail-closed when busy or overwritten without interruption", arguments: ["live-followup-idle", "live-terminal-interrupted", "live-followup-busy", "live-same-turn-overwrite"])
    func liveOriginalProcessBackgroundTurnInterruptionAndFailClosed(scenario: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let f = try await makeAGYFixture(backgroundReply: "Interim progress")
            defer { try? FileManager.default.removeItem(at: f.root) }
            let prompt = f.call.submissionText(pluginID: "antigravity")
            let rows: [[String: Any]] = switch scenario {
            case "live-followup-idle",
                 "live-followup-busy":
                [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Interim progress", "tool_calls": []],
                    ["step_index": 2, "type": "USER_INPUT", "source": "SYSTEM_SDK", "content": "Background step"],
                    ["step_index": 3, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nTake over\n</USER_REQUEST>"],
                    ["step_index": 4, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Manual answer", "tool_calls": []],
                ]
            case "live-terminal-interrupted":
                [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Interim progress", "tool_calls": []],
                ]
            default:
                [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Interim progress", "tool_calls": []],
                    ["step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Overwritten same-turn reply", "tool_calls": []],
                ]
            }
            try writeAGYState(f, rows: rows)

            let core = AntigravityPluginCore(sidecar: EchoPluginCore())
            if scenario == "live-terminal-interrupted" {
                let host = InterruptedTerminalPluginHost(conversationID: f.conversationID, pane: f.instance.workspacePane)
                await core.setOperatorTestHost(host)
            }
            let liveObs = AgentWorkflowObservation(f.instance)
            let recovery = AgentWorkflowResultRecovery(
                store: f.store,
                inspect: { $0 },
                inspectReadiness: { instance in
                    var updated = instance
                    if scenario == "live-followup-busy" {
                        updated.readiness = .busy
                    }
                    return updated
                },
                provider: { _ in core },
                originalProcessHasExited: { _ in false }
            )
            let sends = LockIsolated(0)
            let service = AgentWorkflowService(
                store: f.store,
                scan: { _ in [liveObs] },
                schedule: { _ in sends.withValue { $0 += 1 } },
                resumeStep: { _, _ in sends.withValue { $0 += 1 } },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )
            let runResponse = try await service.handle(.init(.run(f.run.id), expectedHostID: f.hostID))
            let shouldUnblock = scenario == "live-followup-idle" || scenario == "live-terminal-interrupted"
            if shouldUnblock {
                #expect(runResponse.backgroundResultInvocationIDs == [])
                let rev = try #require(runResponse.run?.summary.revision)
                let continued = try await service.handle(.init(.resume(f.run.id, expectedRevision: rev, roundLimit: nil), expectedHostID: f.hostID))
                #expect(continued.run?.summary.status == .paused)
                #expect(sends.value == 0)
                let savedCall = try #require(await f.store.snapshot().runs[0].invocations.first { $0.id == f.call.id })
                #expect(savedCall.status == .running && savedCall.interruptedTurnID == "step-0")
                #expect(try await f.store.snapshot().pendingReceipts?[f.call.id]?.backgroundTurn == nil)
            } else {
                // Busy or same-turn overwritten live process is `.temporarilyUnreviewable`:
                // hides unusable review button while keeping retry & resume fail-closed.
                #expect(runResponse.backgroundResultInvocationIDs == [])
                #expect(runResponse.recoverableUncertainInvocationIDs == nil)
                #expect(runResponse.latestReplyInvocationIDs == nil)
                let rev = try #require(runResponse.run?.summary.revision)
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.handle(.init(.resume(f.run.id, expectedRevision: rev, roundLimit: nil), expectedHostID: f.hostID))
                }
                #expect(sends.value == 0)
            }
        }
    }

    @Test("Same-turn superseded background reply restored via real Host restart stays paused with zero sends for both replyEnded and explicit steps, and preserves approval restriction", arguments: ["replyEnded", "explicit", "approval"])
    func sameTurnSupersededBackgroundReplyAfterRealLedgerRestore(mode: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-restore-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let dbURL = root.appendingPathComponent("conversation_summaries.db")
            let ledgerURL = root.appendingPathComponent("ledger.json")
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)

            let devInstance = AgentWorkflowInstance(
                hostID: hostID, pluginID: "antigravity", processID: 100, processRuntimeID: "orig-rt",
                workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%1", conversationID: conversationID, displayName: "AGY Dev",
                workingDirectory: root.path, capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await store.reconcile([.init(devInstance)])
            let dev = try #require(await store.snapshot().instances.first)

            let definition: AgentWorkflowDefinition
            let targetNodeID: UUID
            if mode == "approval" {
                let prep = AgentWorkflowNode(name: "Prep", content: .init(text: "Ready"))
                let pub = AgentWorkflowNode(name: "Publish", agentInstanceID: dev.id, input: .init(text: "Publish now"))
                var draft = AgentWorkflowDefinition(name: "Approve", hostID: hostID, nodes: [prep, pub], edges: [.init(source: prep.id, target: pub.id)], entryNodeID: prep.id)
                try draft.insertApproval(before: pub.id)
                definition = draft
                targetNodeID = pub.id
            } else {
                let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build fix"), completion: mode == "explicit" ? .explicit : .replyEnded)
                definition = AgentWorkflowDefinition(name: "Build", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id)
                targetNodeID = step.id
            }
            let savedDef = try await store.saveDefinition(definition, expectedRevision: nil)
            var run = try await store.start(definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
            if mode == "approval" {
                let prepID = try #require(definition.nodes.first(where: { $0.kind == .content })?.id)
                let gateID = try #require(definition.nodes.first(where: { $0.kind == .approval })?.id)
                run = try await store.update(runID: run.id) { execution in
                    _ = try execution.prepareInvocation(nodeID: prepID, now: now)
                    let gate = try execution.prepareInvocation(nodeID: gateID, now: now)
                    try execution.decideApproval(id: gate.id, approve: true, live: dev, now: now)
                }
            }
            run = try await store.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: targetNodeID, now: now)
                try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
                try execution.didWrite(invocationID: call.id)
                try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0", transcriptPath: transcript.path)
            }
            let call = try #require(run.invocations.last { $0.nodeID == targetNodeID })
            let stop = PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path, text: "Interim progress", hasPendingWork: true)
            _ = try await store.recordCompletionEvidence(.init(runID: run.id, invocation: call, instance: dev, candidate: stop))

            // Real Host restart reload via fresh AgentWorkflowStore (runs AgentWorkflowExecution(restoring:)).
            let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let restoredRun = try #require(await restartedStore.snapshot().runs.first { $0.id == run.id })
            let restoredCall = try #require(restoredRun.invocations.first { $0.id == call.id })
            if mode == "explicit" {
                #expect(restoredCall.status == .running && restoredCall.stepTurn?.completionRequested == false)
            } else {
                #expect(restoredCall.status == .uncertain)
            }

            // Same turn's interim reply was overwritten by later native output without a follow-up explicit input.
            let prompt = restoredCall.submissionText(pluginID: "antigravity")
            let rows: [[String: Any]] = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Interim progress", "tool_calls": []],
                ["step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Final same-turn reply without Stop", "tool_calls": []],
            ]
            let bytes = try rows.reduce(into: Data()) { data, row in
                try data.append(JSONSerialization.data(withJSONObject: row))
                data.append(10)
            }
            try bytes.write(to: transcript)
            var db: OpaquePointer?
            try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','CASCADE_RUN_STATUS_IDLE',0,3,'r1');", nil, nil, nil) == SQLITE_OK)

            var replacement = AgentWorkflowObservation(dev)
            replacement.processID = 222
            replacement.processRuntimeID = "restarted-rt"
            let replacementObs = replacement
            _ = try await restartedStore.reconcile([replacementObs])

            let recovery = AgentWorkflowResultRecovery(
                store: restartedStore,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in true }
            )
            let sends = LockIsolated(0)
            let service = AgentWorkflowService(
                store: restartedStore,
                scan: { _ in [replacementObs] },
                schedule: { _ in sends.withValue { $0 += 1 } },
                resumeStep: { _, _ in sends.withValue { $0 += 1 } },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )
            let continued = try await service.resume(runID: run.id, expectedRevision: restoredRun.revision)
            #expect(continued.status == .paused)
            #expect(sends.value == 0)
            let updatedCall = try #require(continued.invocations.first { $0.id == call.id })
            if mode == "approval" {
                #expect(updatedCall.status == .uncertain && updatedCall.interruptedTurnID == nil)
            } else {
                #expect(updatedCall.status == .running && updatedCall.interruptedTurnID == "step-0")
            }
            #expect(try await restartedStore.snapshot().pendingReceipts?[call.id]?.backgroundTurn == nil)

            // Verify clean v17 ledger reload after migration.
            let reloaded = try #require(await AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID).snapshot().runs.first { $0.id == run.id })
            _ = try AgentWorkflowExecution(validating: reloaded)
        }
    }

    @Test("Retry rejects unaccepted tasks that already have a final Stop in pending receipt or early completions, and rejects mid-flight late Stop without deleting evidence", arguments: ["pending-receipt-final-stop", "early-stop", "midflight-late-stop"])
    func retryPreservesUnacceptedReceiptAndMidFlightStopEvidence(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-r5-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hostID = UUID()
        let conversationID = UUID().uuidString.lowercased()
        let transcript = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs/transcript.jsonl")
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let initialStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let devInstance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "antigravity", processID: 100, processRuntimeID: "orig-rt",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: conversationID, displayName: "AGY Dev",
            workingDirectory: root.path, capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
        )
        _ = try await initialStore.reconcile([.init(devInstance)])
        let dev = try #require(await initialStore.snapshot().instances.first)
        let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build fix"))
        let savedDef = try await initialStore.saveDefinition(.init(name: "R5", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id), expectedRevision: nil)
        var run = try await initialStore.start(definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        run = try await initialStore.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: step.id, now: now)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
            try execution.didWrite(invocationID: call.id)
            if scenario == "midflight-late-stop" {
                try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0", transcriptPath: transcript.path)
            }
        }
        let initialCall = try #require(run.invocations.first)
        if scenario == "pending-receipt-final-stop" {
            let stop = PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path, text: "Already finished", hasPendingWork: false)
            try await initialStore.saveContinuations([], completions: [.init(writer: dev, event: stop, startedAt: now)], runID: run.id, invocationID: initialCall.id)
            let submission = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "step-0", transcriptPath: transcript.path, text: initialCall.submissionText(pluginID: "antigravity"))
            _ = try await initialStore.recordPendingReceipt(.init(runID: run.id, invocation: initialCall, instance: dev, candidate: submission))
        } else if scenario == "early-stop" {
            let stop = PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path, text: "Already done", hasPendingWork: false)
            try await initialStore.saveContinuations([], completions: [.init(writer: dev, event: stop, startedAt: now)], runID: run.id, invocationID: initialCall.id)
        }
        // Real Host restart via fresh AgentWorkflowStore transitions .awaitingAcceptance/.running to .uncertain.
        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        run = try #require(await store.snapshot().runs.first { $0.id == run.id })
        let call = try #require(run.invocations.first)
        #expect(call.status == .uncertain)

        let runID = run.id
        let syncCalls = LockIsolated(0)
        let recovery = AgentWorkflowResultRecovery(
            store: store,
            inspect: { $0 },
            provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
            synchronizeIngress: {
                let count = syncCalls.withValue { value -> Int in
                    value += 1
                    return value
                }
                if scenario == "midflight-late-stop", count == 2 {
                    let stop = PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path, text: "Late final Stop", hasPendingWork: false)
                    _ = try await store.recordCompletionEvidence(.init(runID: runID, invocation: call, instance: dev, candidate: stop))
                }
            },
            originalProcessHasExited: { _ in false }
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [.init(dev)] },
            schedule: { _ in },
            backgroundRecovery: recovery,
            now: { now }
        )
        if scenario != "midflight-late-stop" {
            let state = try await service.handle(.init(.run(run.id), expectedHostID: hostID))
            #expect(state.recoverableUncertainInvocationIDs == nil)
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: run.revision)
        }
        let snapshot = try await store.snapshot()
        #expect(snapshot.runs.first(where: { $0.id == run.id })?.invocations.first?.status == .uncertain)
        if scenario == "early-stop" {
            #expect(snapshot.earlyCompletions?[call.id]?.isEmpty == false)
        } else {
            #expect(snapshot.pendingReceipts?[call.id]?.completion?.kind == .stopCandidate)
        }
    }

    @Test("Bare .submitted receipt without Stop recovers acceptance and interruption on first Continue with zero sends, and never deadlocks operator recovery", arguments: ["interrupted-followup", "uninterrupted-no-stop"])
    func bareSubmittedReceiptRecoversWithoutDeadlock(scenario: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-bare-receipt-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let dbURL = root.appendingPathComponent("conversation_summaries.db")
            let ledgerURL = root.appendingPathComponent("ledger.json")
            let initialStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)

            let devInstance = AgentWorkflowInstance(
                hostID: hostID, pluginID: "antigravity", processID: 100, processRuntimeID: "orig-rt",
                workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%1", conversationID: conversationID, displayName: "AGY Dev",
                workingDirectory: root.path, capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await initialStore.reconcile([.init(devInstance)])
            let dev = try #require(await initialStore.snapshot().instances.first)
            let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build fix"))
            let savedDef = try await initialStore.saveDefinition(.init(name: "Bare receipt", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id), expectedRevision: nil)
            var run = try await initialStore.start(definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
            run = try await initialStore.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
                try execution.didWrite(invocationID: call.id)
            }
            let initialCall = try #require(run.invocations.first)
            let prompt = initialCall.submissionText(pluginID: "antigravity")
            let submission = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "step-0", transcriptPath: transcript.path, text: prompt)
            #expect(try await initialStore.recordPendingReceipt(.init(runID: run.id, invocation: initialCall, instance: dev, candidate: submission)))

            // Real Host restart while nativeTurnID == nil and only a bare .submitted receipt exists.
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let restored = try #require(await store.snapshot().runs.first { $0.id == run.id })
            let call = try #require(restored.invocations.first)
            #expect(call.status == .uncertain && call.nativeTurnID == nil)

            let rows: [[String: Any]] = if scenario == "interrupted-followup" {
                [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Working", "tool_calls": [["name": "run_command"]]],
                    ["step_index": 2, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nFinish manually\n</USER_REQUEST>"],
                    ["step_index": 3, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Follow-up completed answer", "tool_calls": []],
                ]
            } else {
                [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "No Stop emitted", "tool_calls": []],
                ]
            }
            let bytes = try rows.reduce(into: Data()) { data, row in
                try data.append(JSONSerialization.data(withJSONObject: row))
                data.append(10)
            }
            try bytes.write(to: transcript)
            var db: OpaquePointer?
            try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','CASCADE_RUN_STATUS_IDLE',0,\(rows.count),'r1');", nil, nil, nil) == SQLITE_OK)

            let sends = LockIsolated(0)
            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in false }
            )
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [.init(dev)] },
                schedule: { _ in sends.withValue { $0 += 1 } },
                resumeStep: { _, _ in sends.withValue { $0 += 1 } },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )

            if scenario == "interrupted-followup" {
                let continued = try await service.resume(runID: run.id, expectedRevision: restored.revision)
                #expect(continued.status == .paused && sends.value == 0)
                let recoveredCall = try #require(continued.invocations.first { $0.id == call.id })
                #expect(recoveredCall.status == .running && recoveredCall.nativeTurnID == "step-0" && recoveredCall.interruptedTurnID == "step-0")
                let runResponse = try await service.handle(.init(.run(run.id), expectedHostID: hostID))
                #expect(runResponse.latestReplyInvocationIDs == [call.id])
                #expect(runResponse.recoverableUncertainInvocationIDs == [call.id])
                let preview = try await service.handle(.init(.latestReply(runID: run.id, invocationID: call.id, offset: 0), expectedHostID: hostID))
                let descriptor = try #require(preview.latestReply)
                #expect(descriptor.turnID == "step-2" && descriptor.isFollowUpTurn)
                let accepted = try await service.handle(.init(.acceptLatestReply(
                    runID: run.id, invocationID: call.id, expectedRevision: descriptor.revision, turnID: descriptor.turnID, sha256: descriptor.sha256
                ), expectedHostID: hostID))
                #expect(accepted.run?.summary.status == .paused)
                #expect(accepted.run?.nodes.first?.invocation?.status == .succeeded)
            } else {
                let runResponse = try await service.handle(.init(.run(run.id), expectedHostID: hostID))
                #expect(runResponse.recoverableUncertainInvocationIDs == [call.id])
                let retried = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: restored.revision)
                #expect(retried.status == .paused && retried.invocations.first?.status == .failed)
            }
        }
    }

    @Test("Retry and restarted rebind query fresh inspectReadiness and reject transitions from ready to busy or awaitingHuman", arguments: [AgentWorkflowReadiness.busy, .awaitingHuman])
    func operatorActionsRejectStaleReadyWhenFreshReadinessTurnsBusyOrAwaitingHuman(liveState: AgentWorkflowReadiness) async throws {
        let f = try await makeAGYFixture(explicit: false, interrupted: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let readinessCalls = LockIsolated(0)
        // `inspect` returns stale `.ready` (matching production `inspectWorkflowInstance`),
        // while `inspectReadiness` reflects the live flip before commit.
        let recovery = AgentWorkflowResultRecovery(
            store: f.store,
            inspect: { instance in
                var stale = instance
                stale.readiness = .ready
                return stale
            },
            inspectReadiness: { instance in
                let callNumber = readinessCalls.withValue { count -> Int in
                    count += 1
                    return count
                }
                var updated = instance
                updated.readiness = callNumber >= 2 ? liveState : .ready
                return updated
            },
            provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
            originalProcessHasExited: { _ in true }
        )
        let readyObs = AgentWorkflowObservation(f.instance)
        let service = AgentWorkflowService(
            store: f.store,
            scan: { _ in [readyObs] },
            schedule: { _ in },
            backgroundRecovery: recovery,
            now: { now }
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.retryUncertainStep(runID: f.run.id, invocationID: f.call.id, expectedRevision: f.run.revision)
        }
        let unchanged = try #require(await f.store.snapshot().runs.first { $0.id == f.run.id }?.invocations.first { $0.id == f.call.id })
        #expect(unchanged.status == .running && unchanged.interruptedTurnID == "step-0")

        // Second-Continue restarted AGY rebind also queries fresh inspectReadiness and rejects busy/awaitingHuman.
        var replacement = AgentWorkflowObservation(f.instance)
        replacement.processID = 333
        replacement.processRuntimeID = "restarted-busy-rt"
        let replacementObs = replacement
        _ = try await f.store.reconcile([replacementObs])
        readinessCalls.setValue(2)
        let rebindService = AgentWorkflowService(
            store: f.store,
            scan: { _ in [replacementObs] },
            schedule: { _ in },
            backgroundRecovery: recovery,
            now: { now }
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await rebindService.resume(runID: f.run.id, expectedRevision: f.run.revision)
        }
    }

    @Test(
        "Non-approval explicit step: submit -> restart -> late Stop through real EventRouter blocks retry, preserves receipt evidence, and recovers without resending",
        arguments: ["router-receive-unavailable-inspect", "router-buffered-continuation-completions", "router-receive-live-inspect"]
    )
    func explicitUnacceptedReceiptLateStopAfterRestartThroughEventRouter(scenario: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-r5-router-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let dbURL = root.appendingPathComponent("conversation_summaries.db")
            let ledgerURL = root.appendingPathComponent("ledger.json")
            let initialStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)

            let originalPID: Int32 = 100
            let originalRuntimeID = "501:100:1800000010:4"
            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let devObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: originalPID, processRuntimeID: originalRuntimeID,
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await initialStore.reconcile([devObs])
            let dev = try #require(await initialStore.snapshot().instances.first)
            let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build fix"), completion: .explicit)
            let savedDef = try await initialStore.saveDefinition(
                .init(name: "R5 Router", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id),
                expectedRevision: nil
            )
            var run = try await initialStore.start(
                definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
                now: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            run = try await initialStore.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
                try execution.didWrite(invocationID: call.id)
            }
            let initialCall = try #require(run.invocations.first)
            let prompt = initialCall.submissionText(pluginID: "antigravity")
            let finalText = "Explicit turn finished before restart"

            // Write verified native transcript for step-0 -> step-1.
            let rows: [[String: Any]] = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": finalText, "tool_calls": []],
            ]
            var jsonl = ""
            for row in rows {
                let data = try JSONSerialization.data(withJSONObject: row)
                jsonl += try #require(String(bytes: data, encoding: .utf8)) + "\n"
            }
            try Data(jsonl.utf8).write(to: transcript)
            var db: OpaquePointer?
            try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(
                db,
                "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','CASCADE_RUN_STATUS_IDLE',0,2,'r1');",
                nil, nil, nil
            ) == SQLITE_OK)

            // 1. Persist bare `.submitted` receipt (`nativeTurnID == nil`).
            let submitted = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "step-0", transcriptPath: transcript.path, text: prompt)
            #expect(try await initialStore.recordPendingReceipt(.init(
                runID: run.id, invocation: initialCall, instance: dev, candidate: submitted, hookStartedAt: now
            )))

            // 2. Real Host restart: fresh AgentWorkflowStore loads from disk -> status == .uncertain, nativeTurnID == nil, no in-memory pending submission.
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let restartedRun = try #require(await store.snapshot().runs.first { $0.id == run.id })
            let call = try #require(restartedRun.invocations.first)
            #expect(call.status == .uncertain && call.nativeTurnID == nil)

            let activeObs: AgentWorkflowObservation
            let peer: PluginIngressPeer
            if scenario == "router-buffered-continuation-completions" {
                // Simulate restarted catalog process (same agentID & conversationID, new PID/runtimeID) so
                // `bufferPendingCompletion` stores the Stop exclusively into `receipt.continuationCompletions`.
                let restartedPID: Int32 = 200
                activeObs = AgentWorkflowObservation(
                    pluginID: "antigravity", processID: restartedPID, processRuntimeID: "501:200:1800000020:9",
                    workspacePane: pane, paneID: "%1", conversationID: conversationID,
                    displayName: "AGY Dev", workingDirectory: root.path,
                    capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
                )
                _ = try await store.reconcile([activeObs])
                peer = try #require(PluginIngressPeer.capture(peerPID: restartedPID, userID: 501) { _ in
                    .init(processID: restartedPID, parentProcessID: 1, userID: 501, startSeconds: 1_800_000_020, startMicroseconds: 9)
                })
            } else {
                activeObs = devObs
                peer = try #require(PluginIngressPeer.capture(peerPID: originalPID, userID: 501) { _ in
                    .init(processID: originalPID, parentProcessID: 1, userID: 501, startSeconds: 1_800_000_010, startMicroseconds: 4)
                })
            }

            // 3. Deliver the late final Stop for step-0 through a real AgentWorkflowEventRouter.
            let runner = AgentWorkflowRunner(store: store, transport: .init(
                inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in Issue.record("Unexpected runner resend.") }
            ), onFailure: { Issue.record(Comment(rawValue: $0)) })
            let router = AgentWorkflowEventRouter(
                store: store,
                runner: runner,
                inspect: { instance in
                    if scenario == "router-receive-unavailable-inspect" {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    return instance
                },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) }
            )
            let stopEvent = PluginEvent(
                pluginID: "antigravity",
                sessionID: conversationID,
                tmuxPane: "%1",
                workflow: .init(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path, text: finalText, hasPendingWork: false)
            )
            _ = try await router.receive(stopEvent, peer: peer)
            await router.shutdown()
            await runner.shutdown()

            let afterStop = try await store.snapshot()
            let afterRun = try #require(afterStop.runs.first { $0.id == run.id })
            let afterCall = try #require(afterRun.invocations.first)
            if scenario == "router-buffered-continuation-completions" {
                #expect(afterCall.status == .uncertain && afterCall.nativeTurnID == nil)
                #expect(afterStop.pendingReceipts?[call.id]?.completion == nil)
                #expect(afterStop.earlyCompletions?[call.id] == nil)
                #expect(afterStop.pendingReceipts?[call.id]?.continuationCompletions?.count == 1)
            } else if scenario == "router-receive-unavailable-inspect" {
                #expect(afterCall.status == .uncertain && afterCall.nativeTurnID == nil)
                #expect(afterStop.pendingReceipts?[call.id]?.completion?.kind == .stopCandidate)
            } else {
                #expect(afterCall.status == .running && afterCall.nativeTurnID == "step-0")
                #expect(afterCall.stepTurn?.stopped == true)
            }

            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in scenario == "router-buffered-continuation-completions" }
            )
            let resends = LockIsolated(0)
            let resumeRunner = AgentWorkflowRunner(store: store, transport: .init(
                inspect: { $0 },
                prepare: { _, _ in },
                write: { _, _ in
                    resends.withValue { $0 += 1 }
                    Issue.record("Original task must not be resent after receiving late final Stop.")
                }
            ), onFailure: { Issue.record(Comment(rawValue: $0)) })
            let reminders = LockIsolated(0)
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [activeObs] },
                schedule: { await resumeRunner.schedule(runID: $0) },
                resumeStep: { invocation, _ in
                    #expect(invocation.nativeTurnID == "step-0" && invocation.stepTurn?.stopped == true)
                    reminders.withValue { $0 += 1 }
                },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )

            // Entry advertising MUST hide Mark for retry, and retry submission MUST throw without deleting evidence.
            let runState = try await service.handle(.init(.run(run.id), expectedHostID: hostID))
            #expect(runState.recoverableUncertainInvocationIDs == nil)
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: afterRun.revision)
            }
            let preserved = try await store.snapshot()
            #expect(preserved.pendingReceipts?[call.id]?.resolvedCompletion(for: .init(nativeTurnID: "step-0", transcriptPath: transcript.path))?.kind == .stopCandidate)
            if scenario == "router-buffered-continuation-completions" {
                #expect(preserved.pendingReceipts?[call.id]?.continuationCompletions?.count == 1)
            }

            // Continue reconciles the buffered Stop into accepted + stopped stepTurn without resending the original task.
            let continued = try await service.resume(runID: run.id, expectedRevision: afterRun.revision)
            await resumeRunner.shutdown()
            #expect(resends.value == 0)
            let settledCall = try #require(continued.invocations.first)
            #expect(continued.invocations.count == 1)
            #expect(settledCall.id == call.id)
            #expect(settledCall.nativeTurnID == "step-0")
            #expect(settledCall.stepTurn?.id == "step-0")
            #expect(settledCall.stepTurn?.stopped == true)
            #expect(reminders.value == 1)
            let reloaded = try #require(await AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID).snapshot().runs.first { $0.id == run.id })
            _ = try AgentWorkflowExecution(validating: reloaded)
        }
    }

    @Test(
        "Settled .interrupted Stop hook through real EventRouter allows retry and latest-reply adoption when idle while still protecting late final Stop",
        arguments: ["retry", "latest-reply", "late-final-stop"]
    )
    func settledInterruptedEventThroughEventRouterAllowsOperatorRecoveryAndProtectsLateStop(scenario: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-r5-interrupted-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let dbURL = root.appendingPathComponent("conversation_summaries.db")
            let ledgerURL = root.appendingPathComponent("ledger.json")
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)

            let pid: Int32 = 100
            let runtimeID = "501:100:1800000010:4"
            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let devObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: pid, processRuntimeID: runtimeID,
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await store.reconcile([devObs])
            let dev = try #require(await store.snapshot().instances.first)
            let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build fix"))
            let savedDef = try await store.saveDefinition(
                .init(name: "R5 Interrupted", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id),
                expectedRevision: nil
            )
            var run = try await store.start(
                definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
                now: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            run = try await store.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
                try execution.didWrite(invocationID: call.id)
                try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0", transcriptPath: transcript.path)
            }
            let call = try #require(run.invocations.first)
            let prompt = call.submissionText(pluginID: "antigravity")

            // Deliver a real USER_CANCELED `.interrupted` Stop hook (`hasPendingWork == false`) through EventRouter.
            let peer = try #require(PluginIngressPeer.capture(peerPID: pid, userID: 501) { _ in
                .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 1_800_000_010, startMicroseconds: 4)
            })
            let runner = AgentWorkflowRunner(store: store, transport: .init(
                inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in Issue.record("Unexpected resend.") }
            ), onFailure: { Issue.record(Comment(rawValue: $0)) })
            let router = AgentWorkflowEventRouter(
                store: store, runner: runner, inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) }
            )
            let interruptedEvent = PluginEvent(
                pluginID: "antigravity",
                sessionID: conversationID,
                tmuxPane: "%1",
                workflow: .init(
                    kind: .interrupted,
                    nativeTurnID: "step-0",
                    transcriptPath: transcript.path,
                    text: "USER_CANCELED",
                    hasPendingWork: false
                )
            )
            _ = try await router.receive(interruptedEvent, peer: peer)

            let afterInterrupt = try await store.snapshot()
            let pausedRun = try #require(afterInterrupt.runs.first { $0.id == run.id })
            let interruptedCall = try #require(pausedRun.invocations.first { $0.id == call.id })
            #expect(pausedRun.status == .paused)
            #expect(interruptedCall.status == .running && interruptedCall.interruptedTurnID == "step-0")
            #expect(afterInterrupt.pendingReceipts?[call.id]?.completion?.kind == .interrupted)

            // Write native AGY transcript for latest-reply verification (and original delivery check).
            let rows: [[String: Any]] = if scenario == "latest-reply" {
                [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Interrupted mid-tool", "tool_calls": [["name": "run_command"]]],
                    ["step_index": 2, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\nFinish it manually\n</USER_REQUEST>"],
                    ["step_index": 3, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Completed manual follow-up", "tool_calls": []],
                ]
            } else {
                [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Interrupted mid-tool", "tool_calls": [["name": "run_command"]]],
                ]
            }
            var jsonl = ""
            for row in rows {
                let data = try JSONSerialization.data(withJSONObject: row)
                jsonl += try #require(String(bytes: data, encoding: .utf8)) + "\n"
            }
            try Data(jsonl.utf8).write(to: transcript)
            var db: OpaquePointer?
            try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(
                db,
                "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','CASCADE_RUN_STATUS_IDLE',0,\(rows.count),'r1');",
                nil, nil, nil
            ) == SQLITE_OK)

            if scenario == "late-final-stop" {
                let lateStop = PluginEvent(
                    pluginID: "antigravity",
                    sessionID: conversationID,
                    tmuxPane: "%1",
                    workflow: .init(
                        kind: .stopCandidate,
                        nativeTurnID: "step-0",
                        transcriptPath: transcript.path,
                        text: "Late final completion",
                        hasPendingWork: false
                    )
                )
                let latePeer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501) { current in
                    if current == 101 {
                        return .init(processID: 101, parentProcessID: pid, userID: 501, startSeconds: 1_800_000_020, startMicroseconds: 4)
                    }
                    return .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 1_800_000_010, startMicroseconds: 4)
                })
                _ = try await router.receive(lateStop, peer: latePeer)
            }
            await router.shutdown()
            await runner.shutdown()

            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in false }
            )
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [devObs] },
                schedule: { _ in },
                backgroundRecovery: recovery,
                now: { now }
            )

            let currentRun = try #require(await store.snapshot().runs.first { $0.id == run.id })
            let state = try await service.handle(.init(.run(run.id), expectedHostID: hostID))

            switch scenario {
            case "retry":
                #expect(state.recoverableUncertainInvocationIDs == [call.id])
                let retried = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: currentRun.revision)
                let failedCall = try #require(retried.invocations.first { $0.id == call.id })
                #expect(failedCall.status == .failed && failedCall.interruptedTurnID == nil)
                #expect(try await store.snapshot().pendingReceipts?[call.id] == nil)
            case "latest-reply":
                #expect(state.recoverableUncertainInvocationIDs == [call.id])
                #expect(state.latestReplyInvocationIDs == [call.id])
                let preview = try await service.handle(.init(.latestReply(runID: run.id, invocationID: call.id, offset: 0), expectedHostID: hostID))
                let descriptor = try #require(preview.latestReply)
                #expect(descriptor.turnID == "step-2" && descriptor.isFollowUpTurn)
                let accepted = try await service.handle(.init(.acceptLatestReply(
                    runID: run.id, invocationID: call.id, expectedRevision: descriptor.revision, turnID: descriptor.turnID, sha256: descriptor.sha256
                ), expectedHostID: hostID))
                #expect(accepted.run?.nodes.first(where: { $0.id == call.nodeID })?.invocation?.status == .succeeded)
                #expect(try await store.snapshot().pendingReceipts?[call.id] == nil)
            default:
                #expect(state.recoverableUncertainInvocationIDs == nil)
                #expect(state.latestReplyInvocationIDs == nil)
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: currentRun.revision)
                }
                #expect(try await store.snapshot().pendingReceipts?[call.id]?.resolvedCompletion(for: .init(nativeTurnID: "step-0", transcriptPath: transcript.path))?.kind == .stopCandidate)
            }
            let reloaded = try #require(await AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID).snapshot().runs.first { $0.id == run.id })
            _ = try AgentWorkflowExecution(validating: reloaded)
        }
    }

    @Test(
        "Old background Stop in receipt.completion does not shadow a subsequent final Stop or failure delivered into continuationCompletions, while an unsuperseded background Stop remains blocked",
        arguments: ["same-text-final-stop", "buffered-failure", "only-background-stop"]
    )
    func mixedOldBackgroundStopAndBufferedFinalOutcomeFromRestartedProcess(scenario: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-r5-mixed-bg-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let dbURL = root.appendingPathComponent("conversation_summaries.db")
            let ledgerURL = root.appendingPathComponent("ledger.json")
            let initialStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)

            let originalPID: Int32 = 100
            let originalRuntimeID = "501:100:1800000010:4"
            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let devObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: originalPID, processRuntimeID: originalRuntimeID,
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await initialStore.reconcile([devObs])
            let dev = try #require(await initialStore.snapshot().instances.first)
            let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build fix"), completion: .explicit)
            let savedDef = try await initialStore.saveDefinition(
                .init(name: "R5 Mixed BG", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id),
                expectedRevision: nil
            )
            var run = try await initialStore.start(
                definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
                now: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            run = try await initialStore.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
                try execution.didWrite(invocationID: call.id)
            }
            let initialCall = try #require(run.invocations.first)
            let prompt = initialCall.submissionText(pluginID: "antigravity")
            let sharedText = "Interim and final answer match verbatim"

            let rows: [[String: Any]] = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": sharedText, "tool_calls": []],
            ]
            var jsonl = ""
            for row in rows {
                let data = try JSONSerialization.data(withJSONObject: row)
                jsonl += try #require(String(bytes: data, encoding: .utf8)) + "\n"
            }
            try Data(jsonl.utf8).write(to: transcript)
            var db: OpaquePointer?
            try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(
                db,
                "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','CASCADE_RUN_STATUS_IDLE',0,2,'r1');",
                nil, nil, nil
            ) == SQLITE_OK)

            // 1. Before restart: persist `.submitted` receipt + interim background Stop (`hasPendingWork: true`).
            let submitted = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "step-0", transcriptPath: transcript.path, text: prompt)
            #expect(try await initialStore.recordPendingReceipt(.init(
                runID: run.id, invocation: initialCall, instance: dev, candidate: submitted, hookStartedAt: now
            )))
            let interimStop = PluginWorkflowEvent(
                kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path,
                text: sharedText, hasPendingWork: true
            )
            _ = try await initialStore.recordCompletionEvidence(.init(
                runID: run.id, invocation: initialCall, instance: dev, candidate: interimStop,
                hookStartedAt: now.addingTimeInterval(10)
            ))

            // 2. Real Host restart: fresh store -> status == .uncertain, nativeTurnID == nil, receipt.completion == interimStop (`hasPendingWork: true`).
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let restartedRun = try #require(await store.snapshot().runs.first { $0.id == run.id })
            let call = try #require(restartedRun.invocations.first)
            #expect(call.status == .uncertain && call.nativeTurnID == nil)

            let restartedPID: Int32 = 200
            let restartedObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: restartedPID, processRuntimeID: "501:200:1800000020:9",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await store.reconcile([restartedObs])
            let restartedPeer = try #require(PluginIngressPeer.capture(peerPID: restartedPID, userID: 501) { _ in
                .init(processID: restartedPID, parentProcessID: 1, userID: 501, startSeconds: 1_800_000_020, startMicroseconds: 9)
            })

            // 3. Restarted process delivers the final Stop (same verbatim text!) or failure into `receipt.continuationCompletions` via real EventRouter.
            if scenario != "only-background-stop" {
                let runner = AgentWorkflowRunner(store: store, transport: .init(
                    inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in Issue.record("Unexpected resend.") }
                ), onFailure: { Issue.record(Comment(rawValue: $0)) })
                let router = AgentWorkflowEventRouter(
                    store: store, runner: runner, inspect: { $0 },
                    provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) }
                )
                let followEvent = PluginEvent(
                    pluginID: "antigravity",
                    sessionID: conversationID,
                    tmuxPane: "%1",
                    workflow: .init(
                        kind: scenario == "buffered-failure" ? .failed : .stopCandidate,
                        nativeTurnID: "step-0",
                        transcriptPath: transcript.path,
                        text: scenario == "buffered-failure" ? "Provider quota exceeded" : sharedText,
                        hasPendingWork: false
                    )
                )
                _ = try await router.receive(followEvent, peer: restartedPeer)
                await router.shutdown()
                await runner.shutdown()
            }

            let preContinue = try await store.snapshot()
            let preRun = try #require(preContinue.runs.first { $0.id == run.id })
            let preCall = try #require(preRun.invocations.first { $0.id == call.id })
            let preReceipt = try #require(preContinue.pendingReceipts?[call.id])
            let turn = PluginWorkflowTurn(nativeTurnID: "step-0", transcriptPath: transcript.path)
            #expect(preReceipt.completion?.hasPendingWork == true)
            #expect(preReceipt.backgroundTurn == turn)
            if scenario == "only-background-stop" {
                #expect(preReceipt.resolvedCompletion(for: turn)?.hasPendingWork == true)
                #expect(preContinue.hasUnresolvedBackgroundCompletion(for: preCall))
            } else {
                #expect(preReceipt.continuationCompletions?.count == 2)
                #expect(preReceipt.resolvedCompletion(for: turn)?.hasPendingWork == false)
                #expect(preContinue.hasPendingFinalCompletion(for: preCall))
                #expect(!preContinue.hasUnresolvedBackgroundCompletion(for: preCall))
            }

            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in true }
            )
            let resends = LockIsolated(0)
            let resumeRunner = AgentWorkflowRunner(store: store, transport: .init(
                inspect: { $0 },
                prepare: { _, _ in },
                write: { _, _ in
                    resends.withValue { $0 += 1 }
                    Issue.record("Original task must not be resent.")
                }
            ), onFailure: { Issue.record(Comment(rawValue: $0)) })
            let reminders = LockIsolated(0)
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [restartedObs] },
                schedule: { await resumeRunner.schedule(runID: $0) },
                resumeStep: { invocation, _ in
                    #expect(invocation.nativeTurnID == "step-0" && invocation.stepTurn?.stopped == true)
                    reminders.withValue { $0 += 1 }
                },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )

            // Mark for retry MUST remain blocked across all three cases (final Stop/failure OR active background work).
            let state = try await service.handle(.init(.run(run.id), expectedHostID: hostID))
            #expect(state.recoverableUncertainInvocationIDs == nil)
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: preRun.revision)
            }

            switch scenario {
            case "same-text-final-stop":
                let continued = try await service.resume(runID: run.id, expectedRevision: preRun.revision)
                await resumeRunner.shutdown()
                #expect(resends.value == 0)
                let settled = try #require(continued.invocations.first)
                #expect(continued.invocations.count == 1 && settled.id == call.id)
                #expect(settled.nativeTurnID == "step-0" && settled.stepTurn?.stopped == true)
                #expect(reminders.value == 1)
                #expect(try await store.snapshot().pendingReceipts?[call.id]?.backgroundTurn == nil)
            case "buffered-failure":
                let continued = try await service.resume(runID: run.id, expectedRevision: preRun.revision)
                await resumeRunner.shutdown()
                #expect(resends.value == 0 && reminders.value == 0)
                let failed = try #require(continued.invocations.first)
                #expect(continued.status == .paused && failed.status == .failed)
                #expect(failed.issue == "Provider quota exceeded")
            default:
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.resume(runID: run.id, expectedRevision: preRun.revision)
                }
                await resumeRunner.shutdown()
                #expect(resends.value == 0 && reminders.value == 0)
                #expect(try await store.snapshot().runs.first(where: { $0.id == run.id })?.invocations.first?.nativeTurnID == nil)
            }
            let reloaded = try #require(await AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID).snapshot().runs.first { $0.id == run.id })
            _ = try AgentWorkflowExecution(validating: reloaded)
        }
    }

    @Test("Background reply confirmation rejects adoption and preserves evidence when a buffered failure arrives after preview")
    func backgroundReplyConfirmationRejectsBufferedFailureAfterPreview() async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-r5-bg-fail-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let dbURL = root.appendingPathComponent("conversation_summaries.db")
            let ledgerURL = root.appendingPathComponent("ledger.json")
            let initialStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)

            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let origObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: 100, processRuntimeID: "501:100:1800000010:4",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await initialStore.reconcile([origObs])
            let dev = try #require(await initialStore.snapshot().instances.first)
            let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build fix"), completion: .explicit)
            let savedDef = try await initialStore.saveDefinition(
                .init(name: "R5 BG Fail", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id),
                expectedRevision: nil
            )
            var run = try await initialStore.start(
                definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
                now: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            run = try await initialStore.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
                try execution.didWrite(invocationID: call.id)
                try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0", transcriptPath: transcript.path)
                try execution.requestStepCompletion(invocationID: call.id, instance: dev, turnID: "step-0", now: now)
            }
            let initialCall = try #require(run.invocations.first)
            let prompt = initialCall.submissionText(pluginID: "antigravity")
            let savedReply = "Saved background reply"

            let rows: [[String: Any]] = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": savedReply, "tool_calls": []],
            ]
            var jsonl = ""
            for row in rows {
                let data = try JSONSerialization.data(withJSONObject: row)
                jsonl += try #require(String(bytes: data, encoding: .utf8)) + "\n"
            }
            try Data(jsonl.utf8).write(to: transcript)
            var db: OpaquePointer?
            try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(
                db,
                "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','CASCADE_RUN_STATUS_IDLE',0,2,'r1');",
                nil, nil, nil
            ) == SQLITE_OK)

            let bgStop = PluginWorkflowEvent(
                kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path,
                text: savedReply, hasPendingWork: true
            )
            _ = try await initialStore.recordCompletionEvidence(.init(
                runID: run.id, invocation: initialCall, instance: dev, candidate: bgStop,
                hookStartedAt: now.addingTimeInterval(10)
            ))

            // Real Host restart -> status == .uncertain, original process exited, restarted catalog process active.
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let restartedRun = try #require(await store.snapshot().runs.first { $0.id == run.id })
            let call = try #require(restartedRun.invocations.first)
            #expect(call.status == .uncertain)

            let restartedPID: Int32 = 200
            let restartedObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: restartedPID, processRuntimeID: "501:200:1800000020:9",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await store.reconcile([restartedObs])
            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in true }
            )

            // 1. Operator previews the saved background reply before failure arrives.
            let preview = try await recovery.backgroundResult(runID: run.id, invocationID: call.id)
            #expect(preview.text == savedReply)

            // 2. Before confirmation, restarted process delivers a `.failed` event into `continuationCompletions` (run revision unchanged).
            let restartedPeer = try #require(PluginIngressPeer.capture(peerPID: restartedPID, userID: 501) { _ in
                .init(processID: restartedPID, parentProcessID: 1, userID: 501, startSeconds: 1_800_000_020, startMicroseconds: 9)
            })
            let runner = AgentWorkflowRunner(store: store, transport: .init(
                inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in Issue.record("Unexpected resend.") }
            ), onFailure: { Issue.record(Comment(rawValue: $0)) })
            let router = AgentWorkflowEventRouter(
                store: store, runner: runner, inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) }
            )
            let failEvent = PluginEvent(
                pluginID: "antigravity",
                sessionID: conversationID,
                tmuxPane: "%1",
                workflow: .init(
                    kind: .failed, nativeTurnID: "step-0", transcriptPath: transcript.path,
                    text: "Remote publish rejected", hasPendingWork: false
                )
            )
            _ = try await router.receive(failEvent, peer: restartedPeer)
            await router.shutdown()
            await runner.shutdown()

            let afterFailure = try await store.snapshot()
            #expect(afterFailure.runs.first(where: { $0.id == run.id })?.revision == preview.descriptor.revision)

            // 3. Confirmation MUST fail and preserve the failure receipt rather than succeeding with the stale background reply.
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await recovery.acceptBackgroundResult(
                    runID: run.id,
                    invocationID: call.id,
                    expectedRevision: preview.descriptor.revision,
                    sha256: preview.descriptor.sha256
                )
            }
            let preserved = try await store.snapshot()
            let turn = PluginWorkflowTurn(nativeTurnID: "step-0", transcriptPath: transcript.path)
            #expect(preserved.runs.first(where: { $0.id == run.id })?.invocations.first?.status == .uncertain)
            #expect(preserved.pendingReceipts?[call.id]?.resolvedCompletion(for: turn)?.kind == .failed)

            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [restartedObs] },
                schedule: { _ in Issue.record("Failed run must not schedule.") },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )
            let state = try await service.handle(.init(.run(run.id), expectedHostID: hostID))
            #expect(state.backgroundResultInvocationIDs?.isEmpty != false)
            let continued = try await service.resume(runID: run.id, expectedRevision: preview.descriptor.revision)
            #expect(continued.status == .paused)
            #expect(continued.invocations.first?.status == .failed)
            #expect(continued.invocations.first?.issue == "Remote publish rejected")
        }
    }

    @Test("Buffered unsettled .interrupted event after restart recovers acceptance and interruption on first Continue with zero sends even without terminal banner or follow-up input")
    func bufferedUnsettledInterruptedEventRecoversAfterRestartWithoutExternalProof() async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-r5-unsettled-int-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let dbURL = root.appendingPathComponent("conversation_summaries.db")
            let ledgerURL = root.appendingPathComponent("ledger.json")
            let initialStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)

            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let origObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: 100, processRuntimeID: "501:100:1800000010:4",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await initialStore.reconcile([origObs])
            let dev = try #require(await initialStore.snapshot().instances.first)
            let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build fix"), completion: .explicit)
            let savedDef = try await initialStore.saveDefinition(
                .init(name: "R5 Unsettled Interrupted", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id),
                expectedRevision: nil
            )
            var run = try await initialStore.start(
                definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
                now: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            run = try await initialStore.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
                try execution.didWrite(invocationID: call.id)
            }
            let initialCall = try #require(run.invocations.first)
            let prompt = initialCall.submissionText(pluginID: "antigravity")

            // Native transcript has ONLY the original turn ending mid-tool (no follow-up input, no terminal interruption banner).
            let rows: [[String: Any]] = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Mid-tool", "tool_calls": [["name": "run_command"]]],
            ]
            var jsonl = ""
            for row in rows {
                let data = try JSONSerialization.data(withJSONObject: row)
                jsonl += try #require(String(bytes: data, encoding: .utf8)) + "\n"
            }
            try Data(jsonl.utf8).write(to: transcript)
            var db: OpaquePointer?
            try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(
                db,
                "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','CASCADE_RUN_STATUS_IDLE',0,2,'r1');",
                nil, nil, nil
            ) == SQLITE_OK)

            // 1. Bare `.submitted` receipt persisted (`nativeTurnID == nil`), then real Host restart.
            let submitted = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "step-0", transcriptPath: transcript.path, text: prompt)
            #expect(try await initialStore.recordPendingReceipt(.init(
                runID: run.id, invocation: initialCall, instance: dev, candidate: submitted, hookStartedAt: now
            )))

            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let restartedRun = try #require(await store.snapshot().runs.first { $0.id == run.id })
            let call = try #require(restartedRun.invocations.first)
            #expect(call.status == .uncertain && call.nativeTurnID == nil)

            // 2. Restarted process delivers `.interrupted` into `receipt.continuationCompletions`.
            let restartedPID: Int32 = 200
            let restartedObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: restartedPID, processRuntimeID: "501:200:1800000020:9",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await store.reconcile([restartedObs])
            let restartedPeer = try #require(PluginIngressPeer.capture(peerPID: restartedPID, userID: 501) { _ in
                .init(processID: restartedPID, parentProcessID: 1, userID: 501, startSeconds: 1_800_000_020, startMicroseconds: 9)
            })
            let runner = AgentWorkflowRunner(store: store, transport: .init(
                inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in Issue.record("Unexpected resend.") }
            ), onFailure: { Issue.record(Comment(rawValue: $0)) })
            let router = AgentWorkflowEventRouter(
                store: store, runner: runner, inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) }
            )
            let interruptedEvent = PluginEvent(
                pluginID: "antigravity",
                sessionID: conversationID,
                tmuxPane: "%1",
                workflow: .init(
                    kind: .interrupted, nativeTurnID: "step-0", transcriptPath: transcript.path,
                    text: "USER_CANCELED", hasPendingWork: false
                )
            )
            _ = try await router.receive(interruptedEvent, peer: restartedPeer)
            await router.shutdown()
            await runner.shutdown()

            let afterEvent = try await store.snapshot()
            #expect(afterEvent.pendingReceipts?[call.id]?.completion == nil)
            #expect(afterEvent.pendingReceipts?[call.id]?.continuationCompletions?.count == 1)
            #expect(afterEvent.hasPendingFinalCompletion(for: call))

            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in true }
            )
            let sends = LockIsolated(0)
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [restartedObs] },
                schedule: { _ in sends.withValue { $0 += 1 } },
                resumeStep: { _, _ in sends.withValue { $0 += 1 } },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )

            // Retry is blocked until the unsettled interruption is reconciled.
            let preState = try await service.handle(.init(.run(run.id), expectedHostID: hostID))
            #expect(preState.recoverableUncertainInvocationIDs == nil)
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: restartedRun.revision)
            }

            // First Continue atomically accepts `step-0` and transitions to interrupted with ZERO sends.
            let continued = try await service.resume(runID: run.id, expectedRevision: restartedRun.revision)
            #expect(sends.value == 0)
            #expect(continued.status == .paused)
            let settled = try #require(continued.invocations.first)
            #expect(settled.nativeTurnID == "step-0")
            #expect(settled.status == .running && settled.interruptedTurnID == "step-0")
            #expect(settled.stepTurn?.stopped == true)

            // Now that the interruption is settled, operator can immediately mark for retry and reload v17 cleanly.
            let postState = try await service.handle(.init(.run(run.id), expectedHostID: hostID))
            #expect(postState.recoverableUncertainInvocationIDs == [call.id])
            let retried = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: continued.revision)
            #expect(retried.invocations.first?.status == .failed)
            let reloaded = try #require(await AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID).snapshot().runs.first { $0.id == run.id })
            _ = try AgentWorkflowExecution(validating: reloaded)
        }
    }

    @Test(
        "Accepted uncertain explicit step with buffered-only background Stop (backgroundTurn == nil) blocks retry until proven superseded",
        arguments: ["intact-buffered-background", "superseded-buffered-background"]
    )
    func acceptedUncertainStepWithBufferedOnlyBackgroundStopProtectsEvidenceUntilSuperseded(scenario: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-r5-buf-bg-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let dbURL = root.appendingPathComponent("conversation_summaries.db")
            let ledgerURL = root.appendingPathComponent("ledger.json")
            let initialStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)

            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let origObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: 100, processRuntimeID: "501:100:1800000010:4",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await initialStore.reconcile([origObs])
            let dev = try #require(await initialStore.snapshot().instances.first)
            let step = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, input: .init(text: "Build fix"), completion: .explicit)
            let savedDef = try await initialStore.saveDefinition(
                .init(name: "R5 Buffered BG", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id),
                expectedRevision: nil
            )
            var run = try await initialStore.start(
                definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
                now: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            run = try await initialStore.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
                try execution.didWrite(invocationID: call.id)
                try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "step-0", transcriptPath: transcript.path)
                try execution.requestStepCompletion(invocationID: call.id, instance: dev, turnID: "step-0", now: now)
            }
            let initialCall = try #require(run.invocations.first)
            let prompt = initialCall.submissionText(pluginID: "antigravity")

            let rows: [[String: Any]] = if scenario == "intact-buffered-background" {
                [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Interim progress", "tool_calls": []],
                ]
            } else {
                [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Interim progress", "tool_calls": []],
                    ["step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Overwritten same-turn reply", "tool_calls": []],
                ]
            }
            var jsonl = ""
            for row in rows {
                let data = try JSONSerialization.data(withJSONObject: row)
                jsonl += try #require(String(bytes: data, encoding: .utf8)) + "\n"
            }
            try Data(jsonl.utf8).write(to: transcript)
            var db: OpaquePointer?
            try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(
                db,
                "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','CASCADE_RUN_STATUS_IDLE',0,\(rows.count),'r1');",
                nil, nil, nil
            ) == SQLITE_OK)

            // Real Host restart -> accepted step transitions to `.uncertain`, with `backgroundTurn == nil`.
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let restartedRun = try #require(await store.snapshot().runs.first { $0.id == run.id })
            let call = try #require(restartedRun.invocations.first)
            #expect(call.status == .uncertain && call.nativeTurnID == "step-0")

            // Restarted process delivers `hasPendingWork: true` exclusively into `receipt.continuationCompletions` (`backgroundTurn == nil`).
            let restartedPID: Int32 = 200
            let restartedObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: restartedPID, processRuntimeID: "501:200:1800000020:9",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await store.reconcile([restartedObs])
            let restartedPeer = try #require(PluginIngressPeer.capture(peerPID: restartedPID, userID: 501) { _ in
                .init(processID: restartedPID, parentProcessID: 1, userID: 501, startSeconds: 1_800_000_020, startMicroseconds: 9)
            })
            let runner = AgentWorkflowRunner(store: store, transport: .init(
                inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in Issue.record("Unexpected resend.") }
            ), onFailure: { Issue.record(Comment(rawValue: $0)) })
            let router = AgentWorkflowEventRouter(
                store: store, runner: runner, inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) }
            )
            let bufferedBG = PluginEvent(
                pluginID: "antigravity",
                sessionID: conversationID,
                tmuxPane: "%1",
                workflow: .init(
                    kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path,
                    text: "Interim progress", hasPendingWork: true
                )
            )
            _ = try await router.receive(bufferedBG, peer: restartedPeer)
            await router.shutdown()
            await runner.shutdown()

            let snapshot = try await store.snapshot()
            let receipt = try #require(snapshot.pendingReceipts?[call.id])
            let turn = PluginWorkflowTurn(nativeTurnID: "step-0", transcriptPath: transcript.path)
            #expect(receipt.backgroundTurn == nil && receipt.completion == nil)
            #expect(receipt.continuationCompletions?.count == 1)
            #expect(snapshot.unresolvedBackgroundTurn(for: call) == turn)

            // Direct store retry without supersession verification MUST ALWAYS reject and preserve the buffered background receipt.
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await store.retryUncertainStep(
                    runID: run.id,
                    invocationID: call.id,
                    expectedRevision: restartedRun.revision,
                    expectedReceipt: receipt,
                    expectedEarlyCompletions: snapshot.earlyCompletions?[call.id],
                    reason: "Direct retry"
                )
            }
            #expect(try await store.snapshot().pendingReceipts?[call.id]?.continuationCompletions?.count == 1)

            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                originalProcessHasExited: { _ in true }
            )
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [restartedObs] },
                schedule: { _ in },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )

            let state = try await service.handle(.init(.run(run.id), expectedHostID: hostID))
            if scenario == "intact-buffered-background" {
                #expect(state.recoverableUncertainInvocationIDs == nil)
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: restartedRun.revision)
                }
                #expect(try await store.snapshot().pendingReceipts?[call.id]?.continuationCompletions?.count == 1)
            } else {
                #expect(state.recoverableUncertainInvocationIDs == [call.id])
                let retried = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: restartedRun.revision)
                #expect(retried.invocations.first?.status == .failed)
                let reloaded = try #require(await AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID).snapshot().runs.first { $0.id == run.id })
                _ = try AgentWorkflowExecution(validating: reloaded)
            }
        }
    }

    @Test(
        "Buffered background reply from a still-live resumed process B cannot be previewed, adopted, or treated as exited overwrite even after original process A exits",
        arguments: ["live-emitter-blocks-adoption-and-overwrite", "exited-emitter-allows-adoption"]
    )
    func bufferedBackgroundReplyRequiresActualEmittingProcessExit(scenario: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-r5-live-b-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let dbURL = root.appendingPathComponent("conversation_summaries.db")
            let ledgerURL = root.appendingPathComponent("ledger.json")
            let initialStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)

            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let processAObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: 100, processRuntimeID: "501:100:1800000010:4",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await initialStore.reconcile([processAObs])
            let devA = try #require(await initialStore.snapshot().instances.first)
            let step = AgentWorkflowNode(name: "Implement", agentInstanceID: devA.id, input: .init(text: "Build fix"), completion: .explicit)
            let savedDef = try await initialStore.saveDefinition(
                .init(name: "R5 Live B", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id),
                expectedRevision: nil
            )
            var run = try await initialStore.start(
                definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
                now: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            run = try await initialStore.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: devA, now: now)
                try execution.didWrite(invocationID: call.id)
                try execution.accept(invocationID: call.id, instance: devA, nativeTurnID: "step-0", transcriptPath: transcript.path)
                try execution.requestStepCompletion(invocationID: call.id, instance: devA, turnID: "step-0", now: now)
            }
            let initialCall = try #require(run.invocations.first)
            let prompt = initialCall.submissionText(pluginID: "antigravity")
            let interimText = "Interim progress from live process B"

            func writeRows(_ rows: [[String: Any]]) throws {
                var jsonl = ""
                for row in rows {
                    let data = try JSONSerialization.data(withJSONObject: row)
                    jsonl += try #require(String(bytes: data, encoding: .utf8)) + "\n"
                }
                try Data(jsonl.utf8).write(to: transcript)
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
            }

            try writeRows([
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": interimText, "tool_calls": []],
            ])

            // Real Host restart -> process A exits, step becomes `.uncertain`.
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let restartedRun = try #require(await store.snapshot().runs.first { $0.id == run.id })
            let call = try #require(restartedRun.invocations.first)
            #expect(call.status == .uncertain && call.nativeTurnID == "step-0")

            // Process B resumes the same conversation in the same tab and emits a buffered `hasPendingWork: true` reply.
            let processBPID: Int32 = 200
            let processBObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: processBPID, processRuntimeID: "501:200:1800000020:9",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await store.reconcile([processBObs])
            let peerB = try #require(PluginIngressPeer.capture(peerPID: 201, userID: 501) { current in
                if current == 201 {
                    return .init(processID: 201, parentProcessID: processBPID, userID: 501, startSeconds: 1_800_000_025, startMicroseconds: 9)
                }
                return .init(processID: processBPID, parentProcessID: 1, userID: 501, startSeconds: 1_800_000_020, startMicroseconds: 9)
            })
            let runner = AgentWorkflowRunner(store: store, transport: .init(
                inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in Issue.record("Unexpected resend.") }
            ), onFailure: { Issue.record(Comment(rawValue: $0)) })
            let router = AgentWorkflowEventRouter(
                store: store, runner: runner, inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) }
            )
            let bufferedFromB = PluginEvent(
                pluginID: "antigravity",
                sessionID: conversationID,
                tmuxPane: "%1",
                workflow: .init(
                    kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path,
                    text: interimText, hasPendingWork: true
                )
            )
            _ = try await router.receive(bufferedFromB, peer: peerB)
            await router.shutdown()
            await runner.shutdown()

            let exactSHA = SHA256.hash(data: Data(interimText.utf8)).map { String(format: "%02x", $0) }.joined()
            if scenario == "live-emitter-blocks-adoption-and-overwrite" {
                // Only A (100) has exited; B (200) is STILL ALIVE.
                let recovery = AgentWorkflowResultRecovery(
                    store: store,
                    inspect: { $0 },
                    provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                    originalProcessHasExited: { $0.processID == 100 }
                )
                // Idle live emitter B can be previewed with originalProcessStillRunning=true,
                // while legacy acceptBackgroundResult without confirmedLiveProcess is STILL rejected,
                // and busy emitter B cannot be previewed at all.
                let liveProof = try await recovery.backgroundResult(runID: run.id, invocationID: call.id)
                #expect(liveProof.backgroundWriter.processID == 200)
                #expect(liveProof.descriptor.originalProcessStillRunning == true)
                let busyRecovery = AgentWorkflowResultRecovery(
                    store: store,
                    inspect: { $0 },
                    inspectReadiness: { instance in
                        var busy = instance
                        busy.readiness = .busy
                        return busy
                    },
                    provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                    originalProcessHasExited: { $0.processID == 100 }
                )
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await busyRecovery.backgroundResult(runID: run.id, invocationID: call.id)
                }
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await recovery.acceptBackgroundResult(
                        runID: run.id,
                        invocationID: call.id,
                        expectedRevision: restartedRun.revision,
                        sha256: exactSHA
                    )
                }
                let preserved = try await store.snapshot()
                #expect(preserved.runs.first(where: { $0.id == run.id })?.invocations.first?.status == .uncertain)
                #expect(preserved.pendingReceipts?[call.id]?.continuationCompletions?.count == 1)

                // Even if same-turn native output overwrites the interim text while B is still alive (no explicit interruption),
                // `backgroundReplyStatus` must stay `.pendingOrVerifiable` and retry must still be blocked.
                try writeRows([
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": interimText, "tool_calls": []],
                    ["step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Later output while B still running", "tool_calls": []],
                ])
                let service = AgentWorkflowService(
                    store: store,
                    scan: { _ in [processBObs] },
                    schedule: { _ in },
                    recoverResults: { try await recovery.recover($0) },
                    backgroundRecovery: recovery,
                    now: { now }
                )
                let state = try await service.handle(.init(.run(run.id), expectedHostID: hostID))
                #expect(state.recoverableUncertainInvocationIDs == nil)
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.retryUncertainStep(runID: run.id, invocationID: call.id, expectedRevision: restartedRun.revision)
                }
                #expect(try await store.snapshot().pendingReceipts?[call.id]?.continuationCompletions?.count == 1)
            } else {
                // Both A (100) and B (200) have exited, and process C (300) restored the conversation.
                let processCObs = AgentWorkflowObservation(
                    pluginID: "antigravity", processID: 300, processRuntimeID: "501:300:1800000030:1",
                    workspacePane: pane, paneID: "%1", conversationID: conversationID,
                    displayName: "AGY Dev", workingDirectory: root.path,
                    capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
                )
                _ = try await store.reconcile([processCObs])
                let recovery = AgentWorkflowResultRecovery(
                    store: store,
                    inspect: { $0 },
                    provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                    originalProcessHasExited: { $0.processID == 100 || $0.processID == 200 }
                )
                let proof = try await recovery.backgroundResult(runID: run.id, invocationID: call.id)
                #expect(proof.backgroundWriter.processID == 200)
                #expect(proof.live.processID == 300)
                let accepted = try await recovery.acceptBackgroundResult(
                    runID: run.id,
                    invocationID: call.id,
                    expectedRevision: proof.descriptor.revision,
                    sha256: proof.descriptor.sha256
                )
                #expect(accepted.status == .paused)
                #expect(accepted.invocations.first?.status == .succeeded)
                #expect(accepted.invocations.first?.result?.text == interimText)
                #expect(try await store.snapshot().pendingReceipts?[call.id] == nil)
                let reloaded = try #require(await AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID).snapshot().runs.first { $0.id == run.id })
                _ = try AgentWorkflowExecution(validating: reloaded)
            }
        }
    }

    @Test(
        "Continue refuses to clear an exited process A background receipt if live process B delivers a newer matching-text background Stop during sync or before atomic commit",
        arguments: ["during-second-sync", "during-post-recheck-inspect"]
    )
    func continueRejectsStaleBackgroundClearingWhenLiveProcessBDeliversMatchingReplyConcurrently(timing: String) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-r5-race-b-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let conversationID = UUID().uuidString.lowercased()
            let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let dbURL = root.appendingPathComponent("conversation_summaries.db")
            let ledgerURL = root.appendingPathComponent("ledger.json")
            let initialStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)

            let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let processAObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: 100, processRuntimeID: "501:100:1800000010:4",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await initialStore.reconcile([processAObs])
            let devA = try #require(await initialStore.snapshot().instances.first)
            let step = AgentWorkflowNode(name: "Implement", agentInstanceID: devA.id, input: .init(text: "Build fix"), completion: .explicit)
            let savedDef = try await initialStore.saveDefinition(
                .init(name: "R5 Race B", hostID: hostID, nodes: [step], edges: [], entryNodeID: step.id),
                expectedRevision: nil
            )
            var run = try await initialStore.start(
                definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
                now: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            run = try await initialStore.update(runID: run.id) { execution in
                let call = try execution.prepareInvocation(nodeID: step.id, now: now)
                try execution.beginWriting(invocationID: call.id, instance: devA, now: now)
                try execution.didWrite(invocationID: call.id)
                try execution.accept(invocationID: call.id, instance: devA, nativeTurnID: "step-0", transcriptPath: transcript.path)
                try execution.requestStepCompletion(invocationID: call.id, instance: devA, turnID: "step-0", now: now)
            }
            let initialCall = try #require(run.invocations.first)
            let prompt = initialCall.submissionText(pluginID: "antigravity")
            let interimText = "Interim progress"

            // A's interim reply was overwritten by later same-turn output so initial check sees `.provenSuperseded`.
            let rows: [[String: Any]] = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": interimText, "tool_calls": []],
                ["step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Overwritten same-turn reply", "tool_calls": []],
            ]
            var jsonl = ""
            for row in rows {
                let data = try JSONSerialization.data(withJSONObject: row)
                jsonl += try #require(String(bytes: data, encoding: .utf8)) + "\n"
            }
            try Data(jsonl.utf8).write(to: transcript)
            var db: OpaquePointer?
            try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(
                db,
                "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(conversationID)','CASCADE_RUN_STATUS_IDLE',0,3,'r1');",
                nil, nil, nil
            ) == SQLITE_OK)

            let interimFromA = PluginWorkflowEvent(
                kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path,
                text: interimText, hasPendingWork: true
            )
            _ = try await initialStore.recordCompletionEvidence(.init(
                runID: run.id, invocation: initialCall, instance: devA, candidate: interimFromA,
                hookStartedAt: now.addingTimeInterval(10)
            ))

            // Real Host restart -> A exited, live process B restored the conversation.
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let restartedRun = try #require(await store.snapshot().runs.first { $0.id == run.id })
            let call = try #require(restartedRun.invocations.first)
            #expect(call.status == .uncertain)

            let processBPID: Int32 = 200
            let processBObs = AgentWorkflowObservation(
                pluginID: "antigravity", processID: processBPID, processRuntimeID: "501:200:1800000020:9",
                workspacePane: pane, paneID: "%1", conversationID: conversationID,
                displayName: "AGY Dev", workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            _ = try await store.reconcile([processBObs])
            let peerB = try #require(PluginIngressPeer.capture(peerPID: 201, userID: 501) { current in
                if current == 201 {
                    return .init(processID: 201, parentProcessID: processBPID, userID: 501, startSeconds: 1_800_000_025, startMicroseconds: 9)
                }
                return .init(processID: processBPID, parentProcessID: 1, userID: 501, startSeconds: 1_800_000_020, startMicroseconds: 9)
            })
            let routerRunner = AgentWorkflowRunner(store: store, transport: .init(
                inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in Issue.record("Unexpected resend.") }
            ), onFailure: { Issue.record(Comment(rawValue: $0)) })
            let router = AgentWorkflowEventRouter(
                store: store, runner: routerRunner, inspect: { $0 },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) }
            )
            let bufferedFromB = PluginEvent(
                pluginID: "antigravity",
                sessionID: conversationID,
                tmuxPane: "%1",
                workflow: .init(
                    kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcript.path,
                    text: interimText, hasPendingWork: true
                )
            )

            let syncCalls = LockIsolated(0)
            let injected = LockIsolated(false)
            let recovery = AgentWorkflowResultRecovery(
                store: store,
                inspect: { instance in
                    if timing == "during-post-recheck-inspect", !injected.value {
                        injected.setValue(true)
                        _ = try await router.receive(bufferedFromB, peer: peerB)
                    }
                    return instance
                },
                provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
                synchronizeIngress: {
                    let count = syncCalls.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    if timing == "during-second-sync", count == 2, !injected.value {
                        injected.setValue(true)
                        _ = try await router.receive(bufferedFromB, peer: peerB)
                    }
                },
                originalProcessHasExited: { $0.processID == 100 }
            )
            let sends = LockIsolated(0)
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [processBObs] },
                schedule: { _ in sends.withValue { $0 += 1 } },
                resumeStep: { _, _ in sends.withValue { $0 += 1 } },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                now: { now }
            )

            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.resume(runID: run.id, expectedRevision: restartedRun.revision)
            }
            await router.shutdown()
            await routerRunner.shutdown()

            #expect(injected.value)
            #expect(sends.value == 0)
            let after = try await store.snapshot()
            let afterCall = try #require(after.runs.first(where: { $0.id == run.id })?.invocations.first)
            #expect(afterCall.status == .uncertain && afterCall.interruptedTurnID == nil)
            let turn = PluginWorkflowTurn(nativeTurnID: "step-0", transcriptPath: transcript.path)
            let evidence = try #require(after.pendingReceipts?[call.id]?.resolvedCompletionEvidence(for: turn))
            #expect(evidence.event.hasPendingWork && evidence.writer?.processID == processBPID)
        }
    }

    @Test(
        "Paused background-wait Antigravity run unlocks Review latest reply, Mark for retry, and Continue across verified omitted step_type=17 errors while keeping unverified gaps and mid-turn truncated replies blocked",
        arguments: [
            "adoptLatestReply",
            "continueRecoversSuperseded",
            "tailErrorUnlocksRetryAndContinue",
            "midTurnErrorTruncatedStaysBlocked",
            "unverifiedGapRemainsBlocked",
        ]
    )
    func pausedBackgroundRunRecoversAcrossAntigravityOmittedNativeErrorSteps(scenario: String) async throws {
        let interim = "Interim background progress reply"
        let finalReply = "Final verified repair report after user follow-up"
        let f = try await makeAGYFixture(backgroundReply: interim)
        defer { try? FileManager.default.removeItem(at: f.root) }

        let prompt = f.call.submissionText(pluginID: "antigravity")
        let rows: [[String: Any]]
        let stepCount: Int
        let nativeSteps: [(Int, Int, Int)]
        switch scenario {
        case "tailErrorUnlocksRetryAndContinue":
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": interim, "tool_calls": []],
            ]
            stepCount = 3
            nativeSteps = [(2, 17, 3)]
        case "midTurnErrorTruncatedStaysBlocked":
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": interim, "tool_calls": []],
                // step_index 2 omitted mid-turn (native ERROR)
                ["step_index": 3, "type": "SYSTEM_MESSAGE", "source": "SYSTEM", "status": "DONE", "content": "Background task finished"],
                ["step_index": 4, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Partial", "truncated_fields": ["content"], "tool_calls": []],
            ]
            stepCount = 5
            nativeSteps = [(2, 17, 3)]
        default:
            rows = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(prompt)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": interim, "tool_calls": []],
                ["step_index": 2, "type": "ERROR_MESSAGE", "source": "SYSTEM", "status": "DONE"],
                // step_index 3 omitted
                ["step_index": 4, "type": "SYSTEM_MESSAGE", "source": "SYSTEM", "status": "DONE", "content": "Background task finished"],
                ["step_index": 5, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n[Workflow progress check-in]\n</USER_REQUEST>"],
                // step_index 6 omitted
                ["step_index": 7, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"],
                // step_index 8 omitted
                ["step_index": 9, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"],
                ["step_index": 10, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": finalReply, "tool_calls": []],
            ]
            stepCount = 11
            nativeSteps = scenario == "unverifiedGapRemainsBlocked"
                ? [(3, 17, 3), (6, 17, 3), (8, 14, 3)]
                : [(3, 17, 3), (6, 17, 3), (8, 17, 3)]
        }
        try writeAGYState(f, rows: rows, stepCount: stepCount)
        let nativeDBPath = f.root.appendingPathComponent("conversations/\(f.conversationID).db")
        try FileManager.default.createDirectory(at: nativeDBPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        var nativeDB: OpaquePointer?
        try #require(sqlite3_open(nativeDBPath.path, &nativeDB) == SQLITE_OK)
        defer { sqlite3_close(nativeDB) }
        try #require(sqlite3_exec(nativeDB, "CREATE TABLE steps(idx,step_type,status);", nil, nil, nil) == SQLITE_OK)
        for (idx, stepType, status) in nativeSteps {
            try #require(sqlite3_exec(nativeDB, "INSERT INTO steps VALUES(\(idx),\(stepType),\(status));", nil, nil, nil) == SQLITE_OK)
        }

        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let recovery = AgentWorkflowResultRecovery(
            store: f.store,
            inspect: { $0 },
            inspectReadiness: { $0 },
            provider: { _ in core },
            originalProcessHasExited: { _ in false }
        )
        let scheduled = LockIsolated(0)
        let service = AgentWorkflowService(
            store: f.store,
            scan: { _ in [.init(f.instance)] },
            schedule: { _ in scheduled.withValue { $0 += 1 } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            now: { now }
        )

        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let detail = try await service.handle(.init(.run(f.run.id), expectedHostID: f.hostID))
            switch scenario {
            case "adoptLatestReply":
                #expect(detail.backgroundResultInvocationIDs == [])
                #expect(detail.latestReplyInvocationIDs == [f.call.id])
                #expect(detail.recoverableUncertainInvocationIDs == [f.call.id])

                let preview = try await service.handle(.init(.latestReply(runID: f.run.id, invocationID: f.call.id, offset: 0), expectedHostID: f.hostID))
                let desc = try #require(preview.latestReply)
                #expect(desc.turnID == "step-9")
                #expect(desc.isFollowUpTurn)
                #expect(preview.text?.text == finalReply)

                let accepted = try await service.handle(.init(
                    .acceptLatestReply(runID: f.run.id, invocationID: f.call.id, expectedRevision: desc.revision, turnID: desc.turnID, sha256: desc.sha256),
                    expectedHostID: f.hostID
                ))
                let updatedRun = try #require(accepted.run)
                #expect(updatedRun.summary.status == .paused)
                let savedCall = try #require(try await f.store.snapshot().runs.first(where: { $0.id == f.run.id })?.invocations.first(where: { $0.id == f.call.id }))
                #expect(savedCall.status == .succeeded)
                #expect(savedCall.result?.nativeTurnID == "step-9")
                #expect(savedCall.result?.text == finalReply)
                let continued = try await service.resume(runID: f.run.id, expectedRevision: updatedRun.summary.revision)
                #expect(continued.status == .running)
                #expect(scheduled.value == 1)

            case "continueRecoversSuperseded":
                #expect(detail.latestReplyInvocationIDs == [f.call.id])
                #expect(detail.recoverableUncertainInvocationIDs == [f.call.id])
                let resumed = try await service.resume(runID: f.run.id, expectedRevision: f.run.revision)
                // Continue cleanly clears the superseded background receipt and marks the turn interrupted instead of deadlocking.
                #expect(resumed.status == .paused)
                #expect(scheduled.value == 0)
                let savedCall = try #require(resumed.invocations.first(where: { $0.id == f.call.id }))
                #expect(savedCall.status == .running && savedCall.interruptedTurnID == "step-0")
                #expect(try await f.store.snapshot().pendingReceipts?[f.call.id]?.backgroundTurn == nil)

            case "tailErrorUnlocksRetryAndContinue":
                #expect(detail.backgroundResultInvocationIDs == [])
                #expect(detail.latestReplyInvocationIDs == nil)
                #expect(detail.recoverableUncertainInvocationIDs == [f.call.id])
                let retried = try await service.retryUncertainStep(runID: f.run.id, invocationID: f.call.id, expectedRevision: f.run.revision)
                #expect(retried.status == .paused)
                #expect(retried.invocations.first(where: { $0.id == f.call.id })?.status == .failed)
                let continued = try await service.resume(runID: f.run.id, expectedRevision: retried.revision)
                #expect(continued.status == .running)
                #expect(scheduled.value == 1)

            default: // "midTurnErrorTruncatedStaysBlocked", "unverifiedGapRemainsBlocked"
                #expect(detail.backgroundResultInvocationIDs == [])
                #expect(detail.latestReplyInvocationIDs == nil)
                #expect(detail.recoverableUncertainInvocationIDs == nil)
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await service.resume(runID: f.run.id, expectedRevision: f.run.revision)
                }
                #expect(scheduled.value == 0)
            }
        }
    }
}

private actor InterruptedTerminalPluginHost: PluginHost {
    let conversationID: String
    let pane: WorkspacePaneIdentity

    init(conversationID: String, pane: WorkspacePaneIdentity) {
        self.conversationID = conversationID
        self.pane = pane
    }

    func eventOrigin(paneID: String) -> PluginEventOrigin? {
        .init(pluginID: "antigravity", paneID: paneID, workspacePane: pane, conversationID: conversationID, processID: "100", runtimeID: "orig-runtime")
    }

    func agentPanesIfAvailable() -> [String]? {
        ["%1"]
    }

    func terminalSnapshot(paneID _: String) -> [String]? {
        ["⎿  Interrupted · What should Antigravity CLI do instead?", "────────────", ">", "────────────"]
    }

    func setProjects(_: [AgentProject]) { }
    func emit(_: PluginEvent) { }
    func sendText(sessionID _: String, _: String) { }
    func sendKeys(sessionID _: String, _: [PluginTmuxKey]) { }
    func log(_: LogLine) { }
}

private extension AntigravityPluginCore {
    func setOperatorTestHost(_ host: any PluginHost) {
        self.host = host
    }
}
