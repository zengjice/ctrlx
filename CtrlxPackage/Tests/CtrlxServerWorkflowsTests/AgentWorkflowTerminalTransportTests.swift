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
}
