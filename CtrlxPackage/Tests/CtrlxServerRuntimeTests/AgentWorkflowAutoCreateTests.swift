import CtrlxLoopbackTestSupport
import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
import CryptoKit
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
#if os(macOS)
    import CtrlxVaultCore
#endif
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

private actor AutoCreateProbe {
    struct ProvisionAttempt: Sendable {
        let roleID: UUID
        let creationID: UUID
        let existingPaneID: String?
        let spec: AgentWorkflowAgentLaunchSpec
    }

    var attempts: [ProvisionAttempt] = []
    var writes: [AgentWorkflowInvocation] = []

    func recordProvision(roleID: UUID, creationID: UUID, existingPaneID: String?, spec: AgentWorkflowAgentLaunchSpec) -> Int {
        attempts.append(.init(roleID: roleID, creationID: creationID, existingPaneID: existingPaneID, spec: spec))
        return attempts.count
    }

    func recordWrite(_ invocation: AgentWorkflowInvocation) {
        writes.append(invocation)
    }
}

struct AgentWorkflowAutoCreateTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func waitUntil(_ label: String = "expected workflow state", _ condition: () async throws -> Bool) async throws {
        for _ in 0..<2_000 {
            if try await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw AgentWorkflowError("Timed out waiting for \(label).")
    }

