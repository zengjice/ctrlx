import CodexPluginCore
import ConcurrencyExtras
@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentWorkflowAcceptanceExecutionTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeInstance(
        hostID: UUID,
        name: String,
        pane: String,
        pid: Int32,
        runtimeID: String,
        maxInputBytes: Int = 100_000,
        workingDirectory: String = "/work"
    ) -> AgentWorkflowInstance {
        AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: pid,
            processRuntimeID: runtimeID,
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: pane,
            conversationID: "conv-\(name.lowercased())",
            displayName: name,
            workingDirectory: workingDirectory,
            capabilities: .init(maximumInputBytes: maxInputBytes),
            readiness: .ready
        )
    }

    private func makeAcceptanceExecution(
        scenario: AgentWorkflowScenario = .feature,
        commit: Bool = false,
        roundLimit: Int? = nil,
        maxInputBytes: Int = 100_000
    ) throws -> (
        execution: AgentWorkflowExecution,
        dev: AgentWorkflowInstance,
        rev: AgentWorkflowInstance,
        qa: AgentWorkflowInstance
    ) {
        let hostID = UUID()
        let dev = makeInstance(hostID: hostID, name: "Developer", pane: "%1", pid: 101, runtimeID: "rt-dev", maxInputBytes: maxInputBytes)
        let rev = makeInstance(hostID: hostID, name: "Reviewer", pane: "%2", pid: 102, runtimeID: "rt-rev", maxInputBytes: maxInputBytes)
        let qa = makeInstance(hostID: hostID, name: "QA", pane: "%3", pid: 103, runtimeID: "rt-qa", maxInputBytes: maxInputBytes)
        var def = try scenario.builtInDefinition(hostID: hostID, options: .init(commit: commit ? true : nil, acceptance: true))
        def.initialInput = .init(text: "Build acceptance workflow feature")
        if let roundLimit {
            def.loop?.maximumRounds = roundLimit
        }
        def = try def.applyingRoleBindings([
            scenario.leadRoleID: dev.target,
            scenario.reviewerRoleID: rev.target,
            scenario.qaRoleID: qa.target,
        ])
        let execution = try AgentWorkflowExecution(
            definition: def,
            instances: [dev, rev, qa],
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roomID: UUID(),
            presetOptions: .init(commit: commit ? true : nil, acceptance: true)
        )
        return (execution, dev, rev, qa)
    }

    private func node(_ name: String, in execution: AgentWorkflowExecution) throws -> AgentWorkflowNode {
        try #require(execution.run.definition.nodes.first { $0.name == name })
    }

    private func runStep(
        _ name: String,
        agent: AgentWorkflowInstance,
        in execution: inout AgentWorkflowExecution,
        turnID: String? = nil,
        transcriptPath: String = "/tmp/native.jsonl"
    ) throws -> AgentWorkflowInvocation {
        let stepNode = try node(name, in: execution)
        let call = try execution.prepareInvocation(nodeID: stepNode.id, now: now)
        let tid = turnID ?? "turn-\(call.id.uuidString)"
        try execution.beginWriting(invocationID: call.id, instance: agent, now: now)
        try execution.didWrite(invocationID: call.id)
        try execution.accept(invocationID: call.id, instance: agent, nativeTurnID: tid, transcriptPath: transcriptPath)
        return try #require(execution.run.invocations.first { $0.id == call.id })
    }

    private func completeExplicitStep(
        _ call: AgentWorkflowInvocation,
        agent: AgentWorkflowInstance,
        text: String,
        in execution: inout AgentWorkflowExecution
    ) throws {
        try execution.requestStepCompletion(invocationID: call.id, instance: agent, turnID: call.resultTurnID, now: now)
        try execution.succeed(
            .init(invocationID: call.id, nativeTurnID: call.resultTurnID, text: text, completedAt: now),
            instance: agent,
            now: now
        )
    }

    private func finishReplyStep(
        _ call: AgentWorkflowInvocation,
        agent: AgentWorkflowInstance,
        text: String,
        in execution: inout AgentWorkflowExecution
    ) throws {
        try execution.succeed(
            .init(invocationID: call.id, nativeTurnID: call.resultTurnID, text: text, completedAt: now),
            instance: agent,
            now: now
        )
    }

    // MARK: - AC2 & D1 & D2: Review-fail skips QA; first QA run in Round 2 executes full plan; QA return-to-loop -> same-round Judge -> Repair -> Round 3 Pass

    @Test
    func reviewRejectionSkipsQAFirstQARunGetsFullContextAndQAReturnToLoopRoutesToSameRoundJudge() throws {
        var (exec, dev, rev, qa) = try makeAcceptanceExecution(scenario: .feature, commit: true)

        // Pre-loop: Define acceptance -> Review design -> Design test cases -> Implement and verify
        let define = try runStep("Define acceptance", agent: dev, in: &exec)
        try completeExplicitStep(define, agent: dev, text: "Design spec v1", in: &exec)

        let reviewDesign = try runStep("Review design", agent: rev, in: &exec)
        try completeExplicitStep(reviewDesign, agent: rev, text: "Design review approved with D1 note", in: &exec)

        // D2: Design test cases receives Define acceptance + Review design + initial task.
        let designTests = try runStep("Design test cases", agent: qa, in: &exec)
        #expect(designTests.delivery.input.text.contains("Build acceptance workflow feature"))
        #expect(designTests.delivery.input.text.contains("Design spec v1"))
        #expect(designTests.delivery.input.text.contains("Design review approved with D1 note"))
        try completeExplicitStep(designTests, agent: qa, text: "TC1: happy path; TC2: empty state", in: &exec)

        // D2: Developer receives BOTH Design test cases AND Review design!
        let impl = try runStep("Implement and verify", agent: dev, in: &exec)
        #expect(impl.delivery.input.text.contains("TC1: happy path; TC2: empty state"))
        #expect(impl.delivery.input.text.contains("Design review approved with D1 note"))
        try finishReplyStep(impl, agent: dev, text: "Implemented v1 with unit tests", in: &exec)

        // Round 1 Review finds a code bug (does NOT exit-loop) -> QA MUST NOT be scheduled!
        let reviewR1 = try runStep("Review", agent: rev, in: &exec)
        try finishReplyStep(reviewR1, agent: rev, text: "R1: P2 missing nil check", in: &exec)
        let judgeNode = try node("Judge findings", in: exec)
        let verifyNode = try node("Verify test cases", in: exec)
        #expect(exec.readyNodeIDs == [judgeNode.id])
        #expect(!exec.run.hasExitedLoop)

        let judgeR1 = try runStep("Judge findings", agent: dev, in: &exec)
        #expect(judgeR1.delivery.input.text.contains("R1: P2 missing nil check"))
        try completeExplicitStep(judgeR1, agent: dev, text: "Accept R1", in: &exec)
        let repairR1 = try runStep("Repair", agent: dev, in: &exec)
        try finishReplyStep(repairR1, agent: dev, text: "Fixed R1 nil check", in: &exec)
        #expect(exec.run.round == 2)

        // Round 2 Review approves via exit-loop -> Verify test cases runs for the FIRST time in Round 2!
        let reviewR2 = try runStep("Review", agent: rev, in: &exec)
        try exec.requestFinish(invocationID: reviewR2.id, instance: rev, reason: "Code review passed", now: now, exitsLoop: true)
        try finishReplyStep(reviewR2, agent: rev, text: "Code review LGTM (round 2)", in: &exec)
        #expect(exec.run.hasExitedLoop)
        #expect(exec.readyNodeIDs == [verifyNode.id])

        // D2: Even though round == 2, QA has NOT run before, so Verify gets full first-run prompt + Design + Impl + Judge R1 + Repair R1 + Review R2!
        let verifyR2 = try runStep("Verify test cases", agent: qa, in: &exec)
        #expect(verifyR2.delivery.input.text.contains("first acceptance verification run"))
        #expect(verifyR2.delivery.input.text.contains("TC1: happy path; TC2: empty state"))
        #expect(verifyR2.delivery.input.text.contains("Implemented v1 with unit tests"))
        #expect(verifyR2.delivery.input.text.contains("Accept R1"))
        #expect(verifyR2.delivery.input.text.contains("Fixed R1 nil check"))
        #expect(verifyR2.delivery.input.text.contains("Code review LGTM (round 2)"))

        // QA finds mandatory failure (P3) -> return-to-loop!
        // Mutual exclusivity & idempotency checks (D4):
        try exec.requestLoopReentry(invocationID: verifyR2.id, instance: qa, turnID: verifyR2.resultTurnID, reason: "TC2 failed (P3)", now: now)
        // Repeating return-to-loop is idempotent.
        try exec.requestLoopReentry(invocationID: verifyR2.id, instance: qa, turnID: verifyR2.resultTurnID, reason: "TC2 failed (P3)", now: now)
        // Conflicting complete-step is rejected!
        #expect(throws: AgentWorkflowError.self) {
            try exec.requestStepCompletion(invocationID: verifyR2.id, instance: qa, turnID: verifyR2.resultTurnID, now: now)
        }
        // Stall check-in blocked while decision is pending (D4).
        let currentVerifyR2 = try #require(exec.run.invocations.first { $0.id == verifyR2.id })
        #expect(!exec.run.canCheckProgress(for: currentVerifyR2))
        // Pending return-to-loop survives validation and restart restoration!
        _ = try AgentWorkflowExecution(validating: exec.run)
        _ = try AgentWorkflowExecution(restoring: exec.run)

        // Confirm final Stop on Verify R2 -> atomically clears loopExitRequest while retaining Review R2 and Verify R2!
        try finishReplyStep(verifyR2, agent: qa, text: "TC1 Pass; TC2 Fail (P3 empty state crash)", in: &exec)
        #expect(exec.run.round == 2)
        #expect(!exec.run.hasExitedLoop)
        #expect(exec.run.loopExitRequest == nil)
        #expect(exec.readyNodeIDs == [judgeNode.id])
        _ = try AgentWorkflowExecution(validating: exec.run)
        _ = try AgentWorkflowExecution(restoring: exec.run)

        // Same-round Judge R2 MUST receive Verify R2 failure report (real source nodeID & resultID), NOT Review R2!
        let judgeR2 = try runStep("Judge findings", agent: dev, in: &exec)
        #expect(judgeR2.delivery.sources.count == 1)
        #expect(judgeR2.delivery.sources[0].nodeID == verifyNode.id)
        #expect(judgeR2.delivery.input.text.contains("TC1 Pass; TC2 Fail (P3 empty state crash)"))
        #expect(!judgeR2.delivery.input.text.contains("Code review LGTM (round 2)"))
        try completeExplicitStep(judgeR2, agent: dev, text: "Accept TC2; user waived nothing", in: &exec)

        let repairR2 = try runStep("Repair", agent: dev, in: &exec)
        try finishReplyStep(repairR2, agent: dev, text: "Fixed TC2 empty state", in: &exec)
        #expect(exec.run.round == 3)
        _ = try AgentWorkflowExecution(validating: exec.run)

        // Round 3: Code review fails once more (no QA) -> Round 4: Review approves -> Verify R4 gets re-verification prompt AND retains Judge R2 user ruling!
        let reviewR3 = try runStep("Review", agent: rev, in: &exec)
        try finishReplyStep(reviewR3, agent: rev, text: "R3: P2 tidy edge case", in: &exec)
        let judgeR3 = try runStep("Judge findings", agent: dev, in: &exec)
        #expect(judgeR3.delivery.input.text.contains("R3: P2 tidy edge case"))
        try completeExplicitStep(judgeR3, agent: dev, text: "Accept R3", in: &exec)
        let repairR3 = try runStep("Repair", agent: dev, in: &exec)
        try finishReplyStep(repairR3, agent: dev, text: "Fixed R3 edge case", in: &exec)
        #expect(exec.run.round == 4)

        let reviewR4 = try runStep("Review", agent: rev, in: &exec)
        try exec.requestFinish(invocationID: reviewR4.id, instance: rev, reason: "LGTM round 4", now: now, exitsLoop: true)
        try finishReplyStep(reviewR4, agent: rev, text: "Approved round 4", in: &exec)

        let verifyR4 = try runStep("Verify test cases", agent: qa, in: &exec)
        #expect(verifyR4.delivery.input.text.contains("re-verification run"))
        #expect(verifyR4.delivery.input.text.contains("TC1: happy path; TC2: empty state"))
        #expect(verifyR4.delivery.input.text.contains("TC1 Pass; TC2 Fail (P3 empty state crash)"))
        #expect(verifyR4.delivery.input.text.contains("Accept TC2; user waived nothing"))
        #expect(verifyR4.delivery.input.text.contains("Fixed TC2 empty state"))
        #expect(verifyR4.delivery.input.text.contains("Accept R3"))
        #expect(verifyR4.delivery.input.text.contains("Fixed R3 edge case"))
        #expect(verifyR4.delivery.input.text.contains("Approved round 4"))

        // Passing via complete-step is mutually exclusive with return-to-loop.
        try exec.requestStepCompletion(invocationID: verifyR4.id, instance: qa, turnID: verifyR4.resultTurnID, now: now)
        #expect(throws: AgentWorkflowError.self) {
            try exec.requestLoopReentry(invocationID: verifyR4.id, instance: qa, turnID: verifyR4.resultTurnID, reason: "Late fail", now: now)
        }
        try finishReplyStep(verifyR4, agent: qa, text: "TC1 Pass (reused), TC2 Pass", in: &exec)

        // Now Commit is scheduled and receives QA's passing acceptance report!
        let commitNode = try node("Commit", in: exec)
        #expect(exec.readyNodeIDs == [commitNode.id])
        let commitCall = try runStep("Commit", agent: dev, in: &exec)
        #expect(commitCall.delivery.input.text.contains("TC1 Pass (reused), TC2 Pass"))
        try completeExplicitStep(commitCall, agent: dev, text: "Committed abc123", in: &exec)
        #expect(exec.run.status == .completed)
        _ = try AgentWorkflowExecution(validating: exec.run)
    }

    @Test
    func qaReturnToLoopRespectsRoundLimitAndNeverAdvancesToDelivery() throws {
        var (exec, dev, rev, qa) = try makeAcceptanceExecution(scenario: .bugfix, commit: false, roundLimit: 1)

        let reproduce = try runStep("Reproduce", agent: dev, in: &exec)
        try completeExplicitStep(reproduce, agent: dev, text: "Root cause captured", in: &exec)
        let design = try runStep("Design test cases", agent: qa, in: &exec)
        #expect(design.delivery.input.text.contains("Root cause captured"))
        try completeExplicitStep(design, agent: qa, text: "TC1: repro case", in: &exec)
        let fix = try runStep("Fix and retest", agent: dev, in: &exec)
        #expect(fix.delivery.input.text.contains("TC1: repro case"))
        try finishReplyStep(fix, agent: dev, text: "Fixed bug", in: &exec)
        let review = try runStep("Review", agent: rev, in: &exec)
        try exec.requestFinish(invocationID: review.id, instance: rev, reason: "Approved", now: now, exitsLoop: true)
        try finishReplyStep(review, agent: rev, text: "Review approved", in: &exec)

        let verify = try runStep("Verify test cases", agent: qa, in: &exec)
        // D2: Round-1 Verify test cases explicitly receives Round-1 Design test cases + Fix and retest + Review!
        #expect(verify.delivery.input.text.contains("TC1: repro case"))
        #expect(verify.delivery.input.text.contains("Fixed bug"))
        #expect(verify.delivery.input.text.contains("Review approved"))
        #expect(verify.delivery.input.text.contains("first acceptance verification run"))
        try exec.requestLoopReentry(invocationID: verify.id, instance: qa, turnID: verify.resultTurnID, reason: "TC1 still fails", now: now)
        try finishReplyStep(verify, agent: qa, text: "TC1 Fail", in: &exec)

        let judge = try runStep("Judge findings", agent: dev, in: &exec)
        try completeExplicitStep(judge, agent: dev, text: "Accept TC1", in: &exec)
        let repair = try runStep("Repair", agent: dev, in: &exec)
        try finishReplyStep(repair, agent: dev, text: "Repaired TC1", in: &exec)

        #expect(exec.run.status == .paused)
        #expect(exec.run.issue?.contains("Round limit reached") == true)
        #expect(!exec.run.hasExitedLoop)
        let deliveryNode = try node("Delivery", in: exec)
        #expect(!exec.run.invocations.contains { $0.nodeID == deliveryNode.id })
    }

    // MARK: - D2: Input limit enforcement & D3: Operator recovery bypasses closed

    @Test
    func verifyTestCasesClosesAllOperatorRecoveryBypassesWithoutExplicitDecisionAndEnforcesInputLimits() throws {
        var (exec, dev, rev, qa) = try makeAcceptanceExecution(scenario: .bugfix, commit: false)
        let reproduce = try runStep("Reproduce", agent: dev, in: &exec)
        try completeExplicitStep(reproduce, agent: dev, text: "Repro", in: &exec)
        let design = try runStep("Design test cases", agent: qa, in: &exec)
        try completeExplicitStep(design, agent: qa, text: "TC1", in: &exec)
        let fix = try runStep("Fix and retest", agent: dev, in: &exec)
        try finishReplyStep(fix, agent: dev, text: "Fix", in: &exec)
        let review = try runStep("Review", agent: rev, in: &exec)
        try exec.requestFinish(invocationID: review.id, instance: rev, reason: "OK", now: now, exitsLoop: true)
        try finishReplyStep(review, agent: rev, text: "OK", in: &exec)

        let verify = try runStep("Verify test cases", agent: qa, in: &exec)

        // 1. Direct succeed without decision returns false (completionRequested == false).
        let settledEarly = try exec.succeed(
            .init(invocationID: verify.id, nativeTurnID: verify.resultTurnID, text: "Blocked on login", completedAt: now),
            instance: qa,
            now: now
        )
        #expect(!settledEarly)

        // 2. Even if stepTurn.completionRequested were corrupted to true without acceptanceDecision, succeed MUST throw!
        var corruptedRun = exec.run
        if let idx = corruptedRun.invocations.firstIndex(where: { $0.id == verify.id }) {
            corruptedRun.invocations[idx].stepTurn?.completionRequested = true
        }
        var corruptedExec = try AgentWorkflowExecution(validating: corruptedRun)
        #expect(throws: AgentWorkflowError.self) {
            _ = try corruptedExec.succeed(
                .init(invocationID: verify.id, nativeTurnID: verify.resultTurnID, text: "Ambiguous", completedAt: now),
                instance: qa,
                now: now
            )
        }

        // 3. Pause run with uncertain Verify step -> operatorAcceptBackgroundResult and operatorAcceptLatestReply MUST refuse without decision!
        exec.waitForResult(invocationID: verify.id, turnID: verify.resultTurnID, reason: "No verified final Stop")
        #expect(throws: AgentWorkflowError.self) {
            try exec.operatorAcceptBackgroundResult(
                invocationID: verify.id,
                instance: qa,
                nativeTurnID: try #require(verify.resultTurnID),
                transcriptPath: "/tmp/native.jsonl",
                text: "Interim reply",
                now: now,
                allowUnrequestedExplicitCompletion: true
            )
        }
        #expect(throws: AgentWorkflowError.self) {
            try exec.operatorAcceptLatestReply(
                invocationID: verify.id,
                turnID: try #require(verify.resultTurnID),
                transcriptPath: "/tmp/native.jsonl",
                isFollowUpTurn: false,
                text: "Latest reply without decision",
                now: now
            )
        }
        #expect(throws: AgentWorkflowError.self) {
            try exec.operatorAcceptLatestReply(
                invocationID: verify.id,
                turnID: "later-turn",
                transcriptPath: "/tmp/native.jsonl",
                isFollowUpTurn: true,
                text: "Follow-up reply",
                now: now
            )
        }

        // 4. Retry uncertain step and End remain allowed (D3)!
        var retryCopy = exec
        try retryCopy.operatorMarkStepFailedForRetry(invocationID: verify.id, reason: "Retry QA")
        #expect(retryCopy.run.invocations.last?.status == .failed)
        retryCopy.end()
        #expect(retryCopy.run.status == .ended)

        // 5. D2 input-limit error when combined context exceeds QA maximumInputBytes.
        var (tightExec, tDev, tRev, tQA) = try makeAcceptanceExecution(scenario: .bugfix, commit: false, maxInputBytes: 3_500)
        let r = try runStep("Reproduce", agent: tDev, in: &tightExec)
        try completeExplicitStep(r, agent: tDev, text: "Small repro", in: &tightExec)
        let d = try runStep("Design test cases", agent: tQA, in: &tightExec)
        try completeExplicitStep(d, agent: tQA, text: String(repeating: "A", count: 1_800), in: &tightExec)
        let f = try runStep("Fix and retest", agent: tDev, in: &tightExec)
        try finishReplyStep(f, agent: tDev, text: String(repeating: "B", count: 1_200), in: &tightExec)
        let rv = try runStep("Review", agent: tRev, in: &tightExec)
        try tightExec.requestFinish(invocationID: rv.id, instance: tRev, reason: "OK", now: now, exitsLoop: true)
        try finishReplyStep(rv, agent: tRev, text: String(repeating: "C", count: 1_000), in: &tightExec)
        let verifyNodeID = try node("Verify test cases", in: tightExec).id
        #expect(throws: AgentWorkflowError.self) {
            _ = try tightExec.prepareInvocation(nodeID: verifyNodeID, now: now)
        }
    }

    // MARK: - D4: Local & Delegated `workflow.returnToLoop`, Remote Reconciliation & Old Participant Rejection

    @Test
    func agentServiceHandlesReturnToLoopLocallyAndDelegatedWithMutualExclusivityAndStatus() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-acceptance-agent-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let dev = makeInstance(hostID: hostID, name: "Developer", pane: "%1", pid: 10, runtimeID: "501:10:100:0", workingDirectory: dir.path)
        let rev = makeInstance(hostID: hostID, name: "Reviewer", pane: "%2", pid: 20, runtimeID: "501:20:100:0", workingDirectory: dir.path)
        let qa = makeInstance(hostID: hostID, name: "QA", pane: "%3", pid: 30, runtimeID: "501:30:100:0", workingDirectory: dir.path)
        let reconciled = try await store.reconcile([dev, rev, qa].map(AgentWorkflowObservation.init))
        let rDev = reconciled[0], rRev = reconciled[1], rQA = reconciled[2]

        let run = try await store.start(
            definitionID: AgentWorkflowScenario.bugfix.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            initialInput: .init(text: "Fix crash"),
            roleBindings: [
                AgentWorkflowScenario.bugfix.leadRoleID: rDev.target,
                AgentWorkflowScenario.bugfix.reviewerRoleID: rRev.target,
                AgentWorkflowScenario.bugfix.qaRoleID: rQA.target,
            ],
            presetOptions: .init(acceptance: true),
            startRoomID: UUID()
        )
        let transcript = dir.appendingPathComponent("qa.jsonl")
        try Data("""
        {"type":"session_meta","payload":{"id":"\(rQA.conversationID)"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"qa-turn-1"}}

        """.utf8).write(to: transcript)

        // Drive run up to Verify test cases running on QA.
        let verifyCallID = LockIsolated<UUID?>(nil)
        _ = try await store.update(runID: run.id) { exec in
            let r = try self.runStep("Reproduce", agent: rDev, in: &exec)
            try self.completeExplicitStep(r, agent: rDev, text: "Repro", in: &exec)
            let d = try self.runStep("Design test cases", agent: rQA, in: &exec)
            try self.completeExplicitStep(d, agent: rQA, text: "TC1", in: &exec)
            let f = try self.runStep("Fix and retest", agent: rDev, in: &exec)
            try self.finishReplyStep(f, agent: rDev, text: "Fixed", in: &exec)
            let rv = try self.runStep("Review", agent: rRev, in: &exec)
            try exec.requestFinish(invocationID: rv.id, instance: rRev, reason: "OK", now: self.now, exitsLoop: true)
            try self.finishReplyStep(rv, agent: rRev, text: "LGTM", in: &exec)
            let v = try self.runStep("Verify test cases", agent: rQA, in: &exec, turnID: "qa-turn-1", transcriptPath: transcript.path)
            verifyCallID.setValue(v.id)
        }
        let callID = try #require(verifyCallID.value)

        let qaPeer = try #require(PluginIngressPeer.capture(peerPID: 31, userID: 501) { pid in
            switch pid {
            case 31: .init(processID: 31, parentProcessID: 30, userID: 501, startSeconds: 101, startMicroseconds: 0)
            case 30: .init(processID: 30, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            default: nil
            }
        })
        let devPeer = try #require(PluginIngressPeer.capture(peerPID: 11, userID: 501) { pid in
            switch pid {
            case 11: .init(processID: 11, parentProcessID: 10, userID: 501, startSeconds: 101, startMicroseconds: 0)
            case 10: .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            default: nil
            }
        })
        let agentService = AgentWorkflowAgentService(
            store: store,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )

        // Wrong caller (Developer) cannot invoke QA's return-to-loop.
        let wrongCaller = await agentService.handle(
            .init(id: "1", method: "workflow.returnToLoop", params: ["invocationId": .string(callID.uuidString), "reason": .string("TC1 fail")]),
            peer: devPeer
        )
        #expect(!wrongCaller.ok)

        // QA calls workflow.returnToLoop -> succeeds, reflected in workflow.status, idempotent on retry, blocks conflicting completeStep!
        let retResp = await agentService.handle(
            .init(id: "2", method: "workflow.returnToLoop", params: ["invocationId": .string(callID.uuidString), "reason": .string("TC1 failed")]),
            peer: qaPeer
        )
        #expect(retResp.ok, "\(retResp.error?.message ?? "")")
        let statusResp = await agentService.handle(
            .init(id: "3", method: "workflow.status", params: ["invocationId": .string(callID.uuidString)]),
            peer: qaPeer
        )
        #expect(statusResp.ok)
        #expect(statusResp.result?["loopReentryRequested"] == .bool(true))
        #expect(statusResp.result?["acceptanceDecision"] == .string("returnToLoop"))

        let repeatResp = await agentService.handle(
            .init(id: "4", method: "workflow.returnToLoop", params: ["invocationId": .string(callID.uuidString), "reason": .string("TC1 failed")]),
            peer: qaPeer
        )
        #expect(repeatResp.ok)

        let conflictResp = await agentService.handle(
            .init(id: "5", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            peer: qaPeer
        )
        #expect(!conflictResp.ok)
    }

    @Test
    func remoteReconciliationAppliesAcceptanceDecisionRefusesMissingDecisionAndStartGatesOldParticipant() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-acceptance-remote-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordHostID = UUID()
        let qaHostID = UUID()
        let roomID = UUID()
        let dev = makeInstance(hostID: coordHostID, name: "Developer", pane: "%1", pid: 10, runtimeID: "rt-dev", workingDirectory: dir.path)
        let rev = makeInstance(hostID: coordHostID, name: "Reviewer", pane: "%2", pid: 20, runtimeID: "rt-rev", workingDirectory: dir.path)
        let qa = makeInstance(hostID: qaHostID, name: "RemoteQA", pane: "%3", pid: 30, runtimeID: "501:30:10:0", workingDirectory: dir.path)

        // 1. Start-time rejection when QA Participant Host lacks acceptance capability (D4/D5).
        let storeOld = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger-old.json"), hostID: coordHostID)
        let localOld = try await storeOld.reconcile([dev, rev].map(AgentWorkflowObservation.init))
        let reservedCount = LockIsolated(0)
        let oldPeerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in RemoteWorkflowResponse(instances: [qa], homeDirectory: dir.path) },
            reserve: { _, _, _, _, _ in reservedCount.withValue { $0 += 1 } },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("Unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("Unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in },
            validateAcceptanceSupport: { hostID in
                #expect(hostID == qaHostID)
                throw AgentWorkflowStartRejection("Update CtrlX on RemoteMac to run workflow acceptance verification (Verify test cases / return-to-loop).")
            }
        )
        let serviceOld = AgentWorkflowService(
            store: storeOld,
            scan: { _ in localOld.map(AgentWorkflowObservation.init) },
            schedule: { _ in },
            remotePeerClient: oldPeerClient,
            verifyRoomMembership: { _, _ in },
            now: { self.now }
        )
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceOld.start(
                definitionID: AgentWorkflowScenario.bugfix.presetID,
                expectedRevision: AgentWorkflowScenario.currentVersion,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                initialInput: .init(text: "Fix remote"),
                roleBindings: [
                    AgentWorkflowScenario.bugfix.leadRoleID: localOld[0].target,
                    AgentWorkflowScenario.bugfix.reviewerRoleID: localOld[1].target,
                    AgentWorkflowScenario.bugfix.qaRoleID: qa.target,
                ],
                presetOptions: .init(acceptance: true),
                startRoomID: roomID
            )
        }
        #expect(reservedCount.value == 0)

        // 2. Delegated store refuses recordSucceeded without acceptanceDecision; accepts once returnToLoop is saved.
        let delegatedStore = AgentWorkflowDelegatedStore(
            fileURL: dir.appendingPathComponent("delegated.json"),
            hostID: qaHostID,
            now: { self.now }
        )
        let testRunID = UUID()
        let testCallID = UUID()
        _ = try await delegatedStore.reserve(
            runID: testRunID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [qa.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        let dummyDelivery = AgentWorkflowDelivery(
            runID: testRunID,
            round: 1,
            invocationID: testCallID,
            toAgentID: qa.id,
            sources: [],
            input: .init(text: "Verify")
        )
        let dummyCall = AgentWorkflowInvocation(id: testCallID, nodeID: UUID(), round: 1, delivery: dummyDelivery, createdAt: now)
        _ = try await delegatedStore.beginDispatch(
            RemoteWorkflowDispatchRequest(
                roomID: roomID,
                runID: testRunID,
                invocation: dummyCall,
                instance: qa,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        // R1: Before any native turn is accepted, requestCompletionOrFinish MUST reject
        // and MUST NOT create a fake "delegated-turn" placeholder blocking subsequent accept().
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await delegatedStore.requestCompletionOrFinish(
                invocationID: testCallID,
                instance: qa,
                completesStep: true,
                exitsLoop: false,
                returnsToLoop: false,
                reason: ""
            )
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await delegatedStore.requestCompletionOrFinish(
                invocationID: testCallID,
                instance: qa,
                completesStep: false,
                exitsLoop: false,
                returnsToLoop: true,
                reason: "Too early"
            )
        }
        _ = try await delegatedStore.accept(
            invocationID: testCallID,
            turnID: "remote-t1",
            transcriptPath: "/tmp/qa.jsonl",
            conversationID: qa.conversationID,
            prompt: "Verify"
        )
        // Without acceptanceDecision, recordSucceeded keeps `.running` and marks remote-t1 stopped.
        let stillRunning = try await delegatedStore.recordSucceeded(
            invocationID: testCallID,
            turnID: "remote-t1",
            transcriptPath: "/tmp/qa.jsonl",
            text: "Clarification question"
        )
        #expect(stillRunning.status == .running)
        #expect(stillRunning.stepTurn?.stopped == true)

        // R1: An already-stopped turn (T1) MUST NOT accept either complete-step or return-to-loop,
        // and replaying T1 Stop must keep `.running`.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await delegatedStore.requestCompletionOrFinish(
                invocationID: testCallID,
                instance: qa,
                completesStep: true,
                exitsLoop: false,
                returnsToLoop: false,
                reason: ""
            )
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await delegatedStore.requestCompletionOrFinish(
                invocationID: testCallID,
                instance: qa,
                completesStep: false,
                exitsLoop: false,
                returnsToLoop: true,
                reason: "Stale T1 fail"
            )
        }
        let replayedT1 = try await delegatedStore.recordSucceeded(
            invocationID: testCallID,
            turnID: "remote-t1",
            transcriptPath: "/tmp/qa.jsonl",
            text: "Clarification question"
        )
        #expect(replayedT1.status == .running)

        // Accept follow-up turn T2, then register returnToLoop and settle T2 cleanly.
        _ = try await delegatedStore.accept(
            invocationID: testCallID,
            turnID: "remote-t2",
            transcriptPath: "/tmp/qa.jsonl",
            conversationID: qa.conversationID,
            prompt: "Clarification answered"
        )
        _ = try await delegatedStore.requestCompletionOrFinish(
            invocationID: testCallID,
            instance: qa,
            completesStep: false,
            exitsLoop: false,
            returnsToLoop: true,
            reason: "TC1 failed on remote host"
        )
        let settled = try await delegatedStore.recordSucceeded(
            invocationID: testCallID,
            turnID: "remote-t2",
            transcriptPath: "/tmp/qa.jsonl",
            text: "TC1 Fail report"
        )
        #expect(settled.status == .succeeded)
        #expect(settled.snapshot.acceptanceDecision?.outcome == .returnToLoop)

        // R1 preserved path: replyEnded delegated Review step (no stepTurn) still supports exit-loop once accepted.
        let reviewCallID = UUID()
        let reviewCall = AgentWorkflowInvocation(
            id: reviewCallID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: testRunID, round: 1, invocationID: reviewCallID, toAgentID: qa.id, sources: [], input: .init(text: "Review")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: testRunID,
                invocation: reviewCall,
                instance: qa,
                nodeName: "Review",
                nodeCompletion: .replyEnded,
                allowsFinish: false,
                allowsLoopExit: true,
                allowsLoopReentry: false,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: reviewCallID,
            turnID: "rev-t1",
            transcriptPath: "/tmp/rev.jsonl",
            conversationID: qa.conversationID,
            prompt: "Review"
        )
        let exitedReview = try await delegatedStore.requestCompletionOrFinish(
            invocationID: reviewCallID,
            instance: qa,
            completesStep: false,
            exitsLoop: true,
            returnsToLoop: false,
            reason: "Approved"
        )
        #expect(exitedReview.loopExitRequest?.invocationID == reviewCallID)

        // 3. Coordinator remote reconciliation: missing acceptanceDecision on remote `.succeeded` MUST pause and NEVER deliver (D4)!
        let storeRecon = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger-recon.json"), hostID: coordHostID)
        let localRecon = try await storeRecon.reconcile([dev, rev].map(AgentWorkflowObservation.init))
        _ = try await storeRecon.reconcileRemote(hostID: qaHostID, roomID: roomID, instances: [qa], homeDirectory: dir.path)
        let remoteSnapshotBox = LockIsolated<RemoteWorkflowInvocationSnapshot?>(nil)
        let reconPeerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in RemoteWorkflowResponse(instances: [qa], homeDirectory: dir.path) },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
            invocationStatus: { _, _, _ in
                guard let snap = remoteSnapshotBox.value else { throw AgentWorkflowError("Missing snapshot") }
                return snap
            },
            invocationResultText: { _, _, _, _ in .init(text: "Remote QA report", nextOffset: nil, totalBytes: 16) },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )
        let reconService = AgentWorkflowService(
            store: storeRecon,
            scan: { _ in localRecon.map(AgentWorkflowObservation.init) },
            schedule: { _ in },
            remotePeerClient: reconPeerClient,
            verifyRoomMembership: { _, _ in },
            now: { self.now }
        )
        let reconRun = try await reconService.start(
            definitionID: AgentWorkflowScenario.bugfix.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            initialInput: .init(text: "Remote recon"),
            roleBindings: [
                AgentWorkflowScenario.bugfix.leadRoleID: localRecon[0].target,
                AgentWorkflowScenario.bugfix.reviewerRoleID: localRecon[1].target,
                AgentWorkflowScenario.bugfix.qaRoleID: qa.target,
            ],
            presetOptions: .init(acceptance: true),
            startRoomID: roomID
        )
        let reconQA = try #require(reconRun.instances.first { $0.hostID == qaHostID })
        let reconVerifyID = LockIsolated<UUID?>(nil)
        _ = try await storeRecon.update(runID: reconRun.id) { exec in
            let r = try self.runStep("Reproduce", agent: localRecon[0], in: &exec)
            try self.completeExplicitStep(r, agent: localRecon[0], text: "Repro", in: &exec)
            let d = try self.runStep("Design test cases", agent: reconQA, in: &exec)
            try self.completeExplicitStep(d, agent: reconQA, text: "TC1", in: &exec)
            let f = try self.runStep("Fix and retest", agent: localRecon[0], in: &exec)
            try self.finishReplyStep(f, agent: localRecon[0], text: "Fix", in: &exec)
            let rv = try self.runStep("Review", agent: localRecon[1], in: &exec)
            try exec.requestFinish(invocationID: rv.id, instance: localRecon[1], reason: "OK", now: self.now, exitsLoop: true)
            try self.finishReplyStep(rv, agent: localRecon[1], text: "LGTM", in: &exec)
            let v = try self.runStep("Verify test cases", agent: reconQA, in: &exec, turnID: "r-turn-1", transcriptPath: "/tmp/qa.jsonl")
            reconVerifyID.setValue(v.id)
        }
        let vID = try #require(reconVerifyID.value)

        // 3a. Remote reports `.succeeded` with `acceptanceDecision: nil` -> Coordinator MUST pause and NOT settle `.succeeded`!
        var badStep = AgentWorkflowStepTurn(id: "r-turn-1", transcriptPath: "/tmp/qa.jsonl", prompt: "Verify")
        badStep.completionRequested = true
        badStep.stopped = true
        let frozenBadStep = badStep
        remoteSnapshotBox.setValue(RemoteWorkflowInvocationSnapshot(
            runID: reconRun.id,
            invocationID: vID,
            status: .succeeded,
            instance: reconQA,
            nativeTurnID: "r-turn-1",
            transcriptPath: "/tmp/qa.jsonl",
            stepTurn: frozenBadStep,
            acceptanceDecision: nil,
            resultCompletedAt: now,
            resultTotalBytes: 16
        ))
        try await reconService.reconcileRemoteRuns()
        let pausedAfterBad = try #require(try await storeRecon.snapshot().runs.first { $0.id == reconRun.id })
        #expect(pausedAfterBad.status == AgentWorkflowRunStatus.paused)
        #expect(pausedAfterBad.invocations.first { $0.id == vID }?.status != AgentWorkflowInvocationStatus.succeeded)
        #expect(pausedAfterBad.issue?.contains("verified pass or return-to-loop decision") == true)

        // 3b. Now test valid remote `.returnToLoop` snapshot settles cleanly and clears loopExitRequest to schedule Judge!
        let storeGood = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger-good.json"), hostID: coordHostID)
        let localGood = try await storeGood.reconcile([dev, rev].map(AgentWorkflowObservation.init))
        _ = try await storeGood.reconcileRemote(hostID: qaHostID, roomID: roomID, instances: [qa], homeDirectory: dir.path)
        let goodSnapBox = LockIsolated<RemoteWorkflowInvocationSnapshot?>(nil)
        let goodPeerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in RemoteWorkflowResponse(instances: [qa], homeDirectory: dir.path) },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
            invocationStatus: { _, _, _ in
                guard let snap = goodSnapBox.value else { throw AgentWorkflowError("Missing snapshot") }
                return snap
            },
            invocationResultText: { _, _, _, _ in .init(text: "TC1 Fail remote", nextOffset: nil, totalBytes: 15) },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )
        let goodService = AgentWorkflowService(
            store: storeGood,
            scan: { _ in localGood.map(AgentWorkflowObservation.init) },
            schedule: { _ in },
            remotePeerClient: goodPeerClient,
            verifyRoomMembership: { _, _ in },
            now: { self.now }
        )
        let goodRun = try await goodService.start(
            definitionID: AgentWorkflowScenario.bugfix.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            initialInput: .init(text: "Remote return-to-loop"),
            roleBindings: [
                AgentWorkflowScenario.bugfix.leadRoleID: localGood[0].target,
                AgentWorkflowScenario.bugfix.reviewerRoleID: localGood[1].target,
                AgentWorkflowScenario.bugfix.qaRoleID: qa.target,
            ],
            presetOptions: .init(acceptance: true),
            startRoomID: roomID
        )
        let goodQA = try #require(goodRun.instances.first { $0.hostID == qaHostID })
        let goodVID = LockIsolated<UUID?>(nil)
        _ = try await storeGood.update(runID: goodRun.id) { exec in
            let r = try self.runStep("Reproduce", agent: localGood[0], in: &exec)
            try self.completeExplicitStep(r, agent: localGood[0], text: "Repro", in: &exec)
            let d = try self.runStep("Design test cases", agent: goodQA, in: &exec)
            try self.completeExplicitStep(d, agent: goodQA, text: "TC1", in: &exec)
            let f = try self.runStep("Fix and retest", agent: localGood[0], in: &exec)
            try self.finishReplyStep(f, agent: localGood[0], text: "Fix", in: &exec)
            let rv = try self.runStep("Review", agent: localGood[1], in: &exec)
            try exec.requestFinish(invocationID: rv.id, instance: localGood[1], reason: "OK", now: self.now, exitsLoop: true)
            try self.finishReplyStep(rv, agent: localGood[1], text: "LGTM", in: &exec)
            let v = try self.runStep("Verify test cases", agent: goodQA, in: &exec, turnID: "r-turn-2", transcriptPath: "/tmp/qa.jsonl")
            goodVID.setValue(v.id)
        }
        let gvID = try #require(goodVID.value)
        var goodStep = AgentWorkflowStepTurn(id: "r-turn-2", transcriptPath: "/tmp/qa.jsonl", prompt: "Verify")
        goodStep.completionRequested = true
        goodStep.stopped = true
        let frozenGoodStep = goodStep
        goodSnapBox.setValue(RemoteWorkflowInvocationSnapshot(
            runID: goodRun.id,
            invocationID: gvID,
            status: .succeeded,
            instance: goodQA,
            nativeTurnID: "r-turn-2",
            transcriptPath: "/tmp/qa.jsonl",
            stepTurn: frozenGoodStep,
            acceptanceDecision: .init(outcome: .returnToLoop, reason: "TC1 failed remotely", decidedAt: now),
            resultCompletedAt: now,
            resultTotalBytes: 15
        ))
        try await goodService.reconcileRemoteRuns()
        let updatedGood = try #require(try await storeGood.snapshot().runs.first { $0.id == goodRun.id })
        #expect(updatedGood.status == AgentWorkflowRunStatus.running)
        #expect(!updatedGood.hasExitedLoop)
        #expect(updatedGood.loopExitRequest == nil)
        let settledVerify = try #require(updatedGood.invocations.first { $0.id == gvID })
        #expect(settledVerify.status == AgentWorkflowInvocationStatus.succeeded)
        #expect(settledVerify.acceptanceDecision?.outcome == AgentWorkflowAcceptanceDecision.Outcome.returnToLoop)
        let execCheck = try AgentWorkflowExecution(validating: updatedGood)
        let judgeID = try #require(updatedGood.definition.nodes.first { $0.name == "Judge findings" }?.id)
        #expect(execCheck.readyNodeIDs == [judgeID])
    }

    @Test
    func operatorRecoveryServiceBlocksBackgroundAndLatestReplyAdoptionForVerifyWithoutExplicitDecision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-acceptance-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let dev = makeInstance(hostID: hostID, name: "Developer", pane: "%1", pid: 10, runtimeID: "rt-dev", workingDirectory: dir.path)
        let rev = makeInstance(hostID: hostID, name: "Reviewer", pane: "%2", pid: 20, runtimeID: "rt-rev", workingDirectory: dir.path)
        let qa = makeInstance(hostID: hostID, name: "QA", pane: "%3", pid: 30, runtimeID: "rt-qa", workingDirectory: dir.path)
        let reconciled = try await store.reconcile([dev, rev, qa].map(AgentWorkflowObservation.init))
        let rDev = reconciled[0], rRev = reconciled[1], rQA = reconciled[2]

        let run = try await store.start(
            definitionID: AgentWorkflowScenario.bugfix.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            initialInput: .init(text: "Fix bug"),
            roleBindings: [
                AgentWorkflowScenario.bugfix.leadRoleID: rDev.target,
                AgentWorkflowScenario.bugfix.reviewerRoleID: rRev.target,
                AgentWorkflowScenario.bugfix.qaRoleID: rQA.target,
            ],
            presetOptions: .init(acceptance: true),
            startRoomID: UUID()
        )
        let transcriptURL = dir.appendingPathComponent("qa-recovery.jsonl")
        let verifyCallBox = LockIsolated<AgentWorkflowInvocation?>(nil)
        _ = try await store.update(runID: run.id) { exec in
            let r = try self.runStep("Reproduce", agent: rDev, in: &exec)
            try self.completeExplicitStep(r, agent: rDev, text: "Repro", in: &exec)
            let d = try self.runStep("Design test cases", agent: rQA, in: &exec)
            try self.completeExplicitStep(d, agent: rQA, text: "TC1", in: &exec)
            let f = try self.runStep("Fix and retest", agent: rDev, in: &exec)
            try self.finishReplyStep(f, agent: rDev, text: "Fixed", in: &exec)
            let rv = try self.runStep("Review", agent: rRev, in: &exec)
            try exec.requestFinish(invocationID: rv.id, instance: rRev, reason: "OK", now: self.now, exitsLoop: true)
            try self.finishReplyStep(rv, agent: rRev, text: "LGTM", in: &exec)
            let v = try self.runStep("Verify test cases", agent: rQA, in: &exec, turnID: "qa-rec-1", transcriptPath: transcriptURL.path)
            verifyCallBox.setValue(v)
        }
        let verifyCall = try #require(verifyCallBox.value)
        let prompt = verifyCall.submissionText(pluginID: rQA.pluginID)
        let rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": rQA.conversationID]],
            ["type": "event_msg", "timestamp": "2027-01-01T10:00:01.000Z", "payload": ["type": "task_started", "turn_id": "qa-rec-1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": prompt]]]],
            ["type": "event_msg", "timestamp": "2027-01-01T10:00:05.000Z", "payload": ["type": "task_complete", "turn_id": "qa-rec-1", "last_agent_message": "Blocked on login credentials"]],
        ]
        let transcriptData = try rows.reduce(into: Data()) { acc, row in
            try acc.append(JSONSerialization.data(withJSONObject: row))
            acc.append(10)
        }
        try transcriptData.write(to: transcriptURL, options: .atomic)

        // Record an unresolved background stop candidate + pause as uncertain (NO acceptanceDecision!).
        _ = try await store.recordCompletionEvidence(.init(
            runID: run.id,
            invocation: verifyCall,
            instance: rQA,
            candidate: .init(
                kind: .stopCandidate,
                nativeTurnID: "qa-rec-1",
                transcriptPath: transcriptURL.path,
                text: "Blocked on login credentials",
                hasPendingWork: true
            ),
            hookStartedAt: now
        ))
        let pausedRun = try await store.update(runID: run.id) { exec in
            exec.waitForResult(invocationID: verifyCall.id, turnID: "qa-rec-1", reason: "Background reply awaiting verification")
        }
        let archive = try await store.snapshot()
        let recovery = AgentWorkflowResultRecovery(
            store: store,
            inspect: { $0 },
            provider: { _ in CodexPluginCore() },
            originalProcessHasExited: { _ in false }
        )

        let bgStatuses = await recovery.backgroundReplyStatuses(in: pausedRun, archive: archive)
        #expect(bgStatuses[verifyCall.id] == .unadoptableRequiresRetry)
        let bgIDs = await recovery.verifiableBackgroundResultInvocationIDs(in: pausedRun, archive: archive, statuses: bgStatuses)
        #expect(!bgIDs.contains(verifyCall.id))

        let latestIDs = await recovery.latestReplyInvocationIDs(in: pausedRun, archive: archive, backgroundStatuses: bgStatuses)
        #expect(!latestIDs.contains(verifyCall.id))

        // R2: Adoption MUST remain blocked, while explicit Mark-for-retry -> Continue recovers safely with 0 automatic writes!
        let recoverableIDs = recovery.recoverableUncertainInvocationIDs(in: pausedRun, archive: archive, backgroundStatuses: bgStatuses)
        #expect(recoverableIDs.contains(verifyCall.id))

        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.backgroundResult(runID: run.id, invocationID: verifyCall.id)
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await recovery.latestReply(runID: run.id, invocationID: verifyCall.id)
        }

        let liveReadinessBox = LockIsolated<AgentWorkflowReadiness>(.busy)
        let recoveryWithLiveReadiness = AgentWorkflowResultRecovery(
            store: store,
            inspect: { inst in
                var updated = inst
                updated.readiness = liveReadinessBox.value
                return updated
            },
            provider: { _ in CodexPluginCore() },
            originalProcessHasExited: { _ in false }
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                [rDev, rRev, rQA].map { inst in
                    var obs = AgentWorkflowObservation(inst)
                    if inst.agentID == rQA.agentID {
                        obs.readiness = liveReadinessBox.value
                    }
                    return obs
                }
            },
            schedule: { _ in },
            backgroundRecovery: recoveryWithLiveReadiness,
            now: { self.now }
        )

        // R2 preserved guard: while QA is still `.busy`, status stays `.temporarilyUnreviewable` and Retry stays blocked.
        let busyStatuses = await recoveryWithLiveReadiness.backgroundReplyStatuses(in: pausedRun, archive: archive)
        #expect(busyStatuses[verifyCall.id] == .temporarilyUnreviewable)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.retryUncertainStep(runID: run.id, invocationID: verifyCall.id, expectedRevision: pausedRun.revision)
        }

        // Once QA is idle (`.ready`), Continue alone still refuses silent resend with actionable guidance,
        // while explicit Mark-for-retry succeeds (still paused, 0 writes) and subsequent Continue reruns QA cleanly.
        liveReadinessBox.setValue(.ready)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.resume(runID: run.id, expectedRevision: pausedRun.revision)
        }
        let markedForRetry = try await service.retryUncertainStep(
            runID: run.id,
            invocationID: verifyCall.id,
            expectedRevision: pausedRun.revision
        )
        #expect(markedForRetry.status == .paused)
        #expect(markedForRetry.invocations.first { $0.id == verifyCall.id }?.status == .failed)
        let postRetryArchive = try await store.snapshot()
        #expect(postRetryArchive.pendingReceipts?[verifyCall.id] == nil)
        let resumedForRerun = try await service.resume(runID: run.id, expectedRevision: markedForRetry.revision)
        #expect(resumedForRerun.status == .running)

        // R2 preserved path: if QA recorded an explicit acceptanceDecision before the intact background Stop,
        // it remains `.verifiable` for operator background review (not forced to retry).
        let decidedStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger-decided.json"), hostID: hostID)
        let decidedAgents = try await decidedStore.reconcile([dev, rev, qa].map(AgentWorkflowObservation.init))
        let (dDev, dRev, dQA) = (decidedAgents[0], decidedAgents[1], decidedAgents[2])
        let decidedRun = try await decidedStore.start(
            definitionID: AgentWorkflowScenario.bugfix.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            initialInput: .init(text: "Decided QA background test"),
            roleBindings: [
                AgentWorkflowScenario.bugfix.leadRoleID: dDev.target,
                AgentWorkflowScenario.bugfix.reviewerRoleID: dRev.target,
                AgentWorkflowScenario.bugfix.qaRoleID: dQA.target,
            ],
            presetOptions: .init(acceptance: true),
            startRoomID: UUID()
        )
        let decidedTranscriptURL = dir.appendingPathComponent("qa-decided.jsonl")
        let decidedCallBox = LockIsolated<AgentWorkflowInvocation?>(nil)
        _ = try await decidedStore.update(runID: decidedRun.id) { exec in
            let r = try self.runStep("Reproduce", agent: dDev, in: &exec)
            try self.completeExplicitStep(r, agent: dDev, text: "Repro", in: &exec)
            let d = try self.runStep("Design test cases", agent: dQA, in: &exec)
            try self.completeExplicitStep(d, agent: dQA, text: "TC1", in: &exec)
            let f = try self.runStep("Fix and retest", agent: dDev, in: &exec)
            try self.finishReplyStep(f, agent: dDev, text: "Fixed", in: &exec)
            let rv = try self.runStep("Review", agent: dRev, in: &exec)
            try exec.requestFinish(invocationID: rv.id, instance: dRev, reason: "OK", now: self.now, exitsLoop: true)
            try self.finishReplyStep(rv, agent: dRev, text: "LGTM", in: &exec)
            let v = try self.runStep("Verify test cases", agent: dQA, in: &exec, turnID: "qa-dec-1", transcriptPath: decidedTranscriptURL.path)
            try exec.requestStepCompletion(invocationID: v.id, instance: dQA, turnID: "qa-dec-1", now: self.now)
            decidedCallBox.setValue(v)
        }
        let decidedCall = try #require(decidedCallBox.value)
        let decidedRows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": dQA.conversationID]],
            ["type": "event_msg", "timestamp": "2027-01-01T10:00:01.000Z", "payload": ["type": "task_started", "turn_id": "qa-dec-1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": decidedCall.submissionText(pluginID: dQA.pluginID)]]]],
            ["type": "event_msg", "timestamp": "2027-01-01T10:00:05.000Z", "payload": ["type": "task_complete", "turn_id": "qa-dec-1", "last_agent_message": "TC1 Pass"]],
        ]
        try decidedRows.reduce(into: Data()) { acc, row in
            try acc.append(JSONSerialization.data(withJSONObject: row))
            acc.append(10)
        }.write(to: decidedTranscriptURL, options: .atomic)
        _ = try await decidedStore.recordCompletionEvidence(.init(
            runID: decidedRun.id,
            invocation: decidedCall,
            instance: dQA,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "qa-dec-1", transcriptPath: decidedTranscriptURL.path, text: "TC1 Pass", hasPendingWork: true),
            hookStartedAt: now
        ))
        let pausedDecided = try await decidedStore.update(runID: decidedRun.id) { exec in
            exec.waitForResult(invocationID: decidedCall.id, turnID: "qa-dec-1", reason: "Background reply awaiting verification")
        }
        let decidedRecovery = AgentWorkflowResultRecovery(
            store: decidedStore,
            inspect: { $0 },
            provider: { _ in CodexPluginCore() },
            originalProcessHasExited: { _ in false }
        )
        let decidedArchive = try await decidedStore.snapshot()
        let decidedStatuses = await decidedRecovery.backgroundReplyStatuses(in: pausedDecided, archive: decidedArchive)
        #expect(decidedStatuses[decidedCall.id] == .verifiable)
    }

    @Test
    func remoteInterruptionAndTurnAdvancementRevokeStaleAcceptanceDecision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-acceptance-r3-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordHostID = UUID()
        let qaHostID = UUID()
        let roomID = UUID()
        let dev = makeInstance(hostID: coordHostID, name: "Dev", pane: "%1", pid: 101, runtimeID: "rt-101", workingDirectory: dir.path)
        let rev = makeInstance(hostID: coordHostID, name: "Rev", pane: "%2", pid: 102, runtimeID: "rt-102", workingDirectory: dir.path)
        let qa = makeInstance(hostID: qaHostID, name: "QA", pane: "%3", pid: 103, runtimeID: "rt-103", workingDirectory: dir.path)

        func makeRemoteRun(ledgerName: String) async throws -> (
            store: AgentWorkflowStore,
            service: AgentWorkflowService,
            runID: UUID,
            verifyID: UUID,
            remoteQA: AgentWorkflowInstance,
            snapBox: LockIsolated<RemoteWorkflowInvocationSnapshot?>
        ) {
            let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent(ledgerName), hostID: coordHostID)
            let local = try await store.reconcile([dev, rev].map(AgentWorkflowObservation.init))
            _ = try await store.reconcileRemote(hostID: qaHostID, roomID: roomID, instances: [qa], homeDirectory: dir.path)
            let snapBox = LockIsolated<RemoteWorkflowInvocationSnapshot?>(nil)
            let peerClient = RemoteWorkflowPeerClient(
                catalog: { _, _, _ in RemoteWorkflowResponse(instances: [qa], homeDirectory: dir.path) },
                reserve: { _, _, _, _, _ in },
                releaseReservation: { _, _ in },
                dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
                invocationStatus: { _, _, _ in
                    guard let snap = snapBox.value else { throw AgentWorkflowError("Missing snapshot") }
                    return snap
                },
                invocationResultText: { _, _, _, _ in .init(text: "T2 TC1 Fail report", nextOffset: nil, totalBytes: 18) },
                controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
                provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
                verifyCandidate: { _, _, _, _ in }
            )
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in local.map(AgentWorkflowObservation.init) },
                schedule: { _ in },
                remotePeerClient: peerClient,
                verifyRoomMembership: { _, _ in },
                now: { self.now }
            )
            let run = try await service.start(
                definitionID: AgentWorkflowScenario.bugfix.presetID,
                expectedRevision: AgentWorkflowScenario.currentVersion,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                initialInput: .init(text: "R3 remote interruption test"),
                roleBindings: [
                    AgentWorkflowScenario.bugfix.leadRoleID: local[0].target,
                    AgentWorkflowScenario.bugfix.reviewerRoleID: local[1].target,
                    AgentWorkflowScenario.bugfix.qaRoleID: qa.target,
                ],
                presetOptions: .init(acceptance: true),
                startRoomID: roomID
            )
            let remoteQA = try #require(run.instances.first { $0.hostID == qaHostID })
            let vIDBox = LockIsolated<UUID?>(nil)
            _ = try await store.update(runID: run.id) { exec in
                let r = try self.runStep("Reproduce", agent: local[0], in: &exec)
                try self.completeExplicitStep(r, agent: local[0], text: "Repro", in: &exec)
                let d = try self.runStep("Design test cases", agent: remoteQA, in: &exec)
                try self.completeExplicitStep(d, agent: remoteQA, text: "TC1", in: &exec)
                let f = try self.runStep("Fix and retest", agent: local[0], in: &exec)
                try self.finishReplyStep(f, agent: local[0], text: "Fix", in: &exec)
                let rv = try self.runStep("Review", agent: local[1], in: &exec)
                try exec.requestFinish(invocationID: rv.id, instance: local[1], reason: "OK", now: self.now, exitsLoop: true)
                try self.finishReplyStep(rv, agent: local[1], text: "LGTM", in: &exec)
                let v = try self.runStep("Verify test cases", agent: remoteQA, in: &exec, turnID: "r3-t1", transcriptPath: "/tmp/qa-r3.jsonl")
                vIDBox.setValue(v.id)
            }
            return (store, service, run.id, try #require(vIDBox.value), remoteQA, snapBox)
        }

        // Subcase A: Explicit 3-step sequence: T1 passed -> T1 interrupted (.uncertain) -> T2 returnToLoop (.succeeded).
        let seq = try await makeRemoteRun(ledgerName: "ledger-r3-seq.json")
        var t1PassedStep = AgentWorkflowStepTurn(id: "r3-t1", transcriptPath: "/tmp/qa-r3.jsonl", prompt: "Verify")
        t1PassedStep.completionRequested = true
        let frozenT1Passed = t1PassedStep
        seq.snapBox.setValue(.init(
            runID: seq.runID,
            invocationID: seq.verifyID,
            status: .running,
            instance: seq.remoteQA,
            nativeTurnID: "r3-t1",
            transcriptPath: "/tmp/qa-r3.jsonl",
            stepTurn: frozenT1Passed,
            acceptanceDecision: .init(outcome: .passed, reason: nil, decidedAt: now)
        ))
        try await seq.service.reconcileRemoteRuns()
        let afterT1 = try #require(try await seq.store.snapshot().runs.first { $0.id == seq.runID }?.invocations.first { $0.id == seq.verifyID })
        #expect(afterT1.acceptanceDecision?.outcome == .passed && afterT1.stepTurn?.completionRequested == true)

        // Snapshot 2: Participant interrupts T1 (clears decision + completionRequested, reports .uncertain).
        let t1InterruptedStep = AgentWorkflowStepTurn(id: "r3-t1", transcriptPath: "/tmp/qa-r3.jsonl", prompt: "Verify")
        seq.snapBox.setValue(.init(
            runID: seq.runID,
            invocationID: seq.verifyID,
            status: .uncertain,
            instance: seq.remoteQA,
            nativeTurnID: "r3-t1",
            transcriptPath: "/tmp/qa-r3.jsonl",
            stepTurn: t1InterruptedStep,
            acceptanceDecision: nil,
            issue: "Turn interrupted on remote QA"
        ))
        try await seq.service.reconcileRemoteRuns()
        let afterInterrupt = try #require(try await seq.store.snapshot().runs.first { $0.id == seq.runID })
        let callAfterInterrupt = try #require(afterInterrupt.invocations.first { $0.id == seq.verifyID })
        #expect(afterInterrupt.status == .paused && callAfterInterrupt.status == .uncertain)
        #expect(callAfterInterrupt.acceptanceDecision == nil && callAfterInterrupt.stepTurn?.completionRequested == false)

        // Snapshot 3: Participant accepts T2 and records returnToLoop (while still `.running`) -> Coordinator observes T2 & records `.returnToLoop`.
        var t2RunningStep = AgentWorkflowStepTurn(id: "r3-t2", transcriptPath: "/tmp/qa-r3.jsonl", prompt: "Retest after interrupt")
        t2RunningStep.completionRequested = true
        let frozenT2Running = t2RunningStep
        seq.snapBox.setValue(.init(
            runID: seq.runID,
            invocationID: seq.verifyID,
            status: .running,
            instance: seq.remoteQA,
            nativeTurnID: "r3-t1",
            transcriptPath: "/tmp/qa-r3.jsonl",
            stepTurn: frozenT2Running,
            acceptanceDecision: .init(outcome: .returnToLoop, reason: "TC1 failed on T2", decidedAt: now.addingTimeInterval(5))
        ))
        try await seq.service.reconcileRemoteRuns()
        let afterT2Running = try #require(try await seq.store.snapshot().runs.first { $0.id == seq.runID }?.invocations.first { $0.id == seq.verifyID })
        #expect(afterT2Running.status == .running && afterT2Running.stepTurn?.id == "r3-t2")
        #expect(afterT2Running.acceptanceDecision?.outcome == .returnToLoop)

        // Snapshot 4: Participant completes T2 -> Coordinator settles T2, clears loopExitRequest, and operator resumes cleanly.
        var t2ReturnStep = AgentWorkflowStepTurn(id: "r3-t2", transcriptPath: "/tmp/qa-r3.jsonl", prompt: "Retest after interrupt")
        t2ReturnStep.completionRequested = true
        t2ReturnStep.stopped = true
        let frozenT2Return = t2ReturnStep
        seq.snapBox.setValue(.init(
            runID: seq.runID,
            invocationID: seq.verifyID,
            status: .succeeded,
            instance: seq.remoteQA,
            nativeTurnID: "r3-t1",
            transcriptPath: "/tmp/qa-r3.jsonl",
            stepTurn: frozenT2Return,
            acceptanceDecision: .init(outcome: .returnToLoop, reason: "TC1 failed on T2", decidedAt: now.addingTimeInterval(5)),
            resultCompletedAt: now.addingTimeInterval(6),
            resultTotalBytes: 18
        ))
        try await seq.service.reconcileRemoteRuns()
        let settledBeforeResume = try #require(try await seq.store.snapshot().runs.first { $0.id == seq.runID })
        let resumedAfterT2 = try await seq.service.resume(runID: seq.runID, expectedRevision: settledBeforeResume.revision)
        let callAfterT2 = try #require(resumedAfterT2.invocations.first { $0.id == seq.verifyID })
        #expect(resumedAfterT2.status == .running)
        #expect(callAfterT2.status == .succeeded)
        #expect(callAfterT2.stepTurn?.id == "r3-t2")
        #expect(callAfterT2.acceptanceDecision?.outcome == .returnToLoop)
        #expect(!resumedAfterT2.hasExitedLoop)

        // Subcase B: Coalesced polls (T1 passed -> T2 returnToLoop directly without seeing intermediate .uncertain).
        let coal = try await makeRemoteRun(ledgerName: "ledger-r3-coalesced.json")
        coal.snapBox.setValue(.init(
            runID: coal.runID,
            invocationID: coal.verifyID,
            status: .running,
            instance: coal.remoteQA,
            nativeTurnID: "r3-t1",
            transcriptPath: "/tmp/qa-r3.jsonl",
            stepTurn: frozenT1Passed,
            acceptanceDecision: .init(outcome: .passed, reason: nil, decidedAt: now)
        ))
        try await coal.service.reconcileRemoteRuns()
        coal.snapBox.setValue(.init(
            runID: coal.runID,
            invocationID: coal.verifyID,
            status: .succeeded,
            instance: coal.remoteQA,
            nativeTurnID: "r3-t1",
            transcriptPath: "/tmp/qa-r3.jsonl",
            stepTurn: frozenT2Return,
            acceptanceDecision: .init(outcome: .returnToLoop, reason: "TC1 failed on coalesced T2", decidedAt: now.addingTimeInterval(5)),
            resultCompletedAt: now.addingTimeInterval(6),
            resultTotalBytes: 18
        ))
        try await coal.service.reconcileRemoteRuns()
        let coalescedRun = try #require(try await coal.store.snapshot().runs.first { $0.id == coal.runID })
        let coalescedCall = try #require(coalescedRun.invocations.first { $0.id == coal.verifyID })
        #expect(coalescedCall.status == .succeeded && coalescedCall.stepTurn?.id == "r3-t2")
        #expect(coalescedCall.acceptanceDecision?.outcome == .returnToLoop)
        #expect(!coalescedRun.hasExitedLoop)
    }

    @Test
    func multiReentryPreservesEarlierUserWaiverInLaterReverification() throws {
        var (exec, dev, rev, qa) = try makeAcceptanceExecution(scenario: .bugfix, commit: false, roundLimit: 5)
        let repro = try runStep("Reproduce", agent: dev, in: &exec)
        try completeExplicitStep(repro, agent: dev, text: "Repro", in: &exec)
        let design = try runStep("Design test cases", agent: qa, in: &exec)
        try completeExplicitStep(design, agent: qa, text: "TC1; TC2", in: &exec)
        let fix = try runStep("Fix and retest", agent: dev, in: &exec)
        try finishReplyStep(fix, agent: dev, text: "Fix R1", in: &exec)

        // Round 1: Review approves -> QA fails TC1 -> Judge records explicit user waiver for TC1 -> Repair R1.
        let rev1 = try runStep("Review", agent: rev, in: &exec)
        try exec.requestFinish(invocationID: rev1.id, instance: rev, reason: "OK R1", now: now, exitsLoop: true)
        try finishReplyStep(rev1, agent: rev, text: "Approved R1", in: &exec)
        let verify1 = try runStep("Verify test cases", agent: qa, in: &exec)
        try exec.requestLoopReentry(invocationID: verify1.id, instance: qa, turnID: verify1.resultTurnID, reason: "TC1 failed", now: now)
        try finishReplyStep(verify1, agent: qa, text: "R1 QA: TC1 Fail; TC2 Pass", in: &exec)
        let judge1 = try runStep("Judge findings", agent: dev, in: &exec)
        try completeExplicitStep(judge1, agent: dev, text: "User ruling R1: explicit waiver granted for TC1", in: &exec)
        let repair1 = try runStep("Repair", agent: dev, in: &exec)
        try finishReplyStep(repair1, agent: dev, text: "Repair R1 notes", in: &exec)

        // Round 2: Review approves -> QA fails TC2 -> Judge R2 accepts TC2 -> Repair R2.
        let rev2 = try runStep("Review", agent: rev, in: &exec)
        try exec.requestFinish(invocationID: rev2.id, instance: rev, reason: "OK R2", now: now, exitsLoop: true)
        try finishReplyStep(rev2, agent: rev, text: "Approved R2", in: &exec)
        let verify2 = try runStep("Verify test cases", agent: qa, in: &exec)
        try exec.requestLoopReentry(invocationID: verify2.id, instance: qa, turnID: verify2.resultTurnID, reason: "TC2 regressed", now: now)
        try finishReplyStep(verify2, agent: qa, text: "R2 QA: TC1 Waived; TC2 Fail", in: &exec)
        let judge2 = try runStep("Judge findings", agent: dev, in: &exec)
        try completeExplicitStep(judge2, agent: dev, text: "Accept TC2 regression", in: &exec)
        let repair2 = try runStep("Repair", agent: dev, in: &exec)
        try finishReplyStep(repair2, agent: dev, text: "Fixed TC2 regression", in: &exec)

        // Round 3: Review approves -> Verify R3 receives Judge R1 (verbatim user waiver!) + Verify R2 + Judge R2 + Repair R2 + Review R3!
        let rev3 = try runStep("Review", agent: rev, in: &exec)
        try exec.requestFinish(invocationID: rev3.id, instance: rev, reason: "OK R3", now: now, exitsLoop: true)
        try finishReplyStep(rev3, agent: rev, text: "Approved R3", in: &exec)
        let verify3 = try runStep("Verify test cases", agent: qa, in: &exec)
        #expect(verify3.delivery.input.text.contains("User ruling R1: explicit waiver granted for TC1"))
        #expect(verify3.delivery.input.text.contains("R2 QA: TC1 Waived; TC2 Fail"))
        #expect(verify3.delivery.input.text.contains("Accept TC2 regression"))
        #expect(verify3.delivery.input.text.contains("Fixed TC2 regression"))
        #expect(verify3.delivery.input.text.contains("Approved R3"))
    }

    // MARK: - Round 2 Regressions (R1, R3, R2)

    @Test
    func delegatedCommandRejectsTurnSwitchDuringInspectionAndDuplicateSubmittedReplay() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-acceptance-r1-round2-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let qaHostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let callID = UUID()
        let qa = makeInstance(hostID: qaHostID, name: "RemoteQA", pane: "%3", pid: 30, runtimeID: "501:30:10:0", workingDirectory: dir.path)
        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("local.json"), hostID: qaHostID)
        let reconciledQA = try await localStore.reconcile([AgentWorkflowObservation(qa)])[0]
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: qaHostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [reconciledQA.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        let call = AgentWorkflowInvocation(
            id: callID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: callID, toAgentID: reconciledQA.id, sources: [], input: .init(text: "Verify")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: call,
                instance: reconciledQA,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "r1-t1",
            transcriptPath: "/tmp/qa-r1.jsonl",
            conversationID: reconciledQA.conversationID,
            prompt: "Verify"
        )

        // Subcase A: T1 calls workflow.completeStep; while `inspect` is suspended,
        // Participant accepts T2. The in-flight T1 command MUST be rejected and T2 must stay undecided!
        let switchTurnDuringInspect = LockIsolated(true)
        let agentService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: delegatedStore,
            inspect: { inst in
                if switchTurnDuringInspect.withValue({ flag -> Bool in
                    let current = flag
                    flag = false
                    return current
                }) {
                    _ = try await delegatedStore.accept(
                        invocationID: callID,
                        turnID: "r1-t2",
                        transcriptPath: "/tmp/qa-r1.jsonl",
                        conversationID: reconciledQA.conversationID,
                        prompt: "Follow-up T2"
                    )
                }
                return inst
            },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let qaPeer = try #require(PluginIngressPeer.capture(peerPID: 300, userID: 501) { pid in
            switch pid {
            case 300: .init(processID: 300, parentProcessID: 30, userID: 501, startSeconds: 20, startMicroseconds: 0)
            case 30: .init(processID: 30, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0)
            default: nil
            }
        })
        let staleComplete = await agentService.handle(
            .init(id: "stale-t1", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            peer: qaPeer
        )
        #expect(!staleComplete.ok)
        let afterStale = try #require(try await delegatedStore.invocation(id: callID))
        #expect(afterStale.stepTurn?.id == "r1-t2")
        #expect(afterStale.acceptanceDecision == nil && afterStale.stepTurn?.completionRequested == false)

        // Subcase B: Duplicate `.submitted` replay for an already-stopped turn MUST NOT clear `stopped`,
        // and duplicate `.submitted` replay for an interrupted turn MUST NOT flip `.uncertain` back to `.running`.
        let stoppedT2 = try await delegatedStore.recordSucceeded(
            invocationID: callID,
            turnID: "r1-t2",
            transcriptPath: "/tmp/qa-r1.jsonl",
            text: "Clarification question on T2"
        )
        #expect(stoppedT2.status == .running && stoppedT2.stepTurn?.stopped == true)

        let replayedSubmittedT2 = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "r1-t2",
            transcriptPath: "/tmp/qa-r1.jsonl",
            conversationID: qa.conversationID,
            prompt: "Follow-up T2"
        )
        #expect(replayedSubmittedT2.stepTurn?.stopped == true)
        let lateCompleteAfterReplay = await agentService.handle(
            .init(id: "late-t2", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            peer: qaPeer
        )
        #expect(!lateCompleteAfterReplay.ok)
        let replayedStopT2 = try await delegatedStore.recordSucceeded(
            invocationID: callID,
            turnID: "r1-t2",
            transcriptPath: "/tmp/qa-r1.jsonl",
            text: "Clarification question on T2"
        )
        #expect(replayedStopT2.status == .running)

        let interruptedT2 = try await delegatedStore.recordInterrupted(
            invocationID: callID,
            turnID: "r1-t2",
            transcriptPath: "/tmp/qa-r1.jsonl",
            reason: "Interrupted T2"
        )
        #expect(interruptedT2.status == .uncertain)
        let replayedInterruptedT2 = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "r1-t2",
            transcriptPath: "/tmp/qa-r1.jsonl",
            conversationID: qa.conversationID,
            prompt: "Follow-up T2"
        )
        #expect(replayedInterruptedT2.status == .uncertain)

        // Preserved path: Genuine new turn T3 resumes `.running`, accepts workflow.completeStep, and settles `.succeeded`!
        let acceptedT3 = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "r1-t3",
            transcriptPath: "/tmp/qa-r1.jsonl",
            conversationID: qa.conversationID,
            prompt: "Real new turn T3"
        )
        #expect(acceptedT3.status == .running && acceptedT3.stepTurn?.id == "r1-t3" && acceptedT3.stepTurn?.stopped == false)
        let freshCompleteT3 = await agentService.handle(
            .init(id: "fresh-t3", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            peer: qaPeer
        )
        #expect(freshCompleteT3.ok, "\(freshCompleteT3.error?.message ?? "")")
        let settledT3 = try await delegatedStore.recordSucceeded(
            invocationID: callID,
            turnID: "r1-t3",
            transcriptPath: "/tmp/qa-r1.jsonl",
            text: "All mandatory test cases Pass"
        )
        #expect(settledT3.status == .succeeded && settledT3.snapshot.acceptanceDecision?.outcome == .passed)
    }

    @Test
    func remoteInterruptedFinishRequestIsRevokedSoFollowUpClarificationCannotEndRun() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-acceptance-r3-finish-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordHostID = UUID()
        let devHostID = UUID()
        let roomID = UUID()
        let remoteDev = makeInstance(hostID: devHostID, name: "RemoteDev", pane: "%1", pid: 101, runtimeID: "rt-101", workingDirectory: dir.path)
        let localRev = makeInstance(hostID: coordHostID, name: "LocalRev", pane: "%2", pid: 102, runtimeID: "rt-102", workingDirectory: dir.path)

        // 1. Participant Host side: T1 calls `finish` -> T1 interrupted -> finishRequest/loopExitRequest cleared -> T2 clarification stays `.running`!
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated-r3.json"), hostID: devHostID, now: { self.now })
        let pRunID = UUID()
        let pCallID = UUID()
        _ = try await delegatedStore.reserve(
            runID: pRunID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [remoteDev.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        let pCall = AgentWorkflowInvocation(
            id: pCallID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: pRunID, round: 1, invocationID: pCallID, toAgentID: remoteDev.id, sources: [], input: .init(text: "Reproduce")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: pRunID,
                invocation: pCall,
                instance: remoteDev,
                nodeName: "Reproduce",
                nodeCompletion: .explicit,
                allowsFinish: true,
                allowsLoopExit: false,
                allowsLoopReentry: false,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: pCallID,
            turnID: "fin-t1",
            transcriptPath: "/tmp/dev-r3.jsonl",
            conversationID: remoteDev.conversationID,
            prompt: "Reproduce"
        )
        let finishedT1 = try await delegatedStore.requestCompletionOrFinish(
            invocationID: pCallID,
            instance: remoteDev,
            expectedResultTurnID: "fin-t1",
            expectedTranscriptPath: "/tmp/dev-r3.jsonl",
            expectedStepTurnID: "fin-t1",
            completesStep: false,
            exitsLoop: false,
            returnsToLoop: false,
            reason: "Not a bug"
        )
        #expect(finishedT1.finishRequest?.invocationID == pCallID)
        let interruptedT1 = try await delegatedStore.recordInterrupted(
            invocationID: pCallID,
            turnID: "fin-t1",
            transcriptPath: "/tmp/dev-r3.jsonl",
            reason: "Turn interrupted before Stop"
        )
        #expect(interruptedT1.status == .uncertain)
        #expect(interruptedT1.finishRequest == nil && interruptedT1.loopExitRequest == nil)
        #expect(interruptedT1.stepTurn?.completionRequested == false)

        _ = try await delegatedStore.accept(
            invocationID: pCallID,
            turnID: "fin-t2",
            transcriptPath: "/tmp/dev-r3.jsonl",
            conversationID: remoteDev.conversationID,
            prompt: "Need clarification"
        )
        let clarificationT2 = try await delegatedStore.recordSucceeded(
            invocationID: pCallID,
            turnID: "fin-t2",
            transcriptPath: "/tmp/dev-r3.jsonl",
            text: "Please share exact logs"
        )
        #expect(clarificationT2.status == .running && clarificationT2.stepTurn?.stopped == true)
        #expect(clarificationT2.finishRequest == nil)

        // 2. Coordinator side (coalesced poll skipping intermediate `.uncertain`):
        //    Coordinator synced T1 `finishRequest` (`.finishing`), then directly receives Participant's T2 clarification snapshot (`finishRequest == nil`)!
        let coordStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("coord-r3-finish.json"), hostID: coordHostID)
        let localAgents = try await coordStore.reconcile([localRev].map(AgentWorkflowObservation.init))
        _ = try await coordStore.reconcileRemote(hostID: devHostID, roomID: roomID, instances: [remoteDev], homeDirectory: dir.path)
        let snapBox = LockIsolated<RemoteWorkflowInvocationSnapshot?>(nil)
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in RemoteWorkflowResponse(instances: [remoteDev], homeDirectory: dir.path) },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
            invocationStatus: { _, _, _ in
                guard let snap = snapBox.value else { throw AgentWorkflowError("Missing snapshot") }
                return snap
            },
            invocationResultText: { _, _, _, _ in .init(text: "Done", nextOffset: nil, totalBytes: 4) },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )
        let coordService = AgentWorkflowService(
            store: coordStore,
            scan: { _ in localAgents.map(AgentWorkflowObservation.init) },
            schedule: { _ in },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { self.now }
        )
        let run = try await coordService.start(
            definitionID: AgentWorkflowScenario.bugfix.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            initialInput: .init(text: "Check finish revocation"),
            roleBindings: [
                AgentWorkflowScenario.bugfix.leadRoleID: remoteDev.target,
                AgentWorkflowScenario.bugfix.reviewerRoleID: localAgents[0].target,
            ],
            startRoomID: roomID
        )
        let boundRemoteDev = try #require(run.instances.first { $0.hostID == devHostID })
        let reproIDBox = LockIsolated<UUID?>(nil)
        _ = try await coordStore.update(runID: run.id) { exec in
            let r = try self.runStep("Reproduce", agent: boundRemoteDev, in: &exec, turnID: "fin-t1", transcriptPath: "/tmp/dev-r3.jsonl")
            reproIDBox.setValue(r.id)
        }
        let reproID = try #require(reproIDBox.value)
        var t1FinishStep = AgentWorkflowStepTurn(id: "fin-t1", transcriptPath: "/tmp/dev-r3.jsonl", prompt: "Reproduce")
        t1FinishStep.completionRequested = true
        let frozenT1Finish = t1FinishStep
        snapBox.setValue(.init(
            runID: run.id,
            invocationID: reproID,
            status: .running,
            instance: boundRemoteDev,
            nativeTurnID: "fin-t1",
            transcriptPath: "/tmp/dev-r3.jsonl",
            stepTurn: frozenT1Finish,
            finishRequest: .init(invocationID: reproID, reason: "Not a bug", requestedAt: now)
        ))
        try await coordService.reconcileRemoteRuns()
        let finishingRun = try #require(try await coordStore.snapshot().runs.first { $0.id == run.id })
        #expect(finishingRun.status == .finishing && finishingRun.finishRequest?.invocationID == reproID)

        // Coalesced poll directly delivers T2 clarification (skipping `.uncertain`): Coordinator MUST revoke stale finishRequest & restore `.running`!
        var t2ClarifyStep = AgentWorkflowStepTurn(id: "fin-t2", transcriptPath: "/tmp/dev-r3.jsonl", prompt: "Need clarification")
        t2ClarifyStep.stopped = true
        let frozenT2Clarify = t2ClarifyStep
        snapBox.setValue(.init(
            runID: run.id,
            invocationID: reproID,
            status: .running,
            instance: boundRemoteDev,
            nativeTurnID: "fin-t1",
            transcriptPath: "/tmp/dev-r3.jsonl",
            stepTurn: frozenT2Clarify,
            finishRequest: nil
        ))
        try await coordService.reconcileRemoteRuns()
        let afterCoalescedT2 = try #require(try await coordStore.snapshot().runs.first { $0.id == run.id })
        #expect(afterCoalescedT2.status == .running)
        #expect(afterCoalescedT2.finishRequest == nil)
        let afterCall = try #require(afterCoalescedT2.invocations.first { $0.id == reproID })
        #expect(afterCall.status == .running && afterCall.stepTurn?.id == "fin-t2" && afterCall.stepTurn?.stopped == true)
        _ = try AgentWorkflowExecution(validating: afterCoalescedT2)

        // Preserved path: Uninterrupted finish on new turn T3 still ends the workflow cleanly when Participant settles `.succeeded`.
        var t3FinishedStep = AgentWorkflowStepTurn(id: "fin-t3", transcriptPath: "/tmp/dev-r3.jsonl", prompt: "Logs provided")
        t3FinishedStep.completionRequested = true
        t3FinishedStep.stopped = true
        let frozenT3Finished = t3FinishedStep
        snapBox.setValue(.init(
            runID: run.id,
            invocationID: reproID,
            status: .succeeded,
            instance: boundRemoteDev,
            nativeTurnID: "fin-t1",
            transcriptPath: "/tmp/dev-r3.jsonl",
            stepTurn: frozenT3Finished,
            finishRequest: .init(invocationID: reproID, reason: "Confirmed not a bug", requestedAt: now.addingTimeInterval(10)),
            resultCompletedAt: now.addingTimeInterval(11),
            resultTotalBytes: 4
        ))
        try await coordService.reconcileRemoteRuns()
        let completedRun = try #require(try await coordStore.snapshot().runs.first { $0.id == run.id })
        #expect(completedRun.status == .completed && completedRun.finishRequest?.invocationID == reproID)
    }

    @Test
    func activeNativeBackgroundWorkWithExitedParentBlocksUndecidedAcceptanceRetryUntilIdle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-acceptance-r2-active-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let dev = makeInstance(hostID: hostID, name: "Developer", pane: "%1", pid: 10, runtimeID: "rt-dev", workingDirectory: dir.path)
        let rev = makeInstance(hostID: hostID, name: "Reviewer", pane: "%2", pid: 20, runtimeID: "rt-rev", workingDirectory: dir.path)
        let qa = makeInstance(hostID: hostID, name: "QA", pane: "%3", pid: 30, runtimeID: "rt-qa", workingDirectory: dir.path)
        let reconciled = try await store.reconcile([dev, rev, qa].map(AgentWorkflowObservation.init))
        let (rDev, rRev, rQA) = (reconciled[0], reconciled[1], reconciled[2])

        let run = try await store.start(
            definitionID: AgentWorkflowScenario.bugfix.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            initialInput: .init(text: "Verify active background child guard"),
            roleBindings: [
                AgentWorkflowScenario.bugfix.leadRoleID: rDev.target,
                AgentWorkflowScenario.bugfix.reviewerRoleID: rRev.target,
                AgentWorkflowScenario.bugfix.qaRoleID: rQA.target,
            ],
            presetOptions: .init(acceptance: true),
            startRoomID: UUID()
        )
        let transcriptURL = dir.appendingPathComponent("qa-active.jsonl")
        let verifyCallBox = LockIsolated<AgentWorkflowInvocation?>(nil)
        _ = try await store.update(runID: run.id) { exec in
            let r = try self.runStep("Reproduce", agent: rDev, in: &exec)
            try self.completeExplicitStep(r, agent: rDev, text: "Repro", in: &exec)
            let d = try self.runStep("Design test cases", agent: rQA, in: &exec)
            try self.completeExplicitStep(d, agent: rQA, text: "TC1", in: &exec)
            let f = try self.runStep("Fix and retest", agent: rDev, in: &exec)
            try self.finishReplyStep(f, agent: rDev, text: "Fixed", in: &exec)
            let rv = try self.runStep("Review", agent: rRev, in: &exec)
            try exec.requestFinish(invocationID: rv.id, instance: rRev, reason: "OK", now: self.now, exitsLoop: true)
            try self.finishReplyStep(rv, agent: rRev, text: "LGTM", in: &exec)
            let v = try self.runStep("Verify test cases", agent: rQA, in: &exec, turnID: "qa-act-1", transcriptPath: transcriptURL.path)
            verifyCallBox.setValue(v)
        }
        let verifyCall = try #require(verifyCallBox.value)
        _ = try await store.recordCompletionEvidence(.init(
            runID: run.id,
            invocation: verifyCall,
            instance: rQA,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "qa-act-1", transcriptPath: transcriptURL.path, text: "Subagent running tests", hasPendingWork: true),
            hookStartedAt: now
        ))
        let pausedRun = try await store.update(runID: run.id) { exec in
            exec.waitForResult(invocationID: verifyCall.id, turnID: "qa-act-1", reason: "Background work still active")
        }

        let nativeStatusBox = LockIsolated<AgentNativeBackgroundReplyStatus>(.active)
        let stubProvider = StubNativeBackgroundProvider(statusBox: nativeStatusBox)
        let recovery = AgentWorkflowResultRecovery(
            store: store,
            inspect: { $0 },
            provider: { _ in stubProvider },
            originalProcessHasExited: { _ in true } // Parent & writer exited, e.g. Antigravity daemon child sub-conversation still alive!
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [rDev, rRev].map(AgentWorkflowObservation.init) },
            schedule: { _ in },
            backgroundRecovery: recovery,
            now: { self.now }
        )

        // While native status is `.active` (or `.unknown` / `.invalidated`), even with exited parent processes,
        // undecided acceptance MUST stay fail-closed (`.unavailableOrIncomplete`) and block retry!
        for blockingStatus in [AgentNativeBackgroundReplyStatus.active, .unknown, .invalidated] {
            nativeStatusBox.setValue(blockingStatus)
            let archive = try await store.snapshot()
            let statuses = await recovery.backgroundReplyStatuses(in: pausedRun, archive: archive)
            #expect(statuses[verifyCall.id] == .unavailableOrIncomplete)
            #expect(!recovery.recoverableUncertainInvocationIDs(in: pausedRun, archive: archive, backgroundStatuses: statuses).contains(verifyCall.id))
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.retryUncertainStep(runID: run.id, invocationID: verifyCall.id, expectedRevision: pausedRun.revision)
            }
            #expect(try await store.snapshot().pendingReceipts?[verifyCall.id] != nil)
        }

        // Once the child background work finishes and native status transitions to `.intact`,
        // explicit Mark-for-retry unlocks cleanly (still 0 automatic writes, adoption still blocked).
        nativeStatusBox.setValue(.intact)
        let idleArchive = try await store.snapshot()
        let idleStatuses = await recovery.backgroundReplyStatuses(in: pausedRun, archive: idleArchive)
        #expect(idleStatuses[verifyCall.id] == .unadoptableRequiresRetry)
        #expect(recovery.recoverableUncertainInvocationIDs(in: pausedRun, archive: idleArchive, backgroundStatuses: idleStatuses).contains(verifyCall.id))
        let retried = try await service.retryUncertainStep(runID: run.id, invocationID: verifyCall.id, expectedRevision: pausedRun.revision)
        #expect(retried.status == .paused && retried.invocations.first { $0.id == verifyCall.id }?.status == .failed)
        let resumed = try await service.resume(runID: run.id, expectedRevision: retried.revision)
        #expect(resumed.status == .running)
    }

    // MARK: - Round 3 Regressions (R1: local/remote turn pinning, historical replay, same-pane new session)

    @Test(arguments: ["refresh", "inspect", "synchronize"])
    func localAcceptanceCommandsRejectTurnChangeAcrossRefreshInspectAndSynchronize(stage: String) async throws {
        for method in ["workflow.completeStep", "workflow.returnToLoop"] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-local-\(stage)-\(UUID())")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let hostID = UUID()
            let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
            let dev = makeInstance(hostID: hostID, name: "Developer", pane: "%1", pid: 10, runtimeID: "501:10:100:0", workingDirectory: dir.path)
            let rev = makeInstance(hostID: hostID, name: "Reviewer", pane: "%2", pid: 20, runtimeID: "501:20:100:0", workingDirectory: dir.path)
            let qa = makeInstance(hostID: hostID, name: "QA", pane: "%3", pid: 30, runtimeID: "501:30:100:0", workingDirectory: dir.path)
            let reconciled = try await store.reconcile([dev, rev, qa].map(AgentWorkflowObservation.init))
            let (rDev, rRev, rQA) = (reconciled[0], reconciled[1], reconciled[2])

            let run = try await store.start(
                definitionID: AgentWorkflowScenario.bugfix.presetID,
                expectedRevision: AgentWorkflowScenario.currentVersion,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                initialInput: .init(text: "Fix bug"),
                roleBindings: [
                    AgentWorkflowScenario.bugfix.leadRoleID: rDev.target,
                    AgentWorkflowScenario.bugfix.reviewerRoleID: rRev.target,
                    AgentWorkflowScenario.bugfix.qaRoleID: rQA.target,
                ],
                presetOptions: .init(acceptance: true),
                startRoomID: UUID()
            )
            let transcript = dir.appendingPathComponent("qa.jsonl")
            let callIDBox = LockIsolated<UUID?>(nil)
            _ = try await store.update(runID: run.id) { exec in
                let r = try self.runStep("Reproduce", agent: rDev, in: &exec)
                try self.completeExplicitStep(r, agent: rDev, text: "Repro", in: &exec)
                let d = try self.runStep("Design test cases", agent: rQA, in: &exec)
                try self.completeExplicitStep(d, agent: rQA, text: "TC1", in: &exec)
                let f = try self.runStep("Fix and retest", agent: rDev, in: &exec)
                try self.finishReplyStep(f, agent: rDev, text: "Fixed", in: &exec)
                let rv = try self.runStep("Review", agent: rRev, in: &exec)
                try exec.requestFinish(invocationID: rv.id, instance: rRev, reason: "OK", now: self.now, exitsLoop: true)
                try self.finishReplyStep(rv, agent: rRev, text: "LGTM", in: &exec)
                let v = try self.runStep("Verify test cases", agent: rQA, in: &exec, turnID: "qa-t1", transcriptPath: transcript.path)
                callIDBox.setValue(v.id)
            }
            let callID = try #require(callIDBox.value)
            try Data("""
            {"type":"session_meta","payload":{"id":"\(rQA.conversationID)"}}
            {"type":"event_msg","payload":{"type":"task_started","turn_id":"qa-t1"}}
            {"type":"event_msg","payload":{"type":"task_started","turn_id":"qa-t2"}}
            """.utf8).write(to: transcript, options: .atomic)

            let advanceToT2: @Sendable () async throws -> Void = {
                _ = try await store.update(runID: run.id) { exec in
                    _ = try exec.observeStepTurn(
                        invocationID: callID,
                        instance: rQA,
                        turn: .init(id: "qa-t2", transcriptPath: transcript.path, prompt: "Clarification follow-up")
                    )
                }
            }
            if stage == "refresh" {
                // Force commandArchives(peer:) to execute refreshInstances()!
                _ = try await store.reconcile([])
            }
            let didSwitch = LockIsolated(false)
            let dummyDelegatedStore = AgentWorkflowDelegatedStore(
                fileURL: dir.appendingPathComponent("unused-delegated.json"),
                hostID: hostID,
                now: { self.now }
            )
            let delegatedSyncCalls = LockIsolated(0)
            let service = AgentWorkflowAgentService(
                store: store,
                delegatedStore: dummyDelegatedStore,
                inspect: { inst in
                    if stage == "inspect", didSwitch.withValue({ let first = !$0; $0 = true; return first }) {
                        try await advanceToT2()
                    }
                    return inst
                },
                synchronizeEvents: { _ in
                    if stage == "synchronize", didSwitch.withValue({ let first = !$0; $0 = true; return first }) {
                        try await advanceToT2()
                    }
                },
                synchronizeDelegatedEvents: {
                    delegatedSyncCalls.withValue { $0 += 1 }
                },
                refreshInstances: {
                    if stage == "refresh", didSwitch.withValue({ let first = !$0; $0 = true; return first }) {
                        _ = try await store.reconcile([dev, rev, qa].map(AgentWorkflowObservation.init))
                        try await advanceToT2()
                    }
                },
                provider: { _ in CodexPluginCore() },
                now: { self.now }
            )
            let qaPeer = try #require(PluginIngressPeer.capture(peerPID: 31, userID: 501) { pid in
                switch pid {
                case 31: .init(processID: 31, parentProcessID: 30, userID: 501, startSeconds: 101, startMicroseconds: 0)
                case 30: .init(processID: 30, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
                default: nil
                }
            })
            let params: [String: JSONValue] = method == "workflow.completeStep"
                ? ["invocationId": .string(callID.uuidString)]
                : ["invocationId": .string(callID.uuidString), "reason": .string("TC1 failed")]
            let deniedResp = await service.handle(.init(id: "stale", method: method, params: params), peer: qaPeer)
            #expect(!deniedResp.ok && deniedResp.error?.code == "workflow_denied")
            #expect(delegatedSyncCalls.value == 0)
            let callAfter = try #require(try await store.snapshot().runs.first?.invocations.first { $0.id == callID })
            #expect(callAfter.stepTurn?.id == "qa-t2")
            #expect(callAfter.acceptanceDecision == nil && callAfter.stepTurn?.completionRequested == false)

            // Preserved path: fresh command issued on T2 without turn change succeeds cleanly!
            let okResp = await service.handle(.init(id: "fresh-t2", method: method, params: params), peer: qaPeer)
            #expect(okResp.ok, "\(okResp.error?.message ?? "")")
            #expect(delegatedSyncCalls.value == 0)
        }
    }

    @Test
    func delegatedCommandRejectsTurnSwitchDuringRefreshAndHistoricalTurnReplay() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-remote-replay-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let qaHostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let callID = UUID()
        let qa = makeInstance(hostID: qaHostID, name: "RemoteQA", pane: "%3", pid: 30, runtimeID: "501:30:10:0", workingDirectory: dir.path)
        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("local.json"), hostID: qaHostID)
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: qaHostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [qa.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        let call = AgentWorkflowInvocation(
            id: callID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: callID, toAgentID: qa.id, sources: [], input: .init(text: "Verify")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: call,
                instance: qa,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "hist-t1",
            transcriptPath: "/tmp/qa-hist.jsonl",
            conversationID: qa.conversationID,
            prompt: "Verify"
        )
        // T1 stops with a clarification question, then T2 starts during `refreshInstances()`!
        let qaPeer = try #require(PluginIngressPeer.capture(peerPID: 300, userID: 501) { pid in
            switch pid {
            case 300: .init(processID: 300, parentProcessID: 30, userID: 501, startSeconds: 20, startMicroseconds: 0)
            case 30: .init(processID: 30, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0)
            default: nil
            }
        })
        let switchedInRefresh = LockIsolated(false)
        let service = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: delegatedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            refreshInstances: {
                if switchedInRefresh.withValue({ let first = !$0; $0 = true; return first }) {
                    _ = try await delegatedStore.recordSucceeded(
                        invocationID: callID,
                        turnID: "hist-t1",
                        transcriptPath: "/tmp/qa-hist.jsonl",
                        text: "Need clarification on T1"
                    )
                    _ = try await delegatedStore.accept(
                        invocationID: callID,
                        turnID: "hist-t2",
                        transcriptPath: "/tmp/qa-hist.jsonl",
                        conversationID: qa.conversationID,
                        prompt: "User answered clarification"
                    )
                }
            },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )

        // R1 #1 remote refresh window: localStore has empty catalog so refreshInstances runs;
        // switching T1 -> T2 during refresh MUST reject the stale T1 complete-step!
        let staleRefreshResp = await service.handle(
            .init(id: "refresh-t1", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            peer: qaPeer
        )
        #expect(!staleRefreshResp.ok && staleRefreshResp.error?.code == "workflow_denied")
        let afterRefresh = try #require(try await delegatedStore.invocation(id: callID))
        #expect(afterRefresh.stepTurn?.id == "hist-t2" && afterRefresh.acceptanceDecision == nil)

        // R1 #2 historical replay: T1 stopped -> T2 active -> replay old T1 `.submitted` & old T1 Stop!
        // MUST keep `stepTurn == hist-t2` and MUST NOT replace T2 with T1 or settle T1!
        let replayedOldSubmitted = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "hist-t1",
            transcriptPath: "/tmp/qa-hist.jsonl",
            conversationID: qa.conversationID,
            prompt: "Verify"
        )
        #expect(replayedOldSubmitted.stepTurn?.id == "hist-t2")
        #expect(replayedOldSubmitted.stepTurn?.stopped == false)
        let replayedOldStop = try await delegatedStore.recordSucceeded(
            invocationID: callID,
            turnID: "hist-t1",
            transcriptPath: "/tmp/qa-hist.jsonl",
            text: "Need clarification on T1"
        )
        #expect(replayedOldStop.status == .running && replayedOldStop.stepTurn?.id == "hist-t2")

        // Preserved path: T2 registers return-to-loop and settles cleanly on T2 Stop!
        let t2Return = await service.handle(
            .init(id: "t2-ret", method: "workflow.returnToLoop", params: ["invocationId": .string(callID.uuidString), "reason": .string("TC1 failed on T2")]),
            peer: qaPeer
        )
        #expect(t2Return.ok, "\(t2Return.error?.message ?? "")")
        let settledT2 = try await delegatedStore.recordSucceeded(
            invocationID: callID,
            turnID: "hist-t2",
            transcriptPath: "/tmp/qa-hist.jsonl",
            text: "TC1 Fail report"
        )
        #expect(settledT2.status == .succeeded && settledT2.stepTurn?.id == "hist-t2")
        #expect(settledT2.snapshot.acceptanceDecision?.outcome == .returnToLoop)
    }

    @Test
    func delegatedNewSessionInSamePaneCannotModifyOrReadOldAcceptanceInvocation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-session-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let qaHostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let callID = UUID()
        let originalQA = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 30,
            processRuntimeID: "501:30:10:0",
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%3",
            conversationID: "conv-qa-old",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let sharedPane = originalQA.workspacePane
        let newSessionSamePane = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 40,
            processRuntimeID: "501:40:50:0",
            workspacePane: sharedPane,
            paneID: "%3",
            conversationID: "conv-qa-NEW",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedSameSession = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 50,
            processRuntimeID: "501:50:60:0",
            workspacePane: sharedPane,
            paneID: "%3",
            conversationID: "conv-qa-old",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )

        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("local.json"), hostID: qaHostID)
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: qaHostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [originalQA.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        let call = AgentWorkflowInvocation(
            id: callID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: callID, toAgentID: originalQA.id, sources: [], input: .init(text: "Verify")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: call,
                instance: originalQA,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "sess-t1",
            transcriptPath: "/tmp/qa-sess.jsonl",
            conversationID: originalQA.conversationID,
            prompt: "Verify"
        )

        // Attack A: Original QA exited and a brand-new conversation started in the exact same pane!
        _ = try await localStore.reconcile([AgentWorkflowObservation(newSessionSamePane)])
        let newSessionPeer = try #require(PluginIngressPeer.capture(peerPID: 400, userID: 501) { pid in
            switch pid {
            case 400: .init(processID: 400, parentProcessID: 40, userID: 501, startSeconds: 51, startMicroseconds: 0)
            case 40: .init(processID: 40, parentProcessID: 1, userID: 501, startSeconds: 50, startMicroseconds: 0)
            default: nil
            }
        })
        let inspectOverride = LockIsolated<AgentWorkflowInstance?>(nil)
        let service = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: delegatedStore,
            inspect: { inst in inspectOverride.value ?? inst },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        for req in [
            JSONRPCRequest(id: "new-pass", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            JSONRPCRequest(id: "new-ret", method: "workflow.returnToLoop", params: ["invocationId": .string(callID.uuidString), "reason": .string("Spoofed fail")]),
            JSONRPCRequest(id: "new-stat", method: "workflow.status", params: ["invocationId": .string(callID.uuidString)]),
        ] {
            let resp = await service.handle(req, peer: newSessionPeer)
            #expect(!resp.ok && resp.error?.code == "workflow_denied")
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await delegatedStore.delegatedAttachmentFiles(invocationID: callID, instance: newSessionSamePane, now: now)
        }
        let untouched = try #require(try await delegatedStore.invocation(id: callID))
        #expect(untouched.acceptanceDecision == nil && untouched.stepTurn?.completionRequested == false)

        // Attack B: Original process PID 30 switched conversation in-place to "conv-qa-NEW"!
        var switchedInPlace = originalQA
        switchedInPlace.conversationID = "conv-qa-NEW"
        let frozenSwitched = switchedInPlace
        inspectOverride.setValue(frozenSwitched)
        let origPeer = try #require(PluginIngressPeer.capture(peerPID: 300, userID: 501) { pid in
            switch pid {
            case 300: .init(processID: 300, parentProcessID: 30, userID: 501, startSeconds: 11, startMicroseconds: 0)
            case 30: .init(processID: 30, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0)
            default: nil
            }
        })
        let inPlaceResp = await service.handle(
            .init(id: "inplace-pass", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            peer: origPeer
        )
        #expect(!inPlaceResp.ok && inPlaceResp.error?.code == "workflow_denied")
        inspectOverride.setValue(nil)

        // Preserved path: Restarted process PID 50 resuming the EXACT SAME conversation ("conv-qa-old") in the same pane succeeds!
        _ = try await localStore.reconcile([AgentWorkflowObservation(resumedSameSession)])
        let resumedPeer = try #require(PluginIngressPeer.capture(peerPID: 500, userID: 501) { pid in
            switch pid {
            case 500: .init(processID: 500, parentProcessID: 50, userID: 501, startSeconds: 61, startMicroseconds: 0)
            case 50: .init(processID: 50, parentProcessID: 1, userID: 501, startSeconds: 60, startMicroseconds: 0)
            default: nil
            }
        })
        let resumedStatus = await service.handle(
            .init(id: "resumed-stat", method: "workflow.status", params: ["invocationId": .string(callID.uuidString)]),
            peer: resumedPeer
        )
        #expect(resumedStatus.ok, "\(resumedStatus.error?.message ?? "")")
        let resumedReturn = await service.handle(
            .init(id: "resumed-ret", method: "workflow.returnToLoop", params: ["invocationId": .string(callID.uuidString), "reason": .string("TC1 failed after resume")]),
            peer: resumedPeer
        )
        #expect(resumedReturn.ok, "\(resumedReturn.error?.message ?? "")")
        let finalInv = try #require(try await delegatedStore.invocation(id: callID))
        #expect(finalInv.acceptanceDecision?.outcome == .returnToLoop)
        #expect(finalInv.instance.processID == 50 && finalInv.instance.processRuntimeID == "501:50:60:0")

        // R1 #3 (Round 4): Resumed same-conversation process MUST also settle its final Stop through DelegatedRuntime!
        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(),
            temporaryDirectory: dir.appendingPathComponent("rt-tmp"),
            isAuthorized: { _, _ in true },
            localOccupiedAgents: { [] },
            refreshCatalog: { [resumedSameSession] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provider: { _ in CodexPluginCore() },
            verifyReplyOverride: { event, _ in event.text },
            now: { self.now }
        )
        let stopEventResumed = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-old",
            state: .doneWorking(summary: "TC1 Fail after resume"),
            tmuxPane: "%3",
            workflow: .init(kind: .stopCandidate, nativeTurnID: "sess-t1", transcriptPath: "/tmp/qa-sess.jsonl", text: "TC1 Fail after resume")
        )
        let handledStop = await runtime.receivePluginEvent(stopEventResumed, peer: resumedPeer)
        #expect(handledStop)
        let settledResumed = try #require(try await delegatedStore.invocation(id: callID))
        #expect(settledResumed.status == .succeeded)
        #expect(settledResumed.resultText == "TC1 Fail after resume")
        #expect(settledResumed.acceptanceDecision?.outcome == .returnToLoop)
    }

    // MARK: - Round 4 Regressions (R1: cross-invocation replay, resumed event-first Stop, corrupt delegated isolation)

    @Test
    func delegatedCrossInvocationHistoricalTurnReplayCannotClaimOrReplaceVerifyTurn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-cross-inv-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let qaHostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let designCallID = UUID()
        let verifyCallID = UUID()
        let qa = makeInstance(hostID: qaHostID, name: "RemoteQA", pane: "%3", pid: 30, runtimeID: "501:30:10:0", workingDirectory: dir.path)
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: qaHostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [qa.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )

        // 1. Complete Design test cases (invocation 1) on turn `design-t1`.
        let designCall = AgentWorkflowInvocation(
            id: designCallID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: designCallID, toAgentID: qa.id, sources: [], input: .init(text: "Design")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: designCall,
                instance: qa,
                nodeName: "Design test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: false,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: designCallID,
            turnID: "design-t1",
            transcriptPath: "/tmp/qa-cross.jsonl",
            conversationID: qa.conversationID,
            prompt: "Design"
        )
        _ = try await delegatedStore.requestCompletionOrFinish(
            invocationID: designCallID,
            instance: qa,
            expectedResultTurnID: "design-t1",
            expectedTranscriptPath: "/tmp/qa-cross.jsonl",
            expectedStepTurnID: "design-t1",
            completesStep: true,
            exitsLoop: false,
            returnsToLoop: false,
            reason: "Step complete"
        )
        let settledDesign = try await delegatedStore.recordSucceeded(
            invocationID: designCallID,
            turnID: "design-t1",
            transcriptPath: "/tmp/qa-cross.jsonl",
            text: "TC1 plan from Design"
        )
        #expect(settledDesign.status == .succeeded)

        // 2. Dispatch Verify test cases (invocation 2) in the same QA session.
        let verifyCall = AgentWorkflowInvocation(
            id: verifyCallID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: verifyCallID, toAgentID: qa.id, sources: [], input: .init(text: "Verify")),
            createdAt: now.addingTimeInterval(10)
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: verifyCall,
                instance: qa,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.markAwaitingAcceptance(invocationID: verifyCallID)

        // 2a. Replaying `design-t1` BEFORE `verify-t2` arrives MUST NOT claim Verify's nativeTurnID!
        let replayedBeforeT2 = try await delegatedStore.accept(
            invocationID: verifyCallID,
            turnID: "design-t1",
            transcriptPath: "/tmp/qa-cross.jsonl",
            conversationID: qa.conversationID,
            prompt: "Design"
        )
        #expect(replayedBeforeT2.status == .awaitingAcceptance && replayedBeforeT2.nativeTurnID == nil && replayedBeforeT2.stepTurn == nil)

        // 2b. Real `verify-t2` is accepted cleanly; subsequent replay of `design-t1` `.submitted` & Stop MUST keep `verify-t2`!
        let acceptedT2 = try await delegatedStore.accept(
            invocationID: verifyCallID,
            turnID: "verify-t2",
            transcriptPath: "/tmp/qa-cross.jsonl",
            conversationID: qa.conversationID,
            prompt: "Verify"
        )
        #expect(acceptedT2.status == .running && acceptedT2.stepTurn?.id == "verify-t2")

        let replayedAfterT2 = try await delegatedStore.accept(
            invocationID: verifyCallID,
            turnID: "design-t1",
            transcriptPath: "/tmp/qa-cross.jsonl",
            conversationID: qa.conversationID,
            prompt: "Design"
        )
        #expect(replayedAfterT2.stepTurn?.id == "verify-t2")
        let replayedOldStop = try await delegatedStore.recordSucceeded(
            invocationID: verifyCallID,
            turnID: "design-t1",
            transcriptPath: "/tmp/qa-cross.jsonl",
            text: "TC1 plan from Design"
        )
        #expect(replayedOldStop.status == .running && replayedOldStop.resultText == nil)

        // 2c. Preserved path: Verify settles cleanly using `verify-t2` only.
        _ = try await delegatedStore.requestCompletionOrFinish(
            invocationID: verifyCallID,
            instance: qa,
            expectedResultTurnID: "verify-t2",
            expectedTranscriptPath: "/tmp/qa-cross.jsonl",
            expectedStepTurnID: "verify-t2",
            completesStep: true,
            exitsLoop: false,
            returnsToLoop: false,
            reason: "Step complete"
        )
        let settledVerify = try await delegatedStore.recordSucceeded(
            invocationID: verifyCallID,
            turnID: "verify-t2",
            transcriptPath: "/tmp/qa-cross.jsonl",
            text: "All TCs Pass (verify-t2)"
        )
        #expect(settledVerify.status == .succeeded && settledVerify.resultText == "All TCs Pass (verify-t2)")
        #expect(settledVerify.acceptanceDecision?.outcome == .passed)

        // 3. Round 10 (R1 #2 / #3-b): When Run A ends via `releaseReservation`, `revokeCoordinator`, or
        //    `cancelInvocation` while holding an unconfirmed T2, that T2 MUST be archived so a subsequent Run B
        //    reusing the same QA session can never be claimed or rolled back by replaying Run A's T2!
        try await delegatedStore.releaseReservation(runID: runID, coordinatorPairID: "coord")
        for (idx, endMode) in ["release", "revoke", "cancel"].enumerated() {
            let runAID = UUID()
            let callAID = UUID()
            let pairA = "coord-a-\(endMode)"
            let path = "/tmp/qa-cross-\(endMode).jsonl"
            let t1A = "runA-\(endMode)-t1"
            let t2A = "runA-\(endMode)-t2"
            let t3B = "runB-\(endMode)-t3"

            _ = try await delegatedStore.reserve(
                runID: runAID,
                coordinatorPairID: pairA,
                roomID: roomID,
                agentIDs: [qa.agentID],
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                localOccupiedAgents: []
            )
            let callA = AgentWorkflowInvocation(
                id: callAID,
                nodeID: UUID(),
                round: 1,
                delivery: .init(runID: runAID, round: 1, invocationID: callAID, toAgentID: qa.id, sources: [], input: .init(text: "Verify A \(idx)")),
                createdAt: now.addingTimeInterval(TimeInterval(100 + idx * 30))
            )
            _ = try await delegatedStore.beginDispatch(
                .init(
                    roomID: roomID,
                    runID: runAID,
                    invocation: callA,
                    instance: qa,
                    nodeName: "Verify test cases",
                    nodeCompletion: .explicit,
                    allowsFinish: false,
                    allowsLoopExit: false,
                    allowsLoopReentry: true,
                    modelSelection: nil,
                    authorizationExpiresAt: now.addingTimeInterval(3_600)
                ),
                coordinatorPairID: pairA
            )
            _ = try await delegatedStore.accept(
                invocationID: callAID,
                turnID: t1A,
                transcriptPath: path,
                conversationID: qa.conversationID,
                prompt: "Verify A \(idx)"
            )
            await delegatedStore.recordUnconfirmedSubmission(
                invocationID: callAID,
                turn: .init(nativeTurnID: t2A, transcriptPath: path)
            )
            switch endMode {
            case "release":
                try await delegatedStore.releaseReservation(runID: runAID, coordinatorPairID: pairA)
            case "revoke":
                try await delegatedStore.revokeCoordinator(pairID: pairA)
            default:
                let cancelledA = try await delegatedStore.cancelInvocation(runID: runAID, invocationID: callAID, coordinatorPairID: pairA, roomID: roomID)
                #expect(cancelledA.status == .cancelled && cancelledA.unconfirmedSubmission == nil)
                #expect(cancelledA.observedTurnKeys?.contains("\(t2A)\u{0}\(path)") == true)
                let storedCancelledA = try #require(try await delegatedStore.invocation(id: callAID))
                #expect(storedCancelledA.unconfirmedSubmission == nil)
                #expect(storedCancelledA.observedTurnKeys?.contains("\(t2A)\u{0}\(path)") == true)
                try await delegatedStore.releaseReservation(runID: runAID, coordinatorPairID: pairA)
            }
            let finalizedA = try #require(try await delegatedStore.invocation(id: callAID))
            #expect(finalizedA.unconfirmedSubmission == nil)

            // Start Run B reusing the exact same QA session.
            let runBID = UUID()
            let callBID = UUID()
            let pairB = "coord-b-\(endMode)"
            _ = try await delegatedStore.reserve(
                runID: runBID,
                coordinatorPairID: pairB,
                roomID: roomID,
                agentIDs: [qa.agentID],
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                localOccupiedAgents: []
            )
            let callB = AgentWorkflowInvocation(
                id: callBID,
                nodeID: UUID(),
                round: 1,
                delivery: .init(runID: runBID, round: 1, invocationID: callBID, toAgentID: qa.id, sources: [], input: .init(text: "Verify B \(idx)")),
                createdAt: now.addingTimeInterval(TimeInterval(110 + idx * 30))
            )
            _ = try await delegatedStore.beginDispatch(
                .init(
                    roomID: roomID,
                    runID: runBID,
                    invocation: callB,
                    instance: qa,
                    nodeName: "Verify test cases",
                    nodeCompletion: .explicit,
                    allowsFinish: false,
                    allowsLoopExit: false,
                    allowsLoopReentry: true,
                    modelSelection: nil,
                    authorizationExpiresAt: now.addingTimeInterval(3_600)
                ),
                coordinatorPairID: pairB
            )
            _ = try await delegatedStore.markAwaitingAcceptance(invocationID: callBID)

            // Replaying Run A's unconfirmed T2 BEFORE Run B accepts T3 MUST NOT claim Run B!
            let replayBeforeT3 = try await delegatedStore.accept(
                invocationID: callBID,
                turnID: t2A,
                transcriptPath: path,
                conversationID: qa.conversationID,
                prompt: "Replayed old T2"
            )
            #expect(replayBeforeT3.status == .awaitingAcceptance && replayBeforeT3.nativeTurnID == nil && replayBeforeT3.stepTurn == nil)

            // Run B accepts T3, then replaying Run A's T2 MUST NOT roll Run B back from T3 to T2!
            let acceptedT3 = try await delegatedStore.accept(
                invocationID: callBID,
                turnID: t3B,
                transcriptPath: path,
                conversationID: qa.conversationID,
                prompt: "Verify B \(idx)"
            )
            #expect(acceptedT3.status == .running && acceptedT3.stepTurn?.id == t3B)
            let replayAfterT3 = try await delegatedStore.accept(
                invocationID: callBID,
                turnID: t2A,
                transcriptPath: path,
                conversationID: qa.conversationID,
                prompt: "Replayed old T2"
            )
            #expect(replayAfterT3.stepTurn?.id == t3B)

            // Run B settles cleanly ONLY on T3!
            _ = try await delegatedStore.requestCompletionOrFinish(
                invocationID: callBID,
                instance: qa,
                expectedResultTurnID: t3B,
                expectedTranscriptPath: path,
                expectedStepTurnID: t3B,
                completesStep: true,
                exitsLoop: false,
                returnsToLoop: false,
                reason: "Step complete"
            )
            let settledB = try await delegatedStore.recordSucceeded(
                invocationID: callBID,
                turnID: t3B,
                transcriptPath: path,
                text: "Run B T3 Pass (\(endMode))"
            )
            #expect(settledB.status == .succeeded && settledB.stepTurn?.id == t3B && settledB.acceptanceDecision?.outcome == .passed)
            try await delegatedStore.releaseReservation(runID: runBID, coordinatorPairID: pairB)
        }
    }

    @Test
    func resumedSameConversationProcessSubmitsNewTurnAndSettlesViaDelegatedRuntimeBeforeCommand() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-resumed-rt-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let qaHostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let callID = UUID()
        let originalQA = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 30,
            processRuntimeID: "501:30:10:0",
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%3",
            conversationID: "conv-qa-old",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let sharedPane = originalQA.workspacePane
        let newSessionSamePane = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 40,
            processRuntimeID: "501:40:50:0",
            workspacePane: sharedPane,
            paneID: "%3",
            conversationID: "conv-qa-NEW",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedSameSession = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 50,
            processRuntimeID: "501:50:60:0",
            workspacePane: sharedPane,
            paneID: "%3",
            conversationID: "conv-qa-old",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("local.json"), hostID: qaHostID)
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: qaHostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [originalQA.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        let call = AgentWorkflowInvocation(
            id: callID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: callID, toAgentID: originalQA.id, sources: [], input: .init(text: "Verify")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: call,
                instance: originalQA,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "rt-t1",
            transcriptPath: "/tmp/qa-rt.jsonl",
            conversationID: originalQA.conversationID,
            prompt: "Verify"
        )
        // T1 stops with a clarification question; original PID 30 exits.
        _ = try await delegatedStore.recordSucceeded(
            invocationID: callID,
            turnID: "rt-t1",
            transcriptPath: "/tmp/qa-rt.jsonl",
            text: "Clarify login"
        )

        let liveCatalogBox = LockIsolated<[AgentWorkflowInstance]>([newSessionSamePane])
        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(),
            temporaryDirectory: dir.appendingPathComponent("rt-tmp"),
            isAuthorized: { _, _ in true },
            localOccupiedAgents: { [] },
            refreshCatalog: { liveCatalogBox.value },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provider: { _ in CodexPluginCore() },
            verifyReplyOverride: { event, _ in event.text },
            now: { self.now }
        )

        // Different conversation in the same pane MUST be ignored by receivePluginEvent!
        let newSessionPeer = try #require(PluginIngressPeer.capture(peerPID: 400, userID: 501) { pid in
            switch pid {
            case 400: .init(processID: 400, parentProcessID: 40, userID: 501, startSeconds: 51, startMicroseconds: 0)
            case 40: .init(processID: 40, parentProcessID: 1, userID: 501, startSeconds: 50, startMicroseconds: 0)
            default: nil
            }
        })
        let ignoredNewSession = await runtime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-NEW",
                state: .working,
                tmuxPane: "%3",
                workflow: .init(kind: .submitted, nativeTurnID: "rt-spoof", transcriptPath: "/tmp/qa-rt.jsonl", text: "Spoof")
            ),
            peer: newSessionPeer
        )
        #expect(!ignoredNewSession)

        // Now PID 50 resumes exact same conversation ("conv-qa-old") and emits follow-up T2 `.submitted` FIRST!
        liveCatalogBox.setValue([resumedSameSession])
        _ = try await localStore.reconcile([AgentWorkflowObservation(resumedSameSession)])
        let resumedPeer = try #require(PluginIngressPeer.capture(peerPID: 500, userID: 501) { pid in
            switch pid {
            case 500: .init(processID: 500, parentProcessID: 50, userID: 501, startSeconds: 61, startMicroseconds: 0)
            case 50: .init(processID: 50, parentProcessID: 1, userID: 501, startSeconds: 60, startMicroseconds: 0)
            default: nil
            }
        })
        let acceptedT2Event = await runtime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-old",
                state: .working,
                tmuxPane: "%3",
                workflow: .init(kind: .submitted, nativeTurnID: "rt-t2", transcriptPath: "/tmp/qa-rt.jsonl", text: "Login provided")
            ),
            peer: resumedPeer
        )
        #expect(acceptedT2Event)
        let afterT2 = try #require(try await delegatedStore.invocation(id: callID))
        #expect(afterT2.instance.processID == 50 && afterT2.stepTurn?.id == "rt-t2" && afterT2.stepTurn?.stopped == false)

        // Resumed PID 50 registers complete-step on T2, then emits T2 Stop -> settles cleanly!
        let agentService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: delegatedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let passResp = await agentService.handle(
            .init(id: "resumed-t2-pass", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            peer: resumedPeer
        )
        #expect(passResp.ok, "\(passResp.error?.message ?? "")")
        let handledT2Stop = await runtime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-old",
                state: .doneWorking(summary: "All TCs Pass on T2"),
                tmuxPane: "%3",
                workflow: .init(kind: .stopCandidate, nativeTurnID: "rt-t2", transcriptPath: "/tmp/qa-rt.jsonl", text: "All TCs Pass on T2")
            ),
            peer: resumedPeer
        )
        #expect(handledT2Stop)
        let settled = try #require(try await delegatedStore.invocation(id: callID))
        #expect(settled.status == .succeeded && settled.stepTurn?.id == "rt-t2")
        #expect(settled.acceptanceDecision?.outcome == .passed && settled.resultText == "All TCs Pass on T2")
    }

    @Test
    func corruptDelegatedLedgerDoesNotBreakPureLocalWorkflowCommands() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-corrupt-delegated-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let dev = makeInstance(hostID: hostID, name: "Developer", pane: "%1", pid: 10, runtimeID: "501:10:100:0", workingDirectory: dir.path)
        let rev = makeInstance(hostID: hostID, name: "Reviewer", pane: "%2", pid: 20, runtimeID: "501:20:100:0", workingDirectory: dir.path)
        let reconciled = try await localStore.reconcile([dev, rev].map(AgentWorkflowObservation.init))
        let (rDev, rRev) = (reconciled[0], reconciled[1])

        // Start a standard Bugfix run (WITHOUT acceptance) on healthy local ledger.
        let run = try await localStore.start(
            definitionID: AgentWorkflowScenario.bugfix.presetID,
            expectedRevision: AgentWorkflowScenario.currentVersion,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            initialInput: .init(text: "Pure local fix"),
            roleBindings: [
                AgentWorkflowScenario.bugfix.leadRoleID: rDev.target,
                AgentWorkflowScenario.bugfix.reviewerRoleID: rRev.target,
            ],
            startRoomID: UUID()
        )
        let transcript = dir.appendingPathComponent("dev.jsonl")
        let callIDBox = LockIsolated<UUID?>(nil)
        _ = try await localStore.update(runID: run.id) { exec in
            let r = try self.runStep("Reproduce", agent: rDev, in: &exec, turnID: "local-t1", transcriptPath: transcript.path)
            callIDBox.setValue(r.id)
        }
        let callID = try #require(callIDBox.value)
        try Data("""
        {"type":"session_meta","payload":{"id":"\(rDev.conversationID)"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"local-t1"}}
        """.utf8).write(to: transcript, options: .atomic)

        // Corrupt the separate delegated ledger file so any load throws a decode error!
        let corruptURL = dir.appendingPathComponent("delegated.json")
        try Data("not-valid-json{{{".utf8).write(to: corruptURL, options: .atomic)
        let corruptDelegatedStore = AgentWorkflowDelegatedStore(fileURL: corruptURL, hostID: hostID, now: { self.now })

        let service = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: corruptDelegatedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let devPeer = try #require(PluginIngressPeer.capture(peerPID: 11, userID: 501) { pid in
            switch pid {
            case 11: .init(processID: 11, parentProcessID: 10, userID: 501, startSeconds: 101, startMicroseconds: 0)
            case 10: .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            default: nil
            }
        })

        // Pure local complete-step MUST succeed despite corrupt delegated.json!
        let localResp = await service.handle(
            .init(id: "local-ok", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            peer: devPeer
        )
        #expect(localResp.ok, "\(localResp.error?.message ?? "")")
        let updatedCall = try #require(try await localStore.snapshot().runs.first?.invocations.first { $0.id == callID })
        #expect(updatedCall.stepTurn?.completionRequested == true)

        // Remote/non-local invocation MUST still fail closed when delegated.json is corrupt!
        let remoteResp = await service.handle(
            .init(id: "remote-fail", method: "workflow.completeStep", params: ["invocationId": .string(UUID().uuidString)]),
            peer: devPeer
        )
        #expect(!remoteResp.ok)
    }

    // MARK: - Round 5 Regressions (R1 #3-a unaccepted/replyEnded rebind guard, R1 #3-b ingress drain before delegated command)

    @Test
    func resumedProcessCannotHijackUnacceptedOrReplyEndedDelegatedInvocation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-3a-unaccepted-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let originalDev = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 30,
            processRuntimeID: "501:30:10:0",
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "conv-dev-shared",
            displayName: "RemoteDev",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedDev = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 50,
            processRuntimeID: "501:50:60:0",
            workspacePane: originalDev.workspacePane,
            paneID: "%1",
            conversationID: "conv-dev-shared",
            displayName: "RemoteDev",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let origPeer = try #require(PluginIngressPeer.capture(peerPID: 300, userID: 501) { pid in
            switch pid {
            case 300: .init(processID: 300, parentProcessID: 30, userID: 501, startSeconds: 11, startMicroseconds: 0)
            case 30: .init(processID: 30, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0)
            default: nil
            }
        })
        let resumedPeer = try #require(PluginIngressPeer.capture(peerPID: 500, userID: 501) { pid in
            switch pid {
            case 500: .init(processID: 500, parentProcessID: 50, userID: 501, startSeconds: 61, startMicroseconds: 0)
            case 50: .init(processID: 50, parentProcessID: 1, userID: 501, startSeconds: 60, startMicroseconds: 0)
            default: nil
            }
        })

        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("local.json"), hostID: hostID)
        _ = try await localStore.reconcile([AgentWorkflowObservation(resumedDev)])
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: hostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [originalDev.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )

        // Subcase A (R1 #3-a): Unaccepted `.replyEnded` ("Fix and retest") in `.awaitingAcceptance` (`nativeTurnID == nil`).
        // A resumed same-conversation process sending normal chat MUST NOT rebind, accept, or settle it!
        let fixCallID = UUID()
        let fixCall = AgentWorkflowInvocation(
            id: fixCallID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: fixCallID, toAgentID: originalDev.id, sources: [], input: .init(text: "Fix and retest")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: fixCall,
                instance: originalDev,
                nodeName: "Fix and retest",
                nodeCompletion: .replyEnded,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: false,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.markAwaitingAcceptance(invocationID: fixCallID)

        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(),
            temporaryDirectory: dir.appendingPathComponent("rt-tmp"),
            isAuthorized: { _, _ in true },
            localOccupiedAgents: { [] },
            refreshCatalog: { [resumedDev] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provider: { _ in CodexPluginCore() },
            verifyReplyOverride: { event, _ in event.text },
            now: { self.now }
        )
        let chatSubmitted = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-dev-shared",
            state: .working,
            tmuxPane: "%1",
            workflow: .init(kind: .submitted, nativeTurnID: "chat-t1", transcriptPath: "/tmp/dev-chat.jsonl", text: "What is the weather?")
        )
        let chatStop = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-dev-shared",
            state: .doneWorking(summary: "It is sunny"),
            tmuxPane: "%1",
            workflow: .init(kind: .stopCandidate, nativeTurnID: "chat-t1", transcriptPath: "/tmp/dev-chat.jsonl", text: "It is sunny")
        )
        #expect(await !runtime.receivePluginEvent(chatSubmitted, peer: resumedPeer))
        #expect(await !runtime.receivePluginEvent(chatStop, peer: resumedPeer))
        let untouchedFix = try #require(try await delegatedStore.invocation(id: fixCallID))
        #expect(untouchedFix.status == .awaitingAcceptance)
        #expect(untouchedFix.nativeTurnID == nil && untouchedFix.resultText == nil)
        #expect(untouchedFix.instance.processID == 30)
        #expect(try await delegatedStore.ownedInvocation(invocationID: fixCallID, peer: resumedPeer, catalogInstances: [resumedDev]) == nil)

        // Preserved path for `.replyEnded`: Original PID 30 still accepts and settles cleanly.
        let realFixSubmit = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-dev-shared",
            state: .working,
            tmuxPane: "%1",
            workflow: .init(kind: .submitted, nativeTurnID: "fix-t1", transcriptPath: "/tmp/dev-chat.jsonl", text: "Fix and retest")
        )
        let realFixStop = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-dev-shared",
            state: .doneWorking(summary: "Fixed and retested"),
            tmuxPane: "%1",
            workflow: .init(kind: .stopCandidate, nativeTurnID: "fix-t1", transcriptPath: "/tmp/dev-chat.jsonl", text: "Fixed and retested")
        )
        #expect(await runtime.receivePluginEvent(realFixSubmit, peer: origPeer))
        #expect(await runtime.receivePluginEvent(realFixStop, peer: origPeer))
        let settledFix = try #require(try await delegatedStore.invocation(id: fixCallID))
        #expect(settledFix.status == .succeeded && settledFix.resultText == "Fixed and retested")

        // Subcase B (Sibling): Already-accepted `.replyEnded` ("Review", `allowsLoopExit: true`) MUST NOT rebind
        // to a resumed process via native events or `workflow.exitLoop`.
        let revCallID = UUID()
        let revCall = AgentWorkflowInvocation(
            id: revCallID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: revCallID, toAgentID: originalDev.id, sources: [], input: .init(text: "Review")),
            createdAt: now.addingTimeInterval(5)
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: revCall,
                instance: originalDev,
                nodeName: "Review",
                nodeCompletion: .replyEnded,
                allowsFinish: false,
                allowsLoopExit: true,
                allowsLoopReentry: false,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: revCallID,
            turnID: "rev-t1",
            transcriptPath: "/tmp/dev-chat.jsonl",
            conversationID: originalDev.conversationID,
            prompt: "Review"
        )
        let agentService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: delegatedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let resumedExitLoop = await agentService.handle(
            .init(id: "resumed-exit-loop", method: "workflow.exitLoop", params: ["invocationId": .string(revCallID.uuidString), "reason": .string("LGTM")]),
            peer: resumedPeer
        )
        #expect(!resumedExitLoop.ok && resumedExitLoop.error?.code == "workflow_denied")
        #expect(await !runtime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-dev-shared",
                state: .doneWorking(summary: "Spoofed review"),
                tmuxPane: "%1",
                workflow: .init(kind: .stopCandidate, nativeTurnID: "rev-t1", transcriptPath: "/tmp/dev-chat.jsonl", text: "Spoofed review")
            ),
            peer: resumedPeer
        ))
        let untouchedRev = try #require(try await delegatedStore.invocation(id: revCallID))
        #expect(untouchedRev.loopExitRequest == nil && untouchedRev.instance.processID == 30)

        // Subcase C (Sibling): Unaccepted `.explicit` ("Verify test cases") in `.awaitingAcceptance` (`nativeTurnID == nil`)
        // MUST NOT rebind to a resumed process either.
        let verifyCallID = UUID()
        let verifyCall = AgentWorkflowInvocation(
            id: verifyCallID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: verifyCallID, toAgentID: originalDev.id, sources: [], input: .init(text: "Verify")),
            createdAt: now.addingTimeInterval(10)
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: verifyCall,
                instance: originalDev,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.markAwaitingAcceptance(invocationID: verifyCallID)
        #expect(await !runtime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-dev-shared",
                state: .working,
                tmuxPane: "%1",
                workflow: .init(kind: .submitted, nativeTurnID: "chat-qa-t1", transcriptPath: "/tmp/dev-chat.jsonl", text: "Unrelated chat")
            ),
            peer: resumedPeer
        ))
        let untouchedVerify = try #require(try await delegatedStore.invocation(id: verifyCallID))
        #expect(untouchedVerify.status == .awaitingAcceptance && untouchedVerify.nativeTurnID == nil)
    }

    @Test
    func delegatedCommandDrainsInFlightResumedTurnSubmissionBeforeBindingDecision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-3b-drain-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let qaHostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let callID = UUID()
        let originalQA = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 30,
            processRuntimeID: "501:30:10:0",
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%3",
            conversationID: "conv-qa-drain",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedQA = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 50,
            processRuntimeID: "501:50:60:0",
            workspacePane: originalQA.workspacePane,
            paneID: "%3",
            conversationID: "conv-qa-drain",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedPeer = try #require(PluginIngressPeer.capture(peerPID: 500, userID: 501) { pid in
            switch pid {
            case 500: .init(processID: 500, parentProcessID: 50, userID: 501, startSeconds: 61, startMicroseconds: 0)
            case 50: .init(processID: 50, parentProcessID: 1, userID: 501, startSeconds: 60, startMicroseconds: 0)
            default: nil
            }
        })

        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("local.json"), hostID: qaHostID)
        _ = try await localStore.reconcile([AgentWorkflowObservation(resumedQA)])
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: qaHostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [originalQA.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        let call = AgentWorkflowInvocation(
            id: callID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: callID, toAgentID: originalQA.id, sources: [], input: .init(text: "Verify")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: call,
                instance: originalQA,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        // T1 accepted and UNSTOPPED; PID 30 then exits and PID 50 resumes same conversation and submits T2.
        _ = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "rt-t1",
            transcriptPath: "/tmp/qa-drain.jsonl",
            conversationID: originalQA.conversationID,
            prompt: "Verify"
        )

        // Suspend `receivePluginEvent` inside `inspectForFollowUp` to reproduce the exact R1 #3-b race:
        // T2 `.submitted` was ACKed by ingress, and resumed PID 50 immediately calls `workflow.returnToLoop`.
        let (enteredInspectStream, enteredInspectContinuation) = AsyncStream<Void>.makeStream()
        let (releaseInspectStream, releaseInspectContinuation) = AsyncStream<Void>.makeStream()
        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(),
            temporaryDirectory: dir.appendingPathComponent("rt-tmp"),
            isAuthorized: { _, _ in true },
            localOccupiedAgents: { [] },
            refreshCatalog: { [resumedQA] },
            inspectInput: { $0 },
            inspectForFollowUp: { instance in
                enteredInspectContinuation.yield(())
                enteredInspectContinuation.finish()
                for await _ in releaseInspectStream { break }
                return instance
            },
            submit: { _, _, _, _, _ in },
            provider: { _ in CodexPluginCore() },
            verifyReplyOverride: { event, _ in event.text },
            now: { self.now }
        )

        let t2Submitted = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-drain",
            state: .working,
            tmuxPane: "%3",
            workflow: .init(kind: .submitted, nativeTurnID: "rt-t2", transcriptPath: "/tmp/qa-drain.jsonl", text: "Resumed turn T2")
        )
        let eventTask = Task { await runtime.receivePluginEvent(t2Submitted, peer: resumedPeer) }
        for await _ in enteredInspectStream { break }

        // Wire `synchronizeDelegatedEvents` to drain the in-flight ingress event task (mirroring `IngressSocketServer.waitForPendingFrames()`).
        let agentService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: delegatedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            synchronizeDelegatedEvents: { _ = await eventTask.value },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let commandTask = Task {
            await agentService.handle(
                .init(id: "resumed-ret-t2", method: "workflow.returnToLoop", params: [
                    "invocationId": .string(callID.uuidString),
                    "reason": .string("TC1 failed on resumed T2"),
                ]),
                peer: resumedPeer
            )
        }
        // While `inspectForFollowUp` is still suspended, the command MUST NOT bind `.returnToLoop` onto stale T1!
        for _ in 0 ..< 5 { await Task.yield() }
        let midFlight = try #require(try await delegatedStore.invocation(id: callID))
        #expect(midFlight.stepTurn?.id == "rt-t1")
        #expect(midFlight.acceptanceDecision == nil && midFlight.stepTurn?.completionRequested == false)

        // Release `inspectForFollowUp`: T2 commits first, then the command binds `.returnToLoop` onto T2 (NOT T1).
        releaseInspectContinuation.yield(())
        releaseInspectContinuation.finish()
        let handledT2 = await eventTask.value
        let cmdResp = await commandTask.value
        #expect(handledT2)
        #expect(cmdResp.ok, "\(cmdResp.error?.message ?? "")")
        let afterCmd = try #require(try await delegatedStore.invocation(id: callID))
        #expect(afterCmd.instance.processID == 50)
        #expect(afterCmd.stepTurn?.id == "rt-t2" && afterCmd.stepTurn?.completionRequested == true)
        #expect(afterCmd.acceptanceDecision?.outcome == .returnToLoop)

        // T2's Stop settles cleanly on T2!
        let handledT2Stop = await runtime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-drain",
                state: .doneWorking(summary: "TC1 Fail report on T2"),
                tmuxPane: "%3",
                workflow: .init(kind: .stopCandidate, nativeTurnID: "rt-t2", transcriptPath: "/tmp/qa-drain.jsonl", text: "TC1 Fail report on T2")
            ),
            peer: resumedPeer
        )
        #expect(handledT2Stop)
        let settled = try #require(try await delegatedStore.invocation(id: callID))
        #expect(settled.status == .succeeded && settled.stepTurn?.id == "rt-t2")
        #expect(settled.acceptanceDecision?.outcome == .returnToLoop && settled.resultText == "TC1 Fail report on T2")

        // Subcase B (Preserved stale-command rejection): If a newer turn is queued DURING `inspect`,
        // the post-inspect `synchronizeDelegatedEvents()` drains it before commit so the stale T1 command is rejected!
        let call2ID = UUID()
        let call2 = AgentWorkflowInvocation(
            id: call2ID,
            nodeID: UUID(),
            round: 2,
            delivery: .init(runID: runID, round: 2, invocationID: call2ID, toAgentID: resumedQA.id, sources: [], input: .init(text: "Verify round 2")),
            createdAt: now.addingTimeInterval(20)
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: call2,
                instance: resumedQA,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: call2ID,
            turnID: "mid-t1",
            transcriptPath: "/tmp/qa-drain2.jsonl",
            conversationID: resumedQA.conversationID,
            prompt: "Verify round 2"
        )
        let queuedDuringInspect = LockIsolated<Task<Void, Error>?>(nil)
        let midService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: delegatedStore,
            inspect: { instance in
                if queuedDuringInspect.value == nil {
                    queuedDuringInspect.setValue(Task {
                        _ = try await delegatedStore.accept(
                            invocationID: call2ID,
                            turnID: "mid-t2",
                            transcriptPath: "/tmp/qa-drain2.jsonl",
                            conversationID: resumedQA.conversationID,
                            prompt: "Mid-inspect new turn T2"
                        )
                    })
                }
                return instance
            },
            synchronizeEvents: { _ in },
            synchronizeDelegatedEvents: {
                if let pending = queuedDuringInspect.value {
                    try await pending.value
                }
            },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let staleMidResp = await midService.handle(
            .init(id: "stale-mid-t1", method: "workflow.completeStep", params: ["invocationId": .string(call2ID.uuidString)]),
            peer: resumedPeer
        )
        #expect(!staleMidResp.ok && staleMidResp.error?.code == "workflow_denied")
        let afterStaleMid = try #require(try await delegatedStore.invocation(id: call2ID))
        #expect(afterStaleMid.stepTurn?.id == "mid-t2")
        #expect(afterStaleMid.acceptanceDecision == nil && afterStaleMid.stepTurn?.completionRequested == false)
    }

    // MARK: - Round 6 Regressions (R1 #3-b unconfirmed submission guard across follow-up / catalog / disk-write failures)

    @Test
    func delegatedFollowUpFailureBlocksStaleTurnDecisionUntilNewTurnIsAccepted() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-3b-fail-\(UUID())")
        let storeDir = dir.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storeDir.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let qaHostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let originalQA = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 30,
            processRuntimeID: "501:30:10:0",
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%3",
            conversationID: "conv-qa-fail",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedQA = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 50,
            processRuntimeID: "501:50:60:0",
            workspacePane: originalQA.workspacePane,
            paneID: "%3",
            conversationID: "conv-qa-fail",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedPeer = try #require(PluginIngressPeer.capture(peerPID: 500, userID: 501) { pid in
            switch pid {
            case 500: .init(processID: 500, parentProcessID: 50, userID: 501, startSeconds: 61, startMicroseconds: 0)
            case 50: .init(processID: 50, parentProcessID: 1, userID: 501, startSeconds: 60, startMicroseconds: 0)
            default: nil
            }
        })

        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("local.json"), hostID: qaHostID)
        _ = try await localStore.reconcile([AgentWorkflowObservation(resumedQA)])
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: storeDir.appendingPathComponent("delegated.json"), hostID: qaHostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [originalQA.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )

        func dispatchVerify(round: Int, instance: AgentWorkflowInstance, turnID: String, path: String) async throws -> UUID {
            let id = UUID()
            let call = AgentWorkflowInvocation(
                id: id,
                nodeID: UUID(),
                round: round,
                delivery: .init(runID: runID, round: round, invocationID: id, toAgentID: instance.id, sources: [], input: .init(text: "Verify \(round)")),
                createdAt: now.addingTimeInterval(TimeInterval(round * 10))
            )
            _ = try await delegatedStore.beginDispatch(
                .init(
                    roomID: roomID,
                    runID: runID,
                    invocation: call,
                    instance: instance,
                    nodeName: "Verify test cases",
                    nodeCompletion: .explicit,
                    allowsFinish: false,
                    allowsLoopExit: false,
                    allowsLoopReentry: true,
                    modelSelection: nil,
                    authorizationExpiresAt: now.addingTimeInterval(3_600)
                ),
                coordinatorPairID: "coord"
            )
            _ = try await delegatedStore.accept(
                invocationID: id,
                turnID: turnID,
                transcriptPath: path,
                conversationID: instance.conversationID,
                prompt: "Verify \(round)"
            )
            return id
        }

        // Subcase A (R1 #3-b): `inspectForFollowUp` throws `AgentWorkflowInspectionUnavailable` on resumed T2 `.submitted`,
        // while command-side `inspect` succeeds. Command MUST refuse binding onto stale T1 BOTH before AND after
        // Participant Host restarts (reloading the same `delegated.json`), until T2 is genuinely accepted!
        let delegatedURL = storeDir.appendingPathComponent("delegated.json")
        let call1ID = try await dispatchVerify(round: 1, instance: originalQA, turnID: "fail-t1", path: "/tmp/qa-fail-1.jsonl")
        let failFollowUpInspect = LockIsolated(true)
        let catalogMode = LockIsolated<String>("resumed")
        var resumedEmptyConversation = resumedQA
        resumedEmptyConversation.conversationID = ""
        let frozenResumedEmpty = resumedEmptyConversation
        let differentSessionSamePane = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 40,
            processRuntimeID: "501:40:50:0",
            workspacePane: originalQA.workspacePane,
            paneID: "%3",
            conversationID: "conv-qa-OTHER",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let differentSessionPeer = try #require(PluginIngressPeer.capture(peerPID: 400, userID: 501) { pid in
            switch pid {
            case 400: .init(processID: 400, parentProcessID: 40, userID: 501, startSeconds: 51, startMicroseconds: 0)
            case 40: .init(processID: 40, parentProcessID: 1, userID: 501, startSeconds: 50, startMicroseconds: 0)
            default: nil
            }
        })
        let makeRuntime: (AgentWorkflowDelegatedStore) -> AgentWorkflowDelegatedRuntime = { store in
            AgentWorkflowDelegatedRuntime(
                delegatedStore: store,
                gate: AgentWorkflowInputGate(),
                temporaryDirectory: dir.appendingPathComponent("rt-tmp"),
                isAuthorized: { _, _ in true },
                localOccupiedAgents: { [] },
                refreshCatalog: {
                    switch catalogMode.value {
                    case "throw":
                        throw AgentWorkflowError("Transient catalog refresh failure")
                    case "empty":
                        return []
                    case "emptyConversation":
                        return [frozenResumedEmpty]
                    case "differentSession":
                        return [differentSessionSamePane]
                    default:
                        return [resumedQA]
                    }
                },
                inspectInput: { $0 },
                inspectForFollowUp: { instance in
                    if failFollowUpInspect.value {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    return instance
                },
                submit: { _, _, _, _, _ in },
                provider: { _ in CodexPluginCore() },
                verifyReplyOverride: { event, _ in event.text },
                now: { self.now }
            )
        }
        let runtime = makeRuntime(delegatedStore)
        let agentService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: delegatedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )

        let t2Submitted = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-fail",
            state: .working,
            tmuxPane: "%3",
            workflow: .init(kind: .submitted, nativeTurnID: "fail-t2", transcriptPath: "/tmp/qa-fail-1.jsonl", text: "Resumed T2")
        )
        #expect(await !runtime.receivePluginEvent(t2Submitted, peer: resumedPeer))
        let blockedReturn = await agentService.handle(
            .init(id: "blocked-ret", method: "workflow.returnToLoop", params: [
                "invocationId": .string(call1ID.uuidString),
                "reason": .string("TC1 failed"),
            ]),
            peer: resumedPeer
        )
        #expect(!blockedReturn.ok && blockedReturn.error?.code == "workflow_denied")
        let blockedPass = await agentService.handle(
            .init(id: "blocked-pass", method: "workflow.completeStep", params: ["invocationId": .string(call1ID.uuidString)]),
            peer: resumedPeer
        )
        #expect(!blockedPass.ok && blockedPass.error?.code == "workflow_denied")
        let stillT1 = try #require(try await delegatedStore.invocation(id: call1ID))
        #expect(stillT1.stepTurn?.id == "fail-t1")
        #expect(stillT1.acceptanceDecision == nil && stillT1.stepTurn?.completionRequested == false)
        #expect(stillT1.unconfirmedSubmission?.nativeTurnID == "fail-t2")

        // Round 7 R1 (#3-b · #3): Simulate Participant Host restart before T2 is accepted!
        // Rebuilding Store + AgentService from the exact same `delegated.json` MUST still reject stale T1!
        let restartedDelegatedStore = AgentWorkflowDelegatedStore(fileURL: delegatedURL, hostID: qaHostID, now: { self.now })
        let restartedAgentService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: restartedDelegatedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let blockedAfterRestart = await restartedAgentService.handle(
            .init(id: "blocked-after-restart", method: "workflow.returnToLoop", params: [
                "invocationId": .string(call1ID.uuidString),
                "reason": .string("TC1 failed after restart"),
            ]),
            peer: resumedPeer
        )
        #expect(!blockedAfterRestart.ok && blockedAfterRestart.error?.code == "workflow_denied")
        let persistedAfterRestart = try #require(try await restartedDelegatedStore.invocation(id: call1ID))
        #expect(persistedAfterRestart.stepTurn?.id == "fail-t1")
        #expect(persistedAfterRestart.acceptanceDecision == nil && persistedAfterRestart.unconfirmedSubmission?.nativeTurnID == "fail-t2")

        // Once follow-up inspection recovers and T2 is genuinely accepted (even on the restarted store/runtime),
        // `unconfirmedSubmission` clears, command binds onto T2, and T2 Stop settles cleanly!
        failFollowUpInspect.setValue(false)
        let restartedRuntime = makeRuntime(restartedDelegatedStore)
        #expect(await restartedRuntime.receivePluginEvent(t2Submitted, peer: resumedPeer))
        let okReturnT2 = await restartedAgentService.handle(
            .init(id: "ok-ret-t2", method: "workflow.returnToLoop", params: [
                "invocationId": .string(call1ID.uuidString),
                "reason": .string("TC1 failed on T2"),
            ]),
            peer: resumedPeer
        )
        #expect(okReturnT2.ok, "\(okReturnT2.error?.message ?? "")")
        #expect(await restartedRuntime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-fail",
                state: .doneWorking(summary: "TC1 Fail report"),
                tmuxPane: "%3",
                workflow: .init(kind: .stopCandidate, nativeTurnID: "fail-t2", transcriptPath: "/tmp/qa-fail-1.jsonl", text: "TC1 Fail report")
            ),
            peer: resumedPeer
        ))
        let settled1 = try #require(try await restartedDelegatedStore.invocation(id: call1ID))
        #expect(settled1.status == .succeeded && settled1.stepTurn?.id == "fail-t2")
        #expect(settled1.acceptanceDecision?.outcome == .returnToLoop && settled1.unconfirmedSubmission == nil)

        // Continue Subcases B & C on the restarted store/runtime so on-disk archive stays single-writer coherent.
        let activeStore = restartedDelegatedStore
        let activeRuntime = restartedRuntime
        let activeService = restartedAgentService

        func dispatchVerifyActive(round: Int, instance: AgentWorkflowInstance, turnID: String, path: String) async throws -> UUID {
            let id = UUID()
            let call = AgentWorkflowInvocation(
                id: id,
                nodeID: UUID(),
                round: round,
                delivery: .init(runID: runID, round: round, invocationID: id, toAgentID: instance.id, sources: [], input: .init(text: "Verify \(round)")),
                createdAt: now.addingTimeInterval(TimeInterval(round * 10))
            )
            _ = try await activeStore.beginDispatch(
                .init(
                    roomID: roomID,
                    runID: runID,
                    invocation: call,
                    instance: instance,
                    nodeName: "Verify test cases",
                    nodeCompletion: .explicit,
                    allowsFinish: false,
                    allowsLoopExit: false,
                    allowsLoopReentry: true,
                    modelSelection: nil,
                    authorizationExpiresAt: now.addingTimeInterval(3_600)
                ),
                coordinatorPairID: "coord"
            )
            _ = try await activeStore.accept(
                invocationID: id,
                turnID: turnID,
                transcriptPath: path,
                conversationID: instance.conversationID,
                prompt: "Verify \(round)"
            )
            return id
        }

        // Subcase B (R1 #3-b · #1): `refreshCatalog` throwing, returning `[]`, OR returning a candidate with empty `conversationID`
        // MUST all record `unconfirmedSubmission` and block stale T1; while a proven different-session peer MUST NOT poison T2,
        // and historical T1 replay MUST NOT block already-accepted T2!
        for (idx, mode) in ["throw", "empty", "emptyConversation"].enumerated() {
            let roundNum = 2 + idx
            let t1ID = "cat-\(mode)-t1"
            let t2ID = "cat-\(mode)-t2"
            let path = "/tmp/qa-fail-cat-\(mode).jsonl"
            let callID = try await dispatchVerifyActive(round: roundNum, instance: originalQA, turnID: t1ID, path: path)
            catalogMode.setValue(mode)
            let catT2Submitted = PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-fail",
                state: .working,
                tmuxPane: "%3",
                workflow: .init(kind: .submitted, nativeTurnID: t2ID, transcriptPath: path, text: "Resumed \(mode) T2")
            )
            #expect(await !activeRuntime.receivePluginEvent(catT2Submitted, peer: resumedPeer))
            catalogMode.setValue("resumed")
            let blockedAfterCat = await activeService.handle(
                .init(id: "blocked-cat-\(mode)", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
                peer: resumedPeer
            )
            #expect(!blockedAfterCat.ok && blockedAfterCat.error?.code == "workflow_denied")
            let stillCatT1 = try #require(try await activeStore.invocation(id: callID))
            #expect(stillCatT1.stepTurn?.id == t1ID && stillCatT1.acceptanceDecision == nil)

            // Recover catalog -> accept T2 -> verify proven different-session spoof & historical T1 replay do NOT block T2!
            #expect(await activeRuntime.receivePluginEvent(catT2Submitted, peer: resumedPeer))
            if mode == "empty" {
                catalogMode.setValue("differentSession")
                #expect(await !activeRuntime.receivePluginEvent(
                    PluginEvent(
                        pluginID: "codex",
                        sessionID: "conv-qa-fail",
                        state: .working,
                        tmuxPane: "%3",
                        workflow: .init(kind: .submitted, nativeTurnID: "spoof-other-t99", transcriptPath: path, text: "Spoofed session")
                    ),
                    peer: differentSessionPeer
                ))
                catalogMode.setValue("resumed")
            }
            await activeStore.recordUnconfirmedSubmission(
                invocationID: callID,
                turn: .init(nativeTurnID: t1ID, transcriptPath: path)
            )
            let okPassCatT2 = await activeService.handle(
                .init(id: "ok-cat-\(mode)-t2", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
                peer: resumedPeer
            )
            #expect(okPassCatT2.ok, "\(okPassCatT2.error?.message ?? "")")
            #expect(await activeRuntime.receivePluginEvent(
                PluginEvent(
                    pluginID: "codex",
                    sessionID: "conv-qa-fail",
                    state: .doneWorking(summary: "All TCs Pass"),
                    tmuxPane: "%3",
                    workflow: .init(kind: .stopCandidate, nativeTurnID: t2ID, transcriptPath: path, text: "All TCs Pass")
                ),
                peer: resumedPeer
            ))
            let settledCat = try #require(try await activeStore.invocation(id: callID))
            #expect(settledCat.status == .succeeded && settledCat.stepTurn?.id == t2ID)
            #expect(settledCat.acceptanceDecision?.outcome == .passed)
        }

        // Subcase C (Sibling): Same-process `delegatedStore.accept` disk-write failure on T2 `.submitted`
        // MUST block stale T1 decision until T2 is accepted once storage recovers.
        let call3ID = try await dispatchVerifyActive(round: 6, instance: resumedQA, turnID: "disk-t1", path: "/tmp/qa-fail-3.jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: storeDir.path)
        let diskT2Submitted = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-fail",
            state: .working,
            tmuxPane: "%3",
            workflow: .init(kind: .submitted, nativeTurnID: "disk-t2", transcriptPath: "/tmp/qa-fail-3.jsonl", text: "Disk-fail T2")
        )
        _ = await activeRuntime.receivePluginEvent(diskT2Submitted, peer: resumedPeer)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storeDir.path)

        let blockedAfterDiskFail = await activeService.handle(
            .init(id: "blocked-disk", method: "workflow.completeStep", params: ["invocationId": .string(call3ID.uuidString)]),
            peer: resumedPeer
        )
        #expect(!blockedAfterDiskFail.ok && blockedAfterDiskFail.error?.code == "workflow_denied")
        let stillDiskT1 = try #require(try await activeStore.invocation(id: call3ID))
        #expect(stillDiskT1.stepTurn?.id == "disk-t1" && stillDiskT1.acceptanceDecision == nil)
        #expect(stillDiskT1.unconfirmedSubmission?.nativeTurnID == "disk-t2")

        // Round 8 R1 (#3-b · #2): Once storage recovered, the rejected command backfilled `disk-t2`
        // onto `delegated.json`, so restarting Participant Host before T2 is re-delivered MUST STILL reject T1!
        let restartedDiskStore = AgentWorkflowDelegatedStore(fileURL: delegatedURL, hostID: qaHostID, now: { self.now })
        let restartedDiskService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: restartedDiskStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let blockedAfterDiskRestart = await restartedDiskService.handle(
            .init(id: "blocked-disk-restart", method: "workflow.completeStep", params: ["invocationId": .string(call3ID.uuidString)]),
            peer: resumedPeer
        )
        #expect(!blockedAfterDiskRestart.ok && blockedAfterDiskRestart.error?.code == "workflow_denied")
        let persistedDiskT1 = try #require(try await restartedDiskStore.invocation(id: call3ID))
        #expect(persistedDiskT1.stepTurn?.id == "disk-t1" && persistedDiskT1.acceptanceDecision == nil)
        #expect(persistedDiskT1.unconfirmedSubmission?.nativeTurnID == "disk-t2")

        // Once T2 `.submitted` commits cleanly on the restarted store/runtime, T2 decision and Stop succeed!
        let restartedDiskRuntime = makeRuntime(restartedDiskStore)
        #expect(await restartedDiskRuntime.receivePluginEvent(diskT2Submitted, peer: resumedPeer))
        let okDiskT2 = await restartedDiskService.handle(
            .init(id: "ok-disk-t2", method: "workflow.completeStep", params: ["invocationId": .string(call3ID.uuidString)]),
            peer: resumedPeer
        )
        #expect(okDiskT2.ok, "\(okDiskT2.error?.message ?? "")")
        #expect(await restartedDiskRuntime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-fail",
                state: .doneWorking(summary: "Disk recovery Pass"),
                tmuxPane: "%3",
                workflow: .init(kind: .stopCandidate, nativeTurnID: "disk-t2", transcriptPath: "/tmp/qa-fail-3.jsonl", text: "Disk recovery Pass")
            ),
            peer: resumedPeer
        ))
        let settled3 = try #require(try await restartedDiskStore.invocation(id: call3ID))
        #expect(settled3.status == .succeeded && settled3.stepTurn?.id == "disk-t2")
        #expect(settled3.acceptanceDecision?.outcome == .passed)

        // Subcase C2 (Round 9 R1 #3-b · #2): After disk-write failure and recovering write permissions,
        // skipping any command and performing direct graceful shutdown (`flushPendingUnconfirmedSubmissions`)
        // MUST flush `disk-sd-t2` onto `delegated.json` so restarting still rejects stale T1!
        let call3bID = UUID()
        let call3b = AgentWorkflowInvocation(
            id: call3bID,
            nodeID: UUID(),
            round: 60,
            delivery: .init(runID: runID, round: 60, invocationID: call3bID, toAgentID: resumedQA.id, sources: [], input: .init(text: "Verify 60")),
            createdAt: now.addingTimeInterval(65)
        )
        _ = try await restartedDiskStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: call3b,
                instance: resumedQA,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await restartedDiskStore.accept(
            invocationID: call3bID,
            turnID: "disk-sd-t1",
            transcriptPath: "/tmp/qa-fail-3b.jsonl",
            conversationID: resumedQA.conversationID,
            prompt: "Verify 60"
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: storeDir.path)
        let diskShutdownT2 = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-fail",
            state: .working,
            tmuxPane: "%3",
            workflow: .init(kind: .submitted, nativeTurnID: "disk-sd-t2", transcriptPath: "/tmp/qa-fail-3b.jsonl", text: "Disk-fail shutdown T2")
        )
        _ = await restartedDiskRuntime.receivePluginEvent(diskShutdownT2, peer: resumedPeer)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storeDir.path)
        // Skip any command; flush directly on graceful shutdown then rebuild Store + AgentService.
        try await restartedDiskStore.flushPendingUnconfirmedSubmissions()
        let shutdownStore = AgentWorkflowDelegatedStore(fileURL: delegatedURL, hostID: qaHostID, now: { self.now })
        let shutdownService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: shutdownStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let blockedAfterDirectShutdown = await shutdownService.handle(
            .init(id: "blocked-direct-shutdown", method: "workflow.completeStep", params: ["invocationId": .string(call3bID.uuidString)]),
            peer: resumedPeer
        )
        #expect(!blockedAfterDirectShutdown.ok && blockedAfterDirectShutdown.error?.code == "workflow_denied")
        let shutdownInv = try #require(try await shutdownStore.invocation(id: call3bID))
        #expect(shutdownInv.stepTurn?.id == "disk-sd-t1" && shutdownInv.unconfirmedSubmission?.nativeTurnID == "disk-sd-t2")
        let shutdownRuntime = makeRuntime(shutdownStore)
        #expect(await shutdownRuntime.receivePluginEvent(diskShutdownT2, peer: resumedPeer))
        let okShutdownT2 = await shutdownService.handle(
            .init(id: "ok-shutdown-t2", method: "workflow.completeStep", params: ["invocationId": .string(call3bID.uuidString)]),
            peer: resumedPeer
        )
        #expect(okShutdownT2.ok, "\(okShutdownT2.error?.message ?? "")")
        #expect(await shutdownRuntime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-fail",
                state: .doneWorking(summary: "Shutdown recovery Pass"),
                tmuxPane: "%3",
                workflow: .init(kind: .stopCandidate, nativeTurnID: "disk-sd-t2", transcriptPath: "/tmp/qa-fail-3b.jsonl", text: "Shutdown recovery Pass")
            ),
            peer: resumedPeer
        ))
        let settled3b = try #require(try await shutdownStore.invocation(id: call3bID))
        #expect(settled3b.status == .succeeded && settled3b.stepTurn?.id == "disk-sd-t2")

        // Subcase D (Round 8 + Round 9 R1 #2 / #3-b): T2a persisted on disk -> directory read-only during T2b & T2c
        // -> permissions restored before T3 arrives (T3 triggers `rebindResumedInstance` `commit` backfill + `accept`)
        // -> replaying T2c, T2b, or T2a `.submitted` MUST NOT roll T3 back!
        let call4ID = UUID()
        let call4 = AgentWorkflowInvocation(
            id: call4ID,
            nodeID: UUID(),
            round: 7,
            delivery: .init(runID: runID, round: 7, invocationID: call4ID, toAgentID: originalQA.id, sources: [], input: .init(text: "Verify 7")),
            createdAt: now.addingTimeInterval(70)
        )
        _ = try await shutdownStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: call4,
                instance: originalQA,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await shutdownStore.accept(
            invocationID: call4ID,
            turnID: "sup-t1",
            transcriptPath: "/tmp/qa-fail-4.jsonl",
            conversationID: originalQA.conversationID,
            prompt: "Verify 7"
        )
        let supT2aSubmitted = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-fail",
            state: .working,
            tmuxPane: "%3",
            workflow: .init(kind: .submitted, nativeTurnID: "sup-t2a", transcriptPath: "/tmp/qa-fail-4.jsonl", text: "Unconfirmed T2a")
        )
        let supT2bSubmitted = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-fail",
            state: .working,
            tmuxPane: "%3",
            workflow: .init(kind: .submitted, nativeTurnID: "sup-t2b", transcriptPath: "/tmp/qa-fail-4.jsonl", text: "Unconfirmed T2b")
        )
        let supT2cSubmitted = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-fail",
            state: .working,
            tmuxPane: "%3",
            workflow: .init(kind: .submitted, nativeTurnID: "sup-t2c", transcriptPath: "/tmp/qa-fail-4.jsonl", text: "Unconfirmed T2c")
        )
        let supT3Submitted = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-fail",
            state: .working,
            tmuxPane: "%3",
            workflow: .init(kind: .submitted, nativeTurnID: "sup-t3", transcriptPath: "/tmp/qa-fail-4.jsonl", text: "Accepted T3")
        )
        failFollowUpInspect.setValue(true)
        // T2a persists to disk while directory is writable.
        #expect(await !shutdownRuntime.receivePluginEvent(supT2aSubmitted, peer: resumedPeer))
        // T2b and T2c arrive while directory is read-only so `commit` fails for both!
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: storeDir.path)
        #expect(await !shutdownRuntime.receivePluginEvent(supT2bSubmitted, peer: resumedPeer))
        #expect(await !shutdownRuntime.receivePluginEvent(supT2cSubmitted, peer: resumedPeer))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storeDir.path)
        failFollowUpInspect.setValue(false)

        // T3 triggers `rebindResumedInstance` (ordinary `commit` backfill) followed by `accept(T3)`:
        // ALL of T2a, T2b, T2c MUST be archived into `observedTurnKeys`!
        #expect(await shutdownRuntime.receivePluginEvent(supT3Submitted, peer: resumedPeer))
        let afterSupT3 = try #require(try await shutdownStore.invocation(id: call4ID))
        #expect(afterSupT3.stepTurn?.id == "sup-t3" && afterSupT3.unconfirmedSubmission == nil)

        // Replaying superseded T2c, T2b, and T2a MUST keep `stepTurn == sup-t3`!
        _ = await shutdownRuntime.receivePluginEvent(supT2cSubmitted, peer: resumedPeer)
        _ = await shutdownRuntime.receivePluginEvent(supT2bSubmitted, peer: resumedPeer)
        _ = await shutdownRuntime.receivePluginEvent(supT2aSubmitted, peer: resumedPeer)
        let stillSupT3 = try #require(try await shutdownStore.invocation(id: call4ID))
        #expect(stillSupT3.stepTurn?.id == "sup-t3")

        let okSupT3 = await shutdownService.handle(
            .init(id: "ok-sup-t3", method: "workflow.completeStep", params: ["invocationId": .string(call4ID.uuidString)]),
            peer: resumedPeer
        )
        #expect(okSupT3.ok, "\(okSupT3.error?.message ?? "")")
        #expect(await shutdownRuntime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-fail",
                state: .doneWorking(summary: "T3 verified Pass"),
                tmuxPane: "%3",
                workflow: .init(kind: .stopCandidate, nativeTurnID: "sup-t3", transcriptPath: "/tmp/qa-fail-4.jsonl", text: "T3 verified Pass")
            ),
            peer: resumedPeer
        ))
        let settled4 = try #require(try await shutdownStore.invocation(id: call4ID))
        #expect(settled4.status == .succeeded && settled4.stepTurn?.id == "sup-t3")
        #expect(settled4.acceptanceDecision?.outcome == .passed)
    }

    // MARK: - Round 11 Regressions (R1 #2 / #3-b same-Run retry superseding & single-recipient unconfirmed routing)

    @Test
    func sameRunRetrySupersedesUncertainInvocationAndRoutesUnconfirmedTurnOnlyToRetry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-retry-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let qaHostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let qa = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 30,
            processRuntimeID: "501:30:10:0",
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%3",
            conversationID: "conv-qa-retry",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedQA = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 50,
            processRuntimeID: "501:50:60:0",
            workspacePane: qa.workspacePane,
            paneID: "%3",
            conversationID: "conv-qa-retry",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedPeer = try #require(PluginIngressPeer.capture(peerPID: 500, userID: 501) { pid in
            switch pid {
            case 500: .init(processID: 500, parentProcessID: 50, userID: 501, startSeconds: 61, startMicroseconds: 0)
            case 50: .init(processID: 50, parentProcessID: 1, userID: 501, startSeconds: 60, startMicroseconds: 0)
            default: nil
            }
        })

        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("local.json"), hostID: qaHostID)
        _ = try await localStore.reconcile([AgentWorkflowObservation(resumedQA)])
        let delegatedURL = dir.appendingPathComponent("delegated.json")
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: delegatedURL, hostID: qaHostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [qa.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )

        // 1. Part 1: Normal `beginDispatch` retry path.
        //    Call A accepts T1, interrupts to `.uncertain`, records an unconfirmed T1b;
        //    then retry Call B is dispatched via `beginDispatch` in the same Run.
        let callAID = UUID()
        let callA = AgentWorkflowInvocation(
            id: callAID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: callAID, toAgentID: qa.id, sources: [], input: .init(text: "Verify A")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: callA,
                instance: qa,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: callAID,
            turnID: "retry-t1",
            transcriptPath: "/tmp/qa-retry.jsonl",
            conversationID: qa.conversationID,
            prompt: "Verify A"
        )
        _ = try await delegatedStore.recordInterrupted(
            invocationID: callAID,
            turnID: "retry-t1",
            transcriptPath: "/tmp/qa-retry.jsonl",
            reason: "Interrupted A"
        )
        await delegatedStore.recordUnconfirmedSubmission(
            invocationID: callAID,
            turn: .init(nativeTurnID: "retry-t1b", transcriptPath: "/tmp/qa-retry.jsonl")
        )

        let callBID = UUID()
        let callB = AgentWorkflowInvocation(
            id: callBID,
            nodeID: callA.nodeID,
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: callBID, toAgentID: qa.id, sources: [], input: .init(text: "Verify B")),
            createdAt: now.addingTimeInterval(10)
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: callB,
                instance: qa,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )

        // Call A MUST be retired (`.failed`, `unconfirmedSubmission == nil`), while preserving `retry-t1` and `retry-t1b`
        // in `observedTurnKeys` so historical replay cannot claim Call B!
        let retiredA = try #require(try await delegatedStore.invocation(id: callAID))
        #expect(retiredA.status == .failed && retiredA.unconfirmedSubmission == nil)
        #expect(retiredA.observedTurnKeys?.contains("retry-t1\u{0}/tmp/qa-retry.jsonl") == true)
        #expect(retiredA.observedTurnKeys?.contains("retry-t1b\u{0}/tmp/qa-retry.jsonl") == true)

        _ = try await delegatedStore.markAwaitingAcceptance(invocationID: callBID)
        let replayT1b = try await delegatedStore.accept(
            invocationID: callBID,
            turnID: "retry-t1b",
            transcriptPath: "/tmp/qa-retry.jsonl",
            conversationID: qa.conversationID,
            prompt: "Stale T1b"
        )
        #expect(replayT1b.status == .awaitingAcceptance && replayT1b.nativeTurnID == nil)

        // Call B accepts T2; then resumed PID 50 emits T3 unconfirmed -> MUST bind ONLY onto Call B (not Call A)!
        _ = try await delegatedStore.accept(
            invocationID: callBID,
            turnID: "retry-t2",
            transcriptPath: "/tmp/qa-retry.jsonl",
            conversationID: qa.conversationID,
            prompt: "Verify B"
        )
        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(),
            temporaryDirectory: dir.appendingPathComponent("rt-tmp"),
            isAuthorized: { _, _ in true },
            localOccupiedAgents: { [] },
            refreshCatalog: { [resumedQA] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provider: { _ in CodexPluginCore() },
            verifyReplyOverride: { event, _ in event.text },
            now: { self.now }
        )
        let agentService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: delegatedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let t3Submitted = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-retry",
            state: .working,
            tmuxPane: "%3",
            workflow: .init(kind: .submitted, nativeTurnID: "retry-t3", transcriptPath: "/tmp/qa-retry.jsonl", text: "Retry follow-up T3")
        )
        await runtime.receiveUnconfirmedSubmission(t3Submitted, peer: resumedPeer)
        let bAfterUnconfirmed = try #require(try await delegatedStore.invocation(id: callBID))
        #expect(bAfterUnconfirmed.unconfirmedSubmission?.nativeTurnID == "retry-t3")
        let aAfterUnconfirmed = try #require(try await delegatedStore.invocation(id: callAID))
        #expect(aAfterUnconfirmed.unconfirmedSubmission == nil)

        let deniedT2 = await agentService.handle(
            .init(id: "deny-retry-t2", method: "workflow.completeStep", params: ["invocationId": .string(callBID.uuidString)]),
            peer: resumedPeer
        )
        #expect(!deniedT2.ok && deniedT2.error?.code == "workflow_denied")

        // T3 is then genuinely accepted on B, decided, and settled `.succeeded`!
        #expect(await runtime.receivePluginEvent(t3Submitted, peer: resumedPeer))
        let okT3 = await agentService.handle(
            .init(id: "ok-retry-t3", method: "workflow.completeStep", params: ["invocationId": .string(callBID.uuidString)]),
            peer: resumedPeer
        )
        #expect(okT3.ok, "\(okT3.error?.message ?? "")")
        #expect(await runtime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-retry",
                state: .doneWorking(summary: "Retry T3 Pass"),
                tmuxPane: "%3",
                workflow: .init(kind: .stopCandidate, nativeTurnID: "retry-t3", transcriptPath: "/tmp/qa-retry.jsonl", text: "Retry T3 Pass")
            ),
            peer: resumedPeer
        ))
        let settledB = try #require(try await delegatedStore.invocation(id: callBID))
        #expect(settledB.status == .succeeded && settledB.stepTurn?.id == "retry-t3")

        // 2. Part 2: Legacy dual-live archive defense (both UUID orderings `A < B` and `A > B`):
        //    Even if an existing on-disk archive has both A (`.uncertain`) and B (`.running`) live simultaneously
        //    for the same QA session, deterministic single-recipient selection MUST always route unconfirmed T3
        //    exclusively to B (never A), reject stale T2, and allow T3 to accept and settle cleanly!
        for reverseUUIDOrder in [false, true] {
            let pair = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
            let legacyAID = reverseUUIDOrder ? pair[1] : pair[0]
            let legacyBID = reverseUUIDOrder ? pair[0] : pair[1]
            let legacyRunID = UUID()
            let legacyURL = dir.appendingPathComponent("legacy-\(reverseUUIDOrder).json")
            let legacyPath = "/tmp/qa-legacy-\(reverseUUIDOrder).jsonl"
            let legacyA = DelegatedWorkflowInvocation(
                runID: legacyRunID,
                invocationID: legacyAID,
                coordinatorPairID: "coord-leg",
                roomID: roomID,
                instance: qa,
                delivery: .init(runID: legacyRunID, round: 1, invocationID: legacyAID, toAgentID: qa.id, sources: [], input: .init(text: "Legacy A")),
                nodeID: UUID(),
                round: 1,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                stagedAttachments: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                status: .uncertain,
                nativeTurnID: "leg-t1",
                transcriptPath: legacyPath,
                stepTurn: .init(id: "leg-t1", transcriptPath: legacyPath, prompt: "Legacy A"),
                observedTurnKeys: ["leg-t1\u{0}\(legacyPath)"],
                finishRequest: nil,
                loopExitRequest: nil,
                acceptanceDecision: nil,
                hasAskedQuestion: false,
                resultText: nil,
                resultCompletedAt: nil,
                issue: "Interrupted A",
                inputNotWritten: false,
                retryDeferred: false,
                createdAt: now,
                updatedAt: now
            )
            let legacyB = DelegatedWorkflowInvocation(
                runID: legacyRunID,
                invocationID: legacyBID,
                coordinatorPairID: "coord-leg",
                roomID: roomID,
                instance: qa,
                delivery: .init(runID: legacyRunID, round: 1, invocationID: legacyBID, toAgentID: qa.id, sources: [], input: .init(text: "Legacy B")),
                nodeID: legacyA.nodeID,
                round: 1,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                stagedAttachments: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                status: .running,
                nativeTurnID: "leg-t2",
                transcriptPath: legacyPath,
                stepTurn: .init(id: "leg-t2", transcriptPath: legacyPath, prompt: "Legacy B"),
                observedTurnKeys: ["leg-t2\u{0}\(legacyPath)"],
                finishRequest: nil,
                loopExitRequest: nil,
                acceptanceDecision: nil,
                hasAskedQuestion: false,
                resultText: nil,
                resultCompletedAt: nil,
                issue: nil,
                inputNotWritten: false,
                retryDeferred: false,
                createdAt: now,
                updatedAt: now
            )
            let legacyArchive = DelegatedWorkflowArchive(
                hostID: qaHostID,
                reservations: [legacyRunID: .init(runID: legacyRunID, coordinatorPairID: "coord-leg", roomID: roomID, agentIDs: [qa.agentID], authorizationExpiresAt: now.addingTimeInterval(3_600), createdAt: now)],
                invocations: [legacyAID: legacyA, legacyBID: legacyB]
            )
            try JSONEncoder().encode(legacyArchive).write(to: legacyURL, options: .atomic)

            let legacyStore = AgentWorkflowDelegatedStore(fileURL: legacyURL, hostID: qaHostID, now: { self.now })
            let legacyRuntime = AgentWorkflowDelegatedRuntime(
                delegatedStore: legacyStore,
                gate: AgentWorkflowInputGate(),
                temporaryDirectory: dir.appendingPathComponent("rt-leg-\(reverseUUIDOrder)"),
                isAuthorized: { _, _ in true },
                localOccupiedAgents: { [] },
                refreshCatalog: { [resumedQA] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                provider: { _ in CodexPluginCore() },
                verifyReplyOverride: { event, _ in event.text },
                now: { self.now }
            )
            let legacyService = AgentWorkflowAgentService(
                store: localStore,
                delegatedStore: legacyStore,
                inspect: { $0 },
                synchronizeEvents: { _ in },
                provider: { _ in CodexPluginCore() },
                now: { self.now }
            )
            let legT3Submitted = PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-retry",
                state: .working,
                tmuxPane: "%3",
                workflow: .init(kind: .submitted, nativeTurnID: "leg-t3", transcriptPath: legacyPath, text: "Legacy T3")
            )
            await legacyRuntime.receiveUnconfirmedSubmission(legT3Submitted, peer: resumedPeer)
            let loadedA = try #require(try await legacyStore.invocation(id: legacyAID))
            let loadedB = try #require(try await legacyStore.invocation(id: legacyBID))
            #expect(loadedA.unconfirmedSubmission == nil)
            #expect(loadedB.unconfirmedSubmission?.nativeTurnID == "leg-t3")

            let legDeniedT2 = await legacyService.handle(
                .init(id: "leg-deny-t2", method: "workflow.completeStep", params: ["invocationId": .string(legacyBID.uuidString)]),
                peer: resumedPeer
            )
            #expect(!legDeniedT2.ok && legDeniedT2.error?.code == "workflow_denied")

            #expect(await legacyRuntime.receivePluginEvent(legT3Submitted, peer: resumedPeer))
            let legOkT3 = await legacyService.handle(
                .init(id: "leg-ok-t3", method: "workflow.completeStep", params: ["invocationId": .string(legacyBID.uuidString)]),
                peer: resumedPeer
            )
            #expect(legOkT3.ok, "\(legOkT3.error?.message ?? "")")
            #expect(await legacyRuntime.receivePluginEvent(
                PluginEvent(
                    pluginID: "codex",
                    sessionID: "conv-qa-retry",
                    state: .doneWorking(summary: "Legacy T3 Pass"),
                    tmuxPane: "%3",
                    workflow: .init(kind: .stopCandidate, nativeTurnID: "leg-t3", transcriptPath: legacyPath, text: "Legacy T3 Pass")
                ),
                peer: resumedPeer
            ))
            let settledLegB = try #require(try await legacyStore.invocation(id: legacyBID))
            #expect(settledLegB.status == .succeeded && settledLegB.stepTurn?.id == "leg-t3")
        }
    }
}

