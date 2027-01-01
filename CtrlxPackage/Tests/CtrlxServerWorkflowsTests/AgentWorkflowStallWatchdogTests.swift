import CodexPluginCore
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentWorkflowStallWatchdogTests {
    final private class MutableClock: @unchecked Sendable {
        var current: Date

        init(_ start: Date) {
            self.current = start
        }

        func advance(minutes: Double) {
            current = current.addingTimeInterval(minutes * 60)
        }

        func advance(seconds: TimeInterval) {
            current = current.addingTimeInterval(seconds)
        }
    }

    final private class Box<T>: @unchecked Sendable {
        var value: T

        init(_ value: T) {
            self.value = value
        }
    }

    private func makeFixture(
        completion: AgentWorkflowNode.Completion = .explicit,
        readiness: AgentWorkflowReadiness = .busy,
        followUpReadiness: AgentWorkflowReadiness = .ready,
        followUpIssue: String? = nil,
        transcriptPath: String? = nil,
        includeSibling: Bool = false
    ) async throws -> (
        directory: URL,
        store: AgentWorkflowStore,
        hostID: UUID,
        run: AgentWorkflowRun,
        invocation: AgentWorkflowInvocation,
        developer: AgentWorkflowInstance,
        reviewer: AgentWorkflowInstance?,
        clock: MutableClock,
        transcriptURL: URL
    ) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-stall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ledger = directory.appendingPathComponent("ledger.json")
        let transcriptURL = transcriptPath.map { URL(fileURLWithPath: $0) } ?? directory.appendingPathComponent("transcript.jsonl")
        if !FileManager.default.fileExists(atPath: transcriptURL.path) {
            try Data("{\"turn\":\"t1\"}\n".utf8).write(to: transcriptURL)
        }
        let hostID = UUID()
        let start = Date()
        let clock = MutableClock(start)
        let store = AgentWorkflowStore(fileURL: ledger, hostID: hostID, notificationHostName: "Office Mac")

        let devObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 101,
            processRuntimeID: "runtime-dev",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%10",
            conversationID: "conv-dev",
            displayName: "Developer",
            workingDirectory: "/work",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        var observations = [devObs]
        if includeSibling {
            observations.append(AgentWorkflowObservation(
                pluginID: "codex",
                processID: 102,
                processRuntimeID: "runtime-rev",
                workspacePane: .init(serverID: "srv", sessionID: devObs.workspacePane.sessionID, windowID: UUID(), paneID: UUID()),
                paneID: "%11",
                conversationID: "conv-rev",
                displayName: "Reviewer",
                workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            ))
        }
        let reconciled = try await store.reconcile(observations)
        let dev = reconciled[0]
        let rev = includeSibling ? reconciled[1] : nil

        let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: dev.id, completion: completion)
        var nodes = [devNode]
        var edges: [AgentWorkflowEdge] = []
        if let rev {
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: rev.id, completion: .replyEnded)
            nodes.append(revNode)
            edges.append(.init(source: devNode.id, target: revNode.id))
        }
        var definition = AgentWorkflowDefinition(
            name: "ctrlx workflow dev",
            hostID: hostID,
            nodes: nodes,
            edges: edges,
            entryNodeID: devNode.id
        )
        definition.initialInput = .init(text: "Ship feature")
        let savedDef = try await store.saveDefinition(definition, expectedRevision: nil)
        let started = try await store.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: UUID(),
            now: start,
            authorizationExpiresAt: start.addingTimeInterval(24 * 3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let initialTurnID = UUID().uuidString
        let running = try await store.update(runID: started.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: devNode.id, now: start)
            try execution.beginWriting(invocationID: prepared.id, instance: dev, now: start)
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(
                invocationID: prepared.id,
                instance: dev,
                nativeTurnID: initialTurnID,
                transcriptPath: transcriptURL.path
            )
        }
        // Update catalog readiness to the requested running state (e.g. `.busy` while working).
        var updatedObs = observations
        updatedObs[0] = AgentWorkflowObservation(
            pluginID: dev.pluginID,
            processID: dev.processID,
            processRuntimeID: dev.processRuntimeID,
            workspacePane: dev.workspacePane,
            paneID: dev.paneID,
            conversationID: dev.conversationID,
            displayName: dev.displayName,
            workingDirectory: dev.workingDirectory,
            capabilities: dev.capabilities,
            readiness: readiness,
            inputIssue: followUpReadiness == .ready ? nil : followUpIssue
        )
        _ = try await store.reconcile(updatedObs)
        let freshRun = try #require(try await store.snapshot().runs.first { $0.id == running.id })
        let call = try #require(freshRun.invocations.first)
        return (directory, store, hostID, freshRun, call, dev, rev, clock, transcriptURL)
    }

    @Test(arguments: [AgentWorkflowNode.Completion.explicit, .replyEnded])
    func backgroundWaitTriggersCheckInAt5MinutesAndCompletesBothStepModes(completion: AgentWorkflowNode.Completion) async throws {
        let fixture = try await makeFixture(completion: completion, readiness: .busy, followUpReadiness: .ready)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = fixture.store
        let clock = fixture.clock
        let call = fixture.invocation
        let dev = fixture.developer

        // Simulate the exact screenshot scenario: Agent emitted a stopCandidate with hasPendingWork == true
        // (waiting on a background task) while keeping the prompt open.
        let bgEvent = try PluginWorkflowEvent(
            kind: .stopCandidate,
            nativeTurnID: #require(call.nativeTurnID),
            transcriptPath: fixture.transcriptURL.path,
            text: "Running unit tests in background...",
            hasPendingWork: true
        )
        _ = try await store.recordCompletionEvidence(.init(
            runID: fixture.run.id,
            invocation: call,
            instance: dev,
            candidate: bgEvent,
            hookStartedAt: clock.current
        ))

        let submittedTexts = Box<[String]>([])
        let gate = await MainActor.run { AgentWorkflowInputGate() }
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: fixture.directory,
                inspect: { instance in
                    var busy = instance
                    busy.readiness = .busy
                    return busy
                },
                inspectForFollowUp: { instance in
                    var ready = instance
                    ready.readiness = .ready
                    return ready
                },
                submit: { _, file, _, launch, _ in
                    let text = try String(contentsOf: file, encoding: .utf8)
                    try launch { submittedTexts.value.append(text) }
                },
                onFailure: { Issue.record("Unexpected transport failure: \($0)") }
            )
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                [AgentWorkflowObservation(
                    pluginID: dev.pluginID, processID: dev.processID, processRuntimeID: dev.processRuntimeID,
                    workspacePane: dev.workspacePane, paneID: dev.paneID, conversationID: dev.conversationID,
                    displayName: dev.displayName, workingDirectory: dev.workingDirectory,
                    capabilities: dev.capabilities, readiness: .busy
                )]
            },
            schedule: { _ in },
            performCheckIn: { invocation, instance, request in
                try await transport.checkInStep(invocation, instance: instance, request: request)
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 2) }
        )

        // Baseline sample recorded at t+0.
        try await service.checkActiveRuns()
        #expect(submittedTexts.value.isEmpty)

        // At t+4m59s: still below the 5-minute background-wait threshold.
        clock.advance(seconds: 299)
        try await service.checkActiveRuns()
        #expect(submittedTexts.value.isEmpty)

        // At t+5m00s: automatic check-in #1 is written through AgentWorkflowTerminalTransport + InputGate.
        clock.advance(seconds: 1)
        try await service.checkActiveRuns()
        #expect(submittedTexts.value.count == 1)
        let prompt = try #require(submittedTexts.value.first)
        #expect(prompt.contains("background work"))
        #expect(prompt.contains("5m"))
        if completion == .explicit {
            #expect(prompt.contains("complete-step --invocation \(call.id.uuidString)"))
        } else {
            #expect(prompt.contains("Do not end your reply with a bare 'still running' status"))
        }

        let afterCheckIn = try #require(try await store.snapshot().runs.first { $0.id == fixture.run.id })
        let updatedCall = try #require(afterCheckIn.invocations.first { $0.id == call.id })
        #expect(updatedCall.checkInCount == 1)
        #expect(updatedCall.checkInPending == true)
        #expect(updatedCall.lastCheckInAt == clock.current)
        #expect(updatedCall.stalledSince == nil)
        #expect(updatedCall.stepTurn != nil)

        // Agent wakes up and starts a new native turn answering the check-in.
        let followUpTurnID = UUID().uuidString
        let observed = try await store.observeStepTurn(
            runID: fixture.run.id,
            invocationID: call.id,
            instance: dev,
            turn: .init(id: followUpTurnID, transcriptPath: fixture.transcriptURL.path, prompt: prompt)
        )
        #expect(observed)
        let afterWake = try await store.snapshot()
        let wokeRun = try #require(afterWake.runs.first { $0.id == fixture.run.id })
        let wokeCall = try #require(wokeRun.invocations.first { $0.id == call.id })
        #expect(wokeCall.checkInPending == nil)
        #expect(wokeCall.resultTurnID == followUpTurnID)
        #expect(afterWake.pendingReceipts?[call.id]?.backgroundTurn == nil)

        // Agent finishes the follow-up turn.
        let stopEvent = PluginWorkflowEvent(
            kind: .stopCandidate,
            nativeTurnID: followUpTurnID,
            transcriptPath: fixture.transcriptURL.path,
            text: "Recovered stuck test run and all tests passed.",
            hasPendingWork: false
        )
        _ = try await store.recordCompletionEvidence(.init(
            runID: fixture.run.id,
            invocation: wokeCall,
            instance: dev,
            candidate: stopEvent,
            hookStartedAt: clock.current.addingTimeInterval(30)
        ))
        let afterStop = try #require(try await store.snapshot().runs.first { $0.id == fixture.run.id })
        let stoppedCall = try #require(afterStop.invocations.first { $0.id == call.id })
        if completion == .replyEnded {
            // A reply-ended step must NEVER be misclassified as awaiting explicit completion.
            #expect(stoppedCall.stepTurn?.stopped == false)
            #expect(afterStop.awaitingStepCompletionCalls.isEmpty)
            // Verify turnAwaitingStop still recognizes reply-ended steps before completion evidence existed.
            try await store.update(runID: fixture.run.id) { execution in
                let result = AgentWorkflowResult(
                    invocationID: call.id,
                    nativeTurnID: followUpTurnID,
                    text: "Recovered stuck test run and all tests passed.",
                    completedAt: clock.current.addingTimeInterval(35)
                )
                let succeeded = try execution.succeed(result, instance: dev, now: clock.current.addingTimeInterval(35))
                #expect(succeeded)
            }
        } else {
            #expect(stoppedCall.stepTurn?.stopped == true)
            #expect(afterStop.awaitingStepCompletionCalls.map(\.id) == [call.id])
            // Now Agent completes the explicit step on a fresh turn and succeeds.
            let finalTurnID = UUID().uuidString
            _ = try await store.observeStepTurn(
                runID: fixture.run.id,
                invocationID: call.id,
                instance: dev,
                turn: .init(id: finalTurnID, transcriptPath: fixture.transcriptURL.path, prompt: "Complete now")
            )
            try await store.update(runID: fixture.run.id) { execution in
                try execution.requestStepCompletion(invocationID: call.id, instance: dev, turnID: finalTurnID, now: clock.current.addingTimeInterval(40))
                let result = AgentWorkflowResult(
                    invocationID: call.id,
                    nativeTurnID: finalTurnID,
                    text: "Completed explicit step.",
                    completedAt: clock.current.addingTimeInterval(45)
                )
                let succeeded = try execution.succeed(result, instance: dev, now: clock.current.addingTimeInterval(45))
                #expect(succeeded)
            }
        }
        let finished = try #require(try await store.snapshot().runs.first { $0.id == fixture.run.id })
        #expect(finished.status == .completed)
    }

    @Test
    func multiSignalProgressResetsSilenceTimerWithoutFalseCheckIns() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let lastAgentActivity = Box<Date?>(clock.current)
        let inputGate = AgentWorkflowInputGate()
        let checkInCalls = Box(0)

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                [AgentWorkflowObservation(
                    pluginID: dev.pluginID, processID: dev.processID, processRuntimeID: dev.processRuntimeID,
                    workspacePane: dev.workspacePane, paneID: dev.paneID, conversationID: dev.conversationID,
                    displayName: dev.displayName, workingDirectory: dev.workingDirectory,
                    capabilities: dev.capabilities, readiness: .busy
                )]
            },
            schedule: { _ in },
            performCheckIn: { _, _, _ in
                checkInCalls.value += 1
                return .sent
            },
            sampleActivity: { invocation, instance, fingerprint in
                let stats = AgentWorkflowActivitySample.transcriptStats(atPath: invocation.resultTranscriptPath)
                return AgentWorkflowActivitySample(
                    transcriptByteCount: stats.byteCount,
                    transcriptModifiedAt: stats.modifiedAt,
                    lastAgentActivityAt: lastAgentActivity.value,
                    paneInputGeneration: inputGate.claim(paneID: instance.paneID).generation,
                    stateFingerprint: fingerprint
                )
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 2) }
        )

        try await service.checkActiveRuns()

        // 8m later: transcript grows -> resets silence clock.
        clock.advance(minutes: 8)
        let appended = try Data(contentsOf: fixture.transcriptURL) + Data("{\"chunk\":2}\n".utf8)
        try appended.write(to: fixture.transcriptURL)
        try await service.checkActiveRuns()
        #expect(checkInCalls.value == 0)

        // 8m later: lastAgentActivityAt advances -> resets silence clock.
        clock.advance(minutes: 8)
        lastAgentActivity.value = clock.current
        try await service.checkActiveRuns()
        #expect(checkInCalls.value == 0)

        // 8m later: user interacts with the target terminal pane -> resets silence clock.
        clock.advance(minutes: 8)
        #expect(inputGate.admitEdit(paneID: dev.paneID))
        try await service.checkActiveRuns()
        #expect(checkInCalls.value == 0)

        // Total 24m of active work without any false check-ins or stall alerts.
        let run = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id })
        #expect(!run.hasStalledStep && checkInCalls.value == 0)
    }

    @Test
    func generalSilenceEscalatesAfterMaxCheckInsAndPersistsAcrossReload() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy, includeSibling: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let rev = try #require(fixture.reviewer)
        let call = fixture.invocation
        let checkInCount = Box(0)

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                [
                    AgentWorkflowObservation(
                        pluginID: dev.pluginID, processID: dev.processID, processRuntimeID: dev.processRuntimeID,
                        workspacePane: dev.workspacePane, paneID: dev.paneID, conversationID: dev.conversationID,
                        displayName: dev.displayName, workingDirectory: dev.workingDirectory,
                        capabilities: dev.capabilities, readiness: .busy
                    ),
                    AgentWorkflowObservation(
                        pluginID: rev.pluginID, processID: rev.processID, processRuntimeID: rev.processRuntimeID,
                        workspacePane: rev.workspacePane, paneID: rev.paneID, conversationID: rev.conversationID,
                        displayName: rev.displayName, workingDirectory: rev.workingDirectory,
                        capabilities: rev.capabilities, readiness: .ready
                    ),
                ]
            },
            schedule: { _ in },
            performCheckIn: { invocation, instance, request in
                checkInCount.value += 1
                switch try await fixture.store.authorizeCheckIn(
                    invocation, instance: instance, prompt: "check-in",
                    isAutomatic: request.isAutomatic, maxAutomaticCheckIns: request.maxAutomaticCheckIns,
                    expectedTurn: request.expectedTurn, now: request.now
                ) {
                case let .authorized(auth):
                    try await fixture.store.finishCheckIn(invocation, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 2) }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 9)
        try await service.checkActiveRuns()
        #expect(checkInCount.value == 0)

        // 10m general silence -> check-in #1.
        clock.advance(minutes: 1)
        try await service.checkActiveRuns()
        #expect(checkInCount.value == 1)

        // Agent responds to check-in #1 (exact matching check-in prompt -> does not reset backoff).
        clock.advance(minutes: 1)
        _ = try await fixture.store.observeStepTurn(
            runID: fixture.run.id,
            invocationID: call.id,
            instance: dev,
            turn: .init(id: UUID().uuidString, transcriptPath: fixture.transcriptURL.path, prompt: "check-in")
        )
        try await service.checkActiveRuns()

        // 10m is not enough for check-in #2 (2x backoff = 20m); another 10m triggers check-in #2.
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(checkInCount.value == 1)
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(checkInCount.value == 2)

        // Agent responds to check-in #2, then goes silent again for 10m (base alert window) -> escalates to stalled (no #3).
        clock.advance(minutes: 1)
        _ = try await fixture.store.observeStepTurn(
            runID: fixture.run.id,
            invocationID: call.id,
            instance: dev,
            turn: .init(id: UUID().uuidString, transcriptPath: fixture.transcriptURL.path, prompt: "check-in")
        )
        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(checkInCount.value == 2)

        let archive = try await fixture.store.snapshot()
        let stalledRun = try #require(archive.runs.first { $0.id == fixture.run.id })
        #expect(stalledRun.status == .running)
        #expect(stalledRun.hasStalledStep)
        let stalledCall = try #require(stalledRun.stalledCalls.first)
        #expect(stalledCall.checkInCount == 2)
        #expect(stalledCall.stallReason?.contains("2 automatic progress check-ins") == true)

        let notice = try #require(archive.notification(for: stalledRun.id))
        #expect(notice.stalledStep == true)
        #expect(notice.title == "Step may be stuck · ctrlx workflow dev")
        #expect(notice.agentID == dev.agentID)
        #expect(notice.paneID == dev.paneID)
        #expect(notice.eventType == "agent.question")
        let legacyContent = NotificationContent(
            title: notice.title,
            subtitle: notice.subtitle,
            body: notice.body,
            eventType: notice.eventType,
            pairId: "office",
            paneId: notice.paneID,
            agentID: notice.agentID,
            workflow: notice.target
        ).forPeer(supportsStableAgentNotifications: false)
        #expect(legacyContent.agentID == nil && legacyContent.eventType == NotificationDelivery.workflowAttentionEventType)

        // Idle sibling pane stays quiet while stalled pane is live.
        let livePanes: Set<UUID> = [dev.workspacePane.paneID, rev.workspacePane.paneID]
        #expect(archive.runLevelAttentionRunIDs(livePaneIDs: livePanes).isEmpty)

        // Reloading from disk preserves check-in count and stalled state.
        let reloaded = AgentWorkflowStore(fileURL: fixture.directory.appendingPathComponent("ledger.json"), hostID: fixture.hostID)
        let persistedRun = try #require(try await reloaded.snapshot().runs.first { $0.id == fixture.run.id })
        let persistedCall = try #require(persistedRun.invocations.first { $0.id == call.id })
        #expect(persistedCall.checkInCount == 2)
        #expect(persistedCall.stalledSince == stalledCall.stalledSince)
    }

    @Test
    func unansweredCheckInEscalatesWithoutSendingSecondCheckIn() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let checkInCount = Box(0)

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                [AgentWorkflowObservation(
                    pluginID: dev.pluginID, processID: dev.processID, processRuntimeID: dev.processRuntimeID,
                    workspacePane: dev.workspacePane, paneID: dev.paneID, conversationID: dev.conversationID,
                    displayName: dev.displayName, workingDirectory: dev.workingDirectory,
                    capabilities: dev.capabilities, readiness: .busy
                )]
            },
            schedule: { _ in },
            performCheckIn: { invocation, instance, request in
                checkInCount.value += 1
                switch try await fixture.store.authorizeCheckIn(
                    invocation, instance: instance, prompt: "check-in",
                    isAutomatic: request.isAutomatic, maxAutomaticCheckIns: request.maxAutomaticCheckIns,
                    expectedTurn: request.expectedTurn, now: request.now
                ) {
                case let .authorized(auth):
                    try await fixture.store.finishCheckIn(invocation, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 2) }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(checkInCount.value == 1)

        // Agent never responds (checkInPending remains true). Another 10m passes -> escalate, do NOT send #2.
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(checkInCount.value == 1)
        let run = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id })
        #expect(run.hasStalledStep)
        #expect(run.stalledCalls.first?.stallReason?.contains("No response for 10m after sending a progress check-in") == true)
    }

    @Test(arguments: [AgentWorkflowReadiness.draft, .unavailable])
    func notReadyComposerEscalatesImmediatelyAndRecoveryClearsStall(blockedReadiness: AgentWorkflowReadiness) async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: blockedReadiness, includeSibling: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let rev = try #require(fixture.reviewer)

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                [
                    AgentWorkflowObservation(
                        pluginID: dev.pluginID, processID: dev.processID, processRuntimeID: dev.processRuntimeID,
                        workspacePane: dev.workspacePane, paneID: dev.paneID, conversationID: dev.conversationID,
                        displayName: dev.displayName, workingDirectory: dev.workingDirectory,
                        capabilities: dev.capabilities, readiness: blockedReadiness
                    ),
                    AgentWorkflowObservation(
                        pluginID: rev.pluginID, processID: rev.processID, processRuntimeID: rev.processRuntimeID,
                        workspacePane: rev.workspacePane, paneID: rev.paneID, conversationID: rev.conversationID,
                        displayName: rev.displayName, workingDirectory: rev.workingDirectory,
                        capabilities: rev.capabilities, readiness: .ready
                    ),
                ]
            },
            schedule: { _ in },
            performCheckIn: { _, _, _ in .notReady(blockedReadiness, "blocked") },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 2) }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()

        let stalledArchive = try await fixture.store.snapshot()
        let stalledRun = try #require(stalledArchive.runs.first { $0.id == fixture.run.id })
        #expect(stalledRun.hasStalledStep)
        if blockedReadiness == .draft {
            #expect(stalledRun.stalledCalls.first?.stallReason?.contains("unsent draft") == true)
        } else {
            #expect(stalledRun.stalledCalls.first?.stallReason?.contains("not ready") == true)
        }
        // Even when live readiness is `.unavailable` (stuck TUI), the alive pane represents itself directly.
        let livePanes: Set<UUID> = [dev.workspacePane.paneID, rev.workspacePane.paneID]
        #expect(stalledArchive.runLevelAttentionRunIDs(livePaneIDs: livePanes).isEmpty)

        // Closing the stalled pane (R2 parity) falls back to run-level workflow attention on the sibling pane.
        #expect(stalledArchive.runLevelAttentionRunIDs(livePaneIDs: [rev.workspacePane.paneID]) == [stalledRun.id])

        // Progress resumes (transcript grows) -> stall clears automatically and notification prunes.
        clock.advance(minutes: 1)
        let appended = try Data(contentsOf: fixture.transcriptURL) + Data("{\"resumed\":true}\n".utf8)
        try appended.write(to: fixture.transcriptURL)
        try await service.checkActiveRuns()

        let recoveredArchive = try await fixture.store.snapshot()
        let recoveredRun = try #require(recoveredArchive.runs.first { $0.id == fixture.run.id })
        #expect(!recoveredRun.hasStalledStep)
        #expect(recoveredArchive.notification(for: recoveredRun.id) == nil)
    }

    @Test
    func zeroMaxCheckInsIsAlertOnlyAndDisabledWatchdogDoesNothing() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let config = Box(AgentWorkflowStallConfiguration(isEnabled: false, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 0))
        let checkIns = Box(0)

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                [AgentWorkflowObservation(
                    pluginID: dev.pluginID, processID: dev.processID, processRuntimeID: dev.processRuntimeID,
                    workspacePane: dev.workspacePane, paneID: dev.paneID, conversationID: dev.conversationID,
                    displayName: dev.displayName, workingDirectory: dev.workingDirectory,
                    capabilities: dev.capabilities, readiness: .busy
                )]
            },
            schedule: { _ in },
            performCheckIn: { _, _, _ in
                checkIns.value += 1
                return .sent
            },
            now: { clock.current },
            stallConfiguration: { config.value }
        )

        // Disabled watchdog neither injects nor stalls after 60 minutes.
        try await service.checkActiveRuns()
        clock.advance(minutes: 60)
        try await service.checkActiveRuns()
        var run = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id })
        #expect(checkIns.value == 0 && !run.hasStalledStep)

        // Enabling alert-only mode (maxAutomaticCheckIns == 0) escalates without injecting.
        config.value.isEnabled = true
        try await service.checkActiveRuns()
        run = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id })
        #expect(checkIns.value == 0 && run.hasStalledStep)
    }

    @Test
    func safetyGuardsAndUnwrittenCheckInRollbackWorkCleanly() async throws {
        let fixture = try await makeFixture(completion: .replyEnded, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation

        // Verify unwritten check-in rolls back count, pending flag, and newly initialized stepTurn.
        let gate = await MainActor.run { AgentWorkflowInputGate() }
        let failingTransport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: fixture.store,
                gate: gate,
                temporaryDirectory: fixture.directory,
                inspect: { $0 },
                inspectForFollowUp: { instance in
                    var ready = instance
                    ready.readiness = .ready
                    return ready
                },
                submit: { _, _, _, _, _ in
                    throw AgentWorkflowInputNotWritten(reason: "Terminal paste aborted before launch.")
                },
                onFailure: { Issue.record("Unexpected failure: \($0)") }
            )
        }
        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            _ = try await failingTransport.checkInStep(
                call,
                instance: dev,
                request: .init(silenceMinutes: 5, isBackgroundWait: true, isAutomatic: true, maxAutomaticCheckIns: 2, now: clock.current)
            )
        }
        let rollbackRun = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id })
        let afterRollback = try #require(rollbackRun.invocations.first { $0.id == call.id })
        #expect(afterRollback.checkInCount == nil)
        #expect(afterRollback.lastCheckInAt == nil)
        #expect(afterRollback.checkInPending == nil)
        #expect(afterRollback.stepTurn == nil)

        // Open question blocks automatic check-in and stall escalation.
        try await fixture.store.update(runID: fixture.run.id) { $0.recordQuestion(instance: dev) }
        let checkIns = Box(0)
        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                [AgentWorkflowObservation(
                    pluginID: dev.pluginID, processID: dev.processID, processRuntimeID: dev.processRuntimeID,
                    workspacePane: dev.workspacePane, paneID: dev.paneID, conversationID: dev.conversationID,
                    displayName: dev.displayName, workingDirectory: dev.workingDirectory,
                    capabilities: dev.capabilities, readiness: .busy
                )]
            },
            schedule: { _ in },
            performCheckIn: { _, _, _ in
                checkIns.value += 1
                return .sent
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 2) }
        )
        try await service.checkActiveRuns()
        clock.advance(minutes: 20)
        try await service.checkActiveRuns()
        let questionRun = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id })
        #expect(checkIns.value == 0 && !questionRun.hasStalledStep)

        // Manual check-in also rejects an invocation with an open question.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.checkInStep(runID: questionRun.id, invocationID: call.id, expectedRevision: questionRun.revision)
        }
    }

    @Test
    func manualCheckInWorksAfterLimitAndRejectsStaleRevisionOrRapidDuplicate() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation

        // Exhaust automatic check-in limit (2) and mark stalled.
        for index in 0..<2 {
            let latestCall = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first { $0.id == call.id })
            let authResult = try await fixture.store.authorizeCheckIn(
                latestCall, instance: dev, prompt: "auto-\(index)", isAutomatic: true, maxAutomaticCheckIns: 2, now: clock.current
            )
            guard case let .authorized(auth) = authResult else {
                Issue.record("Expected authorized check-in")
                return
            }
            try await fixture.store.finishCheckIn(latestCall, authorization: auth, written: true)
            _ = try await fixture.store.observeStepTurn(
                runID: fixture.run.id, invocationID: call.id, instance: dev,
                turn: .init(id: UUID().uuidString, transcriptPath: fixture.transcriptURL.path, prompt: "auto-\(index)")
            )
            clock.advance(minutes: 2)
        }
        _ = try await fixture.store.markStalled(runID: fixture.run.id, invocationID: call.id, reason: "Stalled after 2 check-ins", since: clock.current)

        let manualSent = Box(0)
        let currentScanDirectory = Box(dev.workingDirectory)
        let inspectDirectoryOverride = Box<String?>(nil)
        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                [AgentWorkflowObservation(
                    pluginID: dev.pluginID, processID: dev.processID, processRuntimeID: dev.processRuntimeID,
                    workspacePane: dev.workspacePane, paneID: dev.paneID, conversationID: dev.conversationID,
                    displayName: dev.displayName, workingDirectory: currentScanDirectory.value,
                    capabilities: dev.capabilities, readiness: .busy
                )]
            },
            schedule: { _ in },
            performCheckIn: { invocation, instance, request in
                #expect(request.isAutomatic == false && request.maxAutomaticCheckIns == nil)
                var inspected = instance
                if let override = inspectDirectoryOverride.value {
                    inspected.workingDirectory = override
                }
                switch try await fixture.store.authorizeCheckIn(
                    invocation, instance: inspected, prompt: "manual",
                    isAutomatic: request.isAutomatic, maxAutomaticCheckIns: request.maxAutomaticCheckIns,
                    expectedTurn: request.expectedTurn, now: request.now
                ) {
                case let .authorized(auth):
                    manualSent.value += 1
                    try await fixture.store.finishCheckIn(invocation, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock.current }
        )

        let stalledRun = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id })
        // Stale revision is rejected.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.checkInStep(runID: stalledRun.id, invocationID: call.id, expectedRevision: stalledRun.revision - 1)
        }

        // Valid manual check-in succeeds past automatic limit and clears stalled state.
        let updated = try await service.checkInStep(runID: stalledRun.id, invocationID: call.id, expectedRevision: stalledRun.revision)
        #expect(manualSent.value == 1)
        #expect(!updated.hasStalledStep)
        let updatedCall = try #require(updated.invocations.first { $0.id == call.id })
        #expect(updatedCall.checkInCount == 3 && updatedCall.checkInPending == true)

        // Rapid duplicate (<30s) while still pending is rejected.
        clock.advance(seconds: 10)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.checkInStep(runID: updated.id, invocationID: call.id, expectedRevision: updated.revision)
        }

        // Round 6 #1: Single-role workflow with no target directory legitimately switches A -> B;
        // once scanned & reconciled at B, manual check-in MUST succeed with matching inspect dir B.
        clock.advance(seconds: 35)
        currentScanDirectory.value = "/work/switched-directory"
        let afterSwitch = try await service.checkInStep(runID: updated.id, invocationID: call.id, expectedRevision: updated.revision)
        #expect(manualSent.value == 2)

        // Preserved path: if final `inspect` observes a new un-reconciled drift B -> C right before write,
        // `beginCheckIn` MUST reject with 0 additional writes!
        clock.advance(seconds: 35)
        inspectDirectoryOverride.value = "/work/unreconciled-inspect-drift"
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.checkInStep(runID: afterSwitch.id, invocationID: call.id, expectedRevision: afterSwitch.revision)
        }
        #expect(manualSent.value == 2)
    }

    // MARK: - R1: replyEnded exact check-in matching and loop-exit isolation

    private func appendCodexTurn(to path: String, id: String, prompt: String, includeSessionMeta: Bool = false) throws {
        var records: [[String: Any]] = []
        if includeSessionMeta {
            records.append(["type": "session_meta", "payload": ["id": "conversation"]])
        }
        records.append([
            "type": "event_msg",
            "timestamp": Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
            "payload": ["type": "task_started", "turn_id": id],
        ])
        records.append([
            "type": "response_item",
            "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": prompt]]],
        ])
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        for record in records {
            try handle.write(contentsOf: JSONSerialization.data(withJSONObject: record) + Data([10]))
        }
    }

    private func appendCodexStop(to path: String, id: String, answer: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        let record: [String: Any] = ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": id, "last_agent_message": answer]]
        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: record) + Data([10]))
    }

    @Test(arguments: ["without", "pending", "after", "legit"])
    func replyEndedCheckInRejectsUnrelatedTurnsAndLoopExitWhileAcceptingExactCheckIn(mode: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "conversation", displayName: "Reviewer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let reviewNode = AgentWorkflowNode(name: "Review", agentInstanceID: agent.id, input: .init(text: "Review diff"), initialTask: .text, completion: .replyEnded)
        let repairNode = AgentWorkflowNode(name: "Repair", content: .init(text: "Fix findings"))
        let nextNode = AgentWorkflowNode(name: "Summary", content: .init(text: "Summarize"))
        var draft = AgentWorkflowDefinition(
            name: "Loop workflow", hostID: hostID,
            nodes: [reviewNode, repairNode, nextNode],
            edges: [.init(source: reviewNode.id, target: repairNode.id), .init(source: reviewNode.id, target: nextNode.id)],
            entryNodeID: reviewNode.id, initialInput: .init(text: "Task")
        )
        draft.loop = .init(finalNodeID: repairNode.id, exitNodeID: nextNode.id)
        let def = try await store.saveDefinition(draft, expectedRevision: nil)
        let now = Date()
        let active = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: reviewNode.id, now: now)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: now)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        let monitor = AgentWorkflowCompletionMonitor(store: store, runner: runner, inspect: { $0 }, onFailure: { Issue.record("Monitor failure: \($0)") })
        defer {
            Task {
                await monitor.shutdown()
                await router.shutdown()
                await runner.shutdown()
            }
        }

        func makeEvent(_ kind: PluginWorkflowEvent.Kind, _ turn: String, _ text: String) -> PluginEvent {
            .init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: kind, nativeTurnID: turn, transcriptPath: path, text: text))
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(makeEvent(.submitted, "turn", initialText), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        let sentPrompts = Box<[String]>([])
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: AgentWorkflowInputGate(), temporaryDirectory: dir,
                inspect: { $0 }, inspectForFollowUp: { $0 },
                submit: { _, file, _, launch, _ in
                    let text = try String(contentsOf: file, encoding: .utf8)
                    try launch { sentPrompts.value.append(text) }
                },
                onFailure: { Issue.record("Transport failure: \($0)") }
            )
        }
        if mode != "without" {
            let currentCall = try #require(try await store.snapshot().runs.first?.invocations.first)
            let outcome = try await transport.checkInStep(currentCall, instance: agent, request: .init(now: now))
            #expect(outcome == .sent)
            if mode == "after" || mode == "legit" {
                let checkPrompt = try #require(sentPrompts.value.first)
                try appendCodexTurn(to: path, id: "check", prompt: checkPrompt)
                _ = try await router.receive(makeEvent(.submitted, "check", checkPrompt), peer: peer)
                try await router.requireVerifiedSubmission(call.id)
            }
        }

        if mode != "legit" {
            try appendCodexTurn(to: path, id: "unrelated", prompt: "A separate prompt")
            _ = try await router.receive(makeEvent(.submitted, "unrelated", "A separate prompt"), peer: peer)
            try await router.requireVerifiedSubmission(call.id)
        }

        // Loop exit authorization check: only the verified check-in turn ("legit") may exit the loop.
        let agentService = AgentWorkflowAgentService(
            store: store, inspect: { $0 },
            synchronizeEvents: { try await router.requireVerifiedSubmission($0) },
            provider: { _ in CodexPluginCore() }
        )
        let exitReq = JSONRPCRequest(id: "exit", method: "workflow.exitLoop", params: ["invocationId": .string(call.id.uuidString), "reason": .string("Approved")])
        let exitRes = await agentService.handle(exitReq, peer: peer)
        let afterExit = try #require(try await store.snapshot().runs.first)
        if mode == "legit" {
            #expect(exitRes.error == nil)
            #expect(afterExit.loopExitRequest?.invocationID == call.id)
        } else {
            #expect(exitRes.error?.code == "workflow_denied")
            #expect(afterExit.loopExitRequest == nil)
            let expectedTurn = mode == "after" ? "check" : "turn"
            #expect(afterExit.invocations.first?.resultTurnID == expectedTurn)
        }

        // Completion check: unrelated answer must never settle the workflow step.
        let finalTurn = mode == "legit" ? "check" : "unrelated"
        let finalAnswer = mode == "legit" ? "Approved after check-in" : "Unrelated human answer"
        try appendCodexStop(to: path, id: finalTurn, answer: finalAnswer)
        let ctx = try await router.receive(makeEvent(.stopCandidate, finalTurn, finalAnswer), peer: peer)
        if mode == "legit" {
            let verifiedCtx = try #require(ctx)
            await monitor.verify(verifiedCtx, provider: CodexPluginCore())
            for _ in 0..<80 {
                if try await store.snapshot().runs.first?.invocations.first?.status == .succeeded {
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            let finishedCall = try #require(try await store.snapshot().runs.first?.invocations.first)
            #expect(finishedCall.status == .succeeded && finishedCall.result?.text == finalAnswer)
        } else {
            #expect(ctx == nil)
            let unchangedCall = try #require(try await store.snapshot().runs.first?.invocations.first)
            #expect(unchangedCall.status == .running && unchangedCall.result == nil)
        }
    }

    // MARK: - R2: Protected approval actions alert only and reject check-in

    @Test
    func protectedApprovalActionAlertsOnlyAndRejectsCheckIn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcriptURL = dir.appendingPathComponent("t.jsonl")
        try Data("{\"turn\":\"t1\"}\n".utf8).write(to: transcriptURL)
        let hostID = UUID()
        let clock = MutableClock(Date())
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 21, processRuntimeID: "rt-21",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%21", conversationID: "conv-21", displayName: "Publisher", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let actionNode = AgentWorkflowNode(name: "Publish once", agentInstanceID: agent.id, input: .init(text: "Publish"), initialTask: .text, completion: .replyEnded)
        var draft = AgentWorkflowDefinition(name: "Release", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Release"))
        try draft.insertApproval(before: actionNode.id)
        let def = try await store.saveDefinition(draft, expectedRevision: nil)
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let running = try await store.update(runID: started.id) { execution in
            let gate = try execution.prepareInvocation(nodeID: def.entryNodeID, now: clock.current)
            try execution.decideApproval(id: gate.id, approve: true, live: agent, now: clock.current)
            let call = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: call.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: agent, nativeTurnID: "pub-turn", transcriptPath: transcriptURL.path)
        }
        let actionCall = try #require(running.invocations.last)
        let checkInCalls = Box(0)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: AgentWorkflowInputGate(), temporaryDirectory: dir,
                inspect: { $0 }, inspectForFollowUp: { $0 },
                submit: { _, _, _, launch, _ in try launch { checkInCalls.value += 1 } },
                onFailure: { _ in }
            )
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var obs = AgentWorkflowObservation(agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                try await transport.checkInStep(inv, instance: inst, request: req)
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 2) }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(checkInCalls.value == 0)

        let stalledRun = try #require(try await store.snapshot().runs.first { $0.id == running.id })
        #expect(stalledRun.hasStalledStep)
        #expect(stalledRun.stalledCalls.first?.stallReason?.contains("approved action") == true)
        let runState = AgentWorkflowRunState(stalledRun, currentInstances: [agent])
        #expect(runState.nodes.first(where: { $0.id == actionNode.id })?.requiresApproval == true)
        let paneStatus = AgentWorkflowPaneStatus(run: stalledRun, hostID: hostID, paneID: agent.workspacePane.paneID)
        #expect(paneStatus.stalled == true && paneStatus.requiresApproval == true)

        // Manual service and direct transport check-in both refuse protected actions.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.checkInStep(runID: stalledRun.id, invocationID: actionCall.id, expectedRevision: stalledRun.revision)
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await transport.checkInStep(actionCall, instance: agent, request: .init(now: clock.current))
        }
        #expect(checkInCalls.value == 0)
    }

    // MARK: - R3: Stale turn during async inspection cancels check-in cleanly

    @Test
    func staleTurnDuringCheckInInspectionCancelsWriteWithoutSpendingQuota() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let dev = fixture.developer
        let call = fixture.invocation
        let writes = Box(0)

        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: fixture.store, gate: AgentWorkflowInputGate(), temporaryDirectory: fixture.directory,
                inspect: { $0 },
                inspectForFollowUp: { instance in
                    // Agent progresses to a new native turn while async follow-up inspection runs.
                    _ = try await fixture.store.observeStepTurn(
                        runID: fixture.run.id, invocationID: call.id, instance: dev,
                        turn: .init(id: "fresh-turn", transcriptPath: fixture.transcriptURL.path, prompt: "User continued")
                    )
                    var ready = instance
                    ready.readiness = .ready
                    return ready
                },
                submit: { _, _, _, launch, _ in try launch { writes.value += 1 } },
                onFailure: { Issue.record("Unexpected failure: \($0)") }
            )
        }
        let outcome = try await transport.checkInStep(
            call, instance: dev,
            request: .init(
                silenceMinutes: 10, isBackgroundWait: false, isAutomatic: true, maxAutomaticCheckIns: 2,
                expectedTurn: .init(resultTurnID: call.resultTurnID, transcriptPath: call.resultTranscriptPath),
                now: fixture.clock.current
            )
        )
        #expect(outcome == .stale)
        #expect(writes.value == 0)
        let after = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first { $0.id == call.id })
        #expect(after.resultTurnID == "fresh-turn" && after.checkInCount == nil && after.checkInPending == nil)
    }

    // MARK: - R4 & R5: Post-auth approval revocation & complete unwritten rollback

    @Test(arguments: ["approval", "pause", "draft"])
    func postAuthRevocationRollsBackAllCheckInStateCleanly(trigger: String) async throws {
        let fixture = try await makeFixture(completion: .replyEnded, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let dev = fixture.developer
        let call = fixture.invocation
        let writes = Box(0)

        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: fixture.store, gate: AgentWorkflowInputGate(), temporaryDirectory: fixture.directory,
                inspect: { $0 },
                inspectForFollowUp: { instance in
                    var ready = instance
                    ready.readiness = .ready
                    return ready
                },
                submit: { _, _, _, launch, _ in
                    switch trigger {
                    case "approval":
                        let ctx = try #require(try await fixture.store.notificationContext(
                            agentID: dev.agentID, runtimeID: dev.processRuntimeID, conversationID: dev.conversationID
                        ))
                        let recorded = try await fixture.store.recordApprovalNotification(context: ctx, requestID: "req-1", body: "Run tests?", action: nil)
                        #expect(recorded)
                    case "pause":
                        _ = try await fixture.store.update(runID: fixture.run.id) { $0.pause(reason: "Operator pause", operatorInitiated: true) }
                    default:
                        var draftObs = AgentWorkflowObservation(dev)
                        draftObs.readiness = .draft
                        _ = try await fixture.store.reconcile([draftObs])
                    }
                    try launch { writes.value += 1 }
                },
                onFailure: { Issue.record("Unexpected failure: \($0)") }
            )
        }

        await #expect(throws: AgentWorkflowError.self) {
            _ = try await transport.checkInStep(call, instance: dev, request: .init(now: fixture.clock.current))
        }
        #expect(writes.value == 0)
        let after = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first { $0.id == call.id })
        #expect(after.checkInCount == nil)
        #expect(after.automaticCheckInCount == nil)
        #expect(after.lastCheckInAt == nil)
        #expect(after.checkInPending == nil)
        #expect(after.pendingCheckInPrompt == nil)
        #expect(after.stepTurn == nil)
    }

    @Test
    func rejectedManualRetryPreservesPriorPendingCheckInState() async throws {
        let fixture = try await makeFixture(completion: .replyEnded, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let dev = fixture.developer
        let clock = fixture.clock
        let shouldReject = Box(false)
        let writes = Box(0)

        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: fixture.store, gate: AgentWorkflowInputGate(), temporaryDirectory: fixture.directory,
                inspect: { $0 },
                inspectForFollowUp: { instance in
                    var ready = instance
                    ready.readiness = .ready
                    return ready
                },
                submit: { _, _, _, launch, _ in
                    if shouldReject.value {
                        throw AgentWorkflowInputNotWritten(reason: "Terminal input mode changed.")
                    }
                    try launch { writes.value += 1 }
                },
                onFailure: { Issue.record("Unexpected failure: \($0)") }
            )
        }

        // First automatic check-in succeeds and stays pending.
        let firstOutcome = try await transport.checkInStep(fixture.invocation, instance: dev, request: .init(isAutomatic: true, now: clock.current))
        #expect(firstOutcome == .sent && writes.value == 1)
        let afterFirst = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterFirst.checkInPending == true && afterFirst.pendingCheckInPrompt != nil && afterFirst.checkInCount == 1 && afterFirst.automaticCheckInCount == 1)

        // 31 seconds later, manual retry fails with confirmed non-write -> prior pending state must remain intact.
        clock.advance(seconds: 31)
        shouldReject.value = true
        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            _ = try await transport.checkInStep(afterFirst, instance: dev, request: .init(isAutomatic: false, now: clock.current))
        }
        let afterRejectedRetry = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterRejectedRetry.checkInPending == true)
        #expect(afterRejectedRetry.pendingCheckInPrompt == afterFirst.pendingCheckInPrompt)
        #expect(afterRejectedRetry.checkInCount == 1)
        #expect(afterRejectedRetry.automaticCheckInCount == 1)
        #expect(afterRejectedRetry.lastCheckInAt == afterFirst.lastCheckInAt)
    }

    // MARK: - R6: Persistent delivery failures escalate cleanly instead of infinite retry

    @Test(arguments: ["oversized", "transient"])
    func persistentCheckInFailuresEscalateInsteadOfLoopingForever(mode: String) async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        var mutableDev = fixture.developer
        if mode == "oversized" {
            mutableDev.capabilities = .init(maximumInputBytes: 425)
            var obs = AgentWorkflowObservation(mutableDev)
            obs.readiness = .busy
            _ = try await fixture.store.reconcile([obs])
        }
        let dev = mutableDev
        let failureMessages = Box<[String]>([])
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: fixture.store, gate: AgentWorkflowInputGate(), temporaryDirectory: fixture.directory,
                inspect: { $0 },
                inspectForFollowUp: { instance in
                    var ready = instance
                    ready.readiness = .ready
                    return ready
                },
                submit: { _, _, _, _, _ in
                    throw AgentWorkflowInputNotWritten(reason: "Terminal rejected paste.")
                },
                onFailure: { _ in }
            )
        }
        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                try await transport.checkInStep(inv, instance: inst, request: req)
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) },
            onFailure: { failureMessages.value.append($0) }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()

        if mode == "oversized" {
            // Deterministic limit error escalates immediately on attempt #1 without looping.
            #expect(failureMessages.value.count == 1)
            let archive = try await fixture.store.snapshot()
            #expect(archive.runs.first?.hasStalledStep == true)
            #expect(archive.deliverableNotifications.count == 1)
            clock.advance(seconds: 10)
            try await service.checkActiveRuns()
            #expect(failureMessages.value.count == 1)
        } else {
            // Transient write rejection backs off for 60s, retries once, then escalates cleanly.
            #expect(failureMessages.value.count == 1)
            let beforeRetry = try await fixture.store.snapshot()
            #expect(beforeRetry.runs.first?.hasStalledStep == false)
            for _ in 0..<3 {
                clock.advance(seconds: 10)
                try await service.checkActiveRuns()
            }
            #expect(failureMessages.value.count == 1)
            clock.advance(seconds: 30)
            try await service.checkActiveRuns()
            #expect(failureMessages.value.count == 2)
            let archive = try await fixture.store.snapshot()
            #expect(archive.runs.first?.hasStalledStep == true)
            #expect(archive.deliverableNotifications.count == 1)
        }
    }

    // MARK: - R7: Manual check-in does not consume automatic budget

    @Test
    func manualCheckInDoesNotConsumeAutomaticBudgetOrMislabelAlert() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation
        let autoSent = Box(0)
        let manualSent = Box(0)

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                switch try await fixture.store.authorizeCheckIn(
                    inv, instance: inst, prompt: req.isAutomatic ? "auto" : "manual",
                    isAutomatic: req.isAutomatic, maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn, now: req.now
                ) {
                case let .authorized(auth):
                    if req.isAutomatic {
                        autoSent.value += 1
                    } else {
                        manualSent.value += 1
                    }
                    try await fixture.store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) }
        )

        // Manual check-in first, Agent responds.
        let initialRun = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id })
        _ = try await service.checkInStep(runID: initialRun.id, invocationID: call.id, expectedRevision: initialRun.revision)
        #expect(manualSent.value == 1 && autoSent.value == 0)
        _ = try await fixture.store.observeStepTurn(
            runID: fixture.run.id, invocationID: call.id, instance: dev,
            turn: .init(id: UUID().uuidString, transcriptPath: fixture.transcriptURL.path, prompt: "manual")
        )

        // 10m silence -> automatic budget (1) is untouched, so automatic check-in #1 runs.
        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(autoSent.value == 1)

        // Agent responds, goes silent another 10m -> escalates accurately reporting 1 automatic check-in.
        _ = try await fixture.store.observeStepTurn(
            runID: fixture.run.id, invocationID: call.id, instance: dev,
            turn: .init(id: UUID().uuidString, transcriptPath: fixture.transcriptURL.path, prompt: "auto")
        )
        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(autoSent.value == 1)
        let finalCall = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(finalCall.checkInCount == 2 && finalCall.automaticCheckInCount == 1)
        #expect(finalCall.stallReason?.contains("after 1 automatic progress check-in.") == true)
    }

    // MARK: - R9: Parallel viewed awaiting-reply does not suppress another step's new stall alert

    @Test
    func parallelViewedAwaitingStepDoesNotSuppressNewStalledNotification() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r9-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let instances = try await store.reconcile((0..<2).map { index in
            AgentWorkflowObservation(
                pluginID: "codex", processID: Int32(30 + index), processRuntimeID: "rt-\(index)",
                workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(30 + index)", conversationID: "conv-\(index)", displayName: "Agent \(index)",
                workingDirectory: dir.path, capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
        })
        let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Task"))
        let stepA = AgentWorkflowNode(name: "Asking", agentInstanceID: instances[0].id, completion: .explicit)
        let stepB = AgentWorkflowNode(name: "Parallel", agentInstanceID: instances[1].id, completion: .explicit)
        let def = try await store.saveDefinition(.init(
            name: "Parallel run", hostID: hostID, nodes: [entry, stepA, stepB],
            edges: [.init(source: entry.id, target: stepA.id), .init(source: entry.id, target: stepB.id)],
            entryNodeID: entry.id
        ), expectedRevision: nil)
        let now = Date()
        let started = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: started.id) { execution in
            _ = try execution.prepareInvocation(nodeID: entry.id, now: now)
            for (node, agent, turn) in [(stepA, instances[0], "turnA"), (stepB, instances[1], "turnB")] {
                let inv = try execution.prepareInvocation(nodeID: node.id, now: now)
                try execution.beginWriting(invocationID: inv.id, instance: agent, now: now)
                try execution.didWrite(invocationID: inv.id)
                try execution.accept(invocationID: inv.id, instance: agent, nativeTurnID: turn, transcriptPath: dir.appendingPathComponent("\(turn).jsonl").path)
            }
        }
        let callA = try #require(run.invocations.first { $0.nodeID == stepA.id })
        let callB = try #require(run.invocations.first { $0.nodeID == stepB.id })

        // Step A stops waiting for reply (unread).
        _ = try await store.update(runID: run.id) { try $0.stopStepTurn(invocationID: callA.id, turnID: "turnA") }
        let noticeA = try #require(try await store.snapshot().notification(for: run.id))
        #expect(noticeA.awaitingStepReply == true && noticeA.invocationID == callA.id)

        // While A is unread, B stalling keeps unread A as primary notification (B still has pane stalled status).
        _ = try await store.markStalled(runID: run.id, invocationID: callB.id, reason: "B stalled", since: now)
        var snapshot = try await store.snapshot()
        #expect(snapshot.notification(for: run.id)?.id == noticeA.id)
        #expect(snapshot.runs[0].stalledCalls.map(\.id) == [callB.id])

        // Clear B, acknowledge A (viewed), then stall B again -> B MUST emit a new unread deliverable notification.
        _ = try await store.clearStalled(runID: run.id, invocationID: callB.id)
        try await store.acknowledgeNotification(runID: run.id, eventID: noticeA.id, now: now)
        _ = try await store.markStalled(runID: run.id, invocationID: callB.id, reason: "B stalled again", since: now.addingTimeInterval(60))
        snapshot = try await store.snapshot()
        let noticeB = try #require(snapshot.notification(for: run.id))
        #expect(noticeB.id != noticeA.id)
        #expect(noticeB.stalledStep == true && noticeB.invocationID == callB.id && noticeB.viewedAt == nil)
        #expect(snapshot.deliverableNotifications.map(\.invocationID) == [callB.id])
        // Step A keeps its per-pane waiting entry intact.
        let statusA = AgentWorkflowPaneStatus(run: snapshot.runs[0], hostID: hostID, paneID: instances[0].workspacePane.paneID)
        #expect(statusA.awaitingStepCompletion == true)

        // Re-committing same stall deduplicates; clearing B prunes B's alert without re-alerting viewed A.
        _ = try await store.markStalled(runID: run.id, invocationID: callB.id, reason: "B stalled again", since: now.addingTimeInterval(60))
        let dedupNotice = try await store.snapshot().notification(for: run.id)
        #expect(dedupNotice?.id == noticeB.id)
        _ = try await store.clearStalled(runID: run.id, invocationID: callB.id)
        let afterRecovery = try await store.snapshot()
        #expect(afterRecovery.notification(for: run.id) == nil && afterRecovery.deliverableNotifications.isEmpty)
        #expect(afterRecovery.runs[0].awaitingStepCompletionCalls.map(\.id) == [callA.id])
    }

    // MARK: - R11: Stop arriving before or after check-in authorization never gets overwritten

    @Test(arguments: ["before", "after"], [true, false])
    func stopCandidateBeforeOrAfterCheckInAuthCancelsWriteAndPreservesOriginalAnswer(timing: String, hasHookTimestamp: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r11-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "conversation", displayName: "Developer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let actionNode = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, input: .init(text: "Do work"), initialTask: .text, completion: .replyEnded)
        let def = try await store.saveDefinition(
            AgentWorkflowDefinition(name: "Workflow", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Task")),
            expectedRevision: nil
        )
        let clock = MutableClock(Date())
        let active = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let basePeer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let hookPeer: @Sendable (Int32) -> PluginIngressPeer = { idx in
            guard hasHookTimestamp, let writer = basePeer.processes.first else { return basePeer }
            return PluginIngressPeer.capture(peerPID: idx, userID: 501) { pid in
                if pid == idx {
                    return .init(processID: idx, parentProcessID: writer.processID, userID: 501, startSeconds: UInt64(idx), startMicroseconds: 0)
                }
                return pid == writer.processID ? writer : nil
            } ?? basePeer
        }
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        let monitor = AgentWorkflowCompletionMonitor(store: store, runner: runner, inspect: { $0 }, onFailure: { Issue.record("Monitor failure: \($0)") })
        defer {
            Task {
                await monitor.shutdown()
                await router.shutdown()
                await runner.shutdown()
            }
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: path, text: initialText)), peer: hookPeer(101))
        try await router.requireVerifiedSubmission(call.id)

        let writes = Box<[String]>([])
        let originalCtx = Box<AgentWorkflowTurnContext?>(nil)
        let errors = Box(0)
        let emitStop: @Sendable () async throws -> AgentWorkflowTurnContext? = {
            try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .stopCandidate, nativeTurnID: "turn", transcriptPath: path, text: "Original final answer", hasPendingWork: false)), peer: hookPeer(102))
        }
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: AgentWorkflowInputGate(), temporaryDirectory: dir,
                inspect: { $0 },
                inspectForFollowUp: { _ in
                    if timing == "before" {
                        originalCtx.value = try await emitStop()
                    }
                    return agent
                },
                provider: { _ in CodexPluginCore() },
                submit: { _, file, _, launch, _ in
                    let prompt = try String(contentsOf: file, encoding: .utf8)
                    if timing == "after" {
                        originalCtx.value = try await emitStop()
                        if let ctx = originalCtx.value {
                            await monitor.verify(ctx, provider: CodexPluginCore())
                        }
                    }
                    try launch { writes.value.append(prompt) }
                },
                onFailure: { _ in errors.value += 1 }
            )
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var obs = AgentWorkflowObservation(agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) },
            onFailure: { _ in errors.value += 1 }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()

        #expect(writes.value.isEmpty)
        #expect(errors.value == 0)
        if timing == "before", let ctx = originalCtx.value {
            await monitor.verify(ctx, provider: CodexPluginCore())
        }
        try appendCodexStop(to: path, id: "turn", answer: "Original final answer")
        for _ in 0..<80 {
            if try await store.snapshot().runs.first?.invocations.first?.status == .succeeded {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let finished = try #require(try await store.snapshot().runs.first?.invocations.first)
        #expect(finished.status == .succeeded)
        #expect(finished.resultTurnID == "turn")
        #expect(finished.result?.text == "Original final answer")
        #expect(finished.checkInCount == nil && finished.automaticCheckInCount == nil)
    }

    // MARK: - R3 (Round 2): Other native task in conversation skips auto check-in & transcript growth resets silence

    @Test(arguments: ["other-started", "other-during-inspect", "other-no-hook-via-provider", "same-turn-transcript-growth"])
    func otherNativeTaskSkipsAutoCheckInAndTranscriptGrowthResetsSilence(mode: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "conversation", displayName: "Developer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let actionNode = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, input: .init(text: "Do work"), initialTask: .text, completion: .replyEnded)
        let def = try await store.saveDefinition(
            AgentWorkflowDefinition(name: "Workflow", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Task")),
            expectedRevision: nil
        )
        let clock = MutableClock(Date())
        let active = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: path, text: initialText)), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        if mode == "other-started" {
            try appendCodexTurn(to: path, id: "other", prompt: "Work on a separate task")
            _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "other", transcriptPath: path, text: "Work on a separate task")), peer: peer)
            try await router.requireVerifiedSubmission(call.id)
        } else if mode == "other-no-hook-via-provider" {
            try appendCodexTurn(to: path, id: "other", prompt: "Work on a separate task")
        }

        let writes = Box(0)
        let errors = Box(0)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: AgentWorkflowInputGate(), temporaryDirectory: dir,
                inspect: { $0 },
                inspectForFollowUp: { _ in
                    if mode == "other-during-inspect" {
                        try self.appendCodexTurn(to: path, id: "other", prompt: "Work on a separate task")
                        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "other", transcriptPath: path, text: "Work on a separate task")), peer: peer)
                        try await router.requireVerifiedSubmission(call.id)
                    }
                    return agent
                },
                provider: { _ in mode == "other-no-hook-via-provider" ? CodexPluginCore() : nil },
                submit: { _, _, _, launch, _ in
                    if mode == "same-turn-transcript-growth" {
                        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                        defer { try? handle.close() }
                        try handle.seekToEnd()
                        try handle.write(contentsOf: Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"progress\"}}\n".utf8))
                    }
                    try launch { writes.value += 1 }
                },
                onFailure: { _ in errors.value += 1 }
            )
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var obs = AgentWorkflowObservation(agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) },
            onFailure: { _ in errors.value += 1 }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()

        let finalCall = try #require(try await store.snapshot().runs.first?.invocations.first)
        #expect(writes.value == 0)
        #expect(errors.value == 0)
        #expect(finalCall.automaticCheckInCount == nil && finalCall.checkInCount == nil)
        if mode == "same-turn-transcript-growth" {
            #expect(finalCall.stalledSince == nil)
        } else {
            #expect(finalCall.stalledSince != nil)
            #expect(finalCall.stallReason?.contains("Another task is active") == true)
        }
    }

    // MARK: - R5 (Round 2): New turn or Stop arriving before write refunds quota completely

    @Test(arguments: ["new", "stop"], ["before", "after"])
    func preWriteTurnOrStopRefundsQuotaSoNextSilenceStillAutoChecksIn(action: String, timing: String) async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation
        let writes = Box(0)
        let errors = Box(0)
        let triggered = Box(false)

        let triggerEvent: @Sendable () async throws -> Void = {
            guard !triggered.value else { return }
            triggered.value = true
            if action == "new" {
                _ = try await fixture.store.observeStepTurn(
                    runID: fixture.run.id, invocationID: call.id, instance: dev,
                    turn: .init(id: "new-turn", transcriptPath: fixture.transcriptURL.path, prompt: "New user turn")
                )
            } else {
                let latest = try #require(try await fixture.store.snapshot().runs.first?.invocations.first)
                let stop = try PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: #require(latest.resultTurnID), transcriptPath: fixture.transcriptURL.path, text: "Stopped", hasPendingWork: false)
                _ = try await fixture.store.recordCompletionEvidence(.init(runID: fixture.run.id, invocation: latest, instance: dev, candidate: stop, hookStartedAt: clock.current))
            }
        }

        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: fixture.store, gate: AgentWorkflowInputGate(), temporaryDirectory: fixture.directory,
                inspect: { $0 },
                inspectForFollowUp: { instance in
                    if timing == "before" {
                        try await triggerEvent()
                    }
                    var ready = instance
                    ready.readiness = .ready
                    return ready
                },
                submit: { _, _, _, launch, _ in
                    if timing == "after" {
                        try await triggerEvent()
                    }
                    try launch { writes.value += 1 }
                },
                onFailure: { _ in errors.value += 1 }
            )
        }
        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) },
            onFailure: { _ in errors.value += 1 }
        )

        // First 10m silence -> cancelled by concurrent new turn or Stop with 0 writes and 0 quota spent.
        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        let afterCancelled = try #require(try await fixture.store.snapshot().runs.first?.invocations.first)
        #expect(writes.value == 0 && errors.value == 0)
        #expect(afterCancelled.checkInCount == nil && afterCancelled.automaticCheckInCount == nil && afterCancelled.checkInPending == nil)
        if action == "stop" {
            #expect(afterCancelled.stepTurn?.stopped == true)
            _ = try await fixture.store.observeStepTurn(
                runID: fixture.run.id, invocationID: call.id, instance: dev,
                turn: .init(id: "resumed-turn", transcriptPath: fixture.transcriptURL.path, prompt: "Resume")
            )
        } else {
            #expect(afterCancelled.resultTurnID == "new-turn")
        }

        // Next 10m silence on the new turn MUST still have its full automatic quota of 1.
        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        let afterNext = try #require(try await fixture.store.snapshot().runs.first?.invocations.first)
        #expect(writes.value == 1 && errors.value == 0)
        #expect(afterNext.automaticCheckInCount == 1 && afterNext.checkInPending == true && afterNext.stalledSince == nil)
    }

    // MARK: - R12: Manual checkInStep rejects turn change during refreshInstancesCatalog()

    @Test(arguments: ["none", "before", "scan", "inspect"])
    func manualCheckInRejectsTurnChangeAcrossAllStages(stage: String) async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let dev = fixture.developer
        let call = fixture.invocation
        let writes = Box(0)

        let advanceTurn: @Sendable () async throws -> Void = {
            _ = try await fixture.store.observeStepTurn(
                runID: fixture.run.id, invocationID: call.id, instance: dev,
                turn: .init(id: "fresh-turn", transcriptPath: fixture.transcriptURL.path, prompt: "New user turn")
            )
        }

        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: fixture.store, gate: AgentWorkflowInputGate(), temporaryDirectory: fixture.directory,
                inspect: { $0 },
                inspectForFollowUp: { instance in
                    if stage == "inspect" {
                        try await advanceTurn()
                    }
                    var ready = instance
                    ready.readiness = .ready
                    return ready
                },
                submit: { _, _, _, launch, _ in try launch { writes.value += 1 } },
                onFailure: { Issue.record("Unexpected failure: \($0)") }
            )
        }
        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                if stage == "scan" {
                    try await advanceTurn()
                }
                var obs = AgentWorkflowObservation(dev)
                obs.readiness = .ready
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { fixture.clock.current }
        )

        let clickedRun = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id })
        if stage == "before" {
            try await advanceTurn()
        }

        if stage == "none" {
            _ = try await service.checkInStep(runID: clickedRun.id, invocationID: call.id, expectedRevision: clickedRun.revision)
            #expect(writes.value == 1)
        } else {
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.checkInStep(runID: clickedRun.id, invocationID: call.id, expectedRevision: clickedRun.revision)
            }
            #expect(writes.value == 0)
            let after = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
            #expect(after.resultTurnID == "fresh-turn" && after.checkInCount == nil)
        }
    }

    // MARK: - R3 (Round 3): Submission boundary verification across replacement, ID reuse, partial growth, and late no-hook switch

    @Test(arguments: ["clean", "other-appended", "replaced-same-path", "reused-turn-id", "partial-line-growth", "submit-no-hook"])
    func autoCheckInVerifiesSubmissionBoundaryAcrossReplacementReuseAndGrowth(mode: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r3-boundary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "conversation", displayName: "Developer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let actionNode = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, input: .init(text: "Do work"), initialTask: .text, completion: .replyEnded)
        let def = try await store.saveDefinition(
            AgentWorkflowDefinition(name: "Workflow", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Task")),
            expectedRevision: nil
        )
        let clock = MutableClock(Date())
        let active = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: path, text: initialText)), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        let savedStart = try await store.snapshot().pendingReceipts?[call.id]?.selectedSubmission?.nativeStart
        #expect(savedStart != nil)

        switch mode {
        case "other-appended":
            try appendCodexTurn(to: path, id: "other", prompt: "Work on a separate task")
        case "replaced-same-path":
            let meta = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["id": "conversation"]]) + Data([10])
            try meta.write(to: URL(fileURLWithPath: path), options: .atomic)
            try appendCodexTurn(to: path, id: "other", prompt: "Work on a separate task")
        case "reused-turn-id":
            try appendCodexTurn(to: path, id: "other", prompt: "Work on a separate task")
            let record: [String: Any] = [
                "type": "event_msg",
                "timestamp": Date().addingTimeInterval(30).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
                "payload": ["type": "task_started", "turn_id": "turn"],
            ]
            let msg: [String: Any] = [
                "type": "response_item",
                "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Different task reusing ID"]]],
            ]
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            try handle.seekToEnd()
            for item in [record, msg] {
                try handle.write(contentsOf: JSONSerialization.data(withJSONObject: item) + Data([10]))
            }
        case "partial-line-growth":
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"progress\"".utf8))
        default:
            break
        }

        let writes = Box(0)
        let errors = Box(0)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: AgentWorkflowInputGate(), temporaryDirectory: dir,
                inspect: { $0 },
                inspectForFollowUp: { _ in agent },
                provider: { _ in CodexPluginCore() },
                submit: { _, _, _, launch, _ in
                    if mode == "submit-no-hook" {
                        try self.appendCodexTurn(to: path, id: "other", prompt: "Late separate task")
                    }
                    try launch { writes.value += 1 }
                },
                onFailure: { _ in errors.value += 1 }
            )
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var obs = AgentWorkflowObservation(agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) },
            onFailure: { _ in errors.value += 1 }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()

        let finalCall = try #require(try await store.snapshot().runs.first?.invocations.first)
        #expect(errors.value == 0)
        switch mode {
        case "clean":
            #expect(writes.value == 1)
            #expect(finalCall.automaticCheckInCount == 1 && finalCall.stalledSince == nil)
        case "partial-line-growth":
            #expect(writes.value == 0)
            #expect(finalCall.automaticCheckInCount == nil && finalCall.checkInCount == nil)
            #expect(finalCall.stalledSince == nil)
        default:
            #expect(writes.value == 0)
            #expect(finalCall.automaticCheckInCount == nil && finalCall.checkInCount == nil)
            #expect(finalCall.stalledSince != nil)
            #expect(finalCall.stallReason?.contains("Another task is active") == true)
        }
    }

    // MARK: - R12 (Round 3): Manual Check progress enforces replyEnded conversation ownership across all timings

    @Test(arguments: ["clean", "before", "scan", "inspect", "submit-hook", "submit-no-hook", "no-hook-before", "after-auto-alert", "replaced-same-path", "reused-turn-id", "antigravity-switched-conversation"])
    func manualCheckInBlocksReplyEndedConversationTakeoverAndPreservesAlerts(mode: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r12-reply-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let isAntigravitySwitch = mode == "antigravity-switched-conversation"
        let pluginID = isAntigravitySwitch ? "antigravity" : "codex"
        let agent = try await store.reconcile([.init(
            pluginID: pluginID, processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "conversation", displayName: "Developer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let actionNode = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, input: .init(text: "Do work"), initialTask: .text, completion: .replyEnded)
        let def = try await store.saveDefinition(
            AgentWorkflowDefinition(name: "Workflow", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Task")),
            expectedRevision: nil
        )
        let clock = MutableClock(Date())
        let active = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(.init(pluginID: pluginID, sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: path, text: initialText)), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        let switched = Box(false)
        let switchTask: @Sendable () async throws -> Void = {
            guard !switched.value else { return }
            switched.value = true
            if isAntigravitySwitch {
                // Keep original valid transcript untouched; switch only conversationID in the same pane/PID/directory.
                return
            }
            if mode == "replaced-same-path" {
                let meta = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["id": "conversation"]]) + Data([10])
                try meta.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
            try self.appendCodexTurn(to: path, id: "other", prompt: "Work on a separate task")
            if mode == "reused-turn-id" {
                let record: [String: Any] = [
                    "type": "event_msg",
                    "timestamp": Date().addingTimeInterval(30).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
                    "payload": ["type": "task_started", "turn_id": "turn"],
                ]
                let msg: [String: Any] = [
                    "type": "response_item",
                    "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Different task reusing ID"]]],
                ]
                let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                defer { try? handle.close() }
                try handle.seekToEnd()
                for item in [record, msg] {
                    try handle.write(contentsOf: JSONSerialization.data(withJSONObject: item) + Data([10]))
                }
            }
            if ["before", "scan", "inspect", "submit-hook", "after-auto-alert"].contains(mode) {
                _ = try await router.receive(.init(pluginID: pluginID, sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "other", transcriptPath: path, text: "Work on a separate task")), peer: peer)
                try await router.requireVerifiedSubmission(call.id)
            }
        }

        let writes = Box(0)
        let switchedAgent: AgentWorkflowInstance = {
            var copy = agent
            copy.conversationID = "conversation-2"
            return copy
        }()
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: AgentWorkflowInputGate(), temporaryDirectory: dir,
                inspect: { $0 },
                inspectForFollowUp: { _ in
                    if mode == "inspect" {
                        try await switchTask()
                    }
                    return isAntigravitySwitch ? switchedAgent : agent
                },
                // For `antigravity-switched-conversation`, simulate Antigravity's transcript parser that
                // does not filter by `conversationID` (`nil` provider skips conversationID transcript filter),
                // verifying `beginCheckIn` itself locks to the original invocation's binding!
                provider: { _ in isAntigravitySwitch ? nil : CodexPluginCore() },
                submit: { _, _, _, launch, _ in
                    if mode == "submit-hook" || mode == "submit-no-hook" {
                        try await switchTask()
                    }
                    try launch { writes.value += 1 }
                },
                onFailure: { Issue.record("Transport failure: \($0)") }
            )
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                if mode == "scan" {
                    try await switchTask()
                }
                var obs = AgentWorkflowObservation(isAntigravitySwitch ? switchedAgent : agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) },
            onFailure: { Issue.record("Service failure: \($0)") }
        )

        if ["before", "no-hook-before", "after-auto-alert", "replaced-same-path", "reused-turn-id"].contains(mode) {
            try await switchTask()
        }
        if mode == "after-auto-alert" {
            try await service.checkActiveRuns()
            clock.advance(minutes: 10)
            try await service.checkActiveRuns()
            let alertedRun = try #require(try await store.snapshot().runs.first)
            #expect(alertedRun.hasStalledStep)
        }

        let before = try #require(try await store.snapshot().runs.first)
        if mode == "clean" {
            _ = try await service.checkInStep(runID: before.id, invocationID: call.id, expectedRevision: before.revision)
            let after = try #require(try await store.snapshot().runs.first?.invocations.first)
            #expect(writes.value == 1)
            #expect(after.checkInCount == 1 && after.automaticCheckInCount == nil)
        } else {
            var caught: AgentWorkflowError?
            do {
                _ = try await service.checkInStep(runID: before.id, invocationID: call.id, expectedRevision: before.revision)
            } catch let error as AgentWorkflowError {
                caught = error
            }
            if isAntigravitySwitch {
                #expect(caught != nil)
            } else {
                #expect(caught?.localizedDescription.contains("Another task is active") == true)
            }
            #expect(writes.value == 0)
            let after = try #require(try await store.snapshot().runs.first?.invocations.first)
            #expect(after.checkInCount == nil && after.automaticCheckInCount == nil)
            #expect((after.stalledSince != nil) == (mode == "after-auto-alert"))
        }
    }

    @Test
    func secondAutoCheckInSucceedsAfterFirstCheckInUpdatesSelectedSubmission() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r3-second-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "conversation", displayName: "Developer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let actionNode = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, input: .init(text: "Do work"), initialTask: .text, completion: .replyEnded)
        let def = try await store.saveDefinition(
            AgentWorkflowDefinition(name: "Workflow", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Task")),
            expectedRevision: nil
        )
        let clock = MutableClock(Date())
        let active = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn-1", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn-1", transcriptPath: path, text: initialText)), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        let prompts = Box<[String]>([])
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: AgentWorkflowInputGate(), temporaryDirectory: dir,
                inspect: { $0 },
                inspectForFollowUp: { _ in agent },
                provider: { _ in CodexPluginCore() },
                submit: { _, file, _, launch, _ in
                    let body = try String(contentsOf: file, encoding: .utf8)
                    try launch { prompts.value.append(body) }
                },
                onFailure: { Issue.record("Transport failure: \($0)") }
            )
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var obs = AgentWorkflowObservation(agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 2) },
            onFailure: { Issue.record("Service failure: \($0)") }
        )

        // First silence -> automatic check-in #1.
        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(prompts.value.count == 1)

        // Agent accepts check-in #1 as turn-2 -> updates resultTurnID and selectedSubmission.nativeStart.
        let checkInText = try #require(prompts.value.first)
        try appendCodexTurn(to: path, id: "turn-2", prompt: checkInText)
        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn-2", transcriptPath: path, text: checkInText)), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        let afterFirst = try #require(try await store.snapshot().runs.first?.invocations.first)
        #expect(afterFirst.resultTurnID == "turn-2" && afterFirst.checkInPending == nil)

        // Second silence on turn-2 -> 10m is inside 2x backoff (20m); at 20m automatic check-in #2 MUST succeed with updated boundary.
        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(prompts.value.count == 1)
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        let afterSecond = try #require(try await store.snapshot().runs.first?.invocations.first)
        #expect(prompts.value.count == 2)
        #expect(afterSecond.automaticCheckInCount == 2 && afterSecond.stalledSince == nil)
    }

    // MARK: - R13: Persistent incomplete transcript escalates after bounded deferral instead of resetting forever

    @Test(arguments: ["partial-replyEnded", "partial-explicit", "partial-background-wait", "partial-finishes", "growing-within-threshold", "partial-alert-only"])
    func persistentIncompleteTranscriptEscalatesAfterBoundedDeferral(mode: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r13-partial-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "conversation", displayName: "Developer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let completionMode: AgentWorkflowNode.Completion = mode == "partial-explicit" ? .explicit : .replyEnded
        let actionNode = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, input: .init(text: "Do work"), initialTask: .text, completion: completionMode)
        let def = try await store.saveDefinition(
            AgentWorkflowDefinition(name: "Workflow", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Task")),
            expectedRevision: nil
        )
        let clock = MutableClock(Date())
        let active = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(24 * 3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: path, text: initialText)), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        let isBackgroundMode = ["partial-background-wait", "partial-finishes", "growing-within-threshold", "partial-alert-only"].contains(mode)
        if isBackgroundMode {
            let currentCall = try #require(try await store.snapshot().runs.first?.invocations.first)
            let pendingStop = PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "turn", transcriptPath: path, text: "Waiting on background task", hasPendingWork: true)
            _ = try await store.recordCompletionEvidence(.init(runID: run.id, invocation: currentCall, instance: agent, candidate: pendingStop, hookStartedAt: clock.current))
        }

        if mode != "growing-within-threshold" {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"progress\"".utf8))
        }

        let writes = Box(0)
        let deliveredStalls = Box(0)
        let delivery = AgentWorkflowNotificationDelivery(store: store, destinations: { ["local"] }, send: { event, _ in
            if event.stalledStep == true {
                deliveredStalls.value += 1
            }
        })
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: AgentWorkflowInputGate(), temporaryDirectory: dir,
                inspect: { $0 },
                inspectForFollowUp: { _ in agent },
                provider: { _ in CodexPluginCore() },
                submit: { _, _, _, launch, _ in try launch { writes.value += 1 } },
                onFailure: { Issue.record("Transport failure: \($0)") }
            )
        }
        let maxCheckIns = mode == "partial-alert-only" ? 0 : 2
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var obs = AgentWorkflowObservation(agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: maxCheckIns) },
            flushNotifications: { try await delivery.flush() },
            onFailure: { Issue.record("Service failure: \($0)") }
        )

        let thresholdMinutes: Double = isBackgroundMode ? 5 : 10
        try await service.checkActiveRuns()

        if mode == "growing-within-threshold" {
            for step in 1...3 {
                clock.advance(minutes: 4)
                let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"progress\",\"step\":\(step)}}\n".utf8))
                try handle.close()
                try await service.checkActiveRuns()
            }
            let current = try #require(try await store.snapshot().runs.first?.invocations.first)
            #expect(writes.value == 0 && deliveredStalls.value == 0 && current.stalledSince == nil)
            return
        }

        // First silence threshold.
        clock.advance(minutes: thresholdMinutes)
        try await service.checkActiveRuns()
        try await delivery.flush()

        if mode == "partial-alert-only" {
            let alerted = try #require(try await store.snapshot().runs.first?.invocations.first)
            #expect(writes.value == 0 && alerted.stalledSince != nil && deliveredStalls.value == 1)
            return
        }

        // First threshold defers without spending quota or writing.
        let afterFirst = try #require(try await store.snapshot().runs.first?.invocations.first)
        #expect(writes.value == 0 && afterFirst.automaticCheckInCount == nil && afterFirst.stalledSince == nil && deliveredStalls.value == 0)

        if mode == "partial-replyEnded" {
            // Manual Check progress explains the incomplete transcript instead of claiming a newer turn.
            let beforeManual = try #require(try await store.snapshot().runs.first)
            var manualError: AgentWorkflowError?
            do {
                _ = try await service.checkInStep(runID: beforeManual.id, invocationID: call.id, expectedRevision: beforeManual.revision)
            } catch let error as AgentWorkflowError {
                manualError = error
            }
            #expect(manualError?.localizedDescription.contains("incomplete") == true)
            #expect(writes.value == 0)
        }

        if mode == "partial-finishes" {
            // Completing the partial line resets deferral and restores normal check-in + escalation.
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("}}\n".utf8))
            try handle.close()
            clock.advance(seconds: 10)
            try await service.checkActiveRuns()
            clock.advance(minutes: thresholdMinutes)
            try await service.checkActiveRuns()
            let afterCheckIn = try #require(try await store.snapshot().runs.first?.invocations.first)
            #expect(writes.value == 1 && afterCheckIn.automaticCheckInCount == 1 && afterCheckIn.stalledSince == nil)
            clock.advance(minutes: thresholdMinutes)
            try await service.checkActiveRuns()
            try await delivery.flush()
            let afterNoReply = try #require(try await store.snapshot().runs.first?.invocations.first)
            #expect(writes.value == 1 && afterNoReply.stalledSince != nil && deliveredStalls.value == 1)
            return
        }

        // Second threshold with the exact same unchanged partial transcript MUST escalate (0 writes, 0 quota spent).
        clock.advance(minutes: thresholdMinutes)
        try await service.checkActiveRuns()
        try await delivery.flush()
        let afterSecond = try #require(try await store.snapshot().runs.first?.invocations.first)
        #expect(writes.value == 0 && afterSecond.automaticCheckInCount == nil && afterSecond.checkInCount == nil)
        #expect(afterSecond.stalledSince != nil)
        #expect(afterSecond.stallReason?.contains("incomplete") == true)
        #expect(deliveredStalls.value == 1)
    }

    // MARK: - R14: Accepted continuation never emits stale stall alert or notification

    @Test(arguments: ["explicit-submit", "explicit-slow-inspect", "replyEnded-submit", "explicit-normal-notReady"])
    func acceptedContinuationNeverEmitsStaleStallAlert(mode: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r14-alerts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "conversation", displayName: "Developer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let completionMode: AgentWorkflowNode.Completion = mode.hasPrefix("explicit") ? .explicit : .replyEnded
        let actionNode = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, input: .init(text: "Do work"), initialTask: .text, completion: completionMode)
        let def = try await store.saveDefinition(
            AgentWorkflowDefinition(name: "Workflow", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Task")),
            expectedRevision: nil
        )
        let clock = MutableClock(Date())
        let active = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: path, text: initialText)), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        let moved = Box(false)
        let submitContinuation: @Sendable () async throws -> Void = {
            guard !moved.value else { return }
            moved.value = true
            try self.appendCodexTurn(to: path, id: "continued", prompt: "Continue this step and finish the remaining tests")
            _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "continued", transcriptPath: path, text: "Continue this step and finish the remaining tests")), peer: peer)
            try await router.requireVerifiedSubmission(call.id)
        }

        let writes = Box(0)
        let deliveredStalls = Box(0)
        let delivery = AgentWorkflowNotificationDelivery(store: store, destinations: { ["local"] }, send: { event, _ in
            if event.stalledStep == true {
                deliveredStalls.value += 1
            }
        })
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: AgentWorkflowInputGate(), temporaryDirectory: dir,
                inspect: { $0 },
                inspectForFollowUp: { _ in
                    if mode == "explicit-slow-inspect" {
                        try await submitContinuation()
                        var busy = agent
                        busy.readiness = .busy
                        return busy
                    }
                    if mode == "explicit-normal-notReady" {
                        var busy = agent
                        busy.readiness = .busy
                        return busy
                    }
                    return agent
                },
                provider: { _ in CodexPluginCore() },
                submit: { _, _, _, launch, _ in
                    if mode == "explicit-submit" || mode == "replyEnded-submit" {
                        try await submitContinuation()
                    }
                    try launch { writes.value += 1 }
                },
                onFailure: { Issue.record("Transport failure: \($0)") }
            )
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var obs = AgentWorkflowObservation(agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) },
            flushNotifications: { try await delivery.flush() },
            onFailure: { Issue.record("Service failure: \($0)") }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        try await delivery.flush()

        let tick0Archive = try await store.snapshot()
        let tick0Call = try #require(tick0Archive.runs.first?.invocations.first)
        #expect(writes.value == 0)
        #expect(tick0Call.automaticCheckInCount == nil && tick0Call.checkInCount == nil)

        // Advance one poll tick and flush again to ensure no delayed stale notification fires or flickers.
        clock.advance(seconds: 10)
        try await service.checkActiveRuns()
        try await delivery.flush()
        let tick1Archive = try await store.snapshot()
        let tick1Call = try #require(tick1Archive.runs.first?.invocations.first)

        switch mode {
        case "explicit-submit",
             "explicit-slow-inspect":
            #expect(tick0Call.resultTurnID == "continued")
            #expect(tick0Call.stalledSince == nil && tick1Call.stalledSince == nil)
            #expect(tick0Archive.notifications?[run.id]?.stalledStep != true)
            #expect(tick1Archive.notifications?[run.id]?.stalledStep != true)
            #expect(deliveredStalls.value == 0)
        case "replyEnded-submit":
            #expect(tick0Call.resultTurnID == "turn")
            #expect(tick0Call.stalledSince != nil && tick1Call.stalledSince != nil)
            #expect(tick0Call.stallReason?.contains("Another task is active") == true)
            #expect(deliveredStalls.value == 1)
        default:
            #expect(tick0Call.stalledSince != nil && tick1Call.stalledSince != nil)
            #expect(deliveredStalls.value == 1)
        }
    }

    // MARK: - R14 (Round 5): Same-turn transcript progress during inspection or failure never emits a stall alert

    @Test(arguments: [
        "unavailable-silent",
        "unavailable-progress",
        "busy-progress",
        "draft-progress",
        "write-error-progress",
        "ready-progress",
        "ready-silent",
    ])
    func sameTurnProgressDuringInspectionOrFailureNeverEmitsStallAlert(mode: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r14-same-turn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "conversation", displayName: "Developer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let actionNode = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, input: .init(text: "Do work"), initialTask: .text, completion: .explicit)
        let def = try await store.saveDefinition(
            AgentWorkflowDefinition(name: "Workflow", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Task")),
            expectedRevision: nil
        )
        let clock = MutableClock(Date())
        let active = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: path, text: initialText)), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        let appendSameTurnProgress: @Sendable () throws -> Void = {
            let line: [String: Any] = [
                "type": "event_msg",
                "payload": ["type": "agent_message", "message": "Still running tests and verifying changes"],
            ]
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: JSONSerialization.data(withJSONObject: line) + Data([10]))
        }

        let writes = Box(0)
        let errors = Box(0)
        let deliveredStalls = Box(0)
        let delivery = AgentWorkflowNotificationDelivery(store: store, destinations: { ["local"] }, send: { event, _ in
            if event.stalledStep == true {
                deliveredStalls.value += 1
            }
        })
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: AgentWorkflowInputGate(), temporaryDirectory: dir,
                inspect: { $0 },
                inspectForFollowUp: { _ in
                    if mode.hasSuffix("-progress"), mode != "write-error-progress" {
                        try appendSameTurnProgress()
                    }
                    var live = agent
                    switch mode {
                    case "unavailable-silent",
                         "unavailable-progress":
                        live.readiness = .unavailable
                    case "busy-progress":
                        live.readiness = .busy
                    case "draft-progress":
                        live.readiness = .draft
                    default:
                        live.readiness = .ready
                    }
                    return live
                },
                provider: { _ in CodexPluginCore() },
                submit: { _, _, _, launch, _ in
                    if mode == "write-error-progress" {
                        try appendSameTurnProgress()
                        throw AgentWorkflowError("Transient terminal transport failure before write")
                    }
                    try launch { writes.value += 1 }
                },
                onFailure: { _ in errors.value += 1 }
            )
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var obs = AgentWorkflowObservation(agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) },
            flushNotifications: { try await delivery.flush() },
            onFailure: { _ in errors.value += 1 }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        try await delivery.flush()

        let tick0Archive = try await store.snapshot()
        let tick0Call = try #require(tick0Archive.runs.first?.invocations.first)

        clock.advance(seconds: 10)
        try await service.checkActiveRuns()
        try await delivery.flush()

        let tick1Archive = try await store.snapshot()
        let tick1Call = try #require(tick1Archive.runs.first?.invocations.first)

        #expect(errors.value == 0)
        switch mode {
        case "unavailable-silent":
            #expect(writes.value == 0)
            #expect(tick0Call.stalledSince != nil && tick1Call.stalledSince != nil)
            #expect(deliveredStalls.value == 1)
        case "ready-silent":
            #expect(writes.value == 1)
            #expect(tick0Call.stalledSince == nil && tick1Call.stalledSince == nil)
            #expect(deliveredStalls.value == 0)
        default:
            #expect(writes.value == 0)
            #expect(tick0Call.automaticCheckInCount == nil && tick0Call.checkInCount == nil)
            #expect(tick0Call.stalledSince == nil && tick1Call.stalledSince == nil)
            #expect(tick0Archive.notifications?[run.id]?.stalledStep != true)
            #expect(tick1Archive.notifications?[run.id]?.stalledStep != true)
            #expect(deliveredStalls.value == 0)
        }
    }

    // MARK: - R15: Same-Room sibling pane interaction never resets or clears bound-pane stall detection

    @Test(arguments: [
        "same-room-background",
        "same-room-general",
        "same-room-alert-only",
        "same-room-after-stall",
        "other-room",
        "target-pane-self",
        "target-pane-passive-scroll",
    ])
    func siblingRoomInteractionDoesNotResetOrClearTargetStallDetection(mode: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r15-room-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let targetPane = WorkspacePaneIdentity(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let siblingPane = WorkspacePaneIdentity(serverID: targetPane.serverID, sessionID: targetPane.sessionID, windowID: UUID(), paneID: UUID())
        let otherRoomPane = WorkspacePaneIdentity(serverID: targetPane.serverID, sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: targetPane,
            paneID: "%1", conversationID: "conversation", displayName: "Developer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let isGeneral = mode == "same-room-general"
        let actionNode = AgentWorkflowNode(
            name: "Implement",
            agentInstanceID: agent.id,
            input: .init(text: "Do work"),
            initialTask: .text,
            completion: isGeneral ? .explicit : .replyEnded
        )
        let def = try await store.saveDefinition(
            AgentWorkflowDefinition(name: "Workflow", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Task")),
            expectedRevision: nil
        )
        let clock = MutableClock(Date())
        let active = try await store.start(
            definitionID: def.id,
            expectedRevision: def.revision,
            requestID: UUID(),
            now: clock.current,
            authorizationExpiresAt: clock.current.addingTimeInterval(24 * 3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: path, text: initialText)), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        if !isGeneral {
            let currentCall = try #require(try await store.snapshot().runs.first?.invocations.first)
            let pendingStop = PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "turn", transcriptPath: path, text: "Waiting on background work", hasPendingWork: true)
            _ = try await store.recordCompletionEvidence(.init(runID: run.id, invocation: currentCall, instance: agent, candidate: pendingStop, hookStartedAt: clock.current))
        }

        let gate = AgentWorkflowInputGate()
        let manager: MirrorWindowManager = await MainActor.run {
            let created = withDependencies {
                $0[PreferencesService.self] = .inMemory()
            } operation: {
                let tmux = TmuxService()
                return MirrorWindowManager(
                    settings: AppSettings(),
                    tmuxService: tmux,
                    paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                    editorSessionManager: EditorSessionManager()
                )
            }
            created.activityNow = { clock.current }
            created.activitySleep = { _ in try await Task.sleep(for: .seconds(3_600)) }
            func makePane(_ id: String, session: String, index: Int, identity: WorkspacePaneIdentity) -> PaneInfo {
                PaneInfo(
                    paneId: id, target: "\(session):\(index).0", sessionName: session, windowIndex: index, paneIndex: 0,
                    command: id == "%1" ? "codex" : "zsh", currentPath: dir.path, width: 80, height: 24,
                    isActive: true, isWindowActive: index == 0, workspaceIdentity: identity
                )
            }
            created.updatePaneStates(from: [
                makePane("%1", session: "dev", index: 0, identity: targetPane),
                makePane("%2", session: "dev", index: 1, identity: siblingPane),
                makePane("%3", session: "other", index: 0, identity: otherRoomPane),
            ])
            return created
        }

        let writes = Box(0)
        let deliveredStalls = Box(0)
        let delivery = AgentWorkflowNotificationDelivery(store: store, destinations: { ["local"] }, send: { event, _ in
            if event.stalledStep == true {
                deliveredStalls.value += 1
            }
        })
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: gate, temporaryDirectory: dir,
                inspect: { $0 },
                inspectForFollowUp: { _ in agent },
                provider: { _ in CodexPluginCore() },
                submit: { _, _, _, launch, _ in try launch { writes.value += 1 } },
                onFailure: { Issue.record("Transport failure: \($0)") }
            )
        }
        let maxCheckIns = mode == "same-room-alert-only" ? 0 : 2
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var obs = AgentWorkflowObservation(agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in try await transport.checkInStep(inv, instance: inst, request: req) },
            sampleActivity: { invocation, instance, fingerprint in
                let pane = await MainActor.run { manager.paneStates[instance.paneID] }
                return AgentWorkflowActivitySample.capture(
                    for: invocation,
                    instance: instance,
                    fingerprint: fingerprint,
                    paneState: pane,
                    inputGate: gate
                )
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: maxCheckIns) },
            flushNotifications: { try await delivery.flush() },
            onFailure: { Issue.record("Service failure: \($0)") }
        )

        let interactionPane = switch mode {
        case "other-room":
            "%3"
        case "target-pane-self",
             "target-pane-passive-scroll":
            "%1"
        default:
            "%2"
        }

        let start = clock.current
        let mirroredRoomUpdates = Box(0)
        let interactAt: @Sendable (Date) async throws -> Void = { now in
            if mode == "target-pane-passive-scroll" {
                try await gate.human(paneID: interactionPane, editsInput: false) { }
            } else {
                #expect(gate.admitEdit(paneID: interactionPane))
                await MainActor.run {
                    let oldRoomDate = manager.paneStates["%1"]?.lastUserInteractionAt
                    _ = manager.recordUserInteraction(paneID: interactionPane, at: now)
                    if manager.paneStates["%1"]?.lastUserInteractionAt != oldRoomDate {
                        mirroredRoomUpdates.value += 1
                    }
                }
            }
        }

        try await service.checkActiveRuns()

        switch mode {
        case "same-room-background",
             "other-room",
             "target-pane-passive-scroll":
            // Sibling/other-room/passive interaction at 4m must NOT defer the 5m check-in or 10m alert.
            clock.advance(minutes: 4)
            try await interactAt(clock.current)
            try await service.checkActiveRuns()
            #expect(writes.value == 0 && deliveredStalls.value == 0)

            clock.advance(minutes: 1) // 5m total
            try await service.checkActiveRuns()
            try await delivery.flush()
            #expect(writes.value == 1 && deliveredStalls.value == 0)

            clock.advance(minutes: 4) // 9m total
            try await interactAt(clock.current)
            try await service.checkActiveRuns()

            clock.advance(minutes: 1) // 10m total
            try await service.checkActiveRuns()
            try await delivery.flush()
            let stalledRun = try #require(try await store.snapshot().runs.first)
            #expect(writes.value == 1 && stalledRun.hasStalledStep && deliveredStalls.value == 1)
            if mode == "same-room-background" {
                // Verify MirrorWindowManager Room recency propagation remains intact.
                #expect(mirroredRoomUpdates.value >= 1)
            }

        case "same-room-general":
            for _ in 0..<2 {
                clock.advance(minutes: 4)
                try await interactAt(clock.current)
                try await service.checkActiveRuns()
            }
            clock.advance(minutes: 2) // 10m total
            try await service.checkActiveRuns()
            #expect(writes.value == 1 && deliveredStalls.value == 0)

            for _ in 0..<2 {
                clock.advance(minutes: 4)
                try await interactAt(clock.current)
                try await service.checkActiveRuns()
            }
            clock.advance(minutes: 2) // 20m total
            try await service.checkActiveRuns()
            try await delivery.flush()
            let stalledRun = try #require(try await store.snapshot().runs.first)
            #expect(writes.value == 1 && stalledRun.hasStalledStep && deliveredStalls.value == 1)
            #expect(mirroredRoomUpdates.value >= 1)

        case "same-room-alert-only":
            clock.advance(minutes: 4)
            try await interactAt(clock.current)
            try await service.checkActiveRuns()
            #expect(writes.value == 0 && deliveredStalls.value == 0)

            clock.advance(minutes: 1) // 5m total
            try await service.checkActiveRuns()
            try await delivery.flush()
            let stalledRun = try #require(try await store.snapshot().runs.first)
            #expect(writes.value == 0 && stalledRun.hasStalledStep && deliveredStalls.value == 1)
            #expect(mirroredRoomUpdates.value == 1)

        case "same-room-after-stall":
            clock.advance(minutes: 5)
            try await service.checkActiveRuns()
            clock.advance(minutes: 5)
            try await service.checkActiveRuns()
            try await delivery.flush()
            let alertedRun = try #require(try await store.snapshot().runs.first)
            #expect(writes.value == 1 && alertedRun.hasStalledStep && deliveredStalls.value == 1)

            // Operating sibling pane %2 in the same Room after stall must NOT clear the stall or duplicate notifications.
            clock.advance(minutes: 1)
            try await interactAt(clock.current)
            try await service.checkActiveRuns()
            try await delivery.flush()
            let afterSiblingInput = try #require(try await store.snapshot().runs.first)
            #expect(afterSiblingInput.hasStalledStep && deliveredStalls.value == 1)
            #expect(mirroredRoomUpdates.value == 1)

            clock.advance(minutes: 10)
            try await service.checkActiveRuns()
            try await delivery.flush()
            let laterRun = try #require(try await store.snapshot().runs.first)
            #expect(laterRun.hasStalledStep && deliveredStalls.value == 1)

        case "target-pane-self":
            // Direct edits on target pane %1 every 4m reset its silence timer without false check-ins.
            for _ in 0..<3 {
                clock.advance(minutes: 4)
                try await interactAt(clock.current)
                try await service.checkActiveRuns()
                try await delivery.flush()
            }
            let activeRun = try #require(try await store.snapshot().runs.first)
            #expect(writes.value == 0 && !activeRun.hasStalledStep && deliveredStalls.value == 0)
            #expect(clock.current.timeIntervalSince(start) == 12 * 60)

            // Once input stops on %1, normal 5m check-in and 10m escalation resume.
            clock.advance(minutes: 5)
            try await service.checkActiveRuns()
            #expect(writes.value == 1 && deliveredStalls.value == 0)

            clock.advance(minutes: 5)
            try await service.checkActiveRuns()
            try await delivery.flush()
            let finalRun = try #require(try await store.snapshot().runs.first)
            #expect(writes.value == 1 && finalRun.hasStalledStep && deliveredStalls.value == 1)

        default:
            Issue.record("Unhandled mode \(mode)")
        }
    }

    // MARK: - R14 (Round 7): Target-pane user edit or Agent activity after sample cancels auto check-in and stall alert

    @Test(arguments: [
        "preclaim-ctrl-u-ready",
        "human-during-notReady",
        "human-during-ready",
        "human-submit-ready",
        "hook-during-ready",
        "hook-during-notReady",
        "hook-submit-ready",
        "truly-silent-ready",
        "sibling-during-ready",
        "passive-during-ready",
    ])
    func targetPaneActivityAfterSampleCancelsAutoCheckInAndAlert(mode: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r14-pane-activity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("native.jsonl").path
        try Data().write(to: URL(fileURLWithPath: path))
        let hostID = UUID()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: gate)
        let targetPane = WorkspacePaneIdentity(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let siblingPane = WorkspacePaneIdentity(serverID: targetPane.serverID, sessionID: targetPane.sessionID, windowID: UUID(), paneID: UUID())
        let agent = try await store.reconcile([.init(
            pluginID: "codex", processID: 10, processRuntimeID: "501:10:100:0",
            workspacePane: targetPane,
            paneID: "%1", conversationID: "conversation", displayName: "Developer", workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])[0]
        let actionNode = AgentWorkflowNode(name: "Implement", agentInstanceID: agent.id, input: .init(text: "Do work"), initialTask: .text, completion: .explicit)
        let def = try await store.saveDefinition(
            AgentWorkflowDefinition(name: "Workflow", hostID: hostID, nodes: [actionNode], edges: [], entryNodeID: actionNode.id, initialInput: .init(text: "Task")),
            expectedRevision: nil
        )
        let clock = MutableClock(Date())
        let active = try await store.start(definitionID: def.id, expectedRevision: def.revision, requestID: UUID(), now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let run = try await store.update(runID: active.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: actionNode.id, now: clock.current)
            try execution.beginWriting(invocationID: prepared.id, instance: agent, now: clock.current)
            try execution.didWrite(invocationID: prepared.id)
        }
        let call = try #require(run.invocations.first)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 10, userID: 501) { pid in
            pid == 10 ? .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0) : nil
        })
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record("Runner failure: \($0)") })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in CodexPluginCore() }, onFailure: { Issue.record("Router failure: \($0)") })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
            }
        }

        let initialText = call.submissionText(pluginID: agent.pluginID)
        try appendCodexTurn(to: path, id: "turn", prompt: initialText, includeSessionMeta: true)
        _ = try await router.receive(.init(pluginID: "codex", sessionID: "conversation", tmuxPane: "%1", workflow: .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: path, text: initialText)), peer: peer)
        try await router.requireVerifiedSubmission(call.id)

        let manager: MirrorWindowManager = await MainActor.run {
            let tmux = TmuxService()
            tmux.workflowInputGate = gate
            let created = withDependencies {
                $0[PreferencesService.self] = .inMemory()
            } operation: {
                MirrorWindowManager(
                    settings: AppSettings(),
                    tmuxService: tmux,
                    paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                    editorSessionManager: EditorSessionManager()
                )
            }
            created.updatePaneStates(from: [
                PaneInfo(paneId: "%1", target: "dev:0.0", sessionName: "dev", windowIndex: 0, paneIndex: 0, command: "codex", currentPath: dir.path, width: 80, height: 24, isActive: true, isWindowActive: true, workspaceIdentity: targetPane),
                PaneInfo(paneId: "%2", target: "dev:1.0", sessionName: "dev", windowIndex: 1, paneIndex: 0, command: "zsh", currentPath: dir.path, width: 80, height: 24, isActive: true, isWindowActive: false, workspaceIdentity: siblingPane),
            ])
            created.applyState(pluginID: "codex", sessionID: "conversation", state: .working, tmuxPane: "%1", projectPath: dir.path, receivedAt: clock.current)
            return created
        }

        let triggerActivity: @MainActor @Sendable () -> Void = {
            switch mode {
            case "preclaim-ctrl-u-ready",
                 "human-during-notReady",
                 "human-during-ready",
                 "human-submit-ready":
                #expect(gate.admitEdit(paneID: "%1"))
            case "hook-during-ready",
                 "hook-during-notReady",
                 "hook-submit-ready":
                manager.applyState(pluginID: "codex", sessionID: "conversation", state: .working, tmuxPane: "%1", projectPath: dir.path, receivedAt: clock.current)
            case "sibling-during-ready":
                #expect(gate.admitEdit(paneID: "%2"))
                manager.applyState(pluginID: "codex", sessionID: "other", state: .working, tmuxPane: "%2", projectPath: dir.path, receivedAt: clock.current)
            default:
                break
            }
        }

        let writes = Box(0)
        let errors = Box(0)
        let deliveredStalls = Box(0)
        let delivery = AgentWorkflowNotificationDelivery(store: store, destinations: { ["local"] }, send: { event, _ in
            if event.stalledStep == true {
                deliveredStalls.value += 1
            }
        })
        let readAgentActivity: (@MainActor @Sendable (AgentWorkflowInstance) -> Date?)? = if mode == "hook-submit-ready" {
            { instance in
                AgentWorkflowActivitySample.agentActivityAt(for: instance, paneState: manager.paneStates[instance.paneID])
            }
        } else {
            nil
        }
        let passiveTask = Box<Task<Void, Error>?>(nil)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store, gate: gate, temporaryDirectory: dir,
                inspect: { $0 },
                inspectForFollowUp: { _ in
                    if
                        [
                            "human-during-notReady",
                            "human-during-ready",
                            "hook-during-ready",
                            "hook-during-notReady",
                            "sibling-during-ready",
                        ].contains(mode) {
                        triggerActivity()
                    } else if mode == "passive-during-ready" {
                        passiveTask.value = Task {
                            try await gate.human(paneID: "%1", editsInput: false) { }
                        }
                    }
                    var live = agent
                    switch mode {
                    case "human-during-notReady":
                        live.readiness = .draft
                    case "hook-during-notReady":
                        live.readiness = .unavailable
                    default:
                        live.readiness = .ready
                    }
                    return live
                },
                provider: { _ in CodexPluginCore() },
                agentActivityAt: readAgentActivity,
                submit: { _, _, _, launch, _ in
                    if mode == "human-submit-ready" || mode == "hook-submit-ready" {
                        triggerActivity()
                    }
                    try launch { writes.value += 1 }
                },
                onFailure: { _ in errors.value += 1 }
            )
        }
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var obs = AgentWorkflowObservation(agent)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                if mode == "preclaim-ctrl-u-ready" {
                    await MainActor.run { triggerActivity() }
                }
                return try await transport.checkInStep(inv, instance: inst, request: req)
            },
            sampleActivity: { inv, inst, fingerprint in
                let pane = await MainActor.run { manager.paneStates[inst.paneID] }
                return AgentWorkflowActivitySample.capture(for: inv, instance: inst, fingerprint: fingerprint, paneState: pane, inputGate: gate)
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) },
            flushNotifications: { try await delivery.flush() },
            onFailure: { _ in errors.value += 1 }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        try await passiveTask.value?.value
        try await delivery.flush()

        let tick0Archive = try await store.snapshot()
        let tick0Call = try #require(tick0Archive.runs.first?.invocations.first)

        clock.advance(seconds: 10)
        try await service.checkActiveRuns()
        try await delivery.flush()

        let tick1Archive = try await store.snapshot()
        let tick1Call = try #require(tick1Archive.runs.first?.invocations.first)

        #expect(errors.value == 0)
        #expect(deliveredStalls.value == 0)
        #expect(tick0Call.stalledSince == nil && tick1Call.stalledSince == nil)
        #expect(tick0Archive.notifications?[run.id]?.stalledStep != true)
        #expect(tick1Archive.notifications?[run.id]?.stalledStep != true)

        switch mode {
        case "truly-silent-ready",
             "sibling-during-ready",
             "passive-during-ready":
            #expect(writes.value == 1)
            #expect(tick0Call.automaticCheckInCount == 1 && tick0Call.checkInCount == 1)
        default:
            #expect(writes.value == 0)
            #expect(tick0Call.automaticCheckInCount == nil && tick0Call.checkInCount == nil)
        }
    }

    @Test("Round 6 #1: Offline remote Host refresh failure on one cross-Host Run does not block automatic check-in for subsequent local Run")
    func crossHostOfflineRefreshFailureDoesNotBlockSiblingRunAutomaticCheckIn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-stall-iso-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let localHostID = UUID()
        let remoteHostID = UUID()
        let roomID = UUID()
        let clock = MutableClock(Date())
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: localHostID, notificationHostName: "Host A")
        let transcriptA = directory.appendingPathComponent("t1.jsonl")
        let transcriptB = directory.appendingPathComponent("t2.jsonl")
        try Data("{\"turn\":\"t1\"}\n".utf8).write(to: transcriptA)
        try Data("{\"turn\":\"t2\"}\n".utf8).write(to: transcriptB)

        let localObs1 = AgentWorkflowObservation(
            pluginID: "codex", processID: 301, processRuntimeID: "rt-301",
            workspacePane: .init(serverID: "srv-a", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%31", conversationID: "conv-31", displayName: "Dev CrossHost", workingDirectory: "/work/a",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let localObs2 = AgentWorkflowObservation(
            pluginID: "codex", processID: 302, processRuntimeID: "rt-302",
            workspacePane: .init(serverID: "srv-a", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%32", conversationID: "conv-32", displayName: "Dev LocalHealthy", workingDirectory: "/work/b",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let localInstances = try await store.reconcile([localObs1, localObs2])
        let dev1 = try #require(localInstances.first { $0.paneID == "%31" })
        let dev2 = try #require(localInstances.first { $0.paneID == "%32" })

        let remoteRev = AgentWorkflowInstance(
            hostID: remoteHostID, pluginID: "codex", processID: 401, processRuntimeID: "rt-401",
            workspacePane: .init(serverID: "srv-b", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%41", conversationID: "conv-41", displayName: "Remote Reviewer", workingDirectory: "/work/remote",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        _ = try await store.reconcileRemote(hostID: remoteHostID, roomID: roomID, instances: [remoteRev], scopedAgentIDs: [remoteRev.agentID])

        // Run 1 (first): cross-Host run (local dev1 + remote Host B reviewer).
        let role1A = UUID()
        let role1B = UUID()
        let n1A = AgentWorkflowNode(name: "Build", agentInstanceID: role1A, completion: .explicit)
        let n1B = AgentWorkflowNode(name: "Review", agentInstanceID: role1B, completion: .explicit)
        var def1 = AgentWorkflowDefinition(
            name: "Cross-Host Run", hostID: localHostID, nodes: [n1A, n1B],
            edges: [.init(source: n1A.id, target: n1B.id)], entryNodeID: n1A.id,
            participants: [.init(agentInstanceID: role1A, name: "Dev"), .init(agentInstanceID: role1B, name: "Rev")]
        )
        def1.usesRoles = true
        let savedDef1 = try await store.saveDefinition(def1, expectedRevision: nil)
        let run1 = try await store.start(
            definitionID: savedDef1.id, expectedRevision: savedDef1.revision, requestID: UUID(),
            now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600),
            roleBindings: [role1A: dev1.target, role1B: remoteRev.target],
            startRoomID: roomID
        )
        let run1Started = try await store.update(runID: run1.id) { exec in
            let call = try exec.prepareInvocation(nodeID: n1A.id, now: clock.current)
            try exec.beginWriting(invocationID: call.id, instance: dev1, now: clock.current)
            try exec.didWrite(invocationID: call.id)
            try exec.accept(invocationID: call.id, instance: dev1, nativeTurnID: "turn-cross", transcriptPath: transcriptA.path)
        }
        let call1 = try #require(run1Started.invocations.first)

        // Run 2 (second): healthy local single-Host run.
        let role2 = UUID()
        let n2 = AgentWorkflowNode(name: "Solo", agentInstanceID: role2, completion: .explicit)
        var def2 = AgentWorkflowDefinition(
            name: "Healthy Local Run", hostID: localHostID, nodes: [n2], edges: [], entryNodeID: n2.id,
            participants: [.init(agentInstanceID: role2, name: "Solo")]
        )
        def2.usesRoles = true
        def2.bind(dev2.target, to: role2)
        let savedDef2 = try await store.saveDefinition(def2, expectedRevision: nil)
        let run2 = try await store.start(
            definitionID: savedDef2.id, expectedRevision: savedDef2.revision, requestID: UUID(),
            now: clock.current, authorizationExpiresAt: clock.current.addingTimeInterval(3_600), startRoomID: roomID
        )
        let run2Started = try await store.update(runID: run2.id) { exec in
            let call = try exec.prepareInvocation(nodeID: n2.id, now: clock.current)
            try exec.beginWriting(invocationID: call.id, instance: dev2, now: clock.current)
            try exec.didWrite(invocationID: call.id)
            try exec.accept(invocationID: call.id, instance: dev2, nativeTurnID: "turn-local", transcriptPath: transcriptB.path)
        }
        let call2 = try #require(run2Started.invocations.first)

        let run1Writes = Box(0)
        let run2Writes = Box(0)
        let remoteCatalogCalls = Box(0)
        let remotePeer = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in
                remoteCatalogCalls.value += 1
                throw AgentWorkflowError("Remote Host B is offline.")
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("unused") },
            verifyCandidate: { _, _, _, _ in }
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var o1 = localObs1
                var o2 = localObs2
                o1.readiness = .busy
                o2.readiness = .busy
                return [o1, o2]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                switch try await store.authorizeCheckIn(
                    inv, instance: inst, prompt: "check-in",
                    isAutomatic: req.isAutomatic, maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn, now: req.now
                ) {
                case let .authorized(auth):
                    if inv.id == call1.id {
                        run1Writes.value += 1
                    } else if inv.id == call2.id {
                        run2Writes.value += 1
                    }
                    try await store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            remotePeerClient: remotePeer,
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 1) }
        )

        // Baseline sample at t=0, then advance 10m so both Runs hit the automatic check-in threshold.
        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()

        #expect(remoteCatalogCalls.value >= 1)
        #expect(run1Writes.value == 0)
        #expect(run2Writes.value == 1)
    }

    // MARK: - Stepped Backoff, Independent Progress Reset & Step Hard Cap (AC1-AC5 / D1-D5)

    @Test
    func stallConfigurationSteppedBackoffHardCapAndCustomBaseAboveThirtyMinutes() {
        let defaults = AgentWorkflowStallConfiguration()
        #expect(defaults.maxCheckIns == 4)
        #expect(defaults.effectiveMaxCheckIns == 4)
        #expect(defaults.effectiveHardMaxCheckIns == 20)

        // Default background (5m): 5m -> 10m -> 20m -> 30m, then base 5m alert.
        #expect(defaults.silenceThreshold(isBackgroundWait: true, consecutiveAutomaticCheckIns: 0, canSendAutomaticCheckIn: true) == 5 * 60)
        #expect(defaults.silenceThreshold(isBackgroundWait: true, consecutiveAutomaticCheckIns: 1, canSendAutomaticCheckIn: true) == 10 * 60)
        #expect(defaults.silenceThreshold(isBackgroundWait: true, consecutiveAutomaticCheckIns: 2, canSendAutomaticCheckIn: true) == 20 * 60)
        #expect(defaults.silenceThreshold(isBackgroundWait: true, consecutiveAutomaticCheckIns: 3, canSendAutomaticCheckIn: true) == 30 * 60)
        #expect(defaults.silenceThreshold(isBackgroundWait: true, consecutiveAutomaticCheckIns: 4, canSendAutomaticCheckIn: false) == 5 * 60)

        // Default general (10m): 10m -> 20m -> 30m -> 30m, then base 10m alert.
        #expect(defaults.silenceThreshold(isBackgroundWait: false, consecutiveAutomaticCheckIns: 0, canSendAutomaticCheckIn: true) == 10 * 60)
        #expect(defaults.silenceThreshold(isBackgroundWait: false, consecutiveAutomaticCheckIns: 1, canSendAutomaticCheckIn: true) == 20 * 60)
        #expect(defaults.silenceThreshold(isBackgroundWait: false, consecutiveAutomaticCheckIns: 2, canSendAutomaticCheckIn: true) == 30 * 60)
        #expect(defaults.silenceThreshold(isBackgroundWait: false, consecutiveAutomaticCheckIns: 3, canSendAutomaticCheckIn: true) == 30 * 60)
        #expect(defaults.silenceThreshold(isBackgroundWait: false, consecutiveAutomaticCheckIns: 4, canSendAutomaticCheckIn: false) == 10 * 60)

        // Custom base > 30m never shrinks below user's base threshold.
        let longBase = AgentWorkflowStallConfiguration(
            isEnabled: true,
            backgroundSilenceSeconds: 45 * 60,
            generalSilenceSeconds: 60 * 60,
            maxCheckIns: 6
        )
        #expect(longBase.effectiveHardMaxCheckIns == 24)
        for consecutive in 0...5 {
            #expect(longBase.silenceThreshold(isBackgroundWait: true, consecutiveAutomaticCheckIns: consecutive, canSendAutomaticCheckIn: true) == 45 * 60)
            #expect(longBase.silenceThreshold(isBackgroundWait: false, consecutiveAutomaticCheckIns: consecutive, canSendAutomaticCheckIn: true) == 60 * 60)
        }

        // Alert-only (maxCheckIns == 0) has hard cap 0 and always uses base silence.
        let alertOnly = AgentWorkflowStallConfiguration(maxCheckIns: 0)
        #expect(alertOnly.effectiveHardMaxCheckIns == 0)
        #expect(alertOnly.silenceThreshold(isBackgroundWait: true, consecutiveAutomaticCheckIns: 3, canSendAutomaticCheckIn: false) == 5 * 60)
    }

    @Test
    func defaultBackgroundAndGeneralTimelinesStepUpAndEscalateAtBaseWindow() async throws {
        // 1) Default background timeline: 5m, 15m, 35m, 65m, alert at 70m.
        let bgFixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: bgFixture.directory) }
        let bgClock = bgFixture.clock
        let bgDev = bgFixture.developer
        let bgCall = bgFixture.invocation
        let bgInitialTurnID = try #require(bgCall.resultTurnID)
        let bgPrompt = "check-in-bg"
        let bgSentAt = Box<[Int]>([])
        let bgStart = bgClock.current

        _ = try await bgFixture.store.recordCompletionEvidence(.init(
            runID: bgFixture.run.id,
            invocation: bgCall,
            instance: bgDev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: bgInitialTurnID, transcriptPath: bgFixture.transcriptURL.path, text: "waiting", hasPendingWork: true),
            hookStartedAt: bgClock.current
        ))

        let bgService = AgentWorkflowService(
            store: bgFixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(bgDev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                switch try await bgFixture.store.authorizeCheckIn(
                    inv, instance: inst, prompt: bgPrompt,
                    isAutomatic: req.isAutomatic,
                    maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn,
                    now: req.now
                ) {
                case let .authorized(auth):
                    bgSentAt.value.append(Int((bgClock.current.timeIntervalSince(bgStart) / 60).rounded()))
                    try await bgFixture.store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { bgClock.current },
            stallConfiguration: { .init() }
        )

        try await bgService.checkActiveRuns()
        let expectedBgSteps = [5, 10, 20, 30]
        for (idx, waitMinutes) in expectedBgSteps.enumerated() {
            bgClock.advance(minutes: Double(waitMinutes - 1))
            try await bgService.checkActiveRuns()
            #expect(bgSentAt.value.count == idx)

            bgClock.advance(minutes: 1)
            try await bgService.checkActiveRuns()
            #expect(bgSentAt.value.count == idx + 1)

            // Agent replies immediately with check-in turn + its own Stop(hasPendingWork=true) -> settles without resetting.
            let replyTurnID = "bg-reply-\(idx + 1)"
            _ = try await bgFixture.store.observeStepTurn(
                runID: bgFixture.run.id,
                invocationID: bgCall.id,
                instance: bgDev,
                turn: .init(id: replyTurnID, transcriptPath: bgFixture.transcriptURL.path, prompt: bgPrompt)
            )
            let updatedCall = try #require(try await bgFixture.store.snapshot().runs.first { $0.id == bgFixture.run.id }?.invocations.first)
            _ = try await bgFixture.store.recordCompletionEvidence(.init(
                runID: bgFixture.run.id,
                invocation: updatedCall,
                instance: bgDev,
                candidate: .init(kind: .stopCandidate, nativeTurnID: replyTurnID, transcriptPath: bgFixture.transcriptURL.path, text: "Still running", hasPendingWork: true),
                hookStartedAt: bgClock.current
            ))
            try await bgService.checkActiveRuns()
        }
        #expect(bgSentAt.value == [5, 15, 35, 65])

        // After 4th check-in settles, alert waits 1x base (5m -> total 70m), never sends #5.
        bgClock.advance(minutes: 4)
        try await bgService.checkActiveRuns()
        let beforeAlert = try #require(try await bgFixture.store.snapshot().runs.first { $0.id == bgFixture.run.id })
        #expect(!beforeAlert.hasStalledStep)

        bgClock.advance(minutes: 1)
        try await bgService.checkActiveRuns()
        let afterAlert = try #require(try await bgFixture.store.snapshot().runs.first { $0.id == bgFixture.run.id })
        #expect(bgSentAt.value.count == 4)
        #expect(afterAlert.hasStalledStep)
        #expect(afterAlert.stalledCalls.first?.stallReason?.contains("4 automatic progress check-ins") == true)
        #expect(Int((bgClock.current.timeIntervalSince(bgStart) / 60).rounded()) == 70)

        // 2) Default general timeline: 10m, 30m, 60m, 90m, alert at 100m.
        let genFixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: genFixture.directory) }
        let genClock = genFixture.clock
        let genDev = genFixture.developer
        let genCall = genFixture.invocation
        let genPrompt = "check-in-gen"
        let genSentAt = Box<[Int]>([])
        let genStart = genClock.current

        let genService = AgentWorkflowService(
            store: genFixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(genDev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                switch try await genFixture.store.authorizeCheckIn(
                    inv, instance: inst, prompt: genPrompt,
                    isAutomatic: req.isAutomatic,
                    maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn,
                    now: req.now
                ) {
                case let .authorized(auth):
                    genSentAt.value.append(Int((genClock.current.timeIntervalSince(genStart) / 60).rounded()))
                    try await genFixture.store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { genClock.current },
            stallConfiguration: { .init() }
        )

        try await genService.checkActiveRuns()
        let expectedGenSteps = [10, 20, 30, 30]
        for (idx, waitMinutes) in expectedGenSteps.enumerated() {
            genClock.advance(minutes: Double(waitMinutes - 1))
            try await genService.checkActiveRuns()
            #expect(genSentAt.value.count == idx)

            genClock.advance(minutes: 1)
            try await genService.checkActiveRuns()
            #expect(genSentAt.value.count == idx + 1)

            _ = try await genFixture.store.observeStepTurn(
                runID: genFixture.run.id,
                invocationID: genCall.id,
                instance: genDev,
                turn: .init(id: "gen-reply-\(idx + 1)", transcriptPath: genFixture.transcriptURL.path, prompt: genPrompt)
            )
            try await genService.checkActiveRuns()
        }
        #expect(genSentAt.value == [10, 30, 60, 90])

        genClock.advance(minutes: 9)
        try await genService.checkActiveRuns()
        #expect(try await genFixture.store.snapshot().runs.first { $0.id == genFixture.run.id }?.hasStalledStep == false)

        genClock.advance(minutes: 1)
        try await genService.checkActiveRuns()
        let genStalled = try #require(try await genFixture.store.snapshot().runs.first { $0.id == genFixture.run.id })
        #expect(genSentAt.value.count == 4)
        #expect(genStalled.hasStalledStep)
        #expect(Int((genClock.current.timeIntervalSince(genStart) / 60).rounded()) == 100)
    }

    @Test
    func backgroundWaitAntiLoopVsIndependentWakeupReset() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation
        let initialTurnID = try #require(call.resultTurnID)
        let prompt = "check-in-bg-progress"
        let sentCount = Box(0)

        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id,
            invocation: call,
            instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: initialTurnID, transcriptPath: fixture.transcriptURL.path, text: "running tests", hasPendingWork: true),
            hookStartedAt: clock.current
        ))

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                switch try await fixture.store.authorizeCheckIn(
                    inv, instance: inst, prompt: prompt,
                    isAutomatic: req.isAutomatic,
                    maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn,
                    now: req.now
                ) {
                case let .authorized(auth):
                    sentCount.value += 1
                    try await fixture.store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )

        // Baseline + 5m -> check-in #1.
        try await service.checkActiveRuns()
        clock.advance(minutes: 5)
        try await service.checkActiveRuns()
        #expect(sentCount.value == 1)

        // Agent replies "Still running" and settles first Stop(hasPendingWork=true) -> consecutive stays 1.
        let reply1ID = "reply-1"
        _ = try await fixture.store.observeStepTurn(
            runID: fixture.run.id, invocationID: call.id, instance: dev,
            turn: .init(id: reply1ID, transcriptPath: fixture.transcriptURL.path, prompt: prompt)
        )
        let afterReply1 = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterReply1.effectiveConsecutiveAutomaticCheckInCount == 1)

        let stop1At = clock.current
        let stop1Event = PluginWorkflowEvent(
            kind: .stopCandidate, nativeTurnID: reply1ID,
            transcriptPath: fixture.transcriptURL.path, text: "Still running", hasPendingWork: true
        )
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: afterReply1, instance: dev, candidate: stop1Event, hookStartedAt: stop1At
        ))
        try await service.checkActiveRuns()

        // Duplicate Stop receipt + trailing flush within < 15s + mtime-only touch must NOT reset consecutive.
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: afterReply1, instance: dev, candidate: stop1Event, hookStartedAt: stop1At
        ))
        clock.advance(seconds: 5)
        let existingData = try Data(contentsOf: fixture.transcriptURL)
        try (existingData + Data("{\"flush\":1}\n".utf8)).write(to: fixture.transcriptURL)
        try await service.checkActiveRuns()

        clock.advance(minutes: 1)
        try FileManager.default.setAttributes([.modificationDate: clock.current], ofItemAtPath: fixture.transcriptURL.path)
        try await service.checkActiveRuns()

        let stillConsecutive1 = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(stillConsecutive1.consecutiveAutomaticCheckInCount == 1)

        // Wait 10m (2x backoff) -> check-in #2 fires; settle its Stop -> consecutive == 2.
        clock.advance(minutes: 9)
        try await service.checkActiveRuns()
        #expect(sentCount.value == 1)
        clock.advance(minutes: 1)
        try await service.checkActiveRuns()
        #expect(sentCount.value == 2)

        let reply2ID = "reply-2"
        _ = try await fixture.store.observeStepTurn(
            runID: fixture.run.id, invocationID: call.id, instance: dev,
            turn: .init(id: reply2ID, transcriptPath: fixture.transcriptURL.path, prompt: prompt)
        )
        let afterReply2 = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: afterReply2, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: reply2ID, transcriptPath: fixture.transcriptURL.path, text: "Restarted batch 1", hasPendingWork: true),
            hookStartedAt: clock.current
        ))
        try await service.checkActiveRuns()
        #expect(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first?.consecutiveAutomaticCheckInCount == 2)

        // Genuine independent background wakeup: batch 1 completes, Agent wakes up and emits a newer Stop(hasPendingWork=true) for batch 2.
        clock.advance(minutes: 3)
        let dataBeforeWake = try Data(contentsOf: fixture.transcriptURL)
        try (dataBeforeWake + Data("{\"batch\":1,\"passed\":767}\n".utf8)).write(to: fixture.transcriptURL)
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: afterReply2, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: reply2ID, transcriptPath: fixture.transcriptURL.path, text: "Batch 1 passed; running batch 2", hasPendingWork: true),
            hookStartedAt: clock.current
        ))
        try await service.checkActiveRuns()

        let resetCall = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(resetCall.consecutiveAutomaticCheckInCount == 0)
        #expect(resetCall.automaticCheckInCount == 2)

        // Batch 2 now genuinely hangs: check-in #3 fires at 1x (5m), NOT 4x (20m).
        clock.advance(minutes: 5)
        try await service.checkActiveRuns()
        #expect(sentCount.value == 3)
        let afterCheckIn3 = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterCheckIn3.consecutiveAutomaticCheckInCount == 1)
        #expect(afterCheckIn3.automaticCheckInCount == 3)
    }

    @Test
    func foregroundContinuousGrowthResetsWhileDelayedWriteTruncationAndMtimeJitterDoNot() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation
        let prompt = "check-in-fg"
        let sentCount = Box(0)

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                switch try await fixture.store.authorizeCheckIn(
                    inv, instance: inst, prompt: prompt,
                    isAutomatic: req.isAutomatic,
                    maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn,
                    now: req.now
                ) {
                case let .authorized(auth):
                    sentCount.value += 1
                    try await fixture.store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )

        // Trigger check-in #1 at 10m.
        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(sentCount.value == 1)

        // Agent accepts check-in prompt -> consecutive stays 1.
        _ = try await fixture.store.observeStepTurn(
            runID: fixture.run.id, invocationID: call.id, instance: dev,
            turn: .init(id: "fg-reply-1", transcriptPath: fixture.transcriptURL.path, prompt: prompt)
        )
        try await service.checkActiveRuns()

        // 1) Initial multi-chunk streaming check-in reply write (within 15s -> counts as 1 burst, not 2).
        func appendLine(_ line: String) throws {
            let current = try Data(contentsOf: fixture.transcriptURL)
            try (current + Data("\(line)\n".utf8)).write(to: fixture.transcriptURL)
        }
        clock.advance(seconds: 10)
        try appendLine("{\"msg\":\"still working\"}")
        try await service.checkActiveRuns()
        clock.advance(seconds: 5)
        try appendLine("{\"msg\":\"part 2\"}")
        try await service.checkActiveRuns()
        #expect(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first?.consecutiveAutomaticCheckInCount == 1)

        // 1b) Single delayed write 9m55s later (< 10m gap, total span >= 10m) still only gives 2 bursts (< 3) -> MUST NOT reset!
        clock.advance(seconds: 9 * 60 + 55)
        try appendLine("{\"msg\":\"delayed single write\"}")
        try await service.checkActiveRuns()
        #expect(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first?.consecutiveAutomaticCheckInCount == 1)

        // 2) Mtime-only jitter does not count as growth.
        clock.advance(minutes: 6)
        try FileManager.default.setAttributes([.modificationDate: clock.current], ofItemAtPath: fixture.transcriptURL.path)
        try await service.checkActiveRuns()
        #expect(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first?.consecutiveAutomaticCheckInCount == 1)

        // 3) Single delayed write after >= 10m silence gap breaks continuity and does NOT reset.
        clock.advance(minutes: 5)
        try appendLine("{\"msg\":\"single delayed heartbeat\"}")
        try await service.checkActiveRuns()
        #expect(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first?.consecutiveAutomaticCheckInCount == 1)

        // 4) File replacement / truncation resets the foreground chain and does NOT reset consecutive.
        clock.advance(minutes: 4)
        try Data("{\"small\":1}\n".utf8).write(to: fixture.transcriptURL)
        try await service.checkActiveRuns()
        #expect(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first?.consecutiveAutomaticCheckInCount == 1)

        // 5) Genuine continuous foreground transcript growth across a full 10m base window (gaps < 10m, 3+ strict growths).
        clock.advance(minutes: 1)
        try appendLine("{\"tool\":\"step1\"}")
        try await service.checkActiveRuns()
        #expect(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first?.consecutiveAutomaticCheckInCount == 1)

        clock.advance(minutes: 5)
        try appendLine("{\"tool\":\"step2\"}")
        try await service.checkActiveRuns()
        #expect(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first?.consecutiveAutomaticCheckInCount == 1)

        clock.advance(minutes: 5)
        try appendLine("{\"tool\":\"step3\"}")
        try await service.checkActiveRuns()
        let resetCall = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(resetCall.consecutiveAutomaticCheckInCount == 0)
        #expect(resetCall.automaticCheckInCount == 1)

        // Next stall fires check-in #2 at 1x (10m) rather than 2x (20m).
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()
        #expect(sentCount.value == 2)
    }

    @Test
    func stepHardCapSharedAcrossSameRoundRetriesResetsConsecutiveAndIsolatesNextRoundAndParallelNodes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-hardcap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcriptA = dir.appendingPathComponent("a.jsonl")
        let transcriptB = dir.appendingPathComponent("b.jsonl")
        try Data("{\"t\":\"a\"}\n".utf8).write(to: transcriptA)
        try Data("{\"t\":\"b\"}\n".utf8).write(to: transcriptB)

        let hostID = UUID()
        let start = Date()
        let clock = MutableClock(start)
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)

        let obsA = AgentWorkflowObservation(
            pluginID: "codex", processID: 201, processRuntimeID: "rt-a",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%21", conversationID: "conv-a", displayName: "Worker A",
            workingDirectory: dir.path, capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let obsB = AgentWorkflowObservation(
            pluginID: "codex", processID: 202, processRuntimeID: "rt-b",
            workspacePane: .init(serverID: "srv", sessionID: obsA.workspacePane.sessionID, windowID: UUID(), paneID: UUID()),
            paneID: "%22", conversationID: "conv-b", displayName: "Worker B",
            workingDirectory: dir.path, capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let instances = try await store.reconcile([obsA, obsB])
        let workerA = instances[0]
        let workerB = instances[1]

        let nodeA = AgentWorkflowNode(name: "Node A", agentInstanceID: workerA.id, completion: .explicit)
        let nodeB = AgentWorkflowNode(name: "Node B", agentInstanceID: workerB.id, completion: .explicit)
        let nodeMerge = AgentWorkflowNode(name: "Merge", agentInstanceID: workerA.id, completion: .replyEnded)
        var definition = AgentWorkflowDefinition(
            name: "Parallel Loop Hard Cap",
            hostID: hostID,
            nodes: [nodeA, nodeB, nodeMerge],
            edges: [
                .init(source: nodeA.id, target: nodeB.id),
                .init(source: nodeB.id, target: nodeMerge.id),
            ],
            entryNodeID: nodeA.id
        )
        definition.loop = .init(finalNodeID: nodeMerge.id, maximumRounds: 2)
        // Also test parallel independent node in a separate parallel run.
        let parallelNodeA = AgentWorkflowNode(name: "Parallel A", agentInstanceID: workerA.id, completion: .explicit)
        let parallelNodeB = AgentWorkflowNode(name: "Parallel B", agentInstanceID: workerB.id, completion: .explicit)
        let parallelStart = AgentWorkflowNode(name: "Start", content: .init(text: "Start parallel work"))
        let parallelDef = AgentWorkflowDefinition(
            name: "Parallel Nodes",
            hostID: hostID,
            nodes: [parallelStart, parallelNodeA, parallelNodeB],
            edges: [
                .init(source: parallelStart.id, target: parallelNodeA.id),
                .init(source: parallelStart.id, target: parallelNodeB.id),
            ],
            entryNodeID: parallelStart.id
        )
        let savedParallelDef = try await store.saveDefinition(parallelDef, expectedRevision: nil)
        let roomID = UUID(uuidString: "00000000-0000-0000-0000-000000000010")!
        let parallelRun = try await store.start(
            definitionID: savedParallelDef.id, expectedRevision: savedParallelDef.revision,
            requestID: UUID(), now: start, authorizationExpiresAt: start.addingTimeInterval(24 * 3_600), startRoomID: roomID
        )
        // Prepare Start + parallelNodeA (attempt 1: 12 check-ins then fails; attempt 2: 8 check-ins = 20 total) + parallelNodeB (0 check-ins).
        let afterRetries = try await store.update(runID: parallelRun.id) { exec in
            _ = try exec.prepareInvocation(nodeID: parallelStart.id, now: start)
            let a1 = try exec.prepareInvocation(nodeID: parallelNodeA.id, now: start)
            try exec.beginWriting(invocationID: a1.id, instance: workerA, now: start)
            try exec.didWrite(invocationID: a1.id)
            try exec.accept(invocationID: a1.id, instance: workerA, nativeTurnID: "a1-t0", transcriptPath: transcriptA.path)
            for idx in 1...12 {
                _ = try exec.beginCheckIn(invocationID: a1.id, instance: workerA, prompt: "ci-\(idx)", isAutomatic: true, maxAutomaticCheckIns: 4, now: start.addingTimeInterval(Double(idx)))
                _ = try exec.observeStepTurn(
                    invocationID: a1.id, instance: workerA,
                    turn: .init(id: "a1-ind-\(idx)", transcriptPath: transcriptA.path, prompt: "independent-\(idx)")
                )
            }
            try exec.fail(invocationID: a1.id, instance: workerA, nativeTurnID: "a1-ind-12", reason: "transient failure")
            try exec.resume(instances: [workerA, workerB], now: start.addingTimeInterval(20))

            let a2 = try exec.prepareInvocation(nodeID: parallelNodeA.id, now: start.addingTimeInterval(21))
            try exec.beginWriting(invocationID: a2.id, instance: workerA, now: start.addingTimeInterval(21))
            try exec.didWrite(invocationID: a2.id)
            try exec.accept(invocationID: a2.id, instance: workerA, nativeTurnID: "a2-t0", transcriptPath: transcriptA.path)
            // Retry starts with consecutive == 0, while round+node cumulative is already 12.
            #expect(a2.effectiveConsecutiveAutomaticCheckInCount == 0)
            for idx in 1...8 {
                _ = try exec.beginCheckIn(invocationID: a2.id, instance: workerA, prompt: "ci2-\(idx)", isAutomatic: true, maxAutomaticCheckIns: 4, now: start.addingTimeInterval(Double(30 + idx)))
                _ = try exec.observeStepTurn(
                    invocationID: a2.id, instance: workerA,
                    turn: .init(id: "a2-ind-\(idx)", transcriptPath: transcriptA.path, prompt: "independent2-\(idx)")
                )
            }

            let b1 = try exec.prepareInvocation(nodeID: parallelNodeB.id, now: start.addingTimeInterval(40))
            try exec.beginWriting(invocationID: b1.id, instance: workerB, now: start.addingTimeInterval(40))
            try exec.didWrite(invocationID: b1.id)
            try exec.accept(invocationID: b1.id, instance: workerB, nativeTurnID: "b1-t0", transcriptPath: transcriptB.path)
        }
        let a2Call = try #require(afterRetries.invocations.last { $0.nodeID == parallelNodeA.id })
        let b1Call = try #require(afterRetries.invocations.last { $0.nodeID == parallelNodeB.id })
        #expect(a2Call.consecutiveAutomaticCheckInCount == 0)
        #expect(afterRetries.automaticCheckInCount(forNodeID: parallelNodeA.id, round: 1) == 20)
        #expect(afterRetries.automaticCheckInCount(forNodeID: parallelNodeB.id, round: 1) == 0)

        // Direct store authorization rejects 21st check-in for Node A even though consecutive == 0.
        await #expect(throws: Error.self) {
            _ = try await store.authorizeCheckIn(
                a2Call, instance: workerA, prompt: "over-limit",
                isAutomatic: true, maxAutomaticCheckIns: 4, hardMaxAutomaticCheckIns: 20, now: start.addingTimeInterval(50)
            )
        }

        // Service watchdog: Node A escalates at 1x base (10m) with step limit message (0 sends);
        // parallel Node B still receives automatic check-in #1!
        let autoCallsByNode = Box<[UUID: Int]>([:])
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in
                var oA = obsA
                var oB = obsB
                oA.readiness = .busy
                oB.readiness = .busy
                return [oA, oB]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                switch try await store.authorizeCheckIn(
                    inv, instance: inst, prompt: "auto",
                    isAutomatic: req.isAutomatic,
                    maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn,
                    now: req.now
                ) {
                case let .authorized(auth):
                    autoCallsByNode.value[inv.nodeID, default: 0] += 1
                    try await store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service.checkActiveRuns()

        #expect(autoCallsByNode.value[parallelNodeA.id, default: 0] == 0)
        #expect(autoCallsByNode.value[parallelNodeB.id, default: 0] == 1)
        let stalledRun = try #require(try await store.snapshot().runs.first { $0.id == parallelRun.id })
        let stalledA = try #require(stalledRun.invocations.first { $0.id == a2Call.id })
        #expect(stalledA.stalledSince != nil)
        #expect(stalledA.stallReason?.contains("reaching the step limit of 20 automatic progress check-ins") == true)
        _ = b1Call

        // End parallelRun and reconcile workers back to `.ready` so the same Agents can start loopRun cleanly.
        _ = try await store.update(runID: parallelRun.id) { $0.end() }
        _ = try await store.reconcile([obsA, obsB])

        // Next round (round 2) gets a fresh 20 budget for Node A!
        let savedLoopDef = try await store.saveDefinition(definition, expectedRevision: nil)
        let loopRun = try await store.start(
            definitionID: savedLoopDef.id, expectedRevision: savedLoopDef.revision,
            requestID: UUID(), now: start, authorizationExpiresAt: start.addingTimeInterval(24 * 3_600), startRoomID: roomID
        )
        let round2Run = try await store.update(runID: loopRun.id) { exec in
            let r1A = try exec.prepareInvocation(nodeID: nodeA.id, now: start)
            try exec.beginWriting(invocationID: r1A.id, instance: workerA, now: start)
            try exec.didWrite(invocationID: r1A.id)
            try exec.accept(invocationID: r1A.id, instance: workerA, nativeTurnID: "r1a", transcriptPath: transcriptA.path)
            for idx in 1...20 {
                _ = try exec.beginCheckIn(invocationID: r1A.id, instance: workerA, prompt: "r1-\(idx)", isAutomatic: true, maxAutomaticCheckIns: 4, now: start.addingTimeInterval(Double(idx)))
                _ = try exec.observeStepTurn(
                    invocationID: r1A.id, instance: workerA,
                    turn: .init(id: "r1a-\(idx)", transcriptPath: transcriptA.path, prompt: "ind-\(idx)")
                )
            }
            try exec.requestStepCompletion(invocationID: r1A.id, instance: workerA, turnID: "r1a-20", now: start.addingTimeInterval(25))
            _ = try exec.succeed(.init(invocationID: r1A.id, nativeTurnID: "r1a-20", text: "done A", attachmentIDs: [], completedAt: start.addingTimeInterval(26)), instance: workerA, now: start.addingTimeInterval(26))

            let r1B = try exec.prepareInvocation(nodeID: nodeB.id, now: start.addingTimeInterval(27))
            try exec.beginWriting(invocationID: r1B.id, instance: workerB, now: start.addingTimeInterval(27))
            try exec.didWrite(invocationID: r1B.id)
            try exec.accept(invocationID: r1B.id, instance: workerB, nativeTurnID: "r1b", transcriptPath: transcriptB.path)
            _ = try exec.observeStepTurn(invocationID: r1B.id, instance: workerB, turn: .init(id: "r1b-done", transcriptPath: transcriptB.path, prompt: "done"))
            try exec.requestStepCompletion(invocationID: r1B.id, instance: workerB, turnID: "r1b-done", now: start.addingTimeInterval(28))
            _ = try exec.succeed(.init(invocationID: r1B.id, nativeTurnID: "r1b-done", text: "done B", attachmentIDs: [], completedAt: start.addingTimeInterval(29)), instance: workerB, now: start.addingTimeInterval(29))

            let r1M = try exec.prepareInvocation(nodeID: nodeMerge.id, now: start.addingTimeInterval(30))
            try exec.beginWriting(invocationID: r1M.id, instance: workerA, now: start.addingTimeInterval(30))
            try exec.didWrite(invocationID: r1M.id)
            try exec.accept(invocationID: r1M.id, instance: workerA, nativeTurnID: "r1m", transcriptPath: transcriptA.path)
            _ = try exec.succeed(.init(invocationID: r1M.id, nativeTurnID: "r1m", text: "loop again", attachmentIDs: [], completedAt: start.addingTimeInterval(31)), instance: workerA, now: start.addingTimeInterval(31))

            // Round 2 Node A: fresh budget!
            let r2A = try exec.prepareInvocation(nodeID: nodeA.id, now: start.addingTimeInterval(32))
            try exec.beginWriting(invocationID: r2A.id, instance: workerA, now: start.addingTimeInterval(32))
            try exec.didWrite(invocationID: r2A.id)
            try exec.accept(invocationID: r2A.id, instance: workerA, nativeTurnID: "r2a", transcriptPath: transcriptA.path)
            _ = try exec.beginCheckIn(invocationID: r2A.id, instance: workerA, prompt: "r2-ci", isAutomatic: true, maxAutomaticCheckIns: 4, now: start.addingTimeInterval(33))
        }
        #expect(round2Run.round == 2)
        #expect(round2Run.automaticCheckInCount(forNodeID: nodeA.id, round: 1) == 20)
        #expect(round2Run.automaticCheckInCount(forNodeID: nodeA.id, round: 2) == 1)
    }

    @Test
    func manualCheckInResetsOnlyOnConfirmedWriteAndPreservesOnRejectOrUncertain() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation

        // Pre-seed 2 consecutive automatic check-ins.
        let seeded = try await fixture.store.update(runID: fixture.run.id) { exec in
            for idx in 1...2 {
                _ = try exec.beginCheckIn(
                    invocationID: call.id, instance: dev, prompt: "auto-\(idx)",
                    isAutomatic: true, maxAutomaticCheckIns: 4, now: clock.current
                )
                _ = try exec.observeStepTurn(
                    invocationID: call.id, instance: dev,
                    turn: .init(id: "auto-turn-\(idx)", transcriptPath: fixture.transcriptURL.path, prompt: "auto-\(idx)")
                )
                clock.advance(minutes: 1)
            }
        }
        let seededCall = try #require(seeded.invocations.first)
        #expect(seededCall.automaticCheckInCount == 2)
        #expect(seededCall.consecutiveAutomaticCheckInCount == 2)

        // 1) Manual check-in rejected (not written) -> refunds checkInCount, keeps consecutive == 2.
        let rejectedAuth = try await fixture.store.authorizeCheckIn(
            seededCall, instance: dev, prompt: "manual-reject",
            isAutomatic: false, maxAutomaticCheckIns: nil, now: clock.current
        )
        guard case let .authorized(auth1) = rejectedAuth else {
            Issue.record("Expected manual authorization")
            return
        }
        try await fixture.store.finishCheckIn(seededCall, authorization: auth1, written: false, confirmedWritten: false)
        let afterReject = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterReject.checkInCount == 2)
        #expect(afterReject.consecutiveAutomaticCheckInCount == 2)
        #expect(afterReject.checkInPending == nil)

        // 2) Manual check-in uncertain (written == true, confirmedWritten == false) -> conservative, keeps consecutive == 2.
        clock.advance(minutes: 1)
        let uncertainAuth = try await fixture.store.authorizeCheckIn(
            afterReject, instance: dev, prompt: "manual-uncertain",
            isAutomatic: false, maxAutomaticCheckIns: nil, now: clock.current
        )
        guard case let .authorized(auth2) = uncertainAuth else {
            Issue.record("Expected manual authorization")
            return
        }
        try await fixture.store.finishCheckIn(afterReject, authorization: auth2, written: true, confirmedWritten: false)
        let afterUncertain = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterUncertain.checkInCount == 3)
        #expect(afterUncertain.checkInPending == true)
        #expect(afterUncertain.consecutiveAutomaticCheckInCount == 2)

        // 3) Manual check-in confirmed written -> resets consecutiveAutomaticCheckInCount to explicit 0!
        clock.advance(minutes: 1)
        let confirmedAuth = try await fixture.store.authorizeCheckIn(
            afterUncertain, instance: dev, prompt: "manual-confirmed",
            isAutomatic: false, maxAutomaticCheckIns: nil, now: clock.current
        )
        guard case let .authorized(auth3) = confirmedAuth else {
            Issue.record("Expected manual authorization")
            return
        }
        try await fixture.store.finishCheckIn(afterUncertain, authorization: auth3, written: true, confirmedWritten: true)
        let afterConfirmed = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterConfirmed.checkInCount == 4)
        #expect(afterConfirmed.automaticCheckInCount == 2)
        #expect(afterConfirmed.consecutiveAutomaticCheckInCount == 0)
    }

    @Test
    func rollbackNeverClobbersConcurrentProgressOrNewTurn() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation

        // Start from 1 consecutive auto check-in.
        let seeded = try await fixture.store.update(runID: fixture.run.id) { exec in
            _ = try exec.beginCheckIn(invocationID: call.id, instance: dev, prompt: "auto-1", isAutomatic: true, maxAutomaticCheckIns: 4, now: clock.current)
            _ = try exec.observeStepTurn(
                invocationID: call.id, instance: dev,
                turn: .init(id: "auto-turn-1", transcriptPath: fixture.transcriptURL.path, prompt: "auto-1")
            )
        }
        let call1 = try #require(seeded.invocations.first)
        #expect(call1.automaticCheckInCount == 1 && call1.consecutiveAutomaticCheckInCount == 1)

        // Begin auto check-in #2 (pre-deducts auto=2, consecutive=2).
        clock.advance(minutes: 10)
        let authRes = try await fixture.store.authorizeCheckIn(
            call1, instance: dev, prompt: "auto-2",
            isAutomatic: true, maxAutomaticCheckIns: 4, now: clock.current
        )
        guard case let .authorized(auth) = authRes else {
            Issue.record("Expected authorization")
            return
        }

        // Before #2 finishes/rolls back, a concurrent independent human turn arrives -> resets consecutive to 0!
        _ = try await fixture.store.observeStepTurn(
            runID: fixture.run.id, invocationID: call.id, instance: dev,
            turn: .init(id: "human-turn-2", transcriptPath: fixture.transcriptURL.path, prompt: "human follow-up")
        )
        let midCall = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(midCall.consecutiveAutomaticCheckInCount == 0)

        // Now #2 is confirmed not written -> refunds total/auto counts, MUST NOT clobber consecutive back to 1!
        try await fixture.store.finishCheckIn(call1, authorization: auth, written: false, confirmedWritten: false)
        let finalCall = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(finalCall.checkInCount == 1)
        #expect(finalCall.automaticCheckInCount == 1)
        #expect(finalCall.consecutiveAutomaticCheckInCount == 0)
        #expect(finalCall.resultTurnID == "human-turn-2")
    }

    @Test
    func remoteManualCheckInResetsOnSuccessStaysConservativeOnUncertainAndReportsRollbackFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-remote-ci-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let localHostID = UUID()
        let remoteHostID = UUID()
        let roomID = UUID(uuidString: "00000000-0000-0000-0000-000000000022")!
        let start = Date()
        let clock = MutableClock(start)
        let ledgerURL = dir.appendingPathComponent("ledger.json")
        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: localHostID)

        let remoteWorker = AgentWorkflowInstance(
            hostID: remoteHostID, pluginID: "codex", processID: 501, processRuntimeID: "rt-rem",
            workspacePane: .init(serverID: "srv-rem", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%51", conversationID: "conv-rem", displayName: "Remote Dev", workingDirectory: "/work/rem",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        _ = try await store.reconcileRemote(hostID: remoteHostID, roomID: roomID, instances: [remoteWorker], scopedAgentIDs: [remoteWorker.agentID])

        let roleID = UUID()
        let node = AgentWorkflowNode(name: "Remote Work", agentInstanceID: roleID, completion: .explicit)
        var def = AgentWorkflowDefinition(
            name: "Remote Manual CheckIn",
            hostID: localHostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            participants: [.init(agentInstanceID: roleID, name: "Remote Dev")]
        )
        def.usesRoles = true
        let savedDef = try await store.saveDefinition(def, expectedRevision: nil)
        let startedRun = try await store.start(
            definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
            now: start, authorizationExpiresAt: start.addingTimeInterval(3_600),
            roleBindings: [roleID: remoteWorker.target], startRoomID: roomID
        )
        let seededRun = try await store.update(runID: startedRun.id) { exec in
            let call = try exec.prepareInvocation(nodeID: node.id, now: start)
            try exec.beginWriting(invocationID: call.id, instance: remoteWorker, now: start)
            try exec.didWrite(invocationID: call.id)
            try exec.accept(invocationID: call.id, instance: remoteWorker, nativeTurnID: "rem-t1", transcriptPath: "/work/rem/t.jsonl")
            _ = try exec.beginCheckIn(invocationID: call.id, instance: remoteWorker, prompt: "auto-1", isAutomatic: true, maxAutomaticCheckIns: 4, now: start.addingTimeInterval(1))
            _ = try exec.observeStepTurn(invocationID: call.id, instance: remoteWorker, turn: .init(id: "rem-t2", transcriptPath: "/work/rem/t.jsonl", prompt: "auto-1"))
        }
        let callID = try #require(seededRun.invocations.first?.id)

        enum RemoteMode { case uncertainError, notWrittenWithRollbackWriteFailure, succeed }
        let mode = Box<RemoteMode>(.uncertainError)
        let failures = Box<[String]>([])
        let remotePeer = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in .init(instances: [remoteWorker], homeDirectory: "/Users/rem") },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("unused") },
            controlInvocation: { _, _, _, _, _ in
                switch mode.value {
                case .uncertainError:
                    throw AgentWorkflowError("Relay transport timed out")
                case .notWrittenWithRollbackWriteFailure:
                    // Make ledger directory read-only so rollback commit fails and must be reported!
                    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
                    throw AgentWorkflowInputNotWritten(reason: "Composer rejected input")
                case .succeed:
                    return .init(
                        runID: startedRun.id,
                        invocationID: callID,
                        status: .running,
                        instance: remoteWorker,
                        nativeTurnID: "rem-t2",
                        transcriptPath: "/work/rem/t.jsonl",
                        hasAskedQuestion: false
                    )
                }
            },
            provisionRole: { _, _ in throw AgentWorkflowError("unused") },
            verifyCandidate: { _, _, _, _ in }
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: remotePeer,
            now: { clock.current },
            onFailure: { failures.value.append($0) }
        )

        // 1) Uncertain remote error -> consecutive remains 1 (conservative).
        let rev1 = try #require(try await store.snapshot().runs.first { $0.id == startedRun.id }?.revision)
        await #expect(throws: Error.self) {
            _ = try await service.checkInStep(runID: startedRun.id, invocationID: callID, expectedRevision: rev1)
        }
        let afterUncertain = try #require(try await store.snapshot().runs.first { $0.id == startedRun.id }?.invocations.first)
        #expect(afterUncertain.consecutiveAutomaticCheckInCount == 1)

        // 2) Confirmed remote success -> resets consecutive to explicit 0!
        clock.advance(minutes: 1)
        mode.value = .succeed
        let rev2 = try #require(try await store.snapshot().runs.first { $0.id == startedRun.id }?.revision)
        let afterSuccess = try await service.checkInStep(runID: startedRun.id, invocationID: callID, expectedRevision: rev2)
        let successCall = try #require(afterSuccess.invocations.first)
        #expect(successCall.consecutiveAutomaticCheckInCount == 0)

        // 3) Remote not-written + rollback persistence failure -> explicitly reported via onFailure and thrown error!
        clock.advance(minutes: 1)
        mode.value = .notWrittenWithRollbackWriteFailure
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let rev3 = try #require(try await store.snapshot().runs.first { $0.id == startedRun.id }?.revision)
        do {
            _ = try await service.checkInStep(runID: startedRun.id, invocationID: callID, expectedRevision: rev3)
            Issue.record("Expected rollback persistence error")
        } catch {
            #expect(error.localizedDescription.contains("rollback failed"))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        #expect(failures.value.contains { $0.contains("rolled-back workflow check-in state") })
    }

    @Test
    func legacyLedgerFallbackConsecutiveRestartsAndDelayedCheckInAdoption() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation
        let initialTurnID = try #require(call.resultTurnID)
        let ledgerURL = fixture.directory.appendingPathComponent("ledger.json")

        // Simulate legacy ledger: automaticCheckInCount = 2, consecutiveAutomaticCheckInCount omitted (nil).
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: call, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: initialTurnID, transcriptPath: fixture.transcriptURL.path, text: "waiting", hasPendingWork: true),
            hookStartedAt: clock.current
        ))
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var legacyArchive = try decoder.decode(AgentWorkflowArchive.self, from: Data(contentsOf: ledgerURL))
        legacyArchive.runs[0].invocations[0].checkInCount = 2
        legacyArchive.runs[0].invocations[0].automaticCheckInCount = 2
        legacyArchive.runs[0].invocations[0].consecutiveAutomaticCheckInCount = nil
        legacyArchive.runs[0].invocations[0].lastCheckInAt = clock.current
        try encoder.encode(legacyArchive).write(to: ledgerURL)

        // Restart #1: fresh store + fresh service.
        let store1 = AgentWorkflowStore(fileURL: ledgerURL, hostID: fixture.hostID)
        let loaded1 = try #require(try await store1.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(loaded1.consecutiveAutomaticCheckInCount == nil)
        #expect(loaded1.effectiveConsecutiveAutomaticCheckInCount == 2)

        let sentCount = Box(0)
        func makeService(for store: AgentWorkflowStore) -> AgentWorkflowService {
            AgentWorkflowService(
                store: store,
                scan: { _ in
                    var obs = AgentWorkflowObservation(dev)
                    obs.readiness = .busy
                    return [obs]
                },
                schedule: { _ in },
                performCheckIn: { inv, inst, req in
                    switch try await store.authorizeCheckIn(
                        inv, instance: inst, prompt: "restart-ci",
                        isAutomatic: req.isAutomatic,
                        maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                        hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                        expectedTurn: req.expectedTurn,
                        now: req.now
                    ) {
                    case let .authorized(auth):
                        sentCount.value += 1
                        try await store.finishCheckIn(inv, authorization: auth, written: true)
                        return .sent
                    case .stale:
                        return .stale
                    case .superseded:
                        return .superseded
                    }
                },
                now: { clock.current },
                stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
            )
        }

        // First scan after Restart #1 establishes baseline without resetting consecutive == 2.
        let service1 = makeService(for: store1)
        try await service1.checkActiveRuns()
        clock.advance(minutes: 10)
        try await service1.checkActiveRuns()
        #expect(sentCount.value == 0)

        // Restart #2 (consecutive restart before threshold): fresh store + fresh service.
        let store2 = AgentWorkflowStore(fileURL: ledgerURL, hostID: fixture.hostID)
        let service2 = makeService(for: store2)
        try await service2.checkActiveRuns()
        // Must wait full 4x backoff (20m) from restart baseline, never falsely reset!
        clock.advance(minutes: 19)
        try await service2.checkActiveRuns()
        #expect(sentCount.value == 0)
        clock.advance(minutes: 1)
        try await service2.checkActiveRuns()
        #expect(sentCount.value == 1)

        let afterCheckIn3 = try #require(try await store2.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterCheckIn3.automaticCheckInCount == 3)
        #expect(afterCheckIn3.consecutiveAutomaticCheckInCount == 3)

        // Delayed check-in adoption after Turn 1 failure preserves consecutive == 3 (does NOT reset).
        _ = try await store2.update(runID: fixture.run.id) { exec in
            try exec.fail(invocationID: call.id, instance: dev, nativeTurnID: initialTurnID, reason: "transient failure")
            let adopted = try exec.adoptDelayedCheckInAfterFailure(
                invocationID: call.id,
                instance: dev,
                turn: .init(id: "adopted-ci-turn", transcriptPath: fixture.transcriptURL.path, prompt: "restart-ci")
            )
            #expect(adopted)
        }
        let afterAdopt = try #require(try await store2.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterAdopt.status == .running)
        #expect(afterAdopt.consecutiveAutomaticCheckInCount == 3)

        // Reopening a stopped turn with a non-check-in human continuation resets consecutive to explicit 0 and persists across reload!
        _ = try await store2.update(runID: fixture.run.id) { exec in
            try exec.stopStepTurn(invocationID: call.id, turnID: "adopted-ci-turn")
            _ = try exec.observeStepTurn(
                invocationID: call.id,
                instance: dev,
                turn: .init(id: "adopted-ci-turn", transcriptPath: fixture.transcriptURL.path, prompt: "human continuation"),
                confirmsContinuation: true
            )
        }
        let store3 = AgentWorkflowStore(fileURL: ledgerURL, hostID: fixture.hostID)
        let afterReopenReload = try #require(try await store3.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterReopenReload.consecutiveAutomaticCheckInCount == 0)
        #expect(afterReopenReload.effectiveConsecutiveAutomaticCheckInCount == 0)
        #expect(afterReopenReload.automaticCheckInCount == 3)
    }

    // MARK: - Review Round 1 Regressions (R1-R5)

    @Test
    func r1DuplicateBackgroundStopWithDifferentWriterReadinessDoesNotDoubleCount() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation
        let initialTurnID = try #require(call.resultTurnID)
        let prompt = "r1-check-in"
        let sentCount = Box(0)

        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: call, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: initialTurnID, transcriptPath: fixture.transcriptURL.path, text: "waiting", hasPendingWork: true),
            hookStartedAt: clock.current
        ))

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                switch try await fixture.store.authorizeCheckIn(
                    inv, instance: inst, prompt: prompt,
                    isAutomatic: req.isAutomatic,
                    maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn,
                    now: req.now
                ) {
                case let .authorized(auth):
                    sentCount.value += 1
                    try await fixture.store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )

        try await service.checkActiveRuns()
        clock.advance(minutes: 5)
        try await service.checkActiveRuns()
        #expect(sentCount.value == 1)

        // Check-in reply turn accepted.
        let replyTurnID = "r1-reply-1"
        _ = try await fixture.store.observeStepTurn(
            runID: fixture.run.id, invocationID: call.id, instance: dev,
            turn: .init(id: replyTurnID, transcriptPath: fixture.transcriptURL.path, prompt: prompt)
        )
        let activeCall = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        let stopAt = clock.current
        let stopEvent = PluginWorkflowEvent(
            kind: .stopCandidate, nativeTurnID: replyTurnID,
            transcriptPath: fixture.transcriptURL.path, text: "Still running", hasPendingWork: true
        )

        // Record the exact same Stop twice with different writer readiness (.ready then .busy),
        // matching buffered continuation persistence followed by live inspection recording.
        var readyWriter = dev
        readyWriter.readiness = .ready
        var busyWriter = dev
        busyWriter.readiness = .busy
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: activeCall, instance: readyWriter, candidate: stopEvent, hookStartedAt: stopAt
        ))
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: activeCall, instance: busyWriter, candidate: stopEvent, hookStartedAt: stopAt
        ))
        let receipt = try #require(try await fixture.store.snapshot().pendingReceipts?[call.id])
        #expect((receipt.continuationCompletions ?? []).filter { $0.event.nativeTurnID == replyTurnID }.count == 2)

        // First poll MUST treat the duplicate writer entries as a single Stop and keep consecutive == 1!
        try await service.checkActiveRuns()
        let afterPoll = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterPoll.consecutiveAutomaticCheckInCount == 1)

        // Next check-in still waits full 2x backoff (10m), not 1x (5m).
        clock.advance(minutes: 5)
        try await service.checkActiveRuns()
        #expect(sentCount.value == 1)

        // A genuinely later Stop resets consecutive to 0 cleanly.
        clock.advance(minutes: 1)
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: afterPoll, instance: busyWriter,
            candidate: .init(kind: .stopCandidate, nativeTurnID: replyTurnID, transcriptPath: fixture.transcriptURL.path, text: "Next batch", hasPendingWork: true),
            hookStartedAt: clock.current
        ))
        try await service.checkActiveRuns()
        let afterRealWake = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterRealWake.consecutiveAutomaticCheckInCount == 0)
    }

    @Test
    func r2TrailingFlushWithinGraceObservedOnLaterPollDoesNotReset() async throws {
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation
        let initialTurnID = try #require(call.resultTurnID)
        let prompt = "r2-check-in"

        try FileManager.default.setAttributes([.modificationDate: clock.current], ofItemAtPath: fixture.transcriptURL.path)
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: call, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: initialTurnID, transcriptPath: fixture.transcriptURL.path, text: "waiting", hasPendingWork: true),
            hookStartedAt: clock.current
        ))

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                switch try await fixture.store.authorizeCheckIn(
                    inv, instance: inst, prompt: prompt,
                    isAutomatic: req.isAutomatic,
                    maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn,
                    now: req.now
                ) {
                case let .authorized(auth):
                    try await fixture.store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )

        // Baseline + 5m -> check-in #1.
        try await service.checkActiveRuns()
        clock.advance(minutes: 5)
        try await service.checkActiveRuns()

        // Check-in #1 settles at t0 (mtime = t0).
        let replyTurnID = "r2-reply"
        _ = try await fixture.store.observeStepTurn(
            runID: fixture.run.id, invocationID: call.id, instance: dev,
            turn: .init(id: replyTurnID, transcriptPath: fixture.transcriptURL.path, prompt: prompt)
        )
        let activeCall = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        try FileManager.default.setAttributes([.modificationDate: clock.current], ofItemAtPath: fixture.transcriptURL.path)
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: activeCall, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: replyTurnID, transcriptPath: fixture.transcriptURL.path, text: "Still running", hasPendingWork: true),
            hookStartedAt: clock.current
        ))
        try await service.checkActiveRuns()

        // Poll at +10s (no change).
        clock.advance(seconds: 10)
        try await service.checkActiveRuns()

        // Trailing flush happens at +12s (within 15s of Stop), but is not observed until the +20s poll!
        clock.advance(seconds: 2)
        let flushTime = clock.current
        let originalData = try Data(contentsOf: fixture.transcriptURL)
        try (originalData + Data("{\"trailing\":true}\n".utf8)).write(to: fixture.transcriptURL)
        try FileManager.default.setAttributes([.modificationDate: flushTime], ofItemAtPath: fixture.transcriptURL.path)

        clock.advance(seconds: 8) // now +20s (>= 15s poll elapsed, but write mtime is +12s < 15s!)
        try await service.checkActiveRuns()
        let afterDelayedPoll = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterDelayedPoll.consecutiveAutomaticCheckInCount == 1)

        // Real post-grace growth at +60s (both poll and mtime elapsed >= 15s) DOES reset to 0.
        clock.advance(seconds: 40)
        let realWakeData = try Data(contentsOf: fixture.transcriptURL)
        try (realWakeData + Data("{\"wakeup\":true}\n".utf8)).write(to: fixture.transcriptURL)
        try FileManager.default.setAttributes([.modificationDate: clock.current], ofItemAtPath: fixture.transcriptURL.path)
        try await service.checkActiveRuns()
        let afterRealWake = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterRealWake.consecutiveAutomaticCheckInCount == 0)

        // Round 2 R2 regression: continuous 10s appends after Stop settle MUST NOT keep pushing out the 15s grace anchor!
        let contFixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: contFixture.directory) }
        let contClock = contFixture.clock
        let contDev = contFixture.developer
        let contCall = contFixture.invocation
        let contSent = Box(0)

        let contSeeded = try await contFixture.store.update(runID: contFixture.run.id) { exec in
            for idx in 1...2 {
                _ = try exec.beginCheckIn(invocationID: contCall.id, instance: contDev, prompt: prompt, isAutomatic: true, maxAutomaticCheckIns: 4, now: contClock.current)
                _ = try exec.observeStepTurn(invocationID: contCall.id, instance: contDev, turn: .init(id: "r2-cont-\(idx)", transcriptPath: contFixture.transcriptURL.path, prompt: prompt))
                contClock.advance(minutes: 1)
            }
        }
        let contSeededCall = try #require(contSeeded.invocations.first)
        try FileManager.default.setAttributes([.modificationDate: contClock.current], ofItemAtPath: contFixture.transcriptURL.path)
        _ = try await contFixture.store.recordCompletionEvidence(.init(
            runID: contFixture.run.id, invocation: contSeededCall, instance: contDev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "r2-cont-2", transcriptPath: contFixture.transcriptURL.path, text: "Still running", hasPendingWork: true),
            hookStartedAt: contClock.current
        ))

        let contService = AgentWorkflowService(
            store: contFixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(contDev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                switch try await contFixture.store.authorizeCheckIn(
                    inv, instance: inst, prompt: prompt,
                    isAutomatic: req.isAutomatic,
                    maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn,
                    now: req.now
                ) {
                case let .authorized(auth):
                    contSent.value += 1
                    try await contFixture.store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { contClock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )

        // Establish settled baseline at t = 0s (consecutive == 2).
        try await contService.checkActiveRuns()

        // First append at +10s is still within 15s grace -> absorbed, consecutive stays 2.
        contClock.advance(seconds: 10)
        let append1 = try Data(contentsOf: contFixture.transcriptURL) + Data("{\"step\":1}\n".utf8)
        try append1.write(to: contFixture.transcriptURL)
        try FileManager.default.setAttributes([.modificationDate: contClock.current], ofItemAtPath: contFixture.transcriptURL.path)
        try await contService.checkActiveRuns()
        #expect(try await contFixture.store.snapshot().runs.first { $0.id == contFixture.run.id }?.invocations.first?.consecutiveAutomaticCheckInCount == 2)

        // Second append at +20s (10s later, 20s since original settle) crosses the fixed 15s anchor -> resets to 0!
        contClock.advance(seconds: 10)
        let append2 = try Data(contentsOf: contFixture.transcriptURL) + Data("{\"step\":2}\n".utf8)
        try append2.write(to: contFixture.transcriptURL)
        try FileManager.default.setAttributes([.modificationDate: contClock.current], ofItemAtPath: contFixture.transcriptURL.path)
        try await contService.checkActiveRuns()
        let afterContProgress = try #require(try await contFixture.store.snapshot().runs.first { $0.id == contFixture.run.id }?.invocations.first)
        #expect(afterContProgress.consecutiveAutomaticCheckInCount == 0)

        // Subsequent hang fires check-in at 1x (5m), NOT 4x (20m).
        contClock.advance(minutes: 5)
        try await contService.checkActiveRuns()
        #expect(contSent.value == 1)
    }

    @Test
    func r3ProgressDuringSendStaleAndStallRecheckIsNotSwallowed() async throws {
        // 1) Progress arriving during performCheckIn causes `.stale` -> MUST immediately reset consecutive to 0
        // so next hang checks in at 1x (5m), not 4x (20m).
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation
        let prompt = "r3-check-in"
        let sentCount = Box(0)
        let injectProgressOnNextSend = Box(false)

        // Seed 2 consecutive automatic check-ins + settled background Stop baseline.
        let seeded = try await fixture.store.update(runID: fixture.run.id) { exec in
            for idx in 1...2 {
                _ = try exec.beginCheckIn(invocationID: call.id, instance: dev, prompt: prompt, isAutomatic: true, maxAutomaticCheckIns: 4, now: clock.current)
                _ = try exec.observeStepTurn(invocationID: call.id, instance: dev, turn: .init(id: "r3-turn-\(idx)", transcriptPath: fixture.transcriptURL.path, prompt: prompt))
                clock.advance(minutes: 1)
            }
        }
        let seededCall = try #require(seeded.invocations.first)
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: seededCall, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "r3-turn-2", transcriptPath: fixture.transcriptURL.path, text: "Still running", hasPendingWork: true),
            hookStartedAt: clock.current
        ))

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                if injectProgressOnNextSend.value {
                    injectProgressOnNextSend.value = false
                    // Concurrent genuine background wakeup arrives during send verification!
                    _ = try await fixture.store.recordCompletionEvidence(.init(
                        runID: fixture.run.id, invocation: inv, instance: inst,
                        candidate: .init(kind: .stopCandidate, nativeTurnID: "r3-turn-2", transcriptPath: fixture.transcriptURL.path, text: "Batch completed", hasPendingWork: true),
                        hookStartedAt: clock.current
                    ))
                }
                switch try await fixture.store.authorizeCheckIn(
                    inv, instance: inst, prompt: prompt,
                    isAutomatic: req.isAutomatic,
                    maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn,
                    now: req.now
                ) {
                case let .authorized(auth):
                    sentCount.value += 1
                    try await fixture.store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )

        // Establish settled baseline at consecutive == 2.
        try await service.checkActiveRuns()
        // Advance 20m (4x backoff) -> performCheckIn runs, concurrent Stop causes `.stale`,
        // and `.stale` reconciliation MUST evaluate the new Stop and reset consecutive to 0!
        injectProgressOnNextSend.value = true
        clock.advance(minutes: 20)
        try await service.checkActiveRuns()
        #expect(sentCount.value == 0)
        let afterStale = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterStale.consecutiveAutomaticCheckInCount == 0)

        // Subsequent hang now fires check-in at 1x (5m), NOT 4x (20m)!
        clock.advance(minutes: 5)
        try await service.checkActiveRuns()
        #expect(sentCount.value == 1)

        // 2) Progress arriving during `recordStall` re-check (after consecutive cap exhausted) is ALSO evaluated and resets consecutive to 0!
        let fixture2 = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture2.directory) }
        let clock2 = fixture2.clock
        let dev2 = fixture2.developer
        let call2 = fixture2.invocation
        let seeded2 = try await fixture2.store.update(runID: fixture2.run.id) { exec in
            for idx in 1...2 {
                _ = try exec.beginCheckIn(invocationID: call2.id, instance: dev2, prompt: prompt, isAutomatic: true, maxAutomaticCheckIns: 2, now: clock2.current)
                _ = try exec.observeStepTurn(invocationID: call2.id, instance: dev2, turn: .init(id: "r3b-turn-\(idx)", transcriptPath: fixture2.transcriptURL.path, prompt: prompt))
                clock2.advance(minutes: 1)
            }
        }
        let seededCall2 = try #require(seeded2.invocations.first)
        try FileManager.default.setAttributes([.modificationDate: clock2.current], ofItemAtPath: fixture2.transcriptURL.path)
        _ = try await fixture2.store.recordCompletionEvidence(.init(
            runID: fixture2.run.id, invocation: seededCall2, instance: dev2,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "r3b-turn-2", transcriptPath: fixture2.transcriptURL.path, text: "Still running", hasPendingWork: true),
            hookStartedAt: clock2.current
        ))

        let sampleCallIndex = Box(0)
        let service2 = AgentWorkflowService(
            store: fixture2.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev2)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            sampleActivity: { invocation, _, fingerprint in
                sampleCallIndex.value += 1
                // Call 1 = baseline, Call 2 = 5m silence tick, Call 3 = recordStall re-check!
                if sampleCallIndex.value == 3 {
                    let existing = (try? Data(contentsOf: fixture2.transcriptURL)) ?? Data()
                    try? (existing + Data("{\"progress_during_stall_recheck\":true}\n".utf8)).write(to: fixture2.transcriptURL)
                    try? FileManager.default.setAttributes([.modificationDate: clock2.current], ofItemAtPath: fixture2.transcriptURL.path)
                }
                let stats = AgentWorkflowActivitySample.transcriptStats(atPath: invocation.resultTranscriptPath)
                return AgentWorkflowActivitySample(
                    transcriptByteCount: stats.byteCount,
                    transcriptModifiedAt: stats.modifiedAt,
                    transcriptFileID: stats.fileID,
                    stateFingerprint: fingerprint
                )
            },
            now: { clock2.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 2) }
        )

        try await service2.checkActiveRuns() // sample #1 (baseline, consecutive=2)
        clock2.advance(minutes: 5)
        try await service2.checkActiveRuns() // sample #2 -> enters recordStall -> sample #3 injects post-grace growth!
        let afterRecheck = try #require(try await fixture2.store.snapshot().runs.first { $0.id == fixture2.run.id }?.invocations.first)
        #expect(afterRecheck.stalledSince == nil)
        #expect(afterRecheck.consecutiveAutomaticCheckInCount == 0)

        // 3) Round 2 R3 regression: manual `checkInStep` encountering `.stale` due to concurrent background Stop
        //    MUST NOT delete the tracker or swallow independent progress -> 0 writes, consecutive resets to 0, next auto check-in at 5m!
        let fixture3 = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture3.directory) }
        let clock3 = fixture3.clock
        let dev3 = fixture3.developer
        let call3 = fixture3.invocation
        let writes3 = Box(0)
        let injectStopOnManualCheckIn = Box(false)

        let seeded3 = try await fixture3.store.update(runID: fixture3.run.id) { exec in
            for idx in 1...2 {
                _ = try exec.beginCheckIn(invocationID: call3.id, instance: dev3, prompt: prompt, isAutomatic: true, maxAutomaticCheckIns: 4, now: clock3.current)
                _ = try exec.observeStepTurn(invocationID: call3.id, instance: dev3, turn: .init(id: "r3c-turn-\(idx)", transcriptPath: fixture3.transcriptURL.path, prompt: prompt))
                clock3.advance(minutes: 1)
            }
        }
        let seededCall3 = try #require(seeded3.invocations.first)
        _ = try await fixture3.store.recordCompletionEvidence(.init(
            runID: fixture3.run.id, invocation: seededCall3, instance: dev3,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "r3c-turn-2", transcriptPath: fixture3.transcriptURL.path, text: "Still running", hasPendingWork: true),
            hookStartedAt: clock3.current
        ))

        let service3 = AgentWorkflowService(
            store: fixture3.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev3)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            performCheckIn: { inv, inst, req in
                if injectStopOnManualCheckIn.value {
                    injectStopOnManualCheckIn.value = false
                    _ = try await fixture3.store.recordCompletionEvidence(.init(
                        runID: fixture3.run.id, invocation: inv, instance: inst,
                        candidate: .init(kind: .stopCandidate, nativeTurnID: "r3c-turn-2", transcriptPath: fixture3.transcriptURL.path, text: "Batch finished", hasPendingWork: true),
                        hookStartedAt: clock3.current
                    ))
                }
                switch try await fixture3.store.authorizeCheckIn(
                    inv, instance: inst, prompt: prompt,
                    isAutomatic: req.isAutomatic,
                    maxAutomaticCheckIns: req.maxAutomaticCheckIns,
                    hardMaxAutomaticCheckIns: req.hardMaxAutomaticCheckIns,
                    expectedTurn: req.expectedTurn,
                    now: req.now
                ) {
                case let .authorized(auth):
                    writes3.value += 1
                    try await fixture3.store.finishCheckIn(inv, authorization: auth, written: true)
                    return .sent
                case .stale:
                    return .stale
                case .superseded:
                    return .superseded
                }
            },
            now: { clock3.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )

        // Establish settled background Stop baseline at consecutive == 2.
        try await service3.checkActiveRuns()
        clock3.advance(minutes: 2)
        injectStopOnManualCheckIn.value = true
        let rev3 = try #require(try await fixture3.store.snapshot().runs.first { $0.id == fixture3.run.id }?.revision)
        await #expect(throws: Error.self) {
            _ = try await service3.checkInStep(runID: fixture3.run.id, invocationID: call3.id, expectedRevision: rev3)
        }
        #expect(writes3.value == 0)
        let afterManualStale = try #require(try await fixture3.store.snapshot().runs.first { $0.id == fixture3.run.id }?.invocations.first)
        #expect(afterManualStale.consecutiveAutomaticCheckInCount == 0)

        // Next stall resumes automatic check-in at 1x (5m), NOT 4x (20m).
        clock3.advance(minutes: 5)
        try await service3.checkActiveRuns()
        #expect(writes3.value == 1)
    }

    @Test
    func r4SamePathLargerReplacementAndUnreadableFirstSampleRecovery() async throws {
        // 1) Background wait: atomic replacement with LARGER file (new inode) at the exact same path MUST NOT reset consecutive;
        //    and when initial Stop settle could not stat the file (nil), becoming readable backfills baseline so subsequent real growth resets!
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation
        let prompt = "r4-bg"

        let seeded = try await fixture.store.update(runID: fixture.run.id) { exec in
            _ = try exec.beginCheckIn(invocationID: call.id, instance: dev, prompt: prompt, isAutomatic: true, maxAutomaticCheckIns: 4, now: clock.current)
            _ = try exec.observeStepTurn(invocationID: call.id, instance: dev, turn: .init(id: "r4-turn-1", transcriptPath: fixture.transcriptURL.path, prompt: prompt))
        }
        let seededCall = try #require(seeded.invocations.first)
        try FileManager.default.setAttributes([.modificationDate: clock.current], ofItemAtPath: fixture.transcriptURL.path)
        _ = try await fixture.store.recordCompletionEvidence(.init(
            runID: fixture.run.id, invocation: seededCall, instance: dev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "r4-turn-1", transcriptPath: fixture.transcriptURL.path, text: "Still running", hasPendingWork: true),
            hookStartedAt: clock.current
        ))

        let service = AgentWorkflowService(
            store: fixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(dev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            now: { clock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )

        // Baseline captured with original inode.
        try await service.checkActiveRuns()

        // Atomically replace transcript at the SAME path with a LARGER file (different inode) past 15s grace -> MUST NOT reset!
        clock.advance(minutes: 2)
        let replacementURL = fixture.directory.appendingPathComponent("replacement-larger.jsonl")
        let largerPayload = Data(String(repeating: "{\"replaced\":true}\n", count: 20).utf8)
        try largerPayload.write(to: replacementURL)
        try FileManager.default.setAttributes([.modificationDate: clock.current], ofItemAtPath: replacementURL.path)
        _ = try FileManager.default.replaceItemAt(fixture.transcriptURL, withItemAt: replacementURL)
        try FileManager.default.setAttributes([.modificationDate: clock.current], ofItemAtPath: fixture.transcriptURL.path)
        try await service.checkActiveRuns()

        let afterReplacement = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(afterReplacement.consecutiveAutomaticCheckInCount == 1)

        // 2) Foreground mode: repeated larger atomic replacements across >= 10m MUST NOT reset consecutive!
        let fgFixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fgFixture.directory) }
        let fgClock = fgFixture.clock
        let fgDev = fgFixture.developer
        let fgCall = fgFixture.invocation
        _ = try await fgFixture.store.update(runID: fgFixture.run.id) { exec in
            _ = try exec.beginCheckIn(invocationID: fgCall.id, instance: fgDev, prompt: "r4-fg", isAutomatic: true, maxAutomaticCheckIns: 4, now: fgClock.current)
            _ = try exec.observeStepTurn(invocationID: fgCall.id, instance: fgDev, turn: .init(id: "r4-fg-turn", transcriptPath: fgFixture.transcriptURL.path, prompt: "r4-fg"))
        }
        let fgService = AgentWorkflowService(
            store: fgFixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(fgDev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            now: { fgClock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )
        try await fgService.checkActiveRuns()
        for step in 1...4 {
            fgClock.advance(minutes: 4)
            let tmp = fgFixture.directory.appendingPathComponent("fg-replace-\(step).jsonl")
            try Data(String(repeating: "x", count: step * 200).utf8).write(to: tmp)
            _ = try FileManager.default.replaceItemAt(fgFixture.transcriptURL, withItemAt: tmp)
            try await fgService.checkActiveRuns()
        }
        let afterFgReplacements = try #require(try await fgFixture.store.snapshot().runs.first { $0.id == fgFixture.run.id }?.invocations.first)
        #expect(afterFgReplacements.consecutiveAutomaticCheckInCount == 1)

        // 3) Background wait: initial Stop settle has unreadable transcript (attributesOfItem returns nil);
        //    becoming readable backfills baseline without resetting, then real growth past grace resets to 0!
        let missingDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r4-missing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: missingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: missingDir) }
        let missingTranscript = missingDir.appendingPathComponent("delayed.jsonl")

        let recFixture = try await makeFixture(completion: .explicit, readiness: .busy, transcriptPath: missingTranscript.path)
        defer { try? FileManager.default.removeItem(at: recFixture.directory) }
        // Remove file before settling so initial sample yields nil stats!
        try? FileManager.default.removeItem(at: missingTranscript)
        let recClock = recFixture.clock
        let recDev = recFixture.developer
        let recCall = recFixture.invocation

        let recSeeded = try await recFixture.store.update(runID: recFixture.run.id) { exec in
            _ = try exec.beginCheckIn(invocationID: recCall.id, instance: recDev, prompt: "r4-rec", isAutomatic: true, maxAutomaticCheckIns: 4, now: recClock.current)
            _ = try exec.observeStepTurn(invocationID: recCall.id, instance: recDev, turn: .init(id: "r4-rec-turn", transcriptPath: missingTranscript.path, prompt: "r4-rec"))
        }
        let recSeededCall = try #require(recSeeded.invocations.first)
        _ = try await recFixture.store.recordCompletionEvidence(.init(
            runID: recFixture.run.id, invocation: recSeededCall, instance: recDev,
            candidate: .init(kind: .stopCandidate, nativeTurnID: "r4-rec-turn", transcriptPath: missingTranscript.path, text: "Still running", hasPendingWork: true),
            hookStartedAt: recClock.current
        ))

        let recService = AgentWorkflowService(
            store: recFixture.store,
            scan: { _ in
                var obs = AgentWorkflowObservation(recDev)
                obs.readiness = .busy
                return [obs]
            },
            schedule: { _ in },
            now: { recClock.current },
            stallConfiguration: { .init(isEnabled: true, backgroundSilenceSeconds: 300, generalSilenceSeconds: 600, maxCheckIns: 4) }
        )

        // First poll: file missing -> settled with nil byteCount.
        try await recService.checkActiveRuns()

        // File recovers readable -> backfills baseline ONLY (must NOT reset yet!).
        recClock.advance(minutes: 1)
        try Data("{\"initial\":1}\n".utf8).write(to: missingTranscript)
        try FileManager.default.setAttributes([.modificationDate: recClock.current], ofItemAtPath: missingTranscript.path)
        try await recService.checkActiveRuns()
        let afterReadable = try #require(try await recFixture.store.snapshot().runs.first { $0.id == recFixture.run.id }?.invocations.first)
        #expect(afterReadable.consecutiveAutomaticCheckInCount == 1)

        // Subsequent genuine append to the SAME file past 15s grace -> MUST reset to 0!
        recClock.advance(minutes: 1)
        let handle = try FileHandle(forWritingTo: missingTranscript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"real_wakeup\":2}\n".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: recClock.current], ofItemAtPath: missingTranscript.path)
        try await recService.checkActiveRuns()
        let afterRealAppend = try #require(try await recFixture.store.snapshot().runs.first { $0.id == recFixture.run.id }?.invocations.first)
        #expect(afterRealAppend.consecutiveAutomaticCheckInCount == 0)
    }

    @Test
    func r5ManualCheckInConfirmedAfterDelayedFailurePreservesResetAcrossAdoption() async throws {
        // 1) Confirmed manual write racing with delayed failure of original turn -> adopted turn MUST have consecutive == 0.
        let fixture = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = fixture.clock
        let dev = fixture.developer
        let call = fixture.invocation

        let seeded = try await fixture.store.update(runID: fixture.run.id) { exec in
            for idx in 1...2 {
                _ = try exec.beginCheckIn(invocationID: call.id, instance: dev, prompt: "auto-\(idx)", isAutomatic: true, maxAutomaticCheckIns: 4, now: clock.current)
                _ = try exec.observeStepTurn(invocationID: call.id, instance: dev, turn: .init(id: "r5-turn-\(idx)", transcriptPath: fixture.transcriptURL.path, prompt: "auto-\(idx)"))
                clock.advance(minutes: 1)
            }
        }
        let seededCall = try #require(seeded.invocations.first)
        #expect(seededCall.consecutiveAutomaticCheckInCount == 2)

        let manualPrompt = "manual-r5-check-in"
        let authRes = try await fixture.store.authorizeCheckIn(
            seededCall, instance: dev, prompt: manualPrompt,
            isAutomatic: false, maxAutomaticCheckIns: nil, now: clock.current
        )
        guard case let .authorized(auth) = authRes else {
            Issue.record("Expected manual authorization")
            return
        }

        // Delayed failure for the previous turn commits BEFORE finishCheckIn!
        _ = try await fixture.store.update(runID: fixture.run.id) { exec in
            try exec.fail(invocationID: call.id, instance: dev, nativeTurnID: "r5-turn-2", reason: "transient failure")
        }

        // Terminal write confirmed -> finishCheckIn MUST reset consecutive to 0 even though status is currently `.failed` with matching pendingCheckInPrompt.
        try await fixture.store.finishCheckIn(seededCall, authorization: auth, written: true, confirmedWritten: true)

        // Delayed check-in adoption restores `.running` on the manual check-in turn -> consecutive MUST remain 0!
        _ = try await fixture.store.update(runID: fixture.run.id) { exec in
            let adopted = try exec.adoptDelayedCheckInAfterFailure(
                invocationID: call.id,
                instance: dev,
                turn: .init(id: "r5-adopted-manual", transcriptPath: fixture.transcriptURL.path, prompt: manualPrompt)
            )
            #expect(adopted)
        }
        let recovered = try #require(try await fixture.store.snapshot().runs.first { $0.id == fixture.run.id }?.invocations.first)
        #expect(recovered.status == .running)
        #expect(recovered.consecutiveAutomaticCheckInCount == 0)
        #expect(recovered.automaticCheckInCount == 2)

        // 2) Negative control: uncertain manual write (confirmedWritten == false) + delayed failure + adoption stays conservative (consecutive stays 2)!
        let fixture2 = try await makeFixture(completion: .explicit, readiness: .busy)
        defer { try? FileManager.default.removeItem(at: fixture2.directory) }
        let clock2 = fixture2.clock
        let dev2 = fixture2.developer
        let call2 = fixture2.invocation
        let seeded2 = try await fixture2.store.update(runID: fixture2.run.id) { exec in
            for idx in 1...2 {
                _ = try exec.beginCheckIn(invocationID: call2.id, instance: dev2, prompt: "auto-\(idx)", isAutomatic: true, maxAutomaticCheckIns: 4, now: clock2.current)
                _ = try exec.observeStepTurn(invocationID: call2.id, instance: dev2, turn: .init(id: "r5b-turn-\(idx)", transcriptPath: fixture2.transcriptURL.path, prompt: "auto-\(idx)"))
                clock2.advance(minutes: 1)
            }
        }
        let seededCall2 = try #require(seeded2.invocations.first)
        let authRes2 = try await fixture2.store.authorizeCheckIn(
            seededCall2, instance: dev2, prompt: manualPrompt,
            isAutomatic: false, maxAutomaticCheckIns: nil, now: clock2.current
        )
        guard case let .authorized(auth2) = authRes2 else {
            Issue.record("Expected manual authorization")
            return
        }
        _ = try await fixture2.store.update(runID: fixture2.run.id) { exec in
            try exec.fail(invocationID: call2.id, instance: dev2, nativeTurnID: "r5b-turn-2", reason: "transient failure")
        }
        try await fixture2.store.finishCheckIn(seededCall2, authorization: auth2, written: true, confirmedWritten: false)
        _ = try await fixture2.store.update(runID: fixture2.run.id) { exec in
            let adopted = try exec.adoptDelayedCheckInAfterFailure(
                invocationID: call2.id,
                instance: dev2,
                turn: .init(id: "r5b-adopted-manual", transcriptPath: fixture2.transcriptURL.path, prompt: manualPrompt)
            )
            #expect(adopted)
        }
        let conservative = try #require(try await fixture2.store.snapshot().runs.first { $0.id == fixture2.run.id }?.invocations.first)
        #expect(conservative.status == .running)
        #expect(conservative.consecutiveAutomaticCheckInCount == 2)
    }
}