    private func makeObservation(
        pluginID: String = "codex",
        pid: Int32,
        paneID: String,
        displayName: String,
        directory: String,
        sessionID: UUID = UUID()
    ) -> AgentWorkflowObservation {
        .init(
            pluginID: pluginID,
            processID: pid,
            processRuntimeID: "runtime-\(pid)",
            workspacePane: .init(serverID: "tmux", sessionID: sessionID, windowID: UUID(), paneID: UUID()),
            paneID: paneID,
            conversationID: "conv-\(pid)",
            displayName: displayName,
            workingDirectory: directory,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
    }

    @Test
    func lazyProvisioningSkipsUnusedRoleWhenEntryFinishesEarly() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-early-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let devObs = makeObservation(pid: 101, paneID: "%1", displayName: "Dev", directory: "/work/wt-dev")
        let catalog = try await store.reconcile([devObs])
        let dev = try #require(catalog.first)

        let devNode = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole, input: .init(text: "Implement"), allowsFinish: true)
        let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole, input: .init(text: "Review"), initialTask: .omit)
        var definition = AgentWorkflowDefinition(
            name: "Early finish",
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [.init(source: devNode.id, target: revNode.id)],
            entryNodeID: devNode.id,
            initialInput: .init(text: "Quick fix")
        )
        definition.participants = [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
        definition.usesRoles = true
        definition.bind(dev.target, to: devRole)
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole), for: revRole)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let probe = AutoCreateProbe()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { call, _ in await probe.recordWrite(call) }),
            provisionRole: { _, roleID, spec, record, _, _ in
                _ = await probe.recordProvision(roleID: roleID, creationID: record.creationID, existingPaneID: record.paneID, spec: spec)
                throw AgentWorkflowError("Unused role must not be provisioned")
            },
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        await runner.schedule(runID: run.id)
        try await waitUntil { await probe.writes.count == 1 }

        let firstCall = try #require(await probe.writes.first)
        #expect(firstCall.delivery.input.text.contains("Working directory (work within this workspace unless explicitly instructed otherwise): /work/wt-dev"))
        #expect(await probe.attempts.isEmpty)

        try await runner.accepted(runID: run.id, invocationID: firstCall.id, instance: dev, nativeTurnID: "t-1")
        try await store.update(runID: run.id) {
            try $0.requestFinish(invocationID: firstCall.id, instance: dev, reason: "Nothing to review", now: now)
        }
        try await runner.succeeded(runID: run.id, result: .init(invocationID: firstCall.id, nativeTurnID: "t-1", text: "Done", completedAt: now), instance: dev)
        try await waitUntil { try await store.snapshot().runs[0].status == .completed }
        #expect(await probe.attempts.isEmpty)
        await runner.shutdown()
    }

    @Test
    func lazyProvisioningSpawnsOncePreservesStepModelAndReusesAcrossRounds() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-loop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), devRole = UUID(), revRole = UUID(), sessionID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let devObs = makeObservation(pid: 201, paneID: "%10", displayName: "Dev", directory: "/work/wt-main", sessionID: sessionID)
        let catalog = try await store.reconcile([devObs])
        let dev = try #require(catalog.first)

        let stepModelOverride = AgentModelSelection(model: "gpt-5.4", effort: "xhigh")
        let devNode = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole, input: .init(text: "Implement"))
        var revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole, input: .init(text: "Audit"), initialTask: .omit)
        revNode.modelSelection = stepModelOverride
        var definition = AgentWorkflowDefinition(
            name: "Dev + Auto Review",
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [.init(source: devNode.id, target: revNode.id)],
            entryNodeID: devNode.id,
            initialInput: .init(text: "Ship feature"),
            loop: .init(finalNodeID: revNode.id, maximumRounds: 2, entryNodeID: devNode.id)
        )
        definition.participants = [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
        definition.usesRoles = true
        definition.bind(dev.target, to: devRole)
        let launchSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            modelSelection: .init(model: "gpt-5.4", effort: "high"),
            destination: .followBoundRole
        )
        definition.setLaunchSpec(launchSpec, for: revRole)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let probe = AutoCreateProbe()
        let spawnedObs = makeObservation(pid: 202, paneID: "%11", displayName: "Auto Reviewer", directory: "/work/wt-main", sessionID: sessionID)
        let spawnedInstanceBox = LockIsolated<AgentWorkflowInstance?>(nil)
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { call, _ in await probe.recordWrite(call) }),
            provisionRole: { _, roleID, spec, record, verifyBeforeLaunch, onPaneCreated in
                _ = await probe.recordProvision(roleID: roleID, creationID: record.creationID, existingPaneID: record.paneID, spec: spec)
                try await verifyBeforeLaunch()
                try await onPaneCreated("%11", "tmux", "/work/wt-main")
                let updatedCatalog = try await store.reconcile([devObs, spawnedObs])
                let spawned = try #require(updatedCatalog.first { $0.paneID == "%11" })
                spawnedInstanceBox.setValue(spawned)
                return .init(instance: spawned, launchedModelSelection: spec.modelSelection)
            },
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        // Round 1: Dev runs while Reviewer is unprovisioned.
        await runner.schedule(runID: run.id)
        try await waitUntil { await probe.writes.count == 1 }
        #expect(await probe.attempts.isEmpty)
        let devR1 = await probe.writes[0]
        try await runner.accepted(runID: run.id, invocationID: devR1.id, instance: dev, nativeTurnID: "dev-1")
        try await runner.succeeded(runID: run.id, result: .init(invocationID: devR1.id, nativeTurnID: "dev-1", text: "Implemented", completedAt: now), instance: dev)

        // Reviewer lazily spawns once and receives prompt with its real working directory and preserved step model override.
        try await waitUntil { await probe.writes.count == 2 }
        #expect(await probe.attempts.count == 1)
        let revR1 = await probe.writes[1]
        let spawned = try #require(spawnedInstanceBox.value)
        #expect(revR1.delivery.toAgentID == spawned.id)
        #expect(revR1.delivery.input.text.contains("Working directory (work within this workspace unless explicitly instructed otherwise): /work/wt-main"))
        let midRun = try await store.snapshot().runs[0]
        #expect(midRun.definition.nodes.first(where: { $0.id == revNode.id })?.modelSelection == stepModelOverride)
        #expect(midRun.provisionedRoles?[revRole]?.status == .bound)
        #expect(midRun.provisionedRoles?[revRole]?.paneID == "%11")

        // Round 2: Reuses spawned Reviewer without calling provisionRole again.
        try await runner.accepted(runID: run.id, invocationID: revR1.id, instance: spawned, nativeTurnID: "rev-1")
        try await runner.succeeded(runID: run.id, result: .init(invocationID: revR1.id, nativeTurnID: "rev-1", text: "Fix issue", completedAt: now), instance: spawned)
        try await waitUntil { await probe.writes.count == 3 }
        let devR2 = await probe.writes[2]
        try await runner.accepted(runID: run.id, invocationID: devR2.id, instance: dev, nativeTurnID: "dev-2")
        try await runner.succeeded(runID: run.id, result: .init(invocationID: devR2.id, nativeTurnID: "dev-2", text: "Fixed", completedAt: now), instance: dev)
        try await waitUntil { await probe.writes.count == 4 }
        #expect(await probe.attempts.count == 1)
        #expect(await probe.writes[3].delivery.toAgentID == spawned.id)
        await runner.shutdown()
    }

    @Test
    func provisioningTimeoutPausesWithDurableRecordAndContinueAdoptsExistingPane() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), roleID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let node = AgentWorkflowNode(name: "Audit", agentInstanceID: roleID, input: .init(text: "Run audit"))
        var definition = AgentWorkflowDefinition(
            name: "Single auto role",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            initialInput: .init(text: "Audit workspace")
        )
        definition.participants = [.init(agentInstanceID: roleID, name: "Auditor")]
        definition.usesRoles = true
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/audit"), for: roleID)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let probe = AutoCreateProbe()
        let spawnedObs = makeObservation(pid: 301, paneID: "%21", displayName: "Auditor Tab", directory: "/work/audit")
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { call, _ in await probe.recordWrite(call) }),
            provisionRole: { _, rID, spec, record, verifyBeforeLaunch, onPaneCreated in
                let attempt = await probe.recordProvision(roleID: rID, creationID: record.creationID, existingPaneID: record.paneID, spec: spec)
                if attempt == 1 {
                    try await verifyBeforeLaunch()
                    try await onPaneCreated("%21", "tmux", "/work/audit")
                    throw AgentWorkflowError("Waiting for login prompt in %21.")
                }
                let catalog = try await store.reconcile([spawnedObs])
                return try .init(instance: #require(catalog.first), launchedModelSelection: spec.modelSelection)
            },
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [spawnedObs] },
            schedule: { await runner.schedule(runID: $0) },
            now: { now }
        )

        await runner.schedule(runID: run.id)
        try await waitUntil { try await store.snapshot().runs[0].status == .paused }
        let paused = try await store.snapshot().runs[0]
        let savedRecord = try #require(paused.provisionedRoles?[roleID])
        #expect(savedRecord.status == .launching && savedRecord.paneID == "%21" && savedRecord.serverID == "tmux")
        #expect(paused.issue?.contains("Waiting for login prompt") == true)

        // Continue must reuse the same creationID & paneID without spawning a duplicate.
        _ = try await service.resume(runID: paused.id, expectedRevision: paused.revision)
        try await waitUntil { await probe.writes.count == 1 }
        let attempts = await probe.attempts
        #expect(attempts.count == 2)
        #expect(attempts[0].creationID == attempts[1].creationID)
        #expect(attempts[0].existingPaneID == nil && attempts[1].existingPaneID == "%21")
        await runner.shutdown()
        await service.shutdown()
    }

    @Test
    func approvalGateProvisionsAutoCreatePublisherBeforeCreatingApprovalInvocation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-approval-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), prepRole = UUID(), pubRole = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let prepObs = makeObservation(pid: 401, paneID: "%30", displayName: "Builder", directory: "/work/release")
        let catalog = try await store.reconcile([prepObs])
        let builder = try #require(catalog.first)

        let prepNode = AgentWorkflowNode(name: "Build", agentInstanceID: prepRole, input: .init(text: "Build candidate"))
        let pubNode = AgentWorkflowNode(name: "Publish", agentInstanceID: pubRole, input: .init(text: "Publish candidate"), initialTask: .omit)
        var definition = AgentWorkflowDefinition(
            name: "Release with auto publisher",
            hostID: hostID,
            nodes: [prepNode, pubNode],
            edges: [.init(source: prepNode.id, target: pubNode.id)],
            entryNodeID: prepNode.id
        )
        definition.participants = [.init(agentInstanceID: prepRole, name: "Builder"), .init(agentInstanceID: pubRole, name: "Publisher")]
        definition.usesRoles = true
        definition.bind(builder.target, to: prepRole)
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole), for: pubRole)
        try definition.insertApproval(before: pubNode.id)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let probe = AutoCreateProbe()
        let pubObs = makeObservation(pid: 402, paneID: "%31", displayName: "Auto Publisher", directory: "/work/release")
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { call, _ in await probe.recordWrite(call) }),
            provisionRole: { _, roleID, spec, record, verifyBeforeLaunch, onPaneCreated in
                _ = await probe.recordProvision(roleID: roleID, creationID: record.creationID, existingPaneID: record.paneID, spec: spec)
                try await verifyBeforeLaunch()
                try await onPaneCreated("%31", "tmux", "/work/release")
                let updated = try await store.reconcile([prepObs, pubObs])
                return try .init(instance: #require(updated.first { $0.paneID == "%31" }), launchedModelSelection: spec.modelSelection)
            },
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        await runner.schedule(runID: run.id)
        try await waitUntil { await probe.writes.count == 1 }
        let buildCall = await probe.writes[0]
        try await runner.accepted(runID: run.id, invocationID: buildCall.id, instance: builder, nativeTurnID: "b-1")
        try await runner.succeeded(runID: run.id, result: .init(invocationID: buildCall.id, nativeTurnID: "b-1", text: "Candidate ready", completedAt: now), instance: builder)

        // Runner lazily provisions Publisher before creating the approval gate invocation.
        try await waitUntil { try await store.snapshot().runs[0].pendingApproval != nil }
        let awaiting = try await store.snapshot().runs[0]
        let approval = try #require(awaiting.pendingApproval?.approval)
        let approvalAttempts = await probe.attempts
        #expect(approvalAttempts.count == 1 && approvalAttempts[0].roleID == pubRole)
        #expect(approval.target.paneID == "%31")
        await runner.shutdown()
    }

    @Test
    func startPreflightOverridesIdempotencyAndV16ArchiveMigration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-start-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let fileURL = directory.appendingPathComponent("workflow.json")
        let store = AgentWorkflowStore(fileURL: fileURL, hostID: hostID, inputGate: .init())
        let devObs = makeObservation(pid: 501, paneID: "%40", displayName: "Dev", directory: "/work/repo")
        let catalog = try await store.reconcile([devObs])
        let dev = try #require(catalog.first)

        let devNode = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole)
        let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
        var definition = AgentWorkflowDefinition(
            name: "Override test",
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [.init(source: devNode.id, target: revNode.id)],
            entryNodeID: devNode.id
        )
        definition.participants = [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
        definition.usesRoles = true
        definition.bind(dev.target, to: devRole)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)

        // Preflight rejection prevents starting.
        let rejectingService = AgentWorkflowService(
            store: store,
            scan: { _ in [devObs] },
            schedule: { _ in },
            validateAutoCreateRoles: { _, _ in throw AgentWorkflowStartRejection("Engine codex is disabled.") },
            now: { now }
        )
        let overrideSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .followBoundRole)
        await #expect(throws: AgentWorkflowStartRejection.self) {
            try await rejectingService.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                roleLaunchSpecs: [revRole: overrideSpec],
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
        }
        #expect(try await store.snapshot().runs.isEmpty)

        // Overlapping roleBindings and roleLaunchSpecs is rejected.
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [devObs] },
            schedule: { _ in },
            validateAutoCreateRoles: { _, _ in [revRole: .init(maximumInputBytes: 100_000)] },
            now: { now }
        )
        await #expect(throws: AgentWorkflowError.self) {
            try await service.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                roleBindings: [revRole: dev.target],
                roleLaunchSpecs: [revRole: overrideSpec],
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
        }

        // Per-run launch spec override does not mutate saved definition, and idempotent retry works even after binding.
        let requestID = UUID()
        let started = try await service.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: requestID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleLaunchSpecs: [revRole: overrideSpec],
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(try await store.snapshot().definitions.first(where: { $0.id == saved.id })?.agentLaunchSpecs == nil)

        let revObs = makeObservation(pid: 502, paneID: "%41", displayName: "Auto Rev", directory: "/work/repo")
        let updatedCatalog = try await store.reconcile([devObs, revObs])
        let revInstance = try #require(updatedCatalog.first { $0.paneID == "%41" })
        _ = try await store.bindProvisionedRole(runID: started.id, roleID: revRole, instance: revInstance)

        // Same requestID + same roleLaunchSpecs returns the original run even after lazy binding cleared agentLaunchSpecs.
        let retried = try await service.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: requestID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleLaunchSpecs: [revRole: overrideSpec],
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(retried.id == started.id)

        // Conflicting roleLaunchSpecs for same requestID is rejected.
        let differentSpec = AgentWorkflowAgentLaunchSpec(pluginID: "claude-code", destination: .followBoundRole)
        await #expect(throws: AgentWorkflowError.self) {
            try await service.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: requestID,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                roleLaunchSpecs: [revRole: differentSpec],
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
        }

        // Legacy v16 archive loads and migrates cleanly to v17 with a .schema-16.backup file.
        var archive = try await store.snapshot()
        archive.schemaVersion = 16
        try JSONEncoder().encode(archive).write(to: fileURL)
        let migratedStore = AgentWorkflowStore(fileURL: fileURL, hostID: hostID, inputGate: .init())
        let reloaded = try await migratedStore.snapshot()
        #expect(reloaded.schemaVersion == AgentWorkflowArchive.currentSchemaVersion)
        #expect(FileManager.default.fileExists(atPath: fileURL.path + ".schema-16.backup"))
        await service.shutdown()
        await rejectingService.shutdown()
    }

    @Test
    @MainActor
    func operatorCLISupportsLaunchCatalogAndStartRoleLaunchSpecs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-cli-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let devObs = makeObservation(pid: 601, paneID: "%50", displayName: "Dev", directory: "/work/repo")
        let catalog = try await store.reconcile([devObs])
        let dev = try #require(catalog.first)

        let devNode = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole)
        let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
        var definition = AgentWorkflowDefinition(
            name: "CLI Auto-Create",
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [.init(source: devNode.id, target: revNode.id)],
            entryNodeID: devNode.id
        )
        definition.participants = [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
        definition.usesRoles = true
        definition.bind(dev.target, to: devRole)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)

        let expectedCatalog = AgentWorkflowLaunchCatalog(
            engines: [.init(id: "codex", name: "Codex", providers: [], defaultProviderID: nil, supportsLaunchModelSelection: true)],
            sessions: [.init(name: "Repo", identity: dev.workspacePane, directory: "/work/repo")],
            models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["high"], defaultEffort: "high")]
        )
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [devObs] },
            schedule: { _ in },
            launchCatalog: { _, _, _, _ in expectedCatalog },
            validateAutoCreateRoles: { _, _ in [revRole: .init(maximumInputBytes: 100_000)] },
            now: { now }
        )
        let operatorPeer = try #require(PluginIngressPeer.capture(peerPID: 990, userID: 501) { pid in
            pid == 990 ? .init(processID: 990, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0) : nil
        })
        let authorizer = CLICallerAuthorizer(
            isOperatorCLIEnabled: { true },
            managedAgents: { ManagedAgentProcessSnapshot(agents: []) },
            confirmOperator: { _, _, _ in .approved }
        )

        let catResp = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "cat", method: "workflow.launch_catalog", params: ["plugin_id": .string("codex")]),
            peer: operatorPeer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { command, op in try await service.handle(command, operatorName: op) }
        )
        #expect(catResp.error == nil)
        let decodedCatalog = try catResp.result?["launchCatalog"]?.decode(AgentWorkflowLaunchCatalog.self)
        #expect(decodedCatalog == expectedCatalog)

        let spec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", modelSelection: .init(model: "gpt-5.4", effort: "high"), destination: .followBoundRole)
        let startResp = try await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "start", method: "workflow.start", params: [
                "id": .string(saved.id.uuidString),
                "revision": .int(saved.revision),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))),
                "room_id": .string(UUID().uuidString),
                "role_launch_specs": .object([revRole.uuidString: JSONValue(encoding: spec)]),
            ]),
            peer: operatorPeer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { command, op in try await service.handle(command, operatorName: op) }
        )
        #expect(startResp.error == nil)
        let startedRun = try await #require(store.snapshot().runs.first)
        #expect(startedRun.definition.launchSpec(for: revRole) == spec)
        await service.shutdown()
    }

    @Test
    func paneLookupUsesRawPaneIDAndFailsClosedOnQueryErrorsOrAmbiguity() throws {
        // R1 + R8: PaneInfo.id is target ("Repo:1.0"), whereas paneId is raw tmux "%11".
        let line = [
            "%11", "Repo", "1", "0", "zsh", "/work/beta", "120", "40", "1", "", "", "Review",
            "1", "", "", "", "@21", "123:456", UUID().uuidString, UUID().uuidString, UUID().uuidString,
        ].joined(separator: "\u{1f}")
        let paneWithIdentity = try #require(PaneInfo(fromTmuxOutput: line))
        #expect(paneWithIdentity.id == "Repo:1.0" && paneWithIdentity.paneId == "%11")
        #expect(WorkflowProvisionedPaneLookup.paneExists("%11", serverID: "123:456", in: [paneWithIdentity]))
        #expect(!WorkflowProvisionedPaneLookup.paneExists("%11", serverID: "999:999", in: [paneWithIdentity]))

        // Even before recovery UUIDs are stamped, tmuxServerID + paneId must still match.
        let unstampedLine = [
            "%11", "Repo", "1", "0", "zsh", "/work/beta", "120", "40", "1", "", "", "Review",
            "1", "", "", "", "@21", "123:456", "", "", "",
        ].joined(separator: "\u{1f}")
        let unstampedPane = try #require(PaneInfo(fromTmuxOutput: unstampedLine))
        #expect(unstampedPane.workspaceIdentity == nil && unstampedPane.tmuxServerID == "123:456")
        #expect(WorkflowProvisionedPaneLookup.paneExists("%11", serverID: "123:456", in: [unstampedPane]))

        // Confirmed no tmux server -> .notFound (safe to create).
        let creationID = UUID()
        let noServer = ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running".utf8))
        #expect(try WorkflowProvisionedPaneLookup.resolve(
            listing: noServer, confirmedNoServer: true, creationID: creationID, savedPaneID: "%11", savedServerID: "123:456"
        ) == .notFound)

        // Query failure without confirmedNoServer MUST throw (never fall through to duplicate spawn).
        let failed = ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("tmux busy".utf8))
        #expect(throws: AgentWorkflowError.self) {
            _ = try WorkflowProvisionedPaneLookup.resolve(
                listing: failed, confirmedNoServer: false, creationID: creationID, savedPaneID: nil, savedServerID: nil
            )
        }

        // Unique match by @ctrlx-creation-id adopts without depending on cached PaneInfo.
        let singleRow = "123:456\u{1f}%11\u{1f}\(creationID.uuidString)\u{1f}/work/beta\n"
        let foundByCreation = try WorkflowProvisionedPaneLookup.resolve(
            listing: .init(exitCode: 0, stdout: Data(singleRow.utf8), stderr: Data()),
            confirmedNoServer: false,
            creationID: creationID,
            savedPaneID: nil,
            savedServerID: nil
        )
        #expect(foundByCreation == .found(.init(paneID: "%11", serverID: "123:456", workingDirectory: "/work/beta")))

        // Saved pane lookup checks serverID strictly (same %11 on another server is NOT adopted).
        let otherServerRow = "999:999\u{1f}%11\u{1f}\u{1f}/work/other\n"
        #expect(try WorkflowProvisionedPaneLookup.resolve(
            listing: .init(exitCode: 0, stdout: Data(otherServerRow.utf8), stderr: Data()),
            confirmedNoServer: false,
            creationID: creationID,
            savedPaneID: "%11",
            savedServerID: "123:456"
        ) == .notFound)

        // R7: Saved pane fallback MUST reject a pane stamped with a DIFFERENT creationID,
        // while preserving local fallback for an unstamped pane on the matching server.
        let differentCreationRow = "123:456\u{1f}%11\u{1f}\(UUID().uuidString)\u{1f}/work/other\n"
        #expect(try WorkflowProvisionedPaneLookup.resolve(
            listing: .init(exitCode: 0, stdout: Data(differentCreationRow.utf8), stderr: Data()),
            confirmedNoServer: false,
            creationID: creationID,
            savedPaneID: "%11",
            savedServerID: "123:456"
        ) == .notFound)
        let matchingServerUnstampedRow = "123:456\u{1f}%11\u{1f}\u{1f}/work/beta\n"
        #expect(try WorkflowProvisionedPaneLookup.resolve(
            listing: .init(exitCode: 0, stdout: Data(matchingServerUnstampedRow.utf8), stderr: Data()),
            confirmedNoServer: false,
            creationID: creationID,
            savedPaneID: "%11",
            savedServerID: "123:456"
        ) == .found(.init(paneID: "%11", serverID: "123:456", workingDirectory: "/work/beta")))

        // Ambiguous duplicate creationID matches across two panes MUST throw.
        let duplicateRows = "123:456\u{1f}%11\u{1f}\(creationID.uuidString)\u{1f}/work/a\n123:456\u{1f}%12\u{1f}\(creationID.uuidString)\u{1f}/work/b\n"
        #expect(throws: AgentWorkflowError.self) {
            _ = try WorkflowProvisionedPaneLookup.resolve(
                listing: .init(exitCode: 0, stdout: Data(duplicateRows.utf8), stderr: Data()),
                confirmedNoServer: false,
                creationID: creationID,
                savedPaneID: nil,
                savedServerID: nil
            )
        }
    }

    @Test
    func freshCodexFirstStepExplicitModelLaunchesDirectlyAndSubsequentStepSwitchesNormally() async throws {
        // R2: Fresh Codex with empty conversationID must launch with step 1's explicit model/effort
        // and submit step 1 without failing conversation verification; step 2 still switches via /model.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let hostID = UUID(), roleID = UUID()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)

        let step1Model = AgentModelSelection(model: "gpt-5.4", effort: "high")
        let step2Model = AgentModelSelection(model: "gpt-5.4", effort: "low")
        let step1 = AgentWorkflowNode(name: "Audit", agentInstanceID: roleID, input: .init(text: "Step 1"), modelSelection: step1Model)
        let step2 = AgentWorkflowNode(name: "Summarize", agentInstanceID: roleID, input: .init(text: "Step 2"), initialTask: .omit, modelSelection: step2Model)
        var definition = AgentWorkflowDefinition(
            name: "Fresh Codex Model",
            hostID: hostID,
            nodes: [step1, step2],
            edges: [.init(source: step1.id, target: step2.id)],
            entryNodeID: step1.id,
            participants: [.init(agentInstanceID: roleID, name: "Reviewer")]
        )
        definition.usesRoles = true
        // Role uses default model (nil), while step 1 explicitly requests gpt-5.4 + high.
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/beta"), for: roleID)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let freshPane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let freshObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 701, processRuntimeID: "rt-701",
            workspacePane: freshPane, paneID: "%71", conversationID: "",
            displayName: "Fresh Codex", workingDirectory: "/work/beta",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let probe = AutoCreateProbe()
        let submittedSteps = LockIsolated<[String]>([])
        let configuredModels = LockIsolated<[AgentModelSelection]>([])
        let loadModelsCalls = LockIsolated(0)
        let terminalTransport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: directory,
                inspect: { $0 },
                loadModels: { instance in
                    loadModelsCalls.withValue { $0 += 1 }
                    return AgentModelSnapshot(
                        runtimeID: instance.processRuntimeID,
                        models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high")],
                        selection: step1Model,
                        unavailableReason: nil,
                        conversationID: instance.conversationID.isEmpty ? nil : instance.conversationID
                    )
                },
                configureModel: { _, selection, input in
                    try input.authorization.performConfiguration {
                        configuredModels.withValue { $0.append(selection) }
                    }
                },
                submit: { _, file, _, beforeWrite, _ in
                    try beforeWrite { }
                    let text = try String(contentsOf: file, encoding: .utf8)
                    submittedSteps.withValue { $0.append(text) }
                },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            ).transport
        }
        let runner = AgentWorkflowRunner(
            store: store,
            transport: terminalTransport,
            provisionRole: { _, rID, spec, record, verifyBeforeLaunch, onPaneCreated in
                _ = await probe.recordProvision(roleID: rID, creationID: record.creationID, existingPaneID: record.paneID, spec: spec)
                try await verifyBeforeLaunch()
                try await onPaneCreated("%71", "srv", "/work/beta")
                let catalog = try await store.reconcile([freshObs])
                return try .init(instance: #require(catalog.first), launchedModelSelection: spec.modelSelection)
            },
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )

        await runner.schedule(runID: run.id)
        try await waitUntil("step 1 awaitingAcceptance") {
            let current = try await store.snapshot().runs[0]
            if current.status == .paused {
                throw AgentWorkflowError("Step 1 unexpectedly paused: \(current.issue ?? "none")")
            }
            return current.invocations.first?.status == .awaitingAcceptance
        }
        // Step 1 launched with gpt-5.4/high and skipped redundant pre-conversation /model switch.
        let attempts = await probe.attempts
        #expect(attempts.count == 1 && attempts[0].spec.modelSelection == step1Model)
        #expect(submittedSteps.value.count == 1)
        #expect(loadModelsCalls.value == 0 && configuredModels.value.isEmpty)

        // Step 1 creates a live native conversation; step 2 MUST perform normal verified model switch.
        let runAfterStep1Write = try await store.snapshot().runs[0]
        let call1 = try #require(runAfterStep1Write.invocations.first)
        var boundWithConv = try #require(runAfterStep1Write.instances.first)
        boundWithConv.conversationID = UUID().uuidString
        try await runner.accepted(runID: run.id, invocationID: call1.id, instance: boundWithConv, nativeTurnID: "t-1", bindFirstConversation: true)
        try await runner.succeeded(runID: run.id, result: .init(invocationID: call1.id, nativeTurnID: "t-1", text: "Audit done", completedAt: now), instance: boundWithConv)

        try await waitUntil("step 2 awaitingAcceptance") {
            let current = try await store.snapshot().runs[0]
            if current.status == .paused {
                throw AgentWorkflowError("Step 2 unexpectedly paused: \(current.issue ?? "none")")
            }
            let calls = current.invocations
            return calls.count == 2 && calls[1].status == .awaitingAcceptance
        }
        #expect(submittedSteps.value.count == 2)
        #expect(loadModelsCalls.value == 1)
        #expect(configuredModels.value == [step2Model])
        await runner.shutdown()

        // Preserved path: a pre-existing bound Agent with empty conversationID MUST still be rejected on model switch.
        let preboundObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 702, processRuntimeID: "rt-702",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%72", conversationID: "",
            displayName: "Prebound Codex", workingDirectory: "/work/beta",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let preboundCatalog = try await store.reconcile([preboundObs])
        let prebound = try #require(preboundCatalog.first)
        let preStep = AgentWorkflowNode(name: "Direct", agentInstanceID: roleID, input: .init(text: "Go"), modelSelection: step1Model)
        var preDef = AgentWorkflowDefinition(
            name: "Prebound Model Check",
            hostID: hostID,
            nodes: [preStep],
            edges: [],
            entryNodeID: preStep.id,
            participants: [.init(agentInstanceID: roleID, name: "Dev")]
        )
        preDef.usesRoles = true
        preDef.bind(prebound.target, to: roleID)
        preDef.nodes[0].modelSelection = step1Model
        let savedPre = try await store.saveDefinition(preDef, expectedRevision: nil)
        let preRun = try await store.start(
            definitionID: savedPre.id,
            expectedRevision: savedPre.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let preRunner = AgentWorkflowRunner(store: store, transport: terminalTransport, now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await preRunner.schedule(runID: preRun.id)
        try await waitUntil("prebound run paused") {
            let current = try await store.snapshot().runs.first(where: { $0.id == preRun.id })
            if current?.invocations.first?.status == .awaitingAcceptance {
                throw AgentWorkflowError("preRun unexpectedly wrote without pausing: \(String(describing: current))")
            }
            return current?.status == .paused
        }
        let pausedPre = try await #require(store.snapshot().runs.first(where: { $0.id == preRun.id }))
        #expect(pausedPre.issue?.contains("active Agent conversation could not be verified") == true)
        await preRunner.shutdown()
    }

    @Test
    func pendingStepRefreshesWorkingDirectoryOnResumeWithoutMutatingApprovedActions() throws {
        // R3: Rebinding a paused pending step to a new working directory refreshes delivery.input.
        let hostID = UUID(), roleID = UUID()
        let identity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let alpha = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 801, processRuntimeID: "rt-alpha",
            workspacePane: identity, paneID: "%80", conversationID: "conv-a", displayName: "Dev",
            workingDirectory: "/work/alpha", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let gamma = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 802, processRuntimeID: "rt-gamma",
            workspacePane: identity, paneID: "%80", conversationID: "conv-g", displayName: "Dev",
            workingDirectory: "/work/gamma", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID, input: .init(text: "Do work"))
        var definition = AgentWorkflowDefinition(
            name: "Rebind CWD",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            participants: [.init(agentInstanceID: roleID, name: "Developer")]
        )
        definition.usesRoles = true
        definition.bind(alpha.target, to: roleID)
        var execution = try AgentWorkflowExecution(definition: definition, instances: [alpha], now: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
        let pending = try execution.prepareInvocation(nodeID: node.id, now: now)
        #expect(pending.delivery.input.text.contains("Working directory (work within this workspace unless explicitly instructed otherwise): /work/alpha"))

        // Unchanged directory keeps exact identical delivery.input.
        let originalInput = pending.delivery.input
        execution.pause(reason: "Operator paused", operatorInitiated: true)
        try execution.resume(instances: [alpha], now: now)
        #expect(execution.run.invocations[0].delivery.input == originalInput)

        // Switching worktree on pause/resume updates the pending prompt to /work/gamma keeping invocation ID.
        execution.pause(reason: "Switch worktree", operatorInitiated: true)
        try execution.resume(instances: [gamma], now: now)
        let refreshed = execution.run.invocations[0]
        #expect(refreshed.id == pending.id)
        #expect(refreshed.delivery.input.text.contains("Working directory (work within this workspace unless explicitly instructed otherwise): /work/gamma"))
        #expect(!refreshed.delivery.input.text.contains("/work/alpha"))

        // Stale directory at beginWriting is rejected; matching directory succeeds.
        #expect(throws: AgentWorkflowError.self) {
            try execution.beginWriting(invocationID: pending.id, instance: alpha, now: now)
        }
        try execution.beginWriting(invocationID: pending.id, instance: gamma, now: now)
        #expect(execution.run.invocations[0].status == .writing)
    }

    @Test(arguments: [false, true])
    func deletingRunDuringInFlightProvisioningDoesNotHaltHostRunner(callbackFails: Bool) async throws {
        // R4: Late success OR failure from a deleted run's provisioning task must NOT halt other runs.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r4-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), roleID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let node = AgentWorkflowNode(name: "Audit", agentInstanceID: roleID, input: .init(text: "Audit"))
        var definition = AgentWorkflowDefinition(
            name: "Delete Race",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            participants: [.init(agentInstanceID: roleID, name: "Auditor")]
        )
        definition.usesRoles = true
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/audit"), for: roleID)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let firstRun = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )

        let (entered, markEntered) = AsyncStream<Void>.makeStream()
        let (release, unblock) = AsyncStream<Void>.makeStream()
        defer {
            markEntered.finish()
            unblock.finish()
        }
        let failures = LockIsolated<[String]>([])
        let probe = AutoCreateProbe()
        let obs1 = makeObservation(pid: 811, paneID: "%81", displayName: "Tab 1", directory: "/work/audit")
        let obs2 = makeObservation(pid: 812, paneID: "%82", displayName: "Tab 2", directory: "/work/audit")
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { call, _ in await probe.recordWrite(call) }),
            provisionRole: { run, _, spec, _, _, onPaneCreated in
                if run.id == firstRun.id {
                    try await onPaneCreated("%81", "tmux", "/work/audit")
                    markEntered.yield(())
                    for await _ in release {
                        break
                    }
                    if callbackFails {
                        throw AgentWorkflowError("Simulated late launch error")
                    }
                    let catalog = try await store.reconcile([obs1])
                    return try .init(instance: #require(catalog.first { $0.paneID == "%81" }), launchedModelSelection: spec.modelSelection)
                }
                try await onPaneCreated("%82", "tmux", "/work/audit")
                let catalog = try await store.reconcile([obs2])
                return try .init(instance: #require(catalog.first { $0.paneID == "%82" }), launchedModelSelection: spec.modelSelection)
            },
            now: { now },
            onFailure: { msg in failures.withValue { $0.append(msg) } }
        )
        let service = AgentWorkflowService(store: store, scan: { _ in [] }, schedule: { await runner.schedule(runID: $0) }, now: { now })

        await runner.schedule(runID: firstRun.id)
        for await _ in entered {
            break
        }
        let currentFirst = try await #require(store.snapshot().runs.first(where: { $0.id == firstRun.id }))
        let ended = try await service.end(runID: firstRun.id, expectedRevision: currentFirst.revision)
        try await service.deleteRun(id: firstRun.id, expectedRevision: ended.revision)
        unblock.yield(())

        // A new run scheduled on the same Host Runner must execute normally with zero Runner halts.
        let secondRun = try await service.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        try await waitUntil { await probe.writes.count == 1 }
        #expect(failures.value.isEmpty)
        #expect(await probe.writes[0].delivery.runID == secondRun.id)
        await runner.shutdown()
        await service.shutdown()
    }

    @Test(arguments: [true, false])
    func artifactVerifiedApprovalGateProvisionsStandalonePublisherBeforeProducerRuns(validManifest: Bool) async throws {
        // R6: Standalone auto-create publisher behind requiresArtifacts=true gate must be provisioned
        // before Producer runs so prompt directory and pre-success manifest verification succeed.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r6-\(UUID())")
        let repoDir = directory.appendingPathComponent("repo")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        let artifactData = Data("release-binary".utf8)
        let artifactURL = repoDir.appendingPathComponent("app.zip")
        try artifactData.write(to: artifactURL)
        let artifactSHA = SHA256.hash(data: artifactData).map { String(format: "%02x", $0) }.joined()
        let commitSHA = String(repeating: "a", count: 40)

        try await withDependencies {
            $0[ProcessRunner.self] = .init(run: { _, args, _, _ in
                if args.contains("rev-parse") {
                    return .init(exitCode: 0, stdout: Data((commitSHA + "\n").utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            })
        } operation: {
            let hostID = UUID(), prepRole = UUID(), pubRole = UUID()
            let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
            let prepObs = makeObservation(pid: 821, paneID: "%85", displayName: "Builder", directory: repoDir.path)
            let pubObs = makeObservation(pid: 822, paneID: "%86", displayName: "Auto Publisher", directory: repoDir.path)
            let catalog = try await store.reconcile([prepObs])
            let builder = try #require(catalog.first)

            let prepNode = AgentWorkflowNode(name: "Verify candidate", agentInstanceID: prepRole, input: .init(text: "Produce manifest"))
            let pubNode = AgentWorkflowNode(name: "Publish", agentInstanceID: pubRole, input: .init(text: "Publish once"), initialTask: .omit)
            var definition = AgentWorkflowDefinition(
                name: "Artifact Auto Publisher",
                hostID: hostID,
                nodes: [prepNode, pubNode],
                edges: [.init(source: prepNode.id, target: pubNode.id)],
                entryNodeID: prepNode.id,
                participants: [.init(agentInstanceID: prepRole, name: "Builder"), .init(agentInstanceID: pubRole, name: "Publisher")]
            )
            definition.usesRoles = true
            definition.bind(builder.target, to: prepRole)
            definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: repoDir.path), for: pubRole)
            try definition.insertApproval(before: pubNode.id)
            let gateID = try #require(definition.nodes.first(where: { $0.kind == .approval })?.id)
            definition.setRequiresArtifacts(true, for: gateID)
            let saved = try await store.saveDefinition(definition, expectedRevision: nil)
            let run = try await store.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )

            let probe = AutoCreateProbe()
            let runner = AgentWorkflowRunner(
                store: store,
                transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { call, _ in await probe.recordWrite(call) }),
                provisionRole: { _, rID, spec, record, verifyBeforeLaunch, onPaneCreated in
                    _ = await probe.recordProvision(roleID: rID, creationID: record.creationID, existingPaneID: record.paneID, spec: spec)
                    try await verifyBeforeLaunch()
                    try await onPaneCreated("%86", "tmux", repoDir.path)
                    let updated = try await store.reconcile([prepObs, pubObs])
                    return try .init(instance: #require(updated.first { $0.paneID == "%86" }), launchedModelSelection: spec.modelSelection)
                },
                now: { now },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )

            await runner.schedule(runID: run.id)
            try await waitUntil { await probe.writes.count == 1 }
            // Publisher was provisioned BEFORE Producer ran, so Producer receives its real directory.
            let attempts = await probe.attempts
            #expect(attempts.count == 1 && attempts[0].roleID == pubRole)
            let prepCall = await probe.writes[0]
            #expect(prepCall.delivery.input.text.contains("Publisher working directory (for relative artifact paths and Git HEAD): \(repoDir.path)"))

            try await runner.accepted(runID: run.id, invocationID: prepCall.id, instance: builder, nativeTurnID: "p-1")
            let manifestText = validManifest
                ? """
                {"target":"prod","commit":"\(commitSHA)","artifacts":[{"path":"app.zip","sha256":"\(artifactSHA)"}],"evidence":"ok","risk":"low","rollback":"revert"}
                """
                : "not-a-json-manifest"
            try await runner.succeeded(
                runID: run.id,
                result: .init(invocationID: prepCall.id, nativeTurnID: "p-1", text: manifestText, completedAt: now),
                instance: builder
            )

            if validManifest {
                try await waitUntil { try await store.snapshot().runs[0].pendingApproval != nil }
                let awaiting = try await store.snapshot().runs[0]
                #expect(awaiting.pendingApproval?.approval?.artifactsVerified == true)
                #expect(awaiting.pendingApproval?.approval?.target.paneID == "%86")
            } else {
                let updated = try await store.snapshot().runs[0]
                let failedCall = try #require(updated.invocations.first { $0.id == prepCall.id })
                #expect(failedCall.status == .failed)
                #expect(failedCall.issue?.contains("publisher Agent is unavailable") != true)
            }
            await runner.shutdown()
        }
    }

    @Test
    func expiredOrPausedRunBlocksProvisioningBeforeLaunch() async throws {
        // R7: Authorization expiry prevents provisioning; operator pause/end before launch aborts via verifyBeforeLaunch.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r7-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), roleID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let node = AgentWorkflowNode(name: "Audit", agentInstanceID: roleID, input: .init(text: "Audit"))
        var definition = AgentWorkflowDefinition(
            name: "Expiry & Pause Guard",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            participants: [.init(agentInstanceID: roleID, name: "Auditor")]
        )
        definition.usesRoles = true
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/audit"), for: roleID)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let expiresAt = now.addingTimeInterval(3_600)

        // 1. Expired authorization must pause cleanly with 0 provision calls and 0 provisionedRoles records.
        let expiredRun = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: expiresAt,
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let probe = AutoCreateProbe()
        let expiredRunner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            provisionRole: { _, rID, spec, record, _, _ in
                _ = await probe.recordProvision(roleID: rID, creationID: record.creationID, existingPaneID: record.paneID, spec: spec)
                throw AgentWorkflowError("Must not launch after expiry")
            },
            now: { expiresAt.addingTimeInterval(1) },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        await expiredRunner.schedule(runID: expiredRun.id)
        try await waitUntil { try await store.snapshot().runs.first(where: { $0.id == expiredRun.id })?.status == .paused }
        let pausedExpired = try await #require(store.snapshot().runs.first(where: { $0.id == expiredRun.id }))
        #expect(pausedExpired.provisionedRoles == nil)
        #expect(await probe.attempts.isEmpty)
        await expiredRunner.shutdown()

        // 2. Operator pause during pre-launch preparation causes verifyBeforeLaunch() to abort before tmux creation.
        let activeRun = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: expiresAt,
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let (entered, markEntered) = AsyncStream<Void>.makeStream()
        let (release, unblock) = AsyncStream<Void>.makeStream()
        defer {
            markEntered.finish()
            unblock.finish()
        }
        let launchedAfterPause = LockIsolated(false)
        let cancelledBeforeLaunch = LockIsolated(false)
        let pauseRunner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            provisionRole: { _, _, _, _, verifyBeforeLaunch, _ in
                markEntered.yield(())
                for await _ in release {
                    break
                }
                do {
                    try await verifyBeforeLaunch()
                } catch is CancellationError {
                    cancelledBeforeLaunch.setValue(true)
                    throw CancellationError()
                }
                launchedAfterPause.setValue(true)
                throw AgentWorkflowError("Should never reach launch")
            },
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        await pauseRunner.schedule(runID: activeRun.id)
        for await _ in entered {
            break
        }
        try await store.update(runID: activeRun.id) { $0.pause(reason: "Paused by operator", operatorInitiated: true) }
        unblock.yield(())
        try await waitUntil { cancelledBeforeLaunch.value }
        #expect(!launchedAfterPause.value)
        await pauseRunner.shutdown()
    }

    @Test
    func serviceStartAllowsSwappingBoundAndAutoCreateRolesWithIdempotentRetry() async throws {
        // R9: Swapping A=X/B=auto -> A=auto/B=X on start must succeed and support idempotent retry.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r9-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), roleA = UUID(), roleB = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let obsX = makeObservation(pid: 831, paneID: "%88", displayName: "Tab X", directory: "/work/repo")
        let catalog = try await store.reconcile([obsX])
        let agentX = try #require(catalog.first)

        let nodeA = AgentWorkflowNode(name: "Develop", agentInstanceID: roleA)
        let nodeB = AgentWorkflowNode(name: "Review", agentInstanceID: roleB)
        var definition = AgentWorkflowDefinition(
            name: "Role Swap",
            hostID: hostID,
            nodes: [nodeA, nodeB],
            edges: [.init(source: nodeA.id, target: nodeB.id)],
            entryNodeID: nodeA.id,
            participants: [.init(agentInstanceID: roleA, name: "Dev"), .init(agentInstanceID: roleB, name: "Rev")]
        )
        definition.usesRoles = true
        definition.bind(agentX.target, to: roleA)
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole), for: roleB)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)

        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [obsX] },
            schedule: { _ in },
            validateAutoCreateRoles: { _, _ in [roleA: .init(maximumInputBytes: 100_000)] },
            now: { now }
        )
        let swapSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .followBoundRole)
        let requestID = UUID()
        let started = try await service.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: requestID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleB: agentX.target],
            roleLaunchSpecs: [roleA: swapSpec],
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(started.definition.agentTargets?[roleB] == agentX.target)
        #expect(started.definition.launchSpec(for: roleA) == swapSpec)

        let retried = try await service.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: requestID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleB: agentX.target],
            roleLaunchSpecs: [roleA: swapSpec],
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(retried.id == started.id)
        await service.shutdown()
    }

    @Test
    @MainActor
    func preflightRejectsRemovedProviderWithDefaultModelAndUnresolvableFollowRole() async throws {
        // R11 + R5: validateWorkflowAutoCreateRoles rejects a removed providerID even when
        // modelSelection is nil (default model), accepts valid/nil providerID, and rejects
        // a followBoundRole with no active source.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r11-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self] = .init(
                resolve: { $0 },
                folderTrustIdentity: { _ in nil },
                list: { _ in throw CancellationError() },
                create: { _ in throw CancellationError() }
            )
            $0[AgentCLIClient.self].inspect = { agent, _ in
                switch agent {
                case .antigravity:
                    .available(path: "/usr/local/bin/agy", version: "agy 1.6.1")
                default:
                    // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
                    .available(path: "/usr/local/bin/codex", version: "codex-cli 0.165.0")
                }
            }
            $0[AgentResumeExecutableClient.self].resolve = { _, configured in "/usr/local/bin/\(configured)" }
            $0[WorkspaceAgentProcessClient.self].version = { _ in "agy 1.6.1" }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin"),
                stateDir: root,
                appVersion: "test",
                settings: Data(#"{"autoRun":true}"#.utf8),
                marketplaceSource: root
            ))
            coordinator.pluginRegistry = registry
            defer { Task { await registry.disable("codex") } }

            let hostID = UUID(), roleID = UUID(), unusedRoleID = UUID()
            let node = AgentWorkflowNode(name: "Audit", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(
                name: "Provider Preflight",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                participants: [
                    .init(agentInstanceID: roleID, name: "Auditor"),
                    .init(agentInstanceID: unusedRoleID, name: "Unused"),
                ]
            )
            definition.usesRoles = true

            // 1. Removed providerID + default model (modelSelection == nil) MUST be rejected.
            definition.setLaunchSpec(
                .init(pluginID: "codex", providerID: "deleted-provider", modelSelection: nil, destination: .newRoom, workingDirectory: "/work/repo"),
                for: roleID
            )
            do {
                _ = try await coordinator.validateWorkflowAutoCreateRoles(definition, instances: [])
                Issue.record("Expected removed providerID to fail preflight")
            } catch let rejection as AgentWorkflowStartRejection {
                #expect(rejection.message.contains("Provider"))
            }

            // 2. Valid built-in providerID ("openai") + default model passes.
            definition.setLaunchSpec(
                .init(pluginID: "codex", providerID: "openai", modelSelection: nil, destination: .newRoom, workingDirectory: "/work/repo"),
                for: roleID
            )
            let validWithProvider = try await coordinator.validateWorkflowAutoCreateRoles(definition, instances: [])
            #expect(validWithProvider[roleID] != nil)

            // 3. Nil providerID + default model passes.
            definition.setLaunchSpec(
                .init(pluginID: "codex", providerID: nil, modelSelection: nil, destination: .newRoom, workingDirectory: "/work/repo"),
                for: roleID
            )
            let validDefault = try await coordinator.validateWorkflowAutoCreateRoles(definition, instances: [])
            #expect(validDefault[roleID] != nil)

            // 4. R5: followBoundRole with ONLY an unused role having an explicit directory MUST be rejected.
            definition.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole), for: roleID)
            definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/unused"), for: unusedRoleID)
            do {
                _ = try await coordinator.validateWorkflowAutoCreateRoles(definition, instances: [])
                Issue.record("Expected unresolvable followBoundRole to fail preflight")
            } catch let rejection as AgentWorkflowStartRejection {
                #expect(rejection.message.contains("Follow-bound-role"))
            }

            // 5. Legacy Antigravity ADC workflow stays valid even when ADC is hidden from default providerOptions(),
            //    while genuinely removed/unknown Antigravity providerIDs are still rejected.
            let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
            #expect(!(await agyCore.providerOptions()).contains(where: { $0.id == "adc" }))
            registry.installCoreForTesting("antigravity", core: agyCore)
            defer { Task { await registry.disable("antigravity") } }

            definition.setLaunchSpec(
                .init(pluginID: "antigravity", providerID: "adc", modelSelection: nil, destination: .newRoom, workingDirectory: "/work/repo"),
                for: roleID
            )
            let validLegacyADC = try await coordinator.validateWorkflowAutoCreateRoles(definition, instances: [])
            #expect(validLegacyADC[roleID] != nil)

            definition.setLaunchSpec(
                .init(pluginID: "antigravity", providerID: "deleted-agy-provider", modelSelection: nil, destination: .newRoom, workingDirectory: "/work/repo"),
                for: roleID
            )
            do {
                _ = try await coordinator.validateWorkflowAutoCreateRoles(definition, instances: [])
                Issue.record("Expected unknown Antigravity providerID to fail preflight")
            } catch let rejection as AgentWorkflowStartRejection {
                #expect(rejection.message.contains("Provider"))
            }
        }
    }

    @Test("D3: Single-role concurrent start via Auto-create accepts explicit Room/directory and rejects unresolvable followBoundRole")
    @MainActor
    func singleRoleConcurrentStartViaAutoCreateValidatesDestination() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-d3-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self] = .init(
                resolve: { $0 },
                folderTrustIdentity: { _ in nil },
                list: { _ in throw CancellationError() },
                create: { _ in throw CancellationError() }
            )
            $0[AgentCLIClient.self].inspect = { _, _ in .available(path: "/usr/local/bin/codex", version: "codex-cli 0.165.1") }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin"),
                stateDir: root,
                appVersion: "test",
                settings: Data(#"{"autoRun":true}"#.utf8),
                marketplaceSource: root
            ))
            coordinator.pluginRegistry = registry
            defer { Task { await registry.disable("codex") } }

            let hostID = UUID(), roleID = UUID()
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
            let observation = AgentWorkflowObservation(
                pluginID: "codex",
                processID: 501,
                processRuntimeID: "d3-dev",
                workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%51",
                conversationID: UUID().uuidString,
                displayName: "Primary Dev",
                workingDirectory: "/work/repo",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let liveInstances = try await store.reconcile([observation])
            let primaryAgent = try #require(liveInstances.first)

            let step = AgentWorkflowNode(name: "Audit", agentInstanceID: roleID, input: .init(text: "Review"))
            var definition = AgentWorkflowDefinition(
                name: "Single Role Flow",
                hostID: hostID,
                nodes: [step],
                edges: [],
                entryNodeID: step.id,
                participants: [.init(agentInstanceID: roleID, name: "Auditor")]
            )
            definition.usesRoles = true
            definition.bind(primaryAgent.target, to: roleID)
            let saved = try await store.saveDefinition(definition, expectedRevision: nil)

            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [observation] },
                schedule: { _ in },
                validateAutoCreateRoles: { candidate, instances in
                    try await coordinator.validateWorkflowAutoCreateRoles(candidate, instances: instances)
                },
                now: { now }
            )

            // 1. Start Run 1 using the saved default live Agent.
            let first = try await service.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            #expect(first.status == .running)

            // 2. Concurrent Run 2 overriding the single role to Auto-create with explicit newRoom + directory succeeds.
            let explicitSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                destination: .newRoom,
                workingDirectory: "/work/repo"
            )
            let second = try await service.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                roleLaunchSpecs: [roleID: explicitSpec],
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            #expect(second.id != first.id)
            #expect(second.status == .running)
            #expect(second.definition.launchSpec(for: roleID) == explicitSpec)

            // 3. Concurrent Run 3 overriding the single role to `.followBoundRole` (no other role to follow) is rejected.
            let followSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .followBoundRole)
            do {
                _ = try await service.start(
                    definitionID: saved.id,
                    expectedRevision: saved.revision,
                    requestID: UUID(),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    roleLaunchSpecs: [roleID: followSpec],
                    startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
                )
                Issue.record("Expected single-role followBoundRole override to fail preflight")
            } catch let rejection as AgentWorkflowStartRejection {
                #expect(rejection.message.contains("Follow-bound-role"))
            }

            let snapshot = try await store.snapshot()
            #expect(snapshot.runs.map(\.id) == [first.id, second.id])
            #expect(snapshot.definitions == [saved])
        }
    }

    @Test(arguments: ["resumeBeforeCancelled", "resumeBeforeFailure", "sameRevisionFailure", "endedRunDoesNotReschedule"])
    func rapidPauseResumeDuringProvisioningReschedulesAndIgnoresStaleErrors(mode: String) async throws {
        // R13 + R15: Rapid pause -> Continue while attempt #1 is still in flight must NOT
        // strand the run in `launching`, and a stale error from initial `controlRevision == nil`
        // must NOT pause the resumed run (`controlRevision == 2`).
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r13-r15-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), roleID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let step = AgentWorkflowNode(name: "Review", agentInstanceID: roleID, input: .init(text: "Audit"))
        var definition = AgentWorkflowDefinition(
            name: "Rapid Pause Resume",
            hostID: hostID,
            nodes: [step],
            edges: [],
            entryNodeID: step.id,
            participants: [.init(agentInstanceID: roleID, name: "Reviewer")]
        )
        definition.usesRoles = true
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/beta"), for: roleID)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)

        let freshObs = makeObservation(pid: 801, paneID: "%81", displayName: "Reviewer", directory: "/work/beta")
        let (startedStream, markStarted) = AsyncStream.makeStream(of: Bool.self)
        let (releaseStream, release) = AsyncStream.makeStream(of: Bool.self)
        let probe = AutoCreateProbe()
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            provisionRole: { _, rID, spec, record, verifyBeforeLaunch, onPaneCreated in
                let attempt = await probe.recordProvision(roleID: rID, creationID: record.creationID, existingPaneID: record.paneID, spec: spec)
                if attempt == 1 {
                    markStarted.yield(true)
                    for await _ in releaseStream {
                        break
                    }
                    if mode == "resumeBeforeFailure" || mode == "sameRevisionFailure" {
                        throw AgentWorkflowError("old launch failed")
                    }
                }
                try await verifyBeforeLaunch()
                try await onPaneCreated(freshObs.paneID, freshObs.workspacePane.serverID, freshObs.workingDirectory)
                let catalog = try await store.reconcile([freshObs])
                return try .init(instance: #require(catalog.first), launchedModelSelection: spec.modelSelection)
            },
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let service = AgentWorkflowService(store: store, scan: { _ in [] }, schedule: { await runner.schedule(runID: $0) }, now: { now })
        let run = try await service.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        for await _ in startedStream {
            break
        }

        switch mode {
        case "resumeBeforeCancelled",
             "resumeBeforeFailure":
            let snapshotBeforePause = try await store.snapshot().runs[0]
            #expect(snapshotBeforePause.controlRevision == nil)
            let paused = try await service.pause(runID: run.id, expectedRevision: snapshotBeforePause.revision)
            let resumed = try await service.resume(runID: run.id, expectedRevision: paused.revision)
            #expect(resumed.status == .running && resumed.controlRevision == 2)
            release.yield(true)
            try await waitUntil("attempt 2 completes step 1 for \(mode)") {
                let current = try await store.snapshot().runs[0]
                return current.status == .running
                    && current.provisionedRoles?[roleID]?.status == .bound
                    && current.invocations.first?.status == .awaitingAcceptance
            }
            let attempts = await probe.attempts
            #expect(attempts.count == 2)
            #expect(attempts[0].creationID == attempts[1].creationID)
        case "sameRevisionFailure":
            release.yield(true)
            try await waitUntil("same-revision failure pauses") {
                try await store.snapshot().runs[0].status == .paused
            }
            let failed = try await store.snapshot().runs[0]
            #expect(failed.issue == "old launch failed")
            #expect(await probe.attempts.count == 1)
        default: // endedRunDoesNotReschedule
            let snapshotBeforeEnd = try await store.snapshot().runs[0]
            _ = try await service.end(runID: run.id, expectedRevision: snapshotBeforeEnd.revision)
            release.yield(true)
            try await Task.sleep(for: .milliseconds(80))
            let ended = try await store.snapshot().runs[0]
            #expect(ended.status == .ended && ended.invocations.isEmpty)
            #expect(await probe.attempts.count == 1)
        }
        await runner.shutdown()
        await service.shutdown()
    }

    @Test(arguments: ["restartedWithConversation", "restartedWithEmptyConversation"])
    func restartedAgentInSamePaneDoesNotSkipFirstStepModelVerification(mode: String) async throws {
        // R14: Replacing the auto-created process in the same tmux pane before Step 1 writes
        // MUST NOT inherit the first-step model-switch bypass (processRuntimeID changed).
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r14-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), roleID = UUID()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let want = AgentModelSelection(model: "gpt-5.4", effort: "high")
        let step = AgentWorkflowNode(name: "Review", agentInstanceID: roleID, input: .init(text: "Audit"), modelSelection: want)
        var definition = AgentWorkflowDefinition(
            name: "Restart Same Pane",
            hostID: hostID,
            nodes: [step],
            edges: [],
            entryNodeID: step.id,
            participants: [.init(agentInstanceID: roleID, name: "Reviewer")]
        )
        definition.usesRoles = true
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/beta"), for: roleID)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)

        let sharedPane = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let originalObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 129, processRuntimeID: "runtime-b",
            workspacePane: sharedPane, paneID: "%11", conversationID: "",
            displayName: "Reviewer", workingDirectory: "/work/beta",
            capabilities: .init(maximumInputBytes: 50_000), readiness: .ready
        )
        let restartedObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 258, processRuntimeID: "runtime-c",
            workspacePane: sharedPane, paneID: "%11",
            conversationID: mode == "restartedWithConversation" ? UUID().uuidString : "",
            displayName: "Reviewer", workingDirectory: "/work/beta",
            capabilities: .init(maximumInputBytes: 50_000), readiness: .ready
        )

        let reserved = try await store.update(runID: run.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/beta", now: now)
        }
        let creationID = try #require(reserved.provisionedRoles?[roleID]?.creationID)
        _ = try await store.recordProvisionedRolePaneIfActive(
            runID: run.id, roleID: roleID, expectedCreationID: creationID,
            paneID: "%11", serverID: "123:456", workingDirectory: "/work/beta"
        )
        let catalog1 = try await store.reconcile([originalObs])
        let boundRun = try await #require(store.bindProvisionedRoleIfRunning(
            runID: run.id, roleID: roleID, expectedCreationID: creationID, instance: catalog1[0], launchedModelSelection: want
        ))
        #expect(boundRun.provisionedRoles?[roleID]?.boundProcessRuntimeID == "runtime-b")
        let prepared = try await store.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: step.id, now: now)
        }
        // Before restart: original empty-conversation process skips redundant /model switch.
        #expect(try await store.modelSelection(for: prepared.invocations[0]) == nil)

        // Pause, restart Agent in the exact same tmux pane, then resume.
        let paused = try await store.update(runID: run.id) { $0.pause(reason: "pause", operatorInitiated: true) }
        _ = try await store.reconcile([restartedObs])
        let resumed = try await store.resume(runID: run.id, expectedRevision: paused.revision, roundLimit: nil, now: now)
        let call = try #require(resumed.invocations.first)
        #expect(try await store.modelSelection(for: call) == want)

        let loadModelsCalls = LockIsolated(0)
        let configured = LockIsolated<[AgentModelSelection]>([])
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: directory,
                inspect: { $0 },
                loadModels: { instance in
                    loadModelsCalls.withValue { $0 += 1 }
                    return AgentModelSnapshot(
                        runtimeID: instance.processRuntimeID,
                        models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high")],
                        selection: .init(model: "gpt-5.4", effort: "low"),
                        unavailableReason: nil,
                        conversationID: instance.conversationID.isEmpty ? nil : instance.conversationID
                    )
                },
                configureModel: { _, selection, input in
                    try input.authorization.performConfiguration {
                        configured.withValue { $0.append(selection) }
                    }
                },
                submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            ).transport
        }
        let runner = AgentWorkflowRunner(store: store, transport: transport, now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await runner.schedule(runID: run.id)
        if mode == "restartedWithConversation" {
            try await waitUntil("restarted live conversation configures model") {
                try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance
            }
            #expect(loadModelsCalls.value == 1 && configured.value == [want])
        } else {
            try await waitUntil("restarted empty conversation pauses for verification") {
                try await store.snapshot().runs[0].status == .paused
            }
            let pausedAfter = try await store.snapshot().runs[0]
            #expect(loadModelsCalls.value == 1 && configured.value.isEmpty)
            #expect(pausedAfter.issue?.contains("active Agent conversation could not be verified") == true)
        }
        await runner.shutdown()
    }

    @Test(arguments: ["originalProcessRecovered", "replacedBeforeBinding", "wrongCreationID", "missingEnvEvidence"])
    func crashRecoveryAndPreBindingReplacementVerifyProcessEnvironment(mode: String) async throws {
        // R2 + R14: Launch-model bypass evidence is verified directly against the live OS
        // process environment (`CTRLX_WORKFLOW_LAUNCH_ID` + `CTRLX_WORKFLOW_LAUNCH_MODEL`).
        // A surviving original process recovers across crash/restart, whereas ANY replacement
        // process started in the same pane (before binding or after crash) fails closed.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r14-env-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("workflow.json")
        let hostID = UUID(), roleID = UUID()
        let gate = AgentWorkflowInputGate()
        let want = AgentModelSelection(model: "gpt-5.4", effort: "high")
        let step = AgentWorkflowNode(name: "Review", agentInstanceID: roleID, input: .init(text: "Audit"), modelSelection: want)
        var definition = AgentWorkflowDefinition(
            name: "Process-Bound Model Evidence",
            hostID: hostID,
            nodes: [step],
            edges: [],
            entryNodeID: step.id,
            participants: [.init(agentInstanceID: roleID, name: "Reviewer")]
        )
        definition.usesRoles = true
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/beta"), for: roleID)

        let store1 = AgentWorkflowStore(fileURL: file, hostID: hostID, inputGate: gate)
        let saved = try await store1.saveDefinition(definition, expectedRevision: nil)
        let run = try await store1.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let reserved = try await store1.update(runID: run.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/beta", now: now)
        }
        let creationID = try #require(reserved.provisionedRoles?[roleID]?.creationID)

        // Simulate Host restart before `onPaneCreated` wrote paneID.
        let store2 = AgentWorkflowStore(fileURL: file, hostID: hostID, inputGate: gate)
        let restored = try await store2.snapshot().runs[0]
        #expect(restored.status == .paused && restored.provisionedRoles?[roleID]?.paneID == nil)
        _ = try await store2.resume(runID: run.id, expectedRevision: restored.revision, roundLimit: nil, now: now)

        let tmuxRow = "123:456\u{1f}%11\u{1f}\(creationID.uuidString)\u{1f}/work/beta\n"
        let lookup = try WorkflowProvisionedPaneLookup.resolve(
            listing: .init(exitCode: 0, stdout: Data(tmuxRow.utf8), stderr: Data()),
            confirmedNoServer: false,
            creationID: creationID,
            savedPaneID: nil,
            savedServerID: nil
        )
        guard case let .found(match) = lookup else {
            Issue.record("Expected pane lookup to adopt creationID")
            return
        }
        _ = try await store2.recordProvisionedRolePaneIfActive(
            runID: run.id, roleID: roleID, expectedCreationID: creationID,
            paneID: match.paneID, serverID: match.serverID, workingDirectory: match.workingDirectory
        )

        let encodedModel = try #require(WorkflowProvisionedPaneLookup.encodeLaunchedModel(want))
        let observedEnv: [String: String]? = switch mode {
        case "originalProcessRecovered":
            [
                WorkflowProvisionedPaneLookup.launchIDEnvKey: creationID.uuidString,
                WorkflowProvisionedPaneLookup.launchModelEnvKey: encodedModel,
            ]
        case "replacedBeforeBinding":
            ["PATH": "/usr/bin"] // Replacement process in same pane does NOT inherit subshell env.
        case "wrongCreationID":
            [
                WorkflowProvisionedPaneLookup.launchIDEnvKey: UUID().uuidString,
                WorkflowProvisionedPaneLookup.launchModelEnvKey: encodedModel,
            ]
        default: // missingEnvEvidence
            nil
        }
        let verifiedModel = WorkflowProvisionedPaneLookup.verifiedLaunchedModel(
            environment: observedEnv,
            expectedCreationID: creationID
        )
        #expect(verifiedModel == (mode == "originalProcessRecovered" ? want : nil))

        let observedObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 711,
            processRuntimeID: mode == "originalProcessRecovered" ? "runtime-b" : "runtime-c",
            workspacePane: .init(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%11", conversationID: "",
            displayName: "Reviewer", workingDirectory: "/work/beta",
            capabilities: .init(maximumInputBytes: 50_000), readiness: .ready
        )
        let catalog = try await store2.reconcile([observedObs])
        let bound = try await #require(store2.bindProvisionedRoleIfRunning(
            runID: run.id, roleID: roleID, expectedCreationID: creationID,
            instance: catalog[0], launchedModelSelection: verifiedModel
        ))
        #expect(bound.provisionedRoles?[roleID]?.launchedModelSelection == verifiedModel)

        let submitted = LockIsolated(0)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store2,
                gate: gate,
                temporaryDirectory: directory,
                inspect: { $0 },
                loadModels: { instance in
                    AgentModelSnapshot(
                        runtimeID: instance.processRuntimeID,
                        models: [],
                        selection: nil,
                        unavailableReason: nil,
                        conversationID: nil
                    )
                },
                submit: { _, _, _, beforeWrite, _ in
                    try beforeWrite { }
                    submitted.withValue { $0 += 1 }
                },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            ).transport
        }
        let runner = AgentWorkflowRunner(store: store2, transport: transport, now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await runner.schedule(runID: run.id)
        if mode == "originalProcessRecovered" {
            try await waitUntil("verified original process submits step 1 once") {
                try await store2.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance
            }
            #expect(submitted.value == 1)
        } else {
            try await waitUntil("unverified or replacement process fails closed") {
                try await store2.snapshot().runs[0].status == .paused
            }
            let paused = try await store2.snapshot().runs[0]
            #expect(submitted.value == 0)
            #expect(paused.issue?.contains("active Agent conversation could not be verified") == true)
            #expect(paused.issue?.contains("Continue") == true)
        }
        await runner.shutdown()
    }

    @Test(arguments: ["directChanged", "afterModelSwitchChanged", "unchangedDirectory"])
    func inQueueDirectoryChangeRejectsSubmissionBeforeWritingAndRebuildsOnResume(mode: String) async throws {
        // R3: AgentInputWriter must recheck workingDirectory inside the input queue (both
        // initially and after model configuration) so stale directory prompts are never sent.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r3-queue-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), roleID = UUID()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let betaObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 810, processRuntimeID: "rt-810",
            workspacePane: pane, paneID: "%82", conversationID: UUID().uuidString,
            displayName: "Dev", workingDirectory: "/work/beta",
            capabilities: .init(maximumInputBytes: 50_000), readiness: .ready
        )
        let gammaObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 810, processRuntimeID: "rt-810",
            workspacePane: pane, paneID: "%82", conversationID: betaObs.conversationID,
            displayName: "Dev", workingDirectory: "/work/gamma",
            capabilities: .init(maximumInputBytes: 50_000), readiness: .ready
        )
        let catalog = try await store.reconcile([betaObs])
        let dev = try #require(catalog.first)
        let step = AgentWorkflowNode(
            name: "Implement",
            agentInstanceID: roleID,
            input: .init(text: "Do work"),
            modelSelection: mode == "afterModelSwitchChanged" ? .init(model: "gpt-5.4", effort: "high") : nil
        )
        var definition = AgentWorkflowDefinition(
            name: "Queue Directory Guard",
            hostID: hostID,
            nodes: [step],
            edges: [],
            entryNodeID: step.id,
            participants: [.init(agentInstanceID: roleID, name: "Dev")]
        )
        definition.usesRoles = true
        definition.bind(dev.target, to: roleID)
        definition.nodes[0].modelSelection = mode == "afterModelSwitchChanged" ? .init(model: "gpt-5.4", effort: "high") : nil
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)

        let inspectCount = LockIsolated(0)
        let submittedPrompts = LockIsolated<[String]>([])
        let phaseTwo = LockIsolated(false)
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: directory,
                inspect: { input in
                    var current = input
                    let n = inspectCount.withValue {
                        $0 += 1
                        return $0
                    }
                    if !phaseTwo.value {
                        if mode == "directChanged", n >= 2 {
                            current.workingDirectory = "/work/gamma"
                        } else if mode == "afterModelSwitchChanged", n >= 3 {
                            current.workingDirectory = "/work/gamma"
                        }
                    }
                    return current
                },
                loadModels: { instance in
                    AgentModelSnapshot(
                        runtimeID: instance.processRuntimeID,
                        models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["high"], defaultEffort: "high")],
                        selection: .init(model: "gpt-5.4", effort: "low"),
                        unavailableReason: nil,
                        conversationID: instance.conversationID
                    )
                },
                configureModel: { _, _, input in
                    try input.authorization.performConfiguration { }
                },
                submit: { _, file, _, beforeWrite, _ in
                    try beforeWrite { }
                    let text = try String(contentsOf: file, encoding: .utf8)
                    submittedPrompts.withValue { $0.append(text) }
                },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            ).transport
        }
        let runner = AgentWorkflowRunner(store: store, transport: transport, now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await runner.schedule(runID: run.id)
        if mode == "unchangedDirectory" {
            try await waitUntil("unchanged directory submits normally") {
                try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance
            }
            #expect(submittedPrompts.value.count == 1 && submittedPrompts.value[0].contains("/work/beta"))
        } else {
            try await waitUntil("directory change aborts before write") {
                try await store.snapshot().runs[0].status == .paused
            }
            let paused = try await store.snapshot().runs[0]
            #expect(submittedPrompts.value.isEmpty)
            #expect(paused.invocations.first?.status == .pending)
            // Reconcile the new directory and resume: rebuilt prompt MUST carry /work/gamma.
            phaseTwo.setValue(true)
            _ = try await store.reconcile([gammaObs])
            _ = try await store.resume(runID: run.id, expectedRevision: paused.revision, roundLimit: nil, now: now)
            await runner.schedule(runID: run.id)
            try await waitUntil("rebuilt prompt submits with /work/gamma") {
                try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance
            }
            #expect(submittedPrompts.value.count == 1)
            #expect(submittedPrompts.value[0].contains("/work/gamma"))
            #expect(!submittedPrompts.value[0].contains("/work/beta"))
        }
        await runner.shutdown()
    }

    @Test
    @MainActor
    func preCreateGuardsBlockTmuxWindowAndSessionCreationAndRetireUnlaunchedPane() async throws {
        // R7 + R2: `beforeCreate` prevents tmux side effects when a run pauses/expires during
        // async preparation, retires unlaunched panes if aborted before `send-keys`, and writes
        // `@ctrlx-launched-model` atomically alongside `send-keys` on normal launch.
        let model = AgentModelSelection(model: "gpt-5.4", effort: "high")
        let encodedModel = try #require(WorkflowProvisionedPaneLookup.encodeLaunchedModel(model))

        // 1. Existing Room via TmuxWindowCreation.create: cancel during real RoomDirectoryClient.resolve
        // inside RoomLaunchPreparation.prepare before `new-window` or `send-keys` executes.
        let r7Root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r7-\(UUID())")
        defer { try? FileManager.default.removeItem(at: r7Root) }
        let tmuxCalls1 = LockIsolated<[[String]]>([])
        let aborted1 = LockIsolated(false)
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            var runner = ProcessRunner()
            runner.run = { _, args, _, _ in
                tmuxCalls1.withValue { $0.append(args) }
                if args.contains("list-sessions") {
                    return ProcessResult(exitCode: 0, stdout: Data("work\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("123:456\u{1f}%91\n".utf8), stderr: Data())
            }
            $0[ProcessRunner.self] = runner
            $0[RoomDirectoryClient.self] = .init(
                resolve: { path in
                    // Simulate Pause/End/Expiry occurring while directory resolution is in flight.
                    aborted1.setValue(true)
                    return path
                },
                folderTrustIdentity: { _ in nil },
                list: { _ in throw CancellationError() },
                create: { _ in throw CancellationError() }
            )
        } operation: {
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: r7Root.appendingPathComponent("plugin"),
                stateDir: r7Root,
                appVersion: "test",
                settings: Data(#"{"autoRun":true}"#.utf8),
                marketplaceSource: r7Root
            ))
            defer { Task { await registry.disable("codex") } }
            let core = registry.core("codex")
            let tmux = TmuxService()
            let request = CreateTmuxWindow(
                sessionName: "work",
                workingDirectory: "/work/beta",
                pluginID: "codex",
                windowName: "Review",
                modelSelection: model
            )
            await #expect(throws: CancellationError.self) {
                _ = try await TmuxWindowCreation.create(
                    request,
                    core: core,
                    tmux: tmux,
                    beforeCreate: {
                        if aborted1.value {
                            throw CancellationError()
                        }
                    }
                )
            }
        }
        #expect(aborted1.value)
        let commands1 = tmuxCalls1.value.map { $0.joined(separator: " ") }
        #expect(!commands1.contains(where: { $0.contains("new-window") || $0.contains("send-keys") }))

        // 1b. Existing Room via TmuxService.newWindow: abort between `new-window` and `send-keys`
        // must NOT send the Agent command and MUST retire ONLY the unlaunched pane via guarded `kill-pane`
        // (never `kill-window`, preserving sibling panes in the same window) while clearing `@ctrlx-launch`.
        let creationID1b = UUID()
        let tmuxCalls1b = LockIsolated<[[String]]>([])
        let newWindowChecks = LockIsolated(0)
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            var runner = ProcessRunner()
            runner.run = { _, args, _, _ in
                tmuxCalls1b.withValue { $0.append(args) }
                if args.contains("new-window") {
                    return ProcessResult(exitCode: 0, stdout: Data("123:456\u{1f}%91\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("%91\n".utf8), stderr: Data())
            }
            runner.runWithInput = { _, _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()) }
            $0[ProcessRunner.self] = runner
        } operation: {
            let tmux = TmuxService()
            await #expect(throws: CancellationError.self) {
                _ = try await tmux.newWindow(
                    sessionName: "work",
                    workingDirectory: "/work/beta",
                    windowName: "Review",
                    runCommand: "codex --model gpt-5.4",
                    launchPayload: "cGF5bG9hZA==",
                    creationID: creationID1b,
                    beforeCreate: {
                        let count = newWindowChecks.withValue {
                            $0 += 1
                            return $0
                        }
                        if count >= 2 {
                            throw CancellationError()
                        }
                    }
                )
            }
        }
        let commands1b = tmuxCalls1b.value.map { $0.joined(separator: " ") }
        #expect(!commands1b.contains(where: { $0.contains("send-keys") }))
        #expect(!commands1b.contains(where: { $0.contains("kill-window") }))
        #expect(commands1b.contains(where: {
            $0.contains("kill-pane")
                && $0.contains("%91")
                && $0.contains("@ctrlx-creation-id")
                && $0.contains(creationID1b.uuidString)
                && $0.contains(RoomLaunchPreparation.launchPayloadOption)
        }))

        // 2. New Room via TmuxService.createSession: abort between `new-session` and `send-keys`
        // must NOT send the Agent launch command and MUST retire ONLY the pane via guarded `kill-pane`.
        let creationID2 = UUID()
        let tmuxCalls2 = LockIsolated<[[String]]>([])
        let beforeCreateChecks = LockIsolated(0)
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            var runner = ProcessRunner()
            runner.run = { _, args, _, _ in
                tmuxCalls2.withValue { $0.append(args) }
                if args.contains("list-sessions") {
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("new-session") {
                    return ProcessResult(exitCode: 0, stdout: Data("123:456\u{1f}%92\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("%92\n".utf8), stderr: Data())
            }
            runner.runWithInput = { _, _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()) }
            $0[ProcessRunner.self] = runner
        } operation: {
            let tmux = TmuxService()
            await #expect(throws: CancellationError.self) {
                _ = try await tmux.createSession(
                    baseName: "AutoRoom",
                    width: 120,
                    height: 40,
                    workingDirectory: "/work/beta",
                    runCommand: "codex --model gpt-5.4",
                    launchPayload: "cGF5bG9hZA==",
                    firstWindowName: "Review",
                    creationID: creationID2,
                    beforeCreate: {
                        let count = beforeCreateChecks.withValue {
                            $0 += 1
                            return $0
                        }
                        if count >= 2 {
                            throw CancellationError()
                        }
                    }
                )
            }
        }
        let commands2 = tmuxCalls2.value.map { $0.joined(separator: " ") }
        #expect(!commands2.contains(where: { $0.contains("send-keys") }))
        #expect(!commands2.contains(where: { $0.contains("kill-window") }))
        #expect(commands2.contains(where: {
            $0.contains("kill-pane")
                && $0.contains("%92")
                && $0.contains("@ctrlx-creation-id")
                && $0.contains(creationID2.uuidString)
                && $0.contains(RoomLaunchPreparation.launchPayloadOption)
        }))

        // 3. R20: Task cancellation (Host `runner.shutdown()`) while `setLaunchPayload` is in flight
        // must NOT send `send-keys`, MUST still clear `@ctrlx-launch`, and MUST retire the pane via
        // guarded `kill-pane` for BOTH `newWindow` and `createSession`.
        for mode in ["window", "session"] {
            let shutdownCreationID = UUID()
            let shutdownCalls = LockIsolated<[[String]]>([])
            let (payloadEntered, markPayloadEntered) = AsyncStream<Void>.makeStream()
            let (payloadRelease, releasePayload) = AsyncStream<Void>.makeStream()
            let task = Task { @MainActor in
                await withDependencies {
                    $0[PreferencesService.self] = .inMemory()
                    $0[SecretsService.self] = .inMemory()
                    var runner = ProcessRunner()
                    runner.run = { _, args, _, _ in
                        shutdownCalls.withValue { $0.append(args) }
                        if args.contains("list-sessions") {
                            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                        }
                        if args.contains("new-window") || args.contains("new-session") {
                            return ProcessResult(exitCode: 0, stdout: Data("123:456\u{1f}%94\n".utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data("%94\n".utf8), stderr: Data())
                    }
                    runner.runWithInput = { _, _, _, _, _ in
                        markPayloadEntered.yield(())
                        for await _ in payloadRelease {
                            break
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    $0[ProcessRunner.self] = runner
                } operation: {
                    let tmux = TmuxService()
                    await #expect(throws: CancellationError.self) {
                        if mode == "window" {
                            _ = try await tmux.newWindow(
                                sessionName: "work",
                                workingDirectory: "/work/beta",
                                windowName: "Review",
                                runCommand: "codex --model gpt-5.4",
                                launchPayload: "cGF5bG9hZA==",
                                creationID: shutdownCreationID,
                                beforeCreate: { }
                            )
                        } else {
                            _ = try await tmux.createSession(
                                baseName: "AutoRoom",
                                width: 120,
                                height: 40,
                                workingDirectory: "/work/beta",
                                runCommand: "codex --model gpt-5.4",
                                launchPayload: "cGF5bG9hZA==",
                                firstWindowName: "Review",
                                creationID: shutdownCreationID,
                                beforeCreate: { }
                            )
                        }
                    }
                }
            }
            for await _ in payloadEntered {
                break
            }
            task.cancel()
            releasePayload.yield(())
            await task.value
            let shutdownCmds = shutdownCalls.value.map { $0.joined(separator: " ") }
            #expect(!shutdownCmds.contains(where: { $0.contains("send-keys") }))
            #expect(!shutdownCmds.contains(where: { $0.contains("kill-window") }))
            #expect(shutdownCmds.contains(where: {
                $0.contains("kill-pane")
                    && $0.contains("%94")
                    && $0.contains(shutdownCreationID.uuidString)
                    && $0.contains(RoomLaunchPreparation.launchPayloadOption)
            }))
        }

        // 4. R20 preserved path: if task cancellation happens AFTER `send-keys` was already
        // dispatched, the pane MUST NOT be killed (left intact for safe adoption).
        let postSendCreationID = UUID()
        let postSendCalls = LockIsolated<[[String]]>([])
        let (sendEntered, markSendEntered) = AsyncStream<Void>.makeStream()
        let (sendRelease, releaseSend) = AsyncStream<Void>.makeStream()
        let postSendTask = Task { @MainActor in
            await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                var runner = ProcessRunner()
                runner.run = { _, args, _, _ in
                    postSendCalls.withValue { $0.append(args) }
                    if args.contains("list-sessions") {
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    if args.contains("new-session") {
                        return ProcessResult(exitCode: 0, stdout: Data("123:456\u{1f}%95\n".utf8), stderr: Data())
                    }
                    if args.joined(separator: " ").contains("send-keys") {
                        markSendEntered.yield(())
                        for await _ in sendRelease {
                            break
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data("%95\n".utf8), stderr: Data())
                }
                runner.runWithInput = { _, _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()) }
                $0[ProcessRunner.self] = runner
            } operation: {
                let tmux = TmuxService()
                _ = try? await tmux.createSession(
                    baseName: "AutoRoom",
                    width: 120,
                    height: 40,
                    workingDirectory: "/work/beta",
                    runCommand: "codex --model gpt-5.4",
                    launchPayload: "cGF5bG9hZA==",
                    firstWindowName: "Review",
                    creationID: postSendCreationID,
                    beforeCreate: { }
                )
            }
        }
        for await _ in sendEntered {
            break
        }
        postSendTask.cancel()
        releaseSend.yield(())
        await postSendTask.value
        let postSendCmds = postSendCalls.value.map { $0.joined(separator: " ") }
        #expect(postSendCmds.contains(where: { $0.contains("send-keys") }))
        #expect(!postSendCmds.contains(where: { $0.contains("kill-pane") || $0.contains("kill-window") }))

        // 5. R14: RoomLaunchPreparation.addingLaunchEnvironment scopes `CTRLX_WORKFLOW_LAUNCH_ID`
        // and `CTRLX_WORKFLOW_LAUNCH_MODEL` inside the subshell payload (never leaking into parent shell).
        let prepCreationID = UUID()
        let prep = RoomLaunchPreparation(
            workingDirectory: "/work/beta",
            launch: LaunchCommand(command: "codex", args: ["--model", "gpt-5.4"])
        ).addingLaunchEnvironment([
            WorkflowProvisionedPaneLookup.launchIDEnvKey: prepCreationID.uuidString,
            WorkflowProvisionedPaneLookup.launchModelEnvKey: encodedModel,
        ])
        let agentLaunch = try #require(try prep.agentLaunch(shell: "/bin/zsh", tmuxExecutable: "/opt/homebrew/bin/tmux"))
        let payloadScript = try #require(agentLaunch.payload.flatMap { Data(base64Encoded: $0) }.flatMap { String(data: $0, encoding: .utf8) })
        #expect(agentLaunch.command.hasPrefix("( "))
        #expect(payloadScript.contains("export \(WorkflowProvisionedPaneLookup.launchIDEnvKey)='\(prepCreationID.uuidString)'"))
        #expect(payloadScript.contains("export \(WorkflowProvisionedPaneLookup.launchModelEnvKey)='\(encodedModel)'"))
    }

    @Test
    func liveKernelProcessEnvironmentVerifiesOriginalChildAndRejectsSiblingProcess() async throws {
        // R14 live macOS KERN_PROCARGS2 verification: `WorkspaceAgentProcessClient.liveValue.environment`
        // reads `CTRLX_WORKFLOW_LAUNCH_ID` + `CTRLX_WORKFLOW_LAUNCH_MODEL` from a child launched with
        // those env vars, and returns nil/unverified for a sibling process launched without them.
        let creationID = UUID()
        let model = AgentModelSelection(model: "gpt-5.4", effort: "high")
        let encoded = try #require(WorkflowProvisionedPaneLookup.encodeLaunchedModel(model))
        let binDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r14-proc-\(UUID())")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: binDir) }
        let source = binDir.appendingPathComponent("agent.c")
        let executable = binDir.appendingPathComponent("agent")
        try "#include <unistd.h>\nint main(void) { sleep(30); return 0; }\n".write(to: source, atomically: true, encoding: .utf8)
        let compile = try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            try await ProcessRunner.liveValue.run("/usr/bin/clang", [source.path, "-o", executable.path], nil, 15)
        }
        try #require(compile.isSuccess, "\(compile.stderrString)")

        func startChild(environment: [String: String]) throws -> (process: Process, stop: @Sendable () async -> Void) {
            let process = Process()
            process.executableURL = executable
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let exits = AsyncStream<Int32> { continuation in
                process.terminationHandler = { ended in
                    continuation.yield(ended.terminationStatus)
                    continuation.finish()
                }
            }
            try process.run()
            return (process, {
                if process.isRunning {
                    process.terminate()
                }
                var iterator = exits.makeAsyncIterator()
                _ = await iterator.next()
            })
        }

        var taggedEnv = ProcessInfo.processInfo.environment
        taggedEnv[WorkflowProvisionedPaneLookup.launchIDEnvKey] = creationID.uuidString
        taggedEnv[WorkflowProvisionedPaneLookup.launchModelEnvKey] = encoded
        let taggedChild = try startChild(environment: taggedEnv)

        var untaggedEnv = ProcessInfo.processInfo.environment
        untaggedEnv.removeValue(forKey: WorkflowProvisionedPaneLookup.launchIDEnvKey)
        untaggedEnv.removeValue(forKey: WorkflowProvisionedPaneLookup.launchModelEnvKey)
        let untaggedChild = try startChild(environment: untaggedEnv)

        do {
            let taggedPID = String(taggedChild.process.processIdentifier)
            let untaggedPID = String(untaggedChild.process.processIdentifier)
            let taggedRuntime = try #require(AgentSessionIdentityClient.processRuntimeID(taggedPID))
            let untaggedRuntime = try #require(AgentSessionIdentityClient.processRuntimeID(untaggedPID))

            let liveClient = WorkspaceAgentProcessClient.liveValue
            let env1 = await liveClient.environment(taggedPID, taggedRuntime)
            let env2 = await liveClient.environment(untaggedPID, untaggedRuntime)
            #expect(WorkflowProvisionedPaneLookup.verifiedLaunchedModel(environment: env1, expectedCreationID: creationID) == model)
            #expect(WorkflowProvisionedPaneLookup.verifiedLaunchedModel(environment: env2, expectedCreationID: creationID) == nil)
            // Wrong runtimeID for the tagged PID must also fail closed.
            let mismatched = await liveClient.environment(taggedPID, "wrong-runtime-id")
            #expect(WorkflowProvisionedPaneLookup.verifiedLaunchedModel(environment: mismatched, expectedCreationID: creationID) == nil)
        } catch {
            await taggedChild.stop()
            await untaggedChild.stop()
            throw error
        }
        await taggedChild.stop()
        await untaggedChild.stop()
    }

    @Test
    func publisherDirectoryChangeRefreshesPendingProducerAndBlocksStaleWrite() throws {
        // R3: When ONLY the publisher behind an artifact-verified approval gate changes its
        // working directory while a producer invocation is still pending, `refreshBindings`
        // must refresh `Publisher working directory` in the producer's prompt and `beginWriting`
        // must reject stale publisher directories if not refreshed.
        let hostID = UUID(), builderRole = UUID(), pubRole = UUID()
        let builderPane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let pubPane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let builderA = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 901, processRuntimeID: "rt-b1",
            workspacePane: builderPane, paneID: "%90", conversationID: "conv-b1", displayName: "Builder",
            workingDirectory: "/work/repo-a", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let builderB = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 901, processRuntimeID: "rt-b1",
            workspacePane: builderPane, paneID: "%90", conversationID: "conv-b1", displayName: "Builder",
            workingDirectory: "/work/repo-b", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let pubA = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 902, processRuntimeID: "rt-p1",
            workspacePane: pubPane, paneID: "%91", conversationID: "conv-p1", displayName: "Publisher",
            workingDirectory: "/work/repo-a", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let pubB = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 902, processRuntimeID: "rt-p1",
            workspacePane: pubPane, paneID: "%91", conversationID: "conv-p1", displayName: "Publisher",
            workingDirectory: "/work/repo-b", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let prepNode = AgentWorkflowNode(name: "Build", agentInstanceID: builderRole, input: .init(text: "Build candidate"))
        let pubNode = AgentWorkflowNode(name: "Publish", agentInstanceID: pubRole, input: .init(text: "Publish candidate"), initialTask: .omit)
        var definition = AgentWorkflowDefinition(
            name: "Artifact Publisher Move",
            hostID: hostID,
            nodes: [prepNode, pubNode],
            edges: [.init(source: prepNode.id, target: pubNode.id)],
            entryNodeID: prepNode.id,
            participants: [
                .init(agentInstanceID: builderRole, name: "Builder"),
                .init(agentInstanceID: pubRole, name: "Publisher"),
            ]
        )
        definition.usesRoles = true
        definition.bind(builderA.target, to: builderRole)
        definition.bind(pubA.target, to: pubRole)
        try definition.insertApproval(before: pubNode.id)
        let gateID = try #require(definition.nodes.first(where: { $0.kind == .approval })?.id)
        definition.setRequiresArtifacts(true, for: gateID)

        var execution = try AgentWorkflowExecution(
            definition: definition,
            instances: [builderA, pubA],
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        let pending = try execution.prepareInvocation(nodeID: prepNode.id, now: now)
        #expect(pending.delivery.input.text.contains("Publisher working directory (for relative artifact paths and Git HEAD): /work/repo-a"))

        // 1. Neither directory changes: refreshBindings keeps exact delivery & revision untouched.
        let revisionBeforeNoop = execution.run.revision
        _ = try execution.refreshBindings(instances: [builderA, pubA])
        #expect(execution.run.revision == revisionBeforeNoop)
        #expect(execution.run.invocations[0].delivery.input == pending.delivery.input)

        // 2. D2: ONLY publisher moves to /work/repo-b while paused -> resume rejects cross-directory drift!
        execution.pause(reason: "Switch publisher worktree", operatorInitiated: true)
        #expect(throws: AgentWorkflowError.self) {
            try execution.resume(instances: [builderA, pubB], now: now)
        }

        // 3. Both move to /work/repo-b -> resume succeeds and refreshes BOTH working directory hints!
        try execution.resume(instances: [builderB, pubB], now: now)
        let refreshedBoth = execution.run.invocations[0]
        #expect(refreshedBoth.id == pending.id)
        #expect(refreshedBoth.delivery.input.text.contains("Working directory (work within this workspace unless explicitly instructed otherwise): /work/repo-b"))
        #expect(refreshedBoth.delivery.input.text.contains("Publisher working directory (for relative artifact paths and Git HEAD): /work/repo-b"))
        #expect(!refreshedBoth.delivery.input.text.contains("/work/repo-a"))

        // 4. Stale publisher directory without refresh is rejected at beginWriting.
        var staleRun = execution.run
        if let pubIdx = staleRun.instances.firstIndex(where: { $0.agentID == pubB.agentID }) {
            staleRun.instances[pubIdx] = pubA
        }
        var staleExecution = try AgentWorkflowExecution(validating: staleRun)
        #expect(throws: AgentWorkflowError.self) {
            try staleExecution.beginWriting(invocationID: pending.id, instance: builderB, now: now)
        }

        // 5. Freshly aligned state enters .writing cleanly.
        try execution.beginWriting(invocationID: pending.id, instance: builderB, now: now)
        #expect(execution.run.invocations[0].status == .writing)
    }

    @Test
    func autoCreateRoleStepInheritsCurrentActiveModelAndAllowsExplicitSwitchBack() async throws {
        // R16: Role launch preset is low, Step 1 overrides to high (launches on high),
        // Step 2 has modelSelection == nil (inherits current high without switching),
        // Step 3 explicitly selects low (switches back to low).
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r16-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), roleID = UUID()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let low = AgentModelSelection(model: "gpt-5.4", effort: "low")
        let high = AgentModelSelection(model: "gpt-5.4", effort: "high")
        let step1 = AgentWorkflowNode(name: "Audit", agentInstanceID: roleID, input: .init(text: "S1"), modelSelection: high)
        let step2 = AgentWorkflowNode(name: "Summarize", agentInstanceID: roleID, input: .init(text: "S2"), initialTask: .omit, modelSelection: nil)
        let step3 = AgentWorkflowNode(name: "Polish", agentInstanceID: roleID, input: .init(text: "S3"), initialTask: .omit, modelSelection: low)
        var definition = AgentWorkflowDefinition(
            name: "Model Inheritance",
            hostID: hostID,
            nodes: [step1, step2, step3],
            edges: [
                .init(source: step1.id, target: step2.id),
                .init(source: step2.id, target: step3.id),
            ],
            entryNodeID: step1.id,
            participants: [.init(agentInstanceID: roleID, name: "Reviewer")]
        )
        definition.usesRoles = true
        definition.setLaunchSpec(.init(pluginID: "codex", modelSelection: low, destination: .newRoom, workingDirectory: "/work/beta"), for: roleID)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)

        let freshObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 820, processRuntimeID: "rt-820",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%83", conversationID: "",
            displayName: "Reviewer", workingDirectory: "/work/beta",
            capabilities: .init(maximumInputBytes: 50_000), readiness: .ready
        )
        let launchModel = LockIsolated<AgentModelSelection?>(nil)
        let stepSelections = LockIsolated<[AgentModelSelection?]>([])
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { call, _ in
                let sel = try await store.modelSelection(for: call)
                stepSelections.withValue { $0.append(sel) }
            }),
            provisionRole: { _, _, spec, _, verify, onPaneCreated in
                try await verify()
                launchModel.setValue(spec.modelSelection)
                try await onPaneCreated("%83", "srv", "/work/beta")
                return try await .init(instance: #require(store.reconcile([freshObs]).first), launchedModelSelection: spec.modelSelection)
            },
            now: { now },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        await runner.schedule(runID: run.id)
        try await waitUntil("step 1 written") { try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance }
        var bound = try await #require(store.snapshot().runs[0].instances.first)
        bound.conversationID = UUID().uuidString
        let call1 = try await #require(store.snapshot().runs[0].invocations.first)
        try await runner.accepted(runID: run.id, invocationID: call1.id, instance: bound, nativeTurnID: "t1", bindFirstConversation: true)
        try await runner.succeeded(runID: run.id, result: .init(invocationID: call1.id, nativeTurnID: "t1", text: "ok1", completedAt: now), instance: bound)
        try await waitUntil("step 2 written") {
            let calls = try await store.snapshot().runs[0].invocations
            return calls.count == 2 && calls[1].status == .awaitingAcceptance
        }
        let call2 = try await store.snapshot().runs[0].invocations[1]
        try await runner.accepted(runID: run.id, invocationID: call2.id, instance: bound, nativeTurnID: "t2")
        try await runner.succeeded(runID: run.id, result: .init(invocationID: call2.id, nativeTurnID: "t2", text: "ok2", completedAt: now), instance: bound)
        try await waitUntil("step 3 written") {
            let calls = try await store.snapshot().runs[0].invocations
            return calls.count == 3 && calls[2].status == .awaitingAcceptance
        }
        #expect(launchModel.value == high)
        #expect(stepSelections.value == [nil, nil, low])
        await runner.shutdown()
    }

    @Test
    func operatorCLIRejectsDuplicateCaseVariantRoleUUIDsInStartOverrides() async throws {
        // R17: Duplicate role UUIDs differing only in letter case in `role_launch_specs` or
        // `role_bindings` must be rejected before creating a run, while a single lowercase UUID
        // still succeeds.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r17-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID()
        let role = try #require(UUID(uuidString: "12345678-90AB-4CDE-8FAB-0123456789AB"))
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: .init())
        let step = AgentWorkflowNode(name: "Audit", agentInstanceID: role)
        var definition = AgentWorkflowDefinition(
            name: "CLI Case Dedup",
            hostID: hostID,
            nodes: [step],
            edges: [],
            entryNodeID: step.id,
            participants: [.init(agentInstanceID: role, name: "Reviewer")]
        )
        definition.usesRoles = true
        definition.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/default"), for: role)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let service = AgentWorkflowService(store: store, scan: { _ in [] }, schedule: { _ in }, now: { now })
        let peer = try #require(PluginIngressPeer.capture(peerPID: 991, userID: 501) { pid in
            pid == 991 ? .init(processID: 991, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0) : nil
        })
        let authorizer = CLICallerAuthorizer(
            isOperatorCLIEnabled: { true },
            managedAgents: { ManagedAgentProcessSnapshot(agents: []) },
            confirmOperator: { _, _, _ in .approved }
        )

        let specA = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/one")
        let specB = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/two")
        let dupSpecsResp = try await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "dup-specs", method: "workflow.start", params: [
                "id": .string(saved.id.uuidString),
                "revision": .int(saved.revision),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))),
                "room_id": .string(UUID().uuidString),
                "role_launch_specs": .object([
                    role.uuidString: JSONValue(encoding: specA),
                    role.uuidString.lowercased(): JSONValue(encoding: specB),
                ]),
            ]),
            peer: peer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { command, op in try await service.handle(command, operatorName: op) }
        )
        #expect(dupSpecsResp.error?.message.contains("Duplicate role UUID") == true)
        #expect(try await store.snapshot().runs.isEmpty)

        let targetA = AgentWorkflowTarget(hostID: hostID, windowID: UUID(), paneID: UUID())
        let targetB = AgentWorkflowTarget(hostID: hostID, windowID: UUID(), paneID: UUID())
        let dupBindingsResp = try await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "dup-bindings", method: "workflow.start", params: [
                "id": .string(saved.id.uuidString),
                "revision": .int(saved.revision),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))),
                "room_id": .string(UUID().uuidString),
                "role_bindings": .object([
                    role.uuidString: JSONValue(encoding: targetA),
                    role.uuidString.lowercased(): JSONValue(encoding: targetB),
                ]),
            ]),
            peer: peer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { command, op in try await service.handle(command, operatorName: op) }
        )
        #expect(dupBindingsResp.error?.message.contains("Duplicate role UUID") == true)
        #expect(try await store.snapshot().runs.isEmpty)

        // Preserved path: single lowercase role UUID starts cleanly.
        let lowerResp = try await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "lower-ok", method: "workflow.start", params: [
                "id": .string(saved.id.uuidString),
                "revision": .int(saved.revision),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))),
                "room_id": .string(UUID().uuidString),
                "role_launch_specs": .object([
                    role.uuidString.lowercased(): JSONValue(encoding: specA),
                ]),
            ]),
            peer: peer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { command, op in try await service.handle(command, operatorName: op) }
        )
        #expect(lowerResp.error == nil)
        #expect(try await store.snapshot().runs.first?.definition.launchSpec(for: role)?.workingDirectory == "/work/one")
        await service.shutdown()
    }

    @Test(arguments: ["beforeAuthorize", "duringModelSwitch", "unchanged"])
    func inQueuePublisherDirectoryChangeAbortsProducerBeforeWriteAndRebuildsOnResume(mode: String) async throws {
        // R3: If an independent publisher moves to a new working directory while the producer
        // is already in `.writing` (either before `authorizeWrite` or during `configureModel`),
        // the stale prompt must NOT be submitted; the run pauses cleanly as `.pending` and
        // rebuilds with the updated publisher directory on Continue.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-autocreate-r3-pubqueue-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hostID = UUID(), builderRole = UUID(), pubRole = UUID()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let builderPane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let pubPane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let builderObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 941, processRuntimeID: "rt-941",
            workspacePane: builderPane, paneID: "%96", conversationID: UUID().uuidString,
            displayName: "Builder", workingDirectory: "/work/repo-a",
            capabilities: .init(maximumInputBytes: 50_000), readiness: .ready
        )
        var builderObsB = builderObs
        builderObsB.workingDirectory = "/work/repo-b"
        let pubObsA = AgentWorkflowObservation(
            pluginID: "codex", processID: 942, processRuntimeID: "rt-942",
            workspacePane: pubPane, paneID: "%97", conversationID: UUID().uuidString,
            displayName: "Publisher", workingDirectory: "/work/repo-a",
            capabilities: .init(maximumInputBytes: 50_000), readiness: .ready
        )
        let pubObsB = AgentWorkflowObservation(
            pluginID: "codex", processID: 942, processRuntimeID: "rt-942",
            workspacePane: pubPane, paneID: "%97", conversationID: pubObsA.conversationID,
            displayName: "Publisher", workingDirectory: "/work/repo-b",
            capabilities: .init(maximumInputBytes: 50_000), readiness: .ready
        )
        let catalog = try await store.reconcile([builderObs, pubObsA])
        let builder = try #require(catalog.first { $0.paneID == "%96" })
        let publisher = try #require(catalog.first { $0.paneID == "%97" })

        let prepNode = AgentWorkflowNode(name: "Build", agentInstanceID: builderRole, input: .init(text: "Produce manifest"))
        let pubNode = AgentWorkflowNode(name: "Publish", agentInstanceID: pubRole, input: .init(text: "Publish"), initialTask: .omit)
        var definition = AgentWorkflowDefinition(
            name: "Publisher Queue Guard",
            hostID: hostID,
            nodes: [prepNode, pubNode],
            edges: [.init(source: prepNode.id, target: pubNode.id)],
            entryNodeID: prepNode.id,
            participants: [
                .init(agentInstanceID: builderRole, name: "Builder"),
                .init(agentInstanceID: pubRole, name: "Publisher"),
            ]
        )
        definition.usesRoles = true
        definition.bind(builder.target, to: builderRole)
        definition.bind(publisher.target, to: pubRole)
        if mode == "duringModelSwitch" {
            definition.nodes[0].modelSelection = .init(model: "gpt-5.4", effort: "high")
        }
        try definition.insertApproval(before: pubNode.id)
        let gateID = try #require(definition.nodes.first(where: { $0.kind == .approval })?.id)
        definition.setRequiresArtifacts(true, for: gateID)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)

        let inspectCalls = LockIsolated(0)
        let switchedPublisher = LockIsolated(false)
        let submittedPrompts = LockIsolated<[String]>([])
        let transport = await MainActor.run {
            AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: directory,
                inspect: { input in
                    let n = inspectCalls.withValue {
                        $0 += 1
                        return $0
                    }
                    if mode == "beforeAuthorize", n == 2, !switchedPublisher.value {
                        switchedPublisher.setValue(true)
                        _ = try await store.reconcile([builderObs, pubObsB])
                    }
                    return input
                },
                loadModels: { instance in
                    AgentModelSnapshot(
                        runtimeID: instance.processRuntimeID,
                        models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high")],
                        selection: .init(model: "gpt-5.4", effort: "low"),
                        unavailableReason: nil,
                        conversationID: instance.conversationID
                    )
                },
                configureModel: { _, _, input in
                    try input.authorization.performConfiguration { }
                    if mode == "duringModelSwitch", !switchedPublisher.value {
                        switchedPublisher.setValue(true)
                        _ = try await store.reconcile([builderObs, pubObsB])
                    }
                },
                submit: { _, file, _, beforeWrite, _ in
                    try beforeWrite { }
                    let text = try String(contentsOf: file, encoding: .utf8)
                    submittedPrompts.withValue { $0.append(text) }
                },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            ).transport
        }
        let runner = AgentWorkflowRunner(store: store, transport: transport, now: { now }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await runner.schedule(runID: run.id)

        if mode == "unchanged" {
            try await waitUntil("unchanged publisher submits once") {
                try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance
            }
            #expect(submittedPrompts.value.count == 1)
            #expect(submittedPrompts.value[0].contains("/work/repo-a"))
        } else {
            try await waitUntil("stale publisher directory pauses and reverts before write for \(mode)") {
                let run = try await store.snapshot().runs[0]
                return run.status == .paused && run.invocations.first?.status == .pending
            }
            let paused = try await store.snapshot().runs[0]
            let originalInvocationID = try #require(paused.invocations.first?.id)
            #expect(submittedPrompts.value.isEmpty)
            #expect(paused.invocations.first?.status == .pending)
            #expect(
                paused.issue?.contains("publisher") == true
                    || paused.issue?.contains("authorized") == true
                    || paused.issue?.contains("working directories") == true
            )

            // D2: Resume rejects while Builder (/work/repo-a) and Publisher (/work/repo-b) still differ.
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await store.resume(runID: run.id, expectedRevision: paused.revision, roundLimit: nil, now: now)
            }
            // Align Builder to /work/repo-b as well -> resume rebuilds the same invocation with /work/repo-b and submits once.
            _ = try await store.reconcile([builderObsB, pubObsB])
            _ = try await store.resume(runID: run.id, expectedRevision: paused.revision, roundLimit: nil, now: now)
            await runner.schedule(runID: run.id)
            try await waitUntil("resumed producer submits updated publisher dir for \(mode)") {
                try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance
            }
            let finalRun = try await store.snapshot().runs[0]
            #expect(finalRun.invocations.count == 1 && finalRun.invocations[0].id == originalInvocationID)
            #expect(submittedPrompts.value.count == 1)
            #expect(submittedPrompts.value[0].contains("/work/repo-b"))
            #expect(!submittedPrompts.value[0].contains("/work/repo-a"))
        }
        await runner.shutdown()
    }

    @Test(arguments: ["window", "session"])
    @MainActor
    func payloadInstallFailureRetiresUnlaunchedPaneSoContinueRelaunchesFresh(mode: String) async {
        // R21: If `setLaunchPayload` (`source-file -`) fails before `send-keys` is dispatched,
        // `TmuxService.newWindow` / `createSession` MUST retire the unlaunched pane using the
        // server + `@ctrlx-creation-id` guarded `kill-pane` (never `kill-window`) and propagate
        // the original error so Continue does not adopt an empty shell pane.
        let creationID = UUID()
        let tmuxCalls = LockIsolated<[[String]]>([])
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            var runner = ProcessRunner()
            runner.run = { _, args, _, _ in
                tmuxCalls.withValue { $0.append(args) }
                if args.contains("list-sessions") {
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("new-window") || args.contains("new-session") {
                    return ProcessResult(exitCode: 0, stdout: Data("123:456\u{1f}%98\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("%98\n".utf8), stderr: Data())
            }
            runner.runWithInput = { _, _, _, _, _ in
                ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("could not install launch payload".utf8))
            }
            $0[ProcessRunner.self] = runner
        } operation: {
            let tmux = TmuxService()
            do {
                if mode == "window" {
                    _ = try await tmux.newWindow(
                        sessionName: "work",
                        workingDirectory: "/work/beta",
                        windowName: "Review",
                        runCommand: "codex --model gpt-5.4",
                        launchPayload: "cGF5bG9hZA==",
                        creationID: creationID,
                        beforeCreate: { }
                    )
                } else {
                    _ = try await tmux.createSession(
                        baseName: "AutoRoom",
                        width: 120,
                        height: 40,
                        workingDirectory: "/work/beta",
                        runCommand: "codex --model gpt-5.4",
                        launchPayload: "cGF5bG9hZA==",
                        firstWindowName: "Review",
                        creationID: creationID,
                        beforeCreate: { }
                    )
                }
                Issue.record("Expected payload install failure to throw")
            } catch {
                #expect(error.localizedDescription.contains("could not install launch payload"))
                #expect(!error.localizedDescription.contains("Check that tab before retrying"))
            }
        }
        let commands = tmuxCalls.value.map { $0.joined(separator: " ") }
        #expect(!commands.contains(where: { $0.contains("send-keys") }))
        #expect(!commands.contains(where: { $0.contains("kill-window") }))
        #expect(commands.contains(where: {
            $0.contains("kill-pane")
                && $0.contains("%98")
                && $0.contains("@ctrlx-creation-id")
                && $0.contains(creationID.uuidString)
                && $0.contains(RoomLaunchPreparation.launchPayloadOption)
        }))

        // Preserved path: once `send-keys` WAS dispatched and a later error occurs, the pane
        // MUST NOT be killed (outcome unknown, keep pane for safe adoption).
        let postSendCreationID = UUID()
        let postSendCalls = LockIsolated<[[String]]>([])
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            var runner = ProcessRunner()
            runner.run = { _, args, _, _ in
                postSendCalls.withValue { $0.append(args) }
                let joined = args.joined(separator: " ")
                if args.contains("list-sessions") {
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("new-window") || args.contains("new-session") {
                    return ProcessResult(exitCode: 0, stdout: Data("123:456\u{1f}%99\n".utf8), stderr: Data())
                }
                if joined.contains("send-keys") {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("transient send-keys failure".utf8))
                }
                return ProcessResult(exitCode: 0, stdout: Data("%99\n".utf8), stderr: Data())
            }
            runner.runWithInput = { _, _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()) }
            $0[ProcessRunner.self] = runner
        } operation: {
            let tmux = TmuxService()
            await #expect(throws: (any Error).self) {
                if mode == "window" {
                    _ = try await tmux.newWindow(
                        sessionName: "work",
                        workingDirectory: "/work/beta",
                        windowName: "Review",
                        runCommand: "codex --model gpt-5.4",
                        launchPayload: "cGF5bG9hZA==",
                        creationID: postSendCreationID,
                        beforeCreate: { }
                    )
                } else {
                    _ = try await tmux.createSession(
                        baseName: "AutoRoom",
                        width: 120,
                        height: 40,
                        workingDirectory: "/work/beta",
                        runCommand: "codex --model gpt-5.4",
                        launchPayload: "cGF5bG9hZA==",
                        firstWindowName: "Review",
                        creationID: postSendCreationID,
                        beforeCreate: { }
                    )
                }
            }
        }
        let postSendCommands = postSendCalls.value.map { $0.joined(separator: " ") }
        #expect(postSendCommands.contains(where: { $0.contains("send-keys") }))
        #expect(!postSendCommands.contains(where: { $0.contains("kill-pane") || $0.contains("kill-window") }))

        // R22 preserved path: non-Workflow callers (e.g. AgentRoleRecovery / OrbieDelegation)
        // pass `creationID` WITHOUT `beforeCreate`. When payload installation fails or the task
        // is cancelled before `send-keys`, `@ctrlx-launch` is cleared while the tagged pane MUST
        // remain alive so role recovery can still locate its creation marker on retry.
        let nonWorkflowCreationID = UUID()
        let nonWorkflowCalls = LockIsolated<[[String]]>([])
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            var runner = ProcessRunner()
            runner.run = { _, args, _, _ in
                nonWorkflowCalls.withValue { $0.append(args) }
                if args.contains("list-sessions") {
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("new-window") || args.contains("new-session") {
                    return ProcessResult(exitCode: 0, stdout: Data("123:456\u{1f}%100\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("%100\n".utf8), stderr: Data())
            }
            runner.runWithInput = { _, _, _, _, _ in
                ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("could not install launch payload".utf8))
            }
            $0[ProcessRunner.self] = runner
        } operation: {
            let tmux = TmuxService()
            await #expect(throws: (any Error).self) {
                if mode == "window" {
                    _ = try await tmux.newWindow(
                        sessionName: "work",
                        workingDirectory: "/work/beta",
                        windowName: "Recovered",
                        runCommand: "codex",
                        launchPayload: "cGF5bG9hZA==",
                        creationID: nonWorkflowCreationID
                    )
                } else {
                    _ = try await tmux.createSession(
                        baseName: "Orbie",
                        width: 120,
                        height: 40,
                        workingDirectory: "/work/beta",
                        runCommand: "codex",
                        launchPayload: "cGF5bG9hZA==",
                        firstWindowName: "Recovered",
                        creationID: nonWorkflowCreationID
                    )
                }
            }
        }
        let nonWorkflowCommands = nonWorkflowCalls.value.map { $0.joined(separator: " ") }
        #expect(!nonWorkflowCommands.contains(where: { $0.contains("send-keys") }))
        #expect(!nonWorkflowCommands.contains(where: { $0.contains("kill-pane") || $0.contains("kill-window") }))
        #expect(nonWorkflowCommands.contains(where: {
            $0.contains("set-option -pu") && $0.contains("%100") && $0.contains(RoomLaunchPreparation.launchPayloadOption)
        }))
    }

    @Test(arguments: ["newRoom", "existingRoom"])
    @MainActor
    func delayedProvisioningRejectsSymlinkSwappedToOrbieDirectoryWhilePreservingExistingPaneRecovery(destinationMode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-delayed-guard-\(UUID())")
        let validDir = root.appendingPathComponent("valid-project")
        let workLink = root.appendingPathComponent("work-link")
        let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("ctrlx-root"))
        try FileManager.default.createDirectory(at: validDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.orbieDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: workLink.path, withDestinationPath: validDir.path)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let roleID = UUID()
        let nodeID = UUID()
        let existingSessionID = UUID()
        let existingWindowID = UUID()
        let existingPaneUUID = UUID()
        let existingIdentity = WorkspacePaneIdentity(
            serverID: "1:500",
            sessionID: existingSessionID,
            windowID: existingWindowID,
            paneID: existingPaneUUID
        )
        let sessionRef = AgentWorkflowSessionReference(existingIdentity)
        let spec: AgentWorkflowAgentLaunchSpec = destinationMode == "existingRoom"
            ? .init(pluginID: "codex", destination: .existingRoom, session: sessionRef, workingDirectory: workLink.path)
            : .init(pluginID: "codex", destination: .newRoom, workingDirectory: workLink.path)

        var definition = AgentWorkflowDefinition(
            name: "Delayed Guard",
            hostID: hostID,
            nodes: [AgentWorkflowNode(id: nodeID, name: "Worker", agentInstanceID: roleID, input: .init(text: "Run"))],
            edges: [],
            entryNodeID: nodeID,
            initialInput: .init(text: "Task"),
            participants: [.init(agentInstanceID: roleID, name: "Worker")]
        )
        definition.usesRoles = true
        definition.setLaunchSpec(spec, for: roleID)

        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflow.json"), hostID: hostID, inputGate: gate)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        // 1. Workflow starts cleanly while `work-link` points to `valid-project` (passes start-time guard).
        let startedRun = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            forbiddenAutoCreateDirectory: paths.orbieDirectory.path,
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let creationID = UUID()
        let runWithRecord = try await store.update(runID: startedRun.id) { execution in
            _ = try execution.beginProvisioningRole(
                roleID: roleID,
                creationID: creationID,
                pluginID: "codex",
                workingDirectory: workLink.path,
                now: now
            )
        }
        let roleRecord = try #require(runWithRecord.provisionedRoles?[roleID])

        // 2. Before delayed provisioning runs (or after pause/resume), swap `work-link` -> `paths.orbieDirectory`.
        try FileManager.default.removeItem(at: workLink)
        try FileManager.default.createSymbolicLink(atPath: workLink.path, withDestinationPath: paths.orbieDirectory.path)

        let codexCore = CodexPluginCore()
        let spawnedCommands = LockIsolated<[[String]]>([])
        let sep = String(PaneInfo.fieldSeparator)
        let existingPaneRow = [
            "%1", "Work", "0", "0", "bash", validDir.path, "120", "40", "1", "shell", "", "shell",
            "1", "", "", "", "@1", "1:500", existingSessionID.uuidString, existingWindowID.uuidString, existingPaneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)

        let recoveredPaneUUID = UUID()
        let recoveredIdentity = WorkspacePaneIdentity(
            serverID: "1:500",
            sessionID: existingSessionID,
            windowID: UUID(),
            paneID: recoveredPaneUUID
        )
        let recoveredObservation = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 4_242,
            processRuntimeID: "501:4242:100:0",
            workspacePane: recoveredIdentity,
            paneID: "%12",
            conversationID: UUID().uuidString,
            displayName: "Worker",
            workingDirectory: workLink.path,
            capabilities: codexCore.workflowCapabilities,
            readiness: .ready
        )
        let existingLookupMatches = LockIsolated(false)
        let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in
            existingLookupMatches.value ? [recoveredObservation] : []
        }
        let workflowService = AgentWorkflowService(
            store: store,
            scan: { _ in
                try await catalog.snapshotEntries(refresh: true).map { AgentWorkflowObservation($0.instance) }
            },
            schedule: { _ in }
        )

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [:] }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("new-session") || arguments.contains("new-window") {
                    spawnedCommands.withValue { $0.append(arguments) }
                }
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        if existingLookupMatches.value {
                            let row = "1:500\u{1f}%12\u{1f}\(creationID.uuidString)\u{1f}\(workLink.path)\n"
                            return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((existingPaneRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = paths
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = catalog
            coordinator.agentWorkflowService = workflowService
            coordinator.tmuxService.workflowInputGate = gate

            // New launch MUST fail closed with zero new-session / new-window tmux calls.
            do {
                _ = try await coordinator.provisionWorkflowRole(
                    run: runWithRecord,
                    roleID: roleID,
                    spec: spec,
                    record: roleRecord,
                    readyComposerSettleDelay: .milliseconds(10),
                    readinessPollInterval: .milliseconds(10),
                    verifyBeforeLaunch: { },
                    onPaneCreated: { _, _, _ in }
                )
                Issue.record("Expected delayed provisioning into swapped orbieDirectory symlink to be rejected")
            } catch {
                #expect(error.localizedDescription.contains("Orbie's own role directory"))
            }
            #expect(spawnedCommands.value.isEmpty)

            // 3. Preserved path: when the pane was already created earlier (`lookupExistingWorkflowPane == .found`),
            //    idempotent recovery succeeds without spawning any duplicate tab.
            existingLookupMatches.setValue(true)
            let recovered = try await coordinator.provisionWorkflowRole(
                run: runWithRecord,
                roleID: roleID,
                spec: spec,
                record: roleRecord,
                readyComposerSettleDelay: .milliseconds(10),
                readinessPollInterval: .milliseconds(10),
                verifyBeforeLaunch: { },
                onPaneCreated: { _, _, _ in }
            )
            #expect(recovered.instance.paneID == "%12")
            #expect(spawnedCommands.value.isEmpty)
        }
    }

    #if os(macOS)
        @Test("R03 (Round 2): Workflow auto-create initializes project-bound shortcuts for existing and new Rooms while preserving unbound Official fallback", arguments: ["existingRoom", "newRoom"])
        @MainActor
        func provisionWorkflowRoleInitializesProjectBoundModelShortcutsForExistingAndNewRooms(destinationMode: String) async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-wfr03-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let boundDir = root.appendingPathComponent("bound-proj", isDirectory: true)
            let unboundDir = root.appendingPathComponent("unbound-proj", isDirectory: true)
            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
            try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: unboundDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let accountRegistry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let managed = try accountRegistry.allocateAccount(pluginID: "codex", alias: "BoundWork")
            try accountRegistry.registerAccount(managed)
            try accountRegistry.bindProject(pluginID: "codex", directory: boundDir.path, identifier: managed.id)

            let officialShortcuts = AgentModelShortcuts(models: ["official-hidden"])
            let boundShortcuts = AgentModelShortcuts(models: ["bound-hidden"], efforts: ["low"])
            let codexSettingsData = try JSONEncoder().encode(CodexSettings(
                autoRun: true,
                exportTelemetry: false,
                defaultProviderID: nil,
                modelShortcutDefaults: [
                    "openai": officialShortcuts,
                    managed.providerID: boundShortcuts,
                ]
            ))

            func runProvision(directory: URL) async throws -> (AgentModelShortcuts?, AgentModelShortcuts?) {
                let hostID = UUID()
                let roleID = UUID()
                let nodeID = UUID()
                let existingSessionID = UUID()
                let existingWindowID = UUID()
                let existingPaneUUID = UUID()
                let existingIdentity = WorkspacePaneIdentity(
                    serverID: "1:500",
                    sessionID: existingSessionID,
                    windowID: existingWindowID,
                    paneID: existingPaneUUID
                )
                let createdWindowID = UUID()
                let createdPaneUUID = UUID()
                let createdIdentity = WorkspacePaneIdentity(
                    serverID: "1:500",
                    sessionID: existingSessionID,
                    windowID: createdWindowID,
                    paneID: createdPaneUUID
                )
                let sessionRef = AgentWorkflowSessionReference(existingIdentity)
                let spec: AgentWorkflowAgentLaunchSpec = destinationMode == "existingRoom"
                    ? .init(pluginID: "codex", providerID: nil, destination: .existingRoom, session: sessionRef, workingDirectory: directory.path)
                    : .init(pluginID: "codex", providerID: nil, destination: .newRoom, workingDirectory: directory.path)

                var definition = AgentWorkflowDefinition(
                    name: "R03 Workflow Shortcuts",
                    hostID: hostID,
                    nodes: [AgentWorkflowNode(id: nodeID, name: "Worker", agentInstanceID: roleID, input: .init(text: "Run"))],
                    edges: [],
                    entryNodeID: nodeID,
                    initialInput: .init(text: "Task"),
                    participants: [.init(agentInstanceID: roleID, name: "Worker")]
                )
                definition.usesRoles = true
                definition.setLaunchSpec(spec, for: roleID)

                let gate = AgentWorkflowInputGate()
                let store = AgentWorkflowStore(
                    fileURL: root.appendingPathComponent("workflow-\(UUID().uuidString.prefix(6)).json"),
                    hostID: hostID,
                    inputGate: gate
                )
                let saved = try await store.saveDefinition(definition, expectedRevision: nil)
                let startedRun = try await store.start(
                    definitionID: saved.id,
                    expectedRevision: saved.revision,
                    requestID: UUID(),
                    now: now,
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
                )
                let creationID = UUID()
                let runWithRecord = try await store.update(runID: startedRun.id) { execution in
                    _ = try execution.beginProvisioningRole(
                        roleID: roleID,
                        creationID: creationID,
                        pluginID: "codex",
                        workingDirectory: directory.path,
                        now: now
                    )
                }
                let roleRecord = try #require(runWithRecord.provisionedRoles?[roleID])

                let sep = String(PaneInfo.fieldSeparator)
                let existingPaneRow = [
                    "%1", "Work", "0", "0", "bash", directory.path, "120", "40", "1", "shell", "", "shell",
                    "1", "", "", "", "@1", "1:500", existingSessionID.uuidString, existingWindowID.uuidString, existingPaneUUID.uuidString,
                    "$1", "", "",
                ].joined(separator: sep)
                let createdPaneRow = [
                    "%12", "Work", "1", "0", "codex", directory.path, "120", "40", "1", "Worker", "", "codex",
                    "1", "", "", "", "@2", "1:500", existingSessionID.uuidString, createdWindowID.uuidString, createdPaneUUID.uuidString,
                    "$1", "", "",
                ].joined(separator: sep)

                let hasCreatedPane = LockIsolated(false)
                let codexCapabilities = CodexPluginCore().workflowCapabilities
                let createdObservation = AgentWorkflowObservation(
                    pluginID: "codex",
                    processID: 4_343,
                    processRuntimeID: "501:4343:100:0",
                    workspacePane: createdIdentity,
                    paneID: "%12",
                    conversationID: UUID().uuidString,
                    displayName: "Worker",
                    workingDirectory: directory.path,
                    capabilities: codexCapabilities,
                    readiness: .ready
                )
                let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in
                    hasCreatedPane.value ? [createdObservation] : []
                }
                let workflowService = AgentWorkflowService(
                    store: store,
                    scan: { _ in
                        try await catalog.snapshotEntries(refresh: true).map { AgentWorkflowObservation($0.instance) }
                    },
                    schedule: { _ in }
                )

                let paneListFormat = TmuxService.paneListFormat
                return try await withDependencies {
                    $0[PreferencesService.self] = .inMemory()
                    $0[SecretsService.self] = .inMemory()
                    $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                    $0[AccountRegistryClient.self] = .backed(by: accountRegistry)
                    $0[RoomDirectoryClient.self] = .liveValue
                    $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [:] }
                    let handleTmux: @Sendable ([String]) -> ProcessResult = { arguments in
                        if arguments.contains(where: { $0.contains("new-window") || $0.contains("new-session") }) {
                            hasCreatedPane.setValue(true)
                            return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%12\n".utf8), stderr: Data())
                        }
                        if arguments.contains("list-sessions") {
                            return ProcessResult(exitCode: 0, stdout: Data((destinationMode == "existingRoom" ? "Work\n" : "").utf8), stderr: Data())
                        }
                        if arguments.contains("display-message"), arguments.contains(paneListFormat) {
                            return ProcessResult(exitCode: 0, stdout: Data((createdPaneRow + "\n").utf8), stderr: Data())
                        }
                        if arguments.contains("list-panes") {
                            if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                            }
                            let rows = hasCreatedPane.value ? "\(existingPaneRow)\n\(createdPaneRow)\n" : "\(existingPaneRow)\n"
                            return ProcessResult(exitCode: 0, stdout: Data(rows.utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    $0[ProcessRunner.self].run = { _, arguments, _, _ in
                        handleTmux(arguments)
                    }
                    $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                        try await launch { }
                        return handleTmux(arguments)
                    }
                    $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                        ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                } operation: {
                    let coordinator = AppCoordinator()
                    coordinator.ctrlxPaths = paths
                    #expect(await coordinator.setPluginSettings(id: "codex", codexSettingsData) == nil)
                    let pluginRegistry = PluginRegistry()
                    await pluginRegistry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                        pluginRoot: root.appendingPathComponent("plugin"),
                        stateDir: paths.pluginStateDir("codex"),
                        appVersion: "test",
                        settings: codexSettingsData,
                        marketplaceSource: root
                    ))
                    defer { Task { await pluginRegistry.disable("codex") } }
                    coordinator.pluginRegistry = pluginRegistry
                    coordinator.agentWorkflowStore = store
                    coordinator.agentRuntimeCatalog = catalog
                    coordinator.agentWorkflowService = workflowService
                    coordinator.tmuxService.workflowInputGate = gate

                    _ = try await coordinator.provisionWorkflowRole(
                        run: runWithRecord,
                        roleID: roleID,
                        spec: spec,
                        record: roleRecord,
                        readyComposerSettleDelay: .milliseconds(10),
                        readinessPollInterval: .milliseconds(10),
                        verifyBeforeLaunch: { },
                        onPaneCreated: { _, _, _ in }
                    )
                    let key = AgentModelPreferences.Key(hostID: "local", windowID: createdWindowID)
                    return (coordinator.agentModelPreferences.defaults[key], coordinator.agentModelPreferences.tabs[key])
                }
            }

            let boundResult = try await runProvision(directory: boundDir)
            #expect(boundResult.0 == boundShortcuts)
            #expect(boundResult.1 == boundShortcuts)

            // Preserved path: unbound directory falls back to Official ("openai") shortcuts.
            let unboundResult = try await runProvision(directory: unboundDir)
            #expect(unboundResult.0 == officialShortcuts)
            #expect(unboundResult.1 == officialShortcuts)
        }
    #endif
}