private actor StubNativeBackgroundProvider: AgentNativeReplyVerifying {
    private let base = CodexPluginCore()
    private let statusBox: LockIsolated<AgentNativeBackgroundReplyStatus>

    init(statusBox: LockIsolated<AgentNativeBackgroundReplyStatus>) {
        self.statusBox = statusBox
    }

    nonisolated var workflowCapabilities: AgentWorkflowCapabilities { base.workflowCapabilities }
    nonisolated var workflowComposer: AgentWorkflowComposer { base.workflowComposer }
    nonisolated var workflowCLIVersionSupport: String? { base.workflowCLIVersionSupport }
    nonisolated func supportsWorkflowCLI(_ version: String) -> Bool { base.supportsWorkflowCLI(version) }

    nonisolated func workflowTranscript(
        conversationID: String,
        nativeTurnID: String,
        prompt: String,
        candidate: String
    ) -> any AgentWorkflowTranscriptParser {
        base.workflowTranscript(conversationID: conversationID, nativeTurnID: nativeTurnID, prompt: prompt, candidate: candidate)
    }

    func recoverNativeReply(conversationID _: String, nativeTurnID _: String, transcriptPath _: String) async throws -> AgentWorkflowTranscriptOutcome? {
        nil
    }

    func backgroundReplyStatus(
        conversationID _: String,
        nativeTurnID _: String,
        transcriptPath _: String,
        savedReplyText _: String
    ) async throws -> AgentNativeBackgroundReplyStatus {
        statusBox.value
    }

    func verifyLiveTurnIntact(conversationID _: String, nativeTurnID _: String, transcriptPath _: String, allowIdle _: Bool) async throws -> Bool? {
        nil
    }

    nonisolated func isLiveTurnIntactSync(conversationID _: String, nativeTurnID _: String, transcriptPath _: String, allowIdle _: Bool) -> Bool {
        true
    }
}
