import ConcurrencyExtras
import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentWorkflowTerminalTransportTests {
    private struct Fixture {
        let root: URL
        let store: AgentWorkflowStore
        let instance: AgentWorkflowInstance
        let invocation: AgentWorkflowInvocation
    }

    private func fixture(text: String = "Initial task", attachments: [UUID] = [], selection: AgentModelSelection? = nil) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-input-test-\(UUID())")
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let instances = try await store.reconcile([.init(
            pluginID: "codex", processID: 42, processRuntimeID: "42:1:0",
            workspacePane: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "test", displayName: "Agent", workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )])
        let instance = try #require(instances.first)
        let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instance.id, modelSelection: selection)
        let definition = try await store.saveDefinition(.init(name: "Test", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: text, attachmentIDs: attachments)), expectedRevision: nil)
        let run = try await store.start(definitionID: definition.id, expectedRevision: 1, requestID: UUID(), now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let updated = try await store.update(runID: run.id) { _ = try $0.prepareInvocation(nodeID: node.id, now: Date()) }
        return try Fixture(root: root, store: store, instance: instance, invocation: #require(updated.invocations.first))
    }

    private func markWriting(_ fixture: Fixture) async throws {
        try await fixture.store.update(runID: fixture.invocation.delivery.runID) {
            try $0.beginWriting(invocationID: fixture.invocation.id, instance: fixture.instance, now: Date())
        }
    }

    @Test(arguments: ["before-prepare", "after-prepare", "manual-continue"])
    func automaticRecoveryRetainsItsOriginalHumanInputClaim(scenario: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let gate = AgentWorkflowInputGate(), writes = LockIsolated(0)
        let delivery = AgentWorkflowTerminalTransport(store: f.store, gate: gate, temporaryDirectory: f.root.appendingPathComponent("input"), inspect: { $0 }, submit: { _, _, _, validate, _ in
            try validate { writes.withValue { $0 += 1 } }
        }, onFailure: { Issue.record("\($0)") })
        let paused = try await f.store.update(runID: f.invocation.delivery.runID) { $0.pause(reason: "Recovering the Agent") }
        let input = AgentWorkflowStore.AutomaticInput(instance: f.instance, claim: gate.claim(paneID: f.instance.paneID))
        let run = try await f.store.resume(runID: paused.id, expectedRevision: paused.revision, roundLimit: nil, now: Date(), automaticInputs: [f.invocation.nodeID: input])
        if scenario == "after-prepare" {
            try await delivery.transport.prepare(f.invocation, f.instance)
        }
        try await gate.human(paneID: f.instance.paneID) { }
        if scenario == "manual-continue" {
            _ = try await f.store.update(runID: run.id) { $0.pause(reason: "Operator paused", operatorInitiated: true) }
            let paused = try await f.store.snapshot().runs[0]
            _ = try await f.store.resume(runID: run.id, expectedRevision: paused.revision, roundLimit: nil, now: Date())
            try await delivery.transport.prepare(f.invocation, f.instance)
            try await markWriting(f)
            try await delivery.transport.write(f.invocation, f.instance)
        } else if scenario == "before-prepare" {
            await #expect(throws: AgentWorkflowError.self) { try await delivery.transport.prepare(f.invocation, f.instance) }
        } else {
            try await markWriting(f)
            await #expect(throws: AgentWorkflowInputNotWritten.self) { try await delivery.transport.write(f.invocation, f.instance) }
        }
        #expect(writes.value == (scenario == "manual-continue" ? 1 : 0))
        await delivery.transport.discard(f.invocation.id)
    }

    @Test(arguments: ["prepare", "write"])
    func automaticInputCannotFollowADifferentTmuxPane(stage: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let gate = AgentWorkflowInputGate()
        let input = AgentWorkflowStore.AutomaticInput(instance: f.instance, claim: gate.claim(paneID: f.instance.paneID))
        let paused = try await f.store.update(runID: f.invocation.delivery.runID) { $0.pause(reason: "Recovering the Agent") }
        _ = try await f.store.resume(runID: paused.id, expectedRevision: paused.revision, roundLimit: nil, now: Date(), automaticInputs: [f.invocation.nodeID: input])
        var replacement = f.instance
        replacement.paneID = "%100"
        let transport = AgentWorkflowTerminalTransport(
            store: f.store, gate: gate, temporaryDirectory: f.root.appendingPathComponent("input"),
            inspect: { [replacement] _ in replacement }, submit: { _, _, _, _, _ in Issue.record("Unexpected submission") },
            onFailure: { Issue.record("\($0)") }
        ).transport
        if stage == "prepare" {
            await #expect(throws: AgentWorkflowError.self) { try await transport.prepare(f.invocation, replacement) }
        } else {
            try await transport.prepare(f.invocation, f.instance)
            try await markWriting(f)
            await #expect(throws: AgentWorkflowInputNotWritten.self) { try await transport.write(f.invocation, f.instance) }
        }
        await transport.discard(f.invocation.id)
    }

    @Test(arguments: [false, true])
    func modelsArePreparedOutsideTheQueueAndConfirmedBeforeTaskInput(configured: Bool) async throws {
        let selection = AgentModelSelection(model: "other", effort: "high")
        let f = try await fixture(selection: configured ? selection : nil)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let gate = AgentWorkflowInputGate()
        let actions = LockIsolated<[String]>([])
        let delivery = AgentWorkflowTerminalTransport(store: f.store, gate: gate, temporaryDirectory: f.root.appendingPathComponent("input"), inspect: { $0 }, loadModels: { instance in
            actions.withValue { $0.append("load") }
            return AgentModelSnapshot(
                runtimeID: instance.processRuntimeID,
                models: [],
                selection: nil,
                unavailableReason: nil,
                conversationID: instance.conversationID
            )
        }, configureModel: { instance, value, input in
            #expect(value == selection)
            #expect(try await f.store.isStagingInput(for: instance))
            try gate.validate(input.claim)
            try input.authorization.performConfiguration { actions.withValue { $0.append("switch") } }
        }, submit: { _, _, _, validate, _ in
            #expect(try await !f.store.isStagingInput(for: f.instance))
            try validate { actions.withValue { $0.append("task") } }
        }, onFailure: { Issue.record("\($0)") })
        try await delivery.transport.prepare(f.invocation, f.instance)
        #expect(actions.value == (configured ? ["load"] : []))
        try await markWriting(f)
        try await delivery.transport.write(f.invocation, f.instance)
        await delivery.transport.discard(f.invocation.id)
        #expect(actions.value == (configured ? ["load", "switch", "task"] : ["task"]))
    }

    @Test(arguments: ["pause", "end", "human", "failed", "replacement"])
    func configurationFailureOrRevocationNeverSendsTheTask(mode: String) async throws {
        let f = try await fixture(selection: .init(model: "other", effort: "high"))
        defer { try? FileManager.default.removeItem(at: f.root) }
        let gate = AgentWorkflowInputGate()
        var changed = false
        var human: Task<Void, Error>?
        let delivery = AgentWorkflowTerminalTransport(store: f.store, gate: gate, temporaryDirectory: f.root.appendingPathComponent("input"), inspect: {
            if changed && mode == "replacement" {
                var observation = AgentWorkflowObservation($0)
                observation.processRuntimeID = "replacement"
                return observation.instance(hostID: $0.hostID, id: $0.id)
            }
            return $0
        }, configureModel: { _, _, input in
            if mode == "failed" {
                throw AgentWorkflowError("The model is unavailable")
            }
            changed = true
            try input.authorization.performConfiguration { }
            if mode == "human" {
                human = Task { try await gate.human(paneID: f.instance.paneID) { @MainActor in } }
                while (try? gate.validate(input.claim)) != nil {
                    await Task.yield()
                }
                try gate.validate(input.claim)
            } else if mode != "replacement" {
                try await f.store.update(runID: f.invocation.delivery.runID) {
                    if mode == "end" {
                        $0.end()
                    } else {
                        $0.pause(reason: "Paused during model selection")
                    }
                }
                #expect(throws: AgentWorkflowError.self) { try input.authorization.performConfiguration { Issue.record("Model input after revocation") } }
            }
        }, submit: { _, _, _, validate, _ in
            try validate { Issue.record("Task submitted after configuration was invalidated") }
        }, onFailure: { Issue.record("\($0)") })
        try await delivery.transport.prepare(f.invocation, f.instance)
        try await markWriting(f)
        await #expect(throws: AgentWorkflowInputNotWritten.self) { try await delivery.transport.write(f.invocation, f.instance) }
        try await human?.value
        await delivery.transport.discard(f.invocation.id)
    }

    @Test
    func configurationDoesNotConsumeTheTaskWriteAndCannotOutliveRevocation() throws {
        let permit = AgentWorkflowWriteAuthorization(expiresAt: .distantFuture)
        try permit.beginConfiguration()
        for _ in 0..<4 {
            try permit.performConfiguration { }
        }
        #expect(permit.isStaging)
        #expect(throws: AgentWorkflowError.self) { try permit.perform { } }
        permit.endConfiguration()
        #expect(!permit.isStaging)
        try permit.perform { }
        #expect(throws: AgentWorkflowError.self) { try permit.perform { } }
        let revoked = AgentWorkflowWriteAuthorization(expiresAt: .distantFuture)
        try revoked.beginConfiguration()
        revoked.revoke()
        revoked.endConfiguration()
        #expect(throws: AgentWorkflowError.self) { try revoked.beginConfiguration() }
        #expect(throws: AgentWorkflowError.self) { try revoked.performConfiguration { } }
    }

    @Test
    func nativeInputIsPreparedPrivatelySubmittedAndRemoved() async throws {
        let fixture = try await fixture(text: "$review-changes\n审查当前修改")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var sent = false
        let inputRoot = fixture.root.appendingPathComponent("input")
        let delivery = AgentWorkflowTerminalTransport(store: fixture.store, gate: .init(), temporaryDirectory: inputRoot, inspect: { $0 }, submit: { _, file, _, validate, _ in
            try validate { }
            #expect(try String(contentsOf: file, encoding: .utf8) == fixture.invocation.delivery.input.text)
            #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
            sent = true
        }, onFailure: { Issue.record("\($0)") })
        let transport = delivery.transport
        try await transport.prepare(fixture.invocation, fixture.instance)
        try await markWriting(fixture)
        try await transport.write(fixture.invocation, fixture.instance)
        await transport.discard(fixture.invocation.id)
        #expect(sent)
        #expect(try FileManager.default.contentsOfDirectory(atPath: inputRoot.path).isEmpty)
    }

    @Test
    func humanInputDuringFinalCaptureStopsSubmission() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: fixture.instance.paneID)
        var human: Task<Void, any Error>?
        let delivery = AgentWorkflowTerminalTransport(store: fixture.store, gate: gate, temporaryDirectory: fixture.root.appendingPathComponent("input"), inspect: { $0 }, submit: { _, _, _, validate, _ in
            human = Task { try await gate.human(paneID: fixture.instance.paneID) { @MainActor in } }
            while (try? gate.validate(claim)) != nil {
                await Task.yield()
            }
            try validate { }
            Issue.record("Automatic input reached an Agent after manual input")
        }, onFailure: { Issue.record("\($0)") })
        let transport = delivery.transport
        try await transport.prepare(fixture.invocation, fixture.instance)
        try await markWriting(fixture)
        await #expect(throws: (any Error).self) { try await transport.write(fixture.invocation, fixture.instance) }
        try await human?.value
        await transport.discard(fixture.invocation.id)
    }

    @Test
    func pauseOrDraftBeforeWriteLeavesInputUntouched() async throws {
        for pause in [false, true] {
            let fixture = try await fixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let delivery = AgentWorkflowTerminalTransport(store: fixture.store, gate: .init(), temporaryDirectory: fixture.root.appendingPathComponent("input"), inspect: {
                var live = $0
                if !pause {
                    live.readiness = .draft
                }
                return live
            }, submit: { _, _, _, _, _ in Issue.record("Unexpected submission") }, onFailure: { Issue.record("\($0)") })
            let transport = delivery.transport
            try await transport.prepare(fixture.invocation, fixture.instance)
            try await markWriting(fixture)
            if pause {
                try await fixture.store.update(runID: fixture.invocation.delivery.runID) { $0.pause(reason: "Paused") }
            }
            await #expect(throws: (any Error).self) { try await transport.write(fixture.invocation, fixture.instance) }
            await transport.discard(fixture.invocation.id)
        }
    }

    @Test(arguments: ["pause", "end", "pause-resume"])
    func controlChangeDuringFinalCapturePreventsDispatch(action: String) async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let delivery = AgentWorkflowTerminalTransport(
            store: fixture.store, gate: .init(), temporaryDirectory: fixture.root.appendingPathComponent("input"),
            inspect: { $0 }, submit: { _, _, _, validate, _ in
                // The transport passed its asynchronous state check. The final
                // terminal capture now suspends while the operator acts.
                try await fixture.store.update(runID: fixture.invocation.delivery.runID) {
                    if action == "end" {
                        $0.end()
                    } else {
                        $0.pause(reason: "Paused")
                    }
                }
                if action == "pause-resume" {
                    try await fixture.store.update(runID: fixture.invocation.delivery.runID) {
                        try $0.resume(instances: [fixture.instance], now: Date())
                    }
                }
                try validate { }
                Issue.record("Input was dispatched after a completed control change")
            }, onFailure: { Issue.record("\($0)") }
        )
        let transport = delivery.transport
        try await transport.prepare(fixture.invocation, fixture.instance)
        try await markWriting(fixture)
        await #expect(throws: AgentWorkflowInputNotWritten.self) { try await transport.write(fixture.invocation, fixture.instance) }
        await transport.discard(fixture.invocation.id)
    }

    @Test
    func finalAuthorizationExpiresAndCanOnlyBeClaimedOnce() throws {
        let expired = AgentWorkflowWriteAuthorization(expiresAt: .distantPast)
        #expect(throws: AgentWorkflowError.self) { try expired.perform { } }
        let live = AgentWorkflowWriteAuthorization(expiresAt: .distantFuture)
        try live.perform { }
        #expect(throws: AgentWorkflowError.self) { try live.perform { } }
    }

    @Test(arguments: [false, true])
    func finalAuthorizationGuardsRealProcessLaunch(revoked: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-launch-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("launched")
        let authorization = AgentWorkflowWriteAuthorization(expiresAt: .distantFuture)
        try await withDependencies {
            $0[LoginShellPath.self] = .init(resolve: { "/usr/bin:/bin" })
            $0.continuousClock = ContinuousClock()
        } operation: {
            let run = {
                try await ProcessRunner.liveValue.runWithLaunch("/usr/bin/touch", [marker.path], nil, 5) { launch in
                    // Executed after ProcessRunner setup and the actor hop,
                    // immediately around the actual Foundation Process.run.
                    if revoked {
                        authorization.revoke()
                    }
                    try authorization.perform(launch)
                }
            }
            if revoked {
                await #expect(throws: AgentWorkflowError.self) { try await run() }
            } else {
                let result = try await run()
                #expect(result.isSuccess)
            }
            #expect(FileManager.default.fileExists(atPath: marker.path) == !revoked)
        }
    }

    @Test
    func firstNativeConversationCanAppearWhileItsImagesAreStillStaging() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await markWriting(f)
        let permit = try await f.store.authorizeWrite(f.invocation, numberOfWrites: 2)
        #expect(try await !f.store.isStagingInput(for: f.instance))
        try permit.perform { }
        #expect(try await f.store.isStagingInput(for: f.instance))
        var confirmed = f.instance
        confirmed.conversationID = UUID().uuidString
        #expect(try await f.store.isStagingInput(for: confirmed))
        try await f.store.update(runID: f.invocation.delivery.runID) { $0.pause(reason: "Taken over") }
        #expect(try await !f.store.isStagingInput(for: confirmed))
        #expect(throws: AgentWorkflowError.self) { try permit.perform { Issue.record("A paused image draft submitted its task") } }
    }

    @Test(arguments: [false, true])
    func stagedImagesKeepTheirPermitOnlyUntilSubmissionOrTakeover(revoked: Bool) throws {
        let permit = AgentWorkflowWriteAuthorization(expiresAt: Date().addingTimeInterval(60), numberOfWrites: 3)
        var writes = 0
        #expect(!permit.isStaging)
        try permit.perform { writes += 1 }
        #expect(permit.isStaging)
        if revoked {
            permit.revoke()
            #expect(!permit.isStaging)
            #expect(throws: AgentWorkflowError.self) { try permit.perform { writes += 1 } }
            #expect(writes == 1)
        } else {
            try permit.perform { writes += 1 }
            #expect(permit.isStaging)
            try permit.perform { writes += 1 }
            #expect(!permit.isStaging)
            #expect(throws: AgentWorkflowError.self) { try permit.perform { writes += 1 } }
            #expect(writes == 3)
        }
    }

    @Test
    func terminalControlCharactersAreNotPasted() async throws {
        let fixture = try await fixture(text: "text\u{1b}[201~\rcommand")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let delivery = AgentWorkflowTerminalTransport(store: fixture.store, gate: .init(), temporaryDirectory: fixture.root.appendingPathComponent("input"), inspect: { $0 }, submit: { _, _, _, _, _ in Issue.record("Unexpected submission") }, onFailure: { Issue.record("\($0)") })
        await #expect(throws: (any Error).self) { try await delivery.transport.prepare(fixture.invocation, fixture.instance) }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("input").path))
    }

    // MARK: - Pre-write identity, human-state, and post-commit regressions (TC9, TC10, TC11)

    @Test(
        "TC9: Pre-write PID, runtimeID, pane, conversation, folder, or capability mismatches hard-fail without deferring",
        arguments: ["pid", "runtimeID", "pane", "conversation", "folder", "capability"]
    )
    func preWriteIdentityFolderOrCapabilityMismatchHardFailsWithoutDeferring(mismatch: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let writes = LockIsolated(0)
        let delivery = AgentWorkflowTerminalTransport(
            store: f.store,
            gate: .init(),
            temporaryDirectory: f.root.appendingPathComponent("input"),
            inspect: { current in
                var obs = AgentWorkflowObservation(current)
                switch mismatch {
                case "pid":
                    obs.processID = 999
                case "runtimeID":
                    obs.processRuntimeID = "999:2:0"
                case "pane":
                    obs.paneID = "%99"
                case "conversation":
                    obs.conversationID = "other-conversation"
                case "folder":
                    obs.workingDirectory = "/other/folder"
                case "capability":
                    obs.capabilityIssue = "Unsupported Codex CLI version."
                    obs.readiness = .unavailable
                default:
                    break
                }
                return obs.instance(hostID: current.hostID, id: current.id)
            },
            submit: { _, _, _, validate, _ in
                try validate { writes.withValue { $0 += 1 } }
            },
            onFailure: { Issue.record("\($0)") }
        )
        try await delivery.transport.prepare(f.invocation, f.instance)
        try await markWriting(f)
        do {
            try await delivery.transport.write(f.invocation, f.instance)
            Issue.record("Expected hard AgentWorkflowInputNotWritten for mismatch \(mismatch)")
        } catch let error as AgentWorkflowInputNotWritten {
            switch mismatch {
            case "folder":
                #expect(error.reason.contains("folder"))
            case "capability":
                #expect(error.reason.contains("Unsupported Codex CLI version."))
            default:
                #expect(error.reason.contains("Agent"))
            }
        } catch {
            Issue.record("Mismatch \(mismatch) must fail with AgentWorkflowInputNotWritten, got \(error)")
        }
        #expect(writes.value == 0)
        await delivery.transport.discard(f.invocation.id)
    }

    @Test(
        "TC10: Pre-write draft, awaitingHuman, tmux copy mode, and human preemption hard-fail without auto-retry",
        arguments: ["draft", "awaitingHuman", "copyMode", "humanPreemptedUnavailable", "humanPreemptedBusy"]
    )
    func preWriteHumanStatesNeverDeferOrOverwrite(scenario: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let gate = AgentWorkflowInputGate()
        let writes = LockIsolated(0)
        let delivery = AgentWorkflowTerminalTransport(
            store: f.store,
            gate: gate,
            temporaryDirectory: f.root.appendingPathComponent("input"),
            inspect: { current in
                var mutated = current
                switch scenario {
                case "draft":
                    mutated.readiness = .draft
                case "awaitingHuman":
                    mutated.readiness = .awaitingHuman
                case "copyMode":
                    mutated.readiness = .unavailable
                    mutated.inputIssue = "The terminal is in tmux copy mode. Exit copy mode in the Agent tab, then try again."
                case "humanPreemptedUnavailable":
                    mutated.readiness = .unavailable
                    mutated.inputIssue = "The Agent's input cursor is not visible."
                case "humanPreemptedBusy":
                    mutated.readiness = .busy
                default:
                    break
                }
                return mutated
            },
            submit: { _, _, _, validate, _ in
                try validate { writes.withValue { $0 += 1 } }
            },
            onFailure: { Issue.record("\($0)") }
        )
        try await delivery.transport.prepare(f.invocation, f.instance)
        if scenario == "humanPreemptedUnavailable" || scenario == "humanPreemptedBusy" {
            try await gate.human(paneID: f.instance.paneID) { }
        }
        try await markWriting(f)
        do {
            try await delivery.transport.write(f.invocation, f.instance)
            Issue.record("Expected hard AgentWorkflowInputNotWritten for \(scenario)")
        } catch is AgentWorkflowInputNotWritten {
            // Expected fail-closed behavior.
        } catch {
            Issue.record("Human state \(scenario) must NOT defer; got \(error)")
        }
        #expect(writes.value == 0)
        await delivery.transport.discard(f.invocation.id)
    }

    @Test("TC11: Post-commit submission error or partial image staging stays uncertain and never auto-resends, while late receipt binds")
    func postCommitSubmissionFailureStaysUncertainWithoutResendAndBindsLateReceipt() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let writes = LockIsolated(0)
        let delivery = AgentWorkflowTerminalTransport(
            store: f.store,
            gate: .init(),
            temporaryDirectory: f.root.appendingPathComponent("input"),
            inspect: { $0 },
            submit: { _, _, _, validate, _ in
                try validate {
                    writes.withValue { $0 += 1 }
                }
                // Simulate failure AFTER bytes were already sent to the terminal.
                throw AgentWorkflowError("Connection lost after pasting input.")
            },
            onFailure: { Issue.record("\($0)") }
        )
        let runner = AgentWorkflowRunner(
            store: f.store,
            transport: delivery.transport,
            onFailure: { Issue.record("\($0)") }
        )
        defer { Task { await runner.shutdown() } }

        await runner.schedule(runID: f.invocation.delivery.runID)
        for _ in 0..<200 {
            if try await f.store.snapshot().runs[0].status == .paused {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let paused = try await f.store.snapshot().runs[0]
        #expect(paused.status == .paused)
        #expect(paused.invocations.first?.status == .uncertain)
        #expect(writes.value == 1)

        // Rescheduling must never resend an uncertain invocation.
        await runner.schedule(runID: paused.id)
        try await Task.sleep(for: .milliseconds(30))
        #expect(writes.value == 1)

        // Late verified receipt still correlates with the original invocation.
        let original = try #require(paused.invocations.first)
        try await runner.accepted(
            runID: paused.id,
            invocationID: original.id,
            instance: f.instance,
            nativeTurnID: "late-turn-1"
        )
        let afterLateReceipt = try await f.store.snapshot().runs[0]
        #expect(afterLateReceipt.invocations.first?.nativeTurnID == "late-turn-1")
        #expect(afterLateReceipt.invocations.first?.status == .running)
        #expect(writes.value == 1)
    }

    @Test("Round 1 #3/#4: AgentInputWriter and direct follow-up paths gate deferred errors on mode, approval, and human preemption")
    func agentInputWriterGatesDeferredRetryByModeApprovalHumanPreemptionAndFollowUps() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let inputFile = f.root.appendingPathComponent("prompt.txt")
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
        try Data("Check status".utf8).write(to: inputFile)

        // 1. Preserved AgentMessageService / sendFollowUpPrompt mode (`deferTransientReadiness: false`):
        // Pre-launch AgentWorkflowRetryDeferredError from submit MUST become AgentWorkflowInputNotWritten.
        do {
            let gate = AgentWorkflowInputGate()
            let claim = gate.claim(paneID: f.instance.paneID)
            let writer = AgentInputWriter(
                gate: gate,
                inspect: { $0 },
                submit: { _, _, _, _, _ in
                    throw AgentWorkflowRetryDeferredError(reason: "Terminal redrawing.", readiness: .unavailable)
                }
            )
            await #expect(throws: AgentWorkflowInputNotWritten.self) {
                try await writer.write(
                    instance: f.instance,
                    file: inputFile,
                    images: [],
                    claim: claim,
                    deferTransientReadiness: false,
                    authorize: { AgentWorkflowWriteAuthorization(expiresAt: Date().addingTimeInterval(600)) }
                )
            }
        }

        // 2. Preserved protected approval path (`authorization.approval != nil`):
        // Even with `deferTransientReadiness: true`, pre-launch deferred errors MUST fail closed.
        do {
            let gate = AgentWorkflowInputGate()
            let claim = gate.claim(paneID: f.instance.paneID)
            let writer = AgentInputWriter(
                gate: gate,
                inspect: { $0 },
                submit: { _, _, _, _, _ in
                    throw AgentWorkflowRetryDeferredError(reason: "Terminal redrawing.", readiness: .unavailable)
                }
            )
            let approval = AgentWorkflowApproval(
                actionID: UUID(),
                target: f.instance,
                expiresAt: Date().addingTimeInterval(600)
            )
            await #expect(throws: AgentWorkflowInputNotWritten.self) {
                try await writer.write(
                    instance: f.instance,
                    file: inputFile,
                    images: [],
                    claim: claim,
                    deferTransientReadiness: true,
                    authorize: {
                        AgentWorkflowWriteAuthorization(
                            expiresAt: Date().addingTimeInterval(600),
                            approval: approval
                        )
                    }
                )
            }
        }

        // 3. Preserved human preemption during submit settle window:
        // If human input arrives before submit throws AgentWorkflowRetryDeferredError, fail closed as InputNotWritten.
        do {
            let gate = AgentWorkflowInputGate()
            let claim = gate.claim(paneID: f.instance.paneID)
            var human: Task<Void, any Error>?
            let writer = AgentInputWriter(
                gate: gate,
                inspect: { $0 },
                submit: { instance, _, _, _, _ in
                    human = Task { try await gate.human(paneID: instance.paneID) { @MainActor in } }
                    while (try? gate.validate(claim)) != nil {
                        await Task.yield()
                    }
                    throw AgentWorkflowRetryDeferredError(reason: "Terminal redrawing.", readiness: .unavailable)
                }
            )
            await #expect(throws: AgentWorkflowInputNotWritten.self) {
                try await writer.write(
                    instance: f.instance,
                    file: inputFile,
                    images: [],
                    claim: claim,
                    deferTransientReadiness: true,
                    authorize: { AgentWorkflowWriteAuthorization(expiresAt: Date().addingTimeInterval(600)) }
                )
            }
            try await human?.value
        }

        // 4. Sibling direct `submit` callers (`resumeStep` and `checkInStep`):
        // Pre-launch AgentWorkflowRetryDeferredError converts to AgentWorkflowInputNotWritten and rolls back cleanly.
        let explicitRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-followup-deferred-\(UUID())")
        defer { try? FileManager.default.removeItem(at: explicitRoot) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: explicitRoot.appendingPathComponent("ledger.json"), hostID: hostID)
        let inst = try #require(try await store.reconcile([.init(
            pluginID: "codex", processID: 77, processRuntimeID: "77:1:0",
            workspacePane: .init(serverID: "77:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%77", conversationID: "conv-77", displayName: "Dev", workingDirectory: explicitRoot.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )]).first)
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: inst.id, completion: .explicit)
        let def = try await store.saveDefinition(
            .init(name: "Explicit", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Work")),
            expectedRevision: nil
        )
        let run = try await store.start(
            definitionID: def.id,
            expectedRevision: def.revision,
            requestID: UUID(),
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let runningRun = try await store.update(runID: run.id) { execution in
            let prepared = try execution.prepareInvocation(nodeID: node.id, now: Date())
            try execution.beginWriting(invocationID: prepared.id, instance: inst, now: Date())
            try execution.didWrite(invocationID: prepared.id)
            try execution.accept(invocationID: prepared.id, instance: inst, nativeTurnID: "turn-1", transcriptPath: "/tmp/t1.jsonl")
        }
        let runningCall = try #require(runningRun.invocations.first)
        let transport = AgentWorkflowTerminalTransport(
            store: store,
            gate: .init(),
            temporaryDirectory: explicitRoot.appendingPathComponent("input"),
            inspect: { $0 },
            inspectForFollowUp: { $0 },
            submit: { _, _, _, _, _ in
                throw AgentWorkflowRetryDeferredError(reason: "Terminal redrawing.", readiness: .unavailable)
            },
            onFailure: { Issue.record("\($0)") }
        )

        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            _ = try await transport.checkInStep(
                runningCall,
                instance: inst,
                request: .init(silenceMinutes: 5, isBackgroundWait: false, isAutomatic: false, now: Date())
            )
        }
        let afterCheckIn = try #require(try await store.snapshot().runs.first?.invocations.first)
        #expect(afterCheckIn.checkInPending != true)
        #expect((afterCheckIn.checkInCount ?? 0) == 0)

        let stoppedRun = try await store.update(runID: run.id) { execution in
            try execution.stopStepTurn(invocationID: runningCall.id, turnID: "turn-1")
        }
        let stoppedCall = try #require(stoppedRun.invocations.first)
        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            try await transport.resumeStep(stoppedCall, instance: inst)
        }
        let afterRemind = try #require(try await store.snapshot().runs.first?.invocations.first)
        #expect(afterRemind.continuationTurnID == nil)
    }
}
