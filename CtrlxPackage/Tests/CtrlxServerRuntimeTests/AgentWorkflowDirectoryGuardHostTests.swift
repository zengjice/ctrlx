import CtrlxLoopbackTestSupport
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

struct AgentWorkflowDirectoryGuardHostTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeObservation(
        pid: Int32,
        paneID: String,
        displayName: String,
        directory: String,
        sessionID: UUID = UUID()
    ) -> AgentWorkflowObservation {
        AgentWorkflowObservation(
            pluginID: "codex",
            processID: pid,
            processRuntimeID: "rt-\(pid)",
            workspacePane: .init(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: UUID()),
            paneID: paneID,
            conversationID: "conv-\(pid)",
            displayName: displayName,
            workingDirectory: directory,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
    }

    private func makeTwoRoleDefinition(
        hostID: UUID,
        name: String = "Feature Flow",
        scenarioID: String? = "feature",
        devRole: UUID = UUID(),
        revRole: UUID = UUID(),
        workingDirectory: String? = nil
    ) -> (AgentWorkflowDefinition, UUID, UUID) {
        let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole, input: .init(text: "Build"))
        let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole, input: .init(text: "Review"))
        var definition = AgentWorkflowDefinition(
            name: name,
            hostID: hostID,
            nodes: [devNode, revNode],
            edges: [.init(source: devNode.id, target: revNode.id)],
            entryNodeID: devNode.id,
            initialInput: .init(text: "Deliver feature"),
            participants: [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")],
            workingDirectory: workingDirectory
        )
        definition.usesRoles = true
        if let scenarioID {
            definition.template = .init(scenarioID: scenarioID, version: 1)
        }
        return (definition, devRole, revRole)
    }

    // MARK: - D1: Legacy save preservation vs explicit clear

    @Test
    func legacySavePreservesWorkingDirectoryAndExplicitClearRemovesIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-save-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let (baseDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, workingDirectory: "/work/main")
        var def = baseDef
        def.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom), for: devRole)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole), for: revRole)

        let savedV1 = try await store.saveDefinition(def, expectedRevision: nil)
        #expect(savedV1.workingDirectory == "/work/main")

        // Older client decodes without `workingDirectory` and renames the workflow (clearWorkingDirectory == nil).
        var legacyEdit = savedV1
        legacyEdit.name = "Renamed by old Viewer"
        legacyEdit.workingDirectory = nil
        let savedV2 = try await store.saveDefinition(legacyEdit, expectedRevision: savedV1.revision, clearWorkingDirectory: nil)
        #expect(savedV2.name == "Renamed by old Viewer")
        #expect(savedV2.workingDirectory == "/work/main")

        // Contradictory set + clear must be rejected.
        await #expect(throws: AgentWorkflowError.self) {
            try await store.saveDefinition(savedV2, expectedRevision: savedV2.revision, clearWorkingDirectory: true)
        }

        // Clearing target directory when `.newRoom` relies on it (with no role dir) must fail validation.
        var clearAttempt = savedV2
        clearAttempt.workingDirectory = nil
        await #expect(throws: AgentWorkflowError.self) {
            try await store.saveDefinition(clearAttempt, expectedRevision: savedV2.revision, clearWorkingDirectory: true)
        }

        // Once `.newRoom` has an explicit role directory, explicit clear succeeds.
        clearAttempt.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/role-dir"), for: devRole)
        let savedV3 = try await store.saveDefinition(clearAttempt, expectedRevision: savedV2.revision, clearWorkingDirectory: true)
        #expect(savedV3.workingDirectory == nil)
    }

    // MARK: - D2 + AC5 + D6: Fingerprint binding, directory change B -> C, idempotent retry & cleanup

    @Test
    func strictMismatchRejectsStaleFingerprintAndSupportsExactConfirmationAndIdempotency() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-gate-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let obsA = makeObservation(pid: 101, paneID: "%1", displayName: "Dev", directory: "/work/repo")
        var obsB = makeObservation(pid: 102, paneID: "%2", displayName: "Rev", directory: "/work/repo/.worktrees/b")
        let initialInstances = try await store.reconcile([obsA, obsB])
        let dev = try #require(initialInstances.first { $0.paneID == "%1" })
        let rev = try #require(initialInstances.first { $0.paneID == "%2" })

        var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "performance")
        def.bind(dev.target, to: devRole)
        def.bind(rev.target, to: revRole)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)

        let observationsBox = MutexBox([obsA, obsB])
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in observationsBox.withLock { $0 } },
            schedule: { _ in },
            now: { now }
        )

        // 1. Unconfirmed start is rejected with structured directoryMismatch and zero runs.
        do {
            _ = try await service.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            Issue.record("Expected directory mismatch rejection")
        } catch let rejection as AgentWorkflowStartRejection {
            let mismatch = try #require(rejection.directoryMismatch)
            #expect(mismatch.hasCrossRoleMismatch)
            #expect(mismatch.requiresConfirmation)
            #expect(try await store.snapshot().runs.isEmpty)

            // 2. Directory changes from B -> C AFTER user saw B's fingerprint: old fingerprint is rejected!
            obsB.workingDirectory = "/work/repo/.worktrees/c"
            observationsBox.withLock { $0 = [obsA, obsB] }
            do {
                _ = try await service.start(
                    definitionID: saved.id,
                    expectedRevision: saved.revision,
                    requestID: UUID(),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    confirmedDirectoryFingerprint: mismatch.fingerprint
                )
                Issue.record("Expected stale fingerprint rejection when directory changed B -> C")
            } catch let staleRejection as AgentWorkflowStartRejection {
                let freshMismatch = try #require(staleRejection.directoryMismatch)
                #expect(freshMismatch.fingerprint != mismatch.fingerprint)
                #expect(freshMismatch.roles.contains { $0.normalizedDirectory == "/work/repo/.worktrees/c" })
                #expect(try await store.snapshot().runs.isEmpty)

                // 3. Confirming with the fresh fingerprint succeeds!
                let confirmedRequestID = UUID()
                let started = try await service.start(
                    definitionID: saved.id,
                    expectedRevision: saved.revision,
                    requestID: confirmedRequestID,
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    confirmedDirectoryFingerprint: freshMismatch.fingerprint
                )
                #expect(started.id == confirmedRequestID)

                // 4. Lost-reply retry with exact same requestID + fingerprint returns original run even if directory changes again!
                obsB.workingDirectory = "/work/repo/.worktrees/d"
                observationsBox.withLock { $0 = [obsA, obsB] }
                let retried = try await service.start(
                    definitionID: saved.id,
                    expectedRevision: saved.revision,
                    requestID: confirmedRequestID,
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    confirmedDirectoryFingerprint: freshMismatch.fingerprint
                )
                #expect(retried.id == started.id)
                #expect(try await store.snapshot().runs.count == 1)

                // 5. Reusing requestID with conflicting confirmation intent fails.
                await #expect(throws: AgentWorkflowError.self) {
                    try await service.start(
                        definitionID: saved.id,
                        expectedRevision: saved.revision,
                        requestID: confirmedRequestID,
                        authorizationExpiresAt: now.addingTimeInterval(3_600),
                        allowDirectoryMismatch: true
                    )
                }

                // 6. Deleting ended run cleans up stored confirmation metadata.
                let ended = try await service.end(runID: started.id, expectedRevision: started.revision)
                try await service.deleteRun(id: ended.id, expectedRevision: ended.revision)
                let afterDelete = try await store.snapshot()
                #expect(afterDelete.startConfirmedDirectoryFingerprints?[ended.id] == nil)
                #expect(afterDelete.startAllowDirectoryMismatch?[ended.id] == nil)
            }
        }
    }

    @Test
    func nonStrictReleaseStartsWithoutConfirmationUnlessTargetDirectoryIsSet() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-release-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let obsA = makeObservation(pid: 201, paneID: "%1", displayName: "Builder", directory: "/work/app")
        let obsB = makeObservation(pid: 202, paneID: "%2", displayName: "Publisher", directory: "/work/publisher")
        let instances = try await store.reconcile([obsA, obsB])
        let builder = try #require(instances.first { $0.paneID == "%1" })
        let publisher = try #require(instances.first { $0.paneID == "%2" })

        var (def, buildRole, pubRole) = makeTwoRoleDefinition(hostID: hostID, name: "Release Flow", scenarioID: "release")
        def.bind(builder.target, to: buildRole)
        def.bind(publisher.target, to: pubRole)
        let savedV1 = try await store.saveDefinition(def, expectedRevision: nil)

        // Release without target directory starts directly despite differing directories.
        let run1 = try await store.start(
            definitionID: savedV1.id,
            expectedRevision: savedV1.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        _ = try await store.update(runID: run1.id) { $0.end() }

        // Adding a workflow target directory enforces confirmation even for Release,
        // and bound Agent prompts continue using their actual instance working directory.
        var targeted = savedV1
        targeted.workingDirectory = "/work/app"
        let savedV2 = try await store.saveDefinition(targeted, expectedRevision: savedV1.revision)
        await #expect(throws: AgentWorkflowStartRejection.self) {
            try await store.start(
                definitionID: savedV2.id,
                expectedRevision: savedV2.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
        }
        let run2 = try await store.start(
            definitionID: savedV2.id,
            expectedRevision: savedV2.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            allowDirectoryMismatch: true
        )
        // Confirm bound instance prompt uses live instance workingDirectory (`/work/publisher`), not workflow target.
        let prompt = AgentWorkflowPrompt.compose(
            definition: run2.definition,
            node: run2.definition.nodes[1],
            answers: [],
            invocationReference: UUID().uuidString,
            workingDirectory: run2.definition.instance(for: pubRole, in: run2.instances)?.workingDirectory
        ).text
        #expect(prompt.contains("Working directory (work within this workspace unless explicitly instructed otherwise): /work/publisher"))
    }

    // MARK: - D3: Pinned auto-create working directories

    @Test
    func autoCreatePinsStartDirectoryAndRejectsDriftedRecoveredPane() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-pinned-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let roomIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let roomRef = AgentWorkflowSessionReference(roomIdentity)

        let devObs = makeObservation(pid: 301, paneID: "%1", displayName: "Dev", directory: "/work/repo", sessionID: roomIdentity.sessionID)
        let instances = try await store.reconcile([devObs])
        let dev = try #require(instances.first)

        let (baseDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
        var def = baseDef
        def.bind(dev.target, to: devRole)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: roomRef), for: revRole)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)

        // Start with room at `/work/repo` — matches Dev, pins `/work/repo` for Rev.
        let run = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            sessionDirectories: [roomRef: "/work/repo"]
        )
        #expect(run.pinnedAutoCreateDirectories?[revRole] == "/work/repo")
        // Original definition & launchSpec remain unchanged (D3).
        #expect(run.definition.agentLaunchSpecs?[revRole]?.workingDirectory == nil)

        // Binding an auto-created Agent whose pane drifted to another worktree is rejected without corrupting run.
        let driftedObs = makeObservation(pid: 302, paneID: "%2", displayName: "Rev", directory: "/work/repo/.worktrees/drifted", sessionID: roomIdentity.sessionID)
        let all = try await store.reconcile([devObs, driftedObs])
        let drifted = try #require(all.first { $0.paneID == "%2" })
        await #expect(throws: AgentWorkflowError.self) {
            try await store.bindProvisionedRole(runID: run.id, roleID: revRole, instance: drifted)
        }
        let stillUnbound = try #require(try await store.snapshot().runs.first { $0.id == run.id })
        #expect(stillUnbound.definition.agentLaunchSpecs?[revRole] != nil)

        // Binding an Agent in the pinned directory (including trailing-slash normalization) succeeds.
        let alignedObs = makeObservation(pid: 302, paneID: "%2", displayName: "Rev", directory: "/work/repo/", sessionID: roomIdentity.sessionID)
        let alignedAll = try await store.reconcile([devObs, alignedObs])
        let aligned = try #require(alignedAll.first { $0.paneID == "%2" })
        let boundRun = try await store.bindProvisionedRole(runID: run.id, roleID: revRole, instance: aligned)
        #expect(boundRun.instances.contains { $0.agentID == aligned.agentID })
    }

    // MARK: - D5 + D6: CLI, Remote Host Bridge (legacy vs updated) & Orbie

    @Test
    func cliAndRemoteBridgeCapabilityGatingAndCrossHostIsolation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-bridge-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })
        let peer = try #require(PluginIngressPeer.capture(peerPID: 999, userID: 501) { pid in
            pid == 999 ? .init(processID: 999, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0) : nil
        })
        let expires = ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))

        func makeBridgeFixture(
            name: String,
            pairID: String,
            supportsGuard: Bool?
        ) async throws -> (
            hostID: UUID,
            store: AgentWorkflowStore,
            dev: AgentWorkflowInstance,
            rev: AgentWorkflowInstance,
            rpcCount: @Sendable () -> Int,
            call: @MainActor (String, [String: JSONValue]) async -> JSONRPCResponse
        ) {
            let hostID = UUID()
            let sub = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let store = AgentWorkflowStore(fileURL: sub.appendingPathComponent("ledger.json"), hostID: hostID)
            let obs1 = makeObservation(pid: 401, paneID: "%1", displayName: "Dev", directory: "/work/repo")
            let obs2 = makeObservation(pid: 402, paneID: "%2", displayName: "Rev", directory: "/work/repo/.worktrees/perf")
            let instances = try await store.reconcile([obs1, obs2])
            let service = AgentWorkflowService(store: store, scan: { _ in [obs1, obs2] }, schedule: { _ in }, now: { now })

            let state = SessionStateMessage(
                pairId: pairID,
                paneStates: [:],
                homeDirectory: "/Users/alice",
                agentWorkflowVersion: AgentWorkflowWire.version,
                workspaceIdentity: .init(hostID: hostID, serverID: "srv"),
                supportsWorkflowStartAttachmentMerge: true,
                supportsWorkflowStartNotify: true,
                supportsWorkflowDirectoryGuard: supportsGuard
            )
            let count = MutexBox(0)
            let transport = CLIRemoteHostBridge.Transport(
                pairID: pairID,
                hostName: name,
                state: state,
                hasReceivedState: { true },
                rooms: { [] },
                roomNamed: { _ in nil },
                windows: { [] },
                panes: { [] },
                paneState: { _ in nil },
                projects: { [] },
                sendCommand: { commandType, _, _ in
                    count.withLock { $0 += 1 }
                    guard case let .manageAgentWorkflows(wire) = commandType else {
                        throw CLIRemoteHostBridge.BridgeError(code: "remote_host_error", message: "Unexpected command")
                    }
                    let wf = try await service.handle(wire, operatorName: "CLI")
                    return CommandResponseMessage(commandId: UUID(), success: true, agentWorkflow: wf)
                },
                submitAgentResponse: { _, _, _, _ in false },
                revealRemotePane: { _ in }
            )
            let dev = try #require(instances.first { $0.paneID == "%1" })
            let rev = try #require(instances.first { $0.paneID == "%2" })
            return (
                hostID,
                store,
                dev,
                rev,
                { count.withLock { $0 } },
                { method, params in
                    await CLIRemoteHostBridge.handle(.init(id: "\(name)-\(method)", method: method, params: params), transport: transport, peer: peer, authorizer: authorizer)
                }
            )
        }

        let legacy = try await makeBridgeFixture(name: "legacy-host", pairID: "pair-old", supportsGuard: nil)
        let modern = try await makeBridgeFixture(name: "modern-host", pairID: "pair-new", supportsGuard: true)

        // Legacy Host rejects saving a definition with `workingDirectory` with 0 RPCs.
        var (legacyTargeted, legacyDevRole, legacyRevRole) = makeTwoRoleDefinition(hostID: legacy.hostID, scenarioID: "feature", workingDirectory: "/work/repo")
        legacyTargeted.bind(legacy.dev.target, to: legacyDevRole)
        legacyTargeted.bind(legacy.rev.target, to: legacyRevRole)
        let legacySaveTarget = try await legacy.call("workflow.save", ["definition": JSONValue(encoding: legacyTargeted)])
        #expect(!legacySaveTarget.ok)
        #expect(legacySaveTarget.error?.code == "unsupported_on_remote_host")
        #expect(legacy.rpcCount() == 0)

        // Legacy Host saves normal workflow (no workingDirectory) cleanly.
        legacyTargeted.workingDirectory = nil
        let legacySaved = try await legacy.call("workflow.save", ["definition": JSONValue(encoding: legacyTargeted)])
        #expect(legacySaved.ok)

        // Legacy Host rejects `--allow-directory-mismatch` (both true and false) with 0 new RPCs.
        let rpcsBeforeFlag = legacy.rpcCount()
        for flagVal in [true, false] {
            let resp = await legacy.call("workflow.start", [
                "id": .string(legacyTargeted.id.uuidString),
                "revision": .int(1),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(expires),
                "allow_directory_mismatch": .bool(flagVal),
            ])
            #expect(!resp.ok)
            #expect(resp.error?.code == "unsupported_on_remote_host")
            #expect(legacy.rpcCount() == rpcsBeforeFlag)
        }

        // Legacy Host blocks strict cross-directory start (user ruling #4) without creating a run.
        let legacyBlockedStart = await legacy.call("workflow.start", [
            "id": .string(legacyTargeted.id.uuidString),
            "revision": .int(1),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
        ])
        #expect(!legacyBlockedStart.ok)
        #expect(legacyBlockedStart.error?.code == "unsupported_on_remote_host")
        #expect(try await legacy.store.snapshot().runs.isEmpty)

        // Legacy Host still allows aligned single-role start (compatibility preserved).
        let singleRole = UUID()
        let singleNode = AgentWorkflowNode(name: "Solo", agentInstanceID: singleRole, input: .init(text: "Go"))
        var soloDef = AgentWorkflowDefinition(
            name: "Solo",
            hostID: legacy.hostID,
            nodes: [singleNode],
            edges: [],
            entryNodeID: singleNode.id,
            participants: [.init(agentInstanceID: singleRole, name: "Worker")]
        )
        soloDef.usesRoles = true
        soloDef.bind(legacy.dev.target, to: singleRole)
        #expect(try await legacy.call("workflow.save", ["definition": JSONValue(encoding: soloDef)]).ok)
        let soloStart = await legacy.call("workflow.start", [
            "id": .string(soloDef.id.uuidString),
            "revision": .int(1),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
        ])
        #expect(soloStart.ok)

        // Modern Host accepts target directory, `.newRoom` launchSpec inheriting target directory,
        // rejects invalid boolean, rejects unconfirmed mismatch, and accepts `--allow-directory-mismatch`.
        var (modernDef, mDevRole, mRevRole) = makeTwoRoleDefinition(hostID: modern.hostID, scenarioID: "feature", workingDirectory: "/work/repo")
        modernDef.bind(modern.dev.target, to: mDevRole)
        modernDef.bind(modern.rev.target, to: mRevRole)
        #expect(try await modern.call("workflow.save", ["definition": JSONValue(encoding: modernDef)]).ok)

        // Invalid boolean type for `allow_directory_mismatch` is rejected cleanly.
        let badBool = await modern.call("workflow.start", [
            "id": .string(modernDef.id.uuidString),
            "revision": .int(1),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "allow_directory_mismatch": .string("yes"),
        ])
        #expect(!badBool.ok)
        #expect(badBool.error?.code == "invalid_params")

        // Unconfirmed mismatch rejected with actionable hint.
        let rejected = await modern.call("workflow.start", [
            "id": .string(modernDef.id.uuidString),
            "revision": .int(1),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
        ])
        #expect(!rejected.ok)
        #expect(rejected.error?.code == "workflow_start_rejected")
        #expect(rejected.error?.message.contains("--allow-directory-mismatch") == true)

        // Confirmed mismatch succeeds on modern Host.
        let confirmed = await modern.call("workflow.start", [
            "id": .string(modernDef.id.uuidString),
            "revision": .int(1),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "allow_directory_mismatch": .bool(true),
        ])
        #expect(confirmed.ok)

        // Explicit `"workingDirectory": null` in JSON clears target directory.
        var defDict = try JSONValue(encoding: modernDef)
        if case var .object(obj) = defDict {
            obj["workingDirectory"] = .null
            defDict = .object(obj)
        }
        let cleared = await modern.call("workflow.save", ["definition": defDict, "revision": .int(1)])
        #expect(cleared.ok)
        #expect(try await modern.store.snapshot().definitions.first { $0.id == modernDef.id }?.workingDirectory == nil)

        // `.newRoom` per-run `role_launch_specs` inherits saved `definition.workingDirectory` on modern Host.
        modernDef.workingDirectory = "/work/repo"
        #expect(try await modern.call("workflow.save", ["definition": JSONValue(encoding: modernDef), "revision": .int(2)]).ok)
        if let activeRun = try await modern.store.snapshot().runs.first(where: { !$0.status.isTerminal }) {
            let ended = await modern.call("workflow.end", ["id": .string(activeRun.id.uuidString), "revision": .int(activeRun.revision)])
            #expect(ended.ok)
        }
        let newRoomSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom)
        let startNewRoom = try await modern.call("workflow.start", [
            "id": .string(modernDef.id.uuidString),
            "revision": .int(3),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "role_launch_specs": .object([mRevRole.uuidString: JSONValue(encoding: newRoomSpec)]),
        ])
        #expect(startNewRoom.ok)
        let pinnedRun = try #require(try await modern.store.snapshot().runs.last)
        #expect(pinnedRun.pinnedAutoCreateDirectories?[mRevRole] == "/work/repo")
    }

    @Test
    @MainActor
    func orbieWorkflowSavePreserveClearStartGateAndDelegationIdempotency() async throws {
        let x = try await OrbieManagementTests.Fixture()
        let devObs = makeObservation(pid: 501, paneID: "%11", displayName: "Dev", directory: "/work/repo")
        let revObs = makeObservation(pid: 502, paneID: "%12", displayName: "Rev", directory: "/work/repo/.worktrees/perf")
        x.f.observations.append(contentsOf: [devObs, revObs])
        let wfInstances = try await x.workflow.refreshInstancesCatalog()
        let dev = try #require(wfInstances.first { $0.paneID == "%11" })
        let rev = try #require(wfInstances.first { $0.paneID == "%12" })

        let parentID = UUID()
        try await x.main.send(text: "Run directory guarded workflow", id: parentID)
        let transcript = x.f.root.appendingPathComponent("orbie.jsonl")
        try (JSONEncoder().encode(["id": parentID.uuidString]) + Data([10])).write(to: transcript)
        try await x.f.interaction.store.update(parentID) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: parentID.uuidString, transcriptPath: transcript.path, text: $0.prompt)
        }

        var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: x.f.hostID, scenarioID: "feature", workingDirectory: "/work/repo")
        def.bind(dev.target, to: devRole)
        def.bind(rev.target, to: revRole)
        #expect(try await x.call("workflows.save", ["definition": JSONValue(encoding: def)]).ok)

        // Omitting `workingDirectory` in Orbie save preserves it (D1).
        var renamed = def
        renamed.name = "Orbie Renamed"
        renamed.workingDirectory = nil
        #expect(try await x.call("workflows.save", [
            "definition": JSONValue(encoding: renamed),
            "revision": .int(1),
        ]).ok)
        #expect(try await x.workflowStore.snapshot().definitions.first { $0.id == def.id }?.workingDirectory == "/work/repo")

        // Non-boolean `allowDirectoryMismatch` rejected.
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        let badBool = await x.call("workflows.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(2),
            "requestID": .string(UUID().uuidString),
            "expiresAt": .string(expires),
            "allowDirectoryMismatch": .string("true"),
        ])
        #expect(!badBool.ok)

        // First delegated attempt without `allowDirectoryMismatch` rejects (recording issue on parent delegation).
        let rejectedReqID = UUID()
        let firstAttempt = await x.call("workflows.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(2),
            "requestID": .string(rejectedReqID.uuidString),
            "expiresAt": .string(expires),
            "parentMessageID": .string(parentID.uuidString),
        ])
        #expect(!firstAttempt.ok)
        #expect(try await x.workflowStore.snapshot().runs.isEmpty)

        // Reusing the rejected requestID with changed params (adding allowDirectoryMismatch) conflicts with saved delegation fingerprint (D6).
        let reusedReqID = await x.call("workflows.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(2),
            "requestID": .string(rejectedReqID.uuidString),
            "expiresAt": .string(expires),
            "parentMessageID": .string(parentID.uuidString),
            "allowDirectoryMismatch": .bool(true),
        ])
        #expect(!reusedReqID.ok)

        // Using a NEW requestID with `allowDirectoryMismatch: true` succeeds, and retrying the same requestID is idempotent!
        let confirmedReqID = UUID()
        let startParams: [String: JSONValue] = [
            "id": .string(def.id.uuidString),
            "revision": .int(2),
            "requestID": .string(confirmedReqID.uuidString),
            "expiresAt": .string(expires),
            "parentMessageID": .string(parentID.uuidString),
            "allowDirectoryMismatch": .bool(true),
        ]
        #expect(await x.call("workflows.start", startParams).ok)
        #expect(await x.call("workflows.start", startParams).ok)
        #expect(try await x.workflowStore.snapshot().runs.count == 1)

        // Explicit `clearWorkingDirectory: true` clears target directory.
        #expect(try await x.call("workflows.save", [
            "definition": JSONValue(encoding: renamed),
            "revision": .int(2),
            "clearWorkingDirectory": .bool(true),
        ]).ok)
        #expect(try await x.workflowStore.snapshot().definitions.first { $0.id == def.id }?.workingDirectory == nil)
    }

    @Test
    @MainActor
    func coordinatorAutoCreateValidatesWorkflowTargetAndKeepsPinnedDirWhenRoomSwitchesWorktree() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-coord-\(UUID())")
        let pinnedDir = root.appendingPathComponent("wt-original")
        let switchedDir = root.appendingPathComponent("wt-switched")
        try FileManager.default.createDirectory(at: pinnedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: switchedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self] = .init(
                resolve: { path in
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                        throw AgentWorkflowError("Directory does not exist on the Host: \(path)")
                    }
                    return path
                },
                folderTrustIdentity: { _ in nil },
                list: { _ in throw CancellationError() },
                create: { _ in throw CancellationError() }
            )
            // swiftlint:disable:next custom_no_number_decimals - Keep full CLI version fixture.
            $0[AgentCLIClient.self].inspect = { _, _ in .available(path: "/usr/local/bin/codex", version: "codex-cli 0.165.0") }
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

            let hostID = UUID()
            let roomIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let roomRef = AgentWorkflowSessionReference(roomIdentity)

            // 1. `.newRoom` with nil `spec.workingDirectory` inherits `definition.workingDirectory` during preflight.
            let (baseDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature", workingDirectory: pinnedDir.path)
            var def = baseDef
            def.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom), for: devRole)
            def.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: roomRef), for: revRole)

            let switchedPane = PaneInfo(
                paneId: "%1",
                target: "work:0.0",
                sessionName: "work",
                windowIndex: 0,
                paneIndex: 0,
                command: "zsh",
                currentPath: switchedDir.path,
                width: 120,
                height: 40,
                isActive: true,
                windowName: "dev",
                isWindowActive: true,
                workspaceIdentity: roomIdentity
            )
            let capabilities = try await coordinator.validateWorkflowAutoCreateRoles(def, instances: [], panes: [switchedPane])
            #expect(capabilities[devRole] != nil && capabilities[revRole] != nil)

            // 2. When `pinnedAutoCreateDirectories` pinned `pinnedDir` at start time,
            //    `resolveWorkflowLaunchDestination` STILL launches into `pinnedDir` inside the
            //    configured Room even after the Room's active pane switched to `switchedDir` (D3).
            var run = AgentWorkflowRun(
                id: UUID(),
                definition: def,
                instances: [],
                createdAt: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            run.pinnedAutoCreateDirectories = [revRole: pinnedDir.path]
            let resolved = try coordinator.resolveWorkflowLaunchDestination(
                run: run,
                roleID: revRole,
                roleName: "Reviewer",
                spec: .init(pluginID: "codex", destination: .existingRoom, session: roomRef),
                panes: [switchedPane]
            )
            #expect(resolved.session?.sessionName == "work")
            #expect(resolved.session?.identity == roomIdentity)
            #expect(resolved.workingDirectory == pinnedDir.path)

            // 3. `verifyPinnedDirectory` rejects nil or drifted recovered pane directory (D3).
            #expect(throws: AgentWorkflowError.self) {
                try AgentWorkflowExecution.verifyPinnedDirectory(
                    roleName: "Reviewer",
                    actualDirectory: switchedDir.path,
                    pinnedDirectory: pinnedDir.path
                )
            }
            #expect(throws: AgentWorkflowError.self) {
                try AgentWorkflowExecution.verifyPinnedDirectory(
                    roleName: "Reviewer",
                    actualDirectory: nil,
                    pinnedDirectory: pinnedDir.path
                )
            }
        }
    }

    // MARK: - R1: Preflight directory drift and unresolved auto-create rejection

    @Test
    func preflightDirectoryChangeOnAgentOrRoomRejectsStartWithZeroRuns() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-r1-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let roomIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let roomRef = AgentWorkflowSessionReference(roomIdentity)

        let obsDev = makeObservation(pid: 601, paneID: "%1", displayName: "Dev", directory: "/work/a", sessionID: roomIdentity.sessionID)
        let instances = try await store.reconcile([obsDev])
        let dev = try #require(instances.first)

        let (baseDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
        var def = baseDef
        def.bind(dev.target, to: devRole)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: roomRef), for: revRole)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)

        // 1. Room switches directory from `/work/a` -> `/work/b` DURING `validateAutoCreateRoles`.
        let obsBox = MutexBox([obsDev])
        let roomDirBox = MutexBox([roomRef: "/work/a"])
        let serviceRoomDrift = AgentWorkflowService(
            store: store,
            scan: { _ in obsBox.withLock { $0 } },
            schedule: { _ in },
            validateAutoCreateRoles: { _, _ in
                roomDirBox.withLock { $0[roomRef] = "/work/b" }
                return [revRole: .init(maximumInputBytes: 100_000)]
            },
            livePaneSnapshot: { .init(sessionDirectories: roomDirBox.withLock { $0 }) },
            now: { now }
        )
        do {
            _ = try await serviceRoomDrift.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            Issue.record("Expected Room directory drift during preflight to be rejected")
        } catch let rejection as AgentWorkflowStartRejection {
            let mismatch = try #require(rejection.directoryMismatch)
            #expect(mismatch.hasCrossRoleMismatch)
            #expect(mismatch.roles.contains { $0.normalizedDirectory == "/work/b" })
            #expect(try await store.snapshot().runs.isEmpty)
        }

        // 2. Bound Agent switches directory from `/work/a` -> `/work/c` DURING `validateAutoCreateRoles`.
        roomDirBox.withLock { $0[roomRef] = "/work/a" }
        let serviceAgentDrift = AgentWorkflowService(
            store: store,
            scan: { _ in obsBox.withLock { $0 } },
            schedule: { _ in },
            validateAutoCreateRoles: { _, _ in
                obsBox.withLock { $0[0].workingDirectory = "/work/c" }
                return [revRole: .init(maximumInputBytes: 100_000)]
            },
            livePaneSnapshot: { .init(sessionDirectories: roomDirBox.withLock { $0 }) },
            now: { now }
        )
        do {
            _ = try await serviceAgentDrift.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            Issue.record("Expected Agent directory drift during preflight to be rejected")
        } catch let rejection as AgentWorkflowStartRejection {
            let mismatch = try #require(rejection.directoryMismatch)
            #expect(mismatch.hasCrossRoleMismatch)
            #expect(mismatch.roles.contains { $0.normalizedDirectory == "/work/c" })
            #expect(try await store.snapshot().runs.isEmpty)
        }

        // 3. Unresolved `.existingRoom` directory (Room disappeared) is rejected instead of skipping pin.
        obsBox.withLock { $0[0].workingDirectory = "/work/a" }
        roomDirBox.withLock { $0 = [:] }
        let serviceMissingRoom = AgentWorkflowService(
            store: store,
            scan: { _ in obsBox.withLock { $0 } },
            schedule: { _ in },
            validateAutoCreateRoles: { _, _ in [revRole: .init(maximumInputBytes: 100_000)] },
            livePaneSnapshot: { .init(sessionDirectories: roomDirBox.withLock { $0 }) },
            now: { now }
        )
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceMissingRoom.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
        }
        #expect(try await store.snapshot().runs.isEmpty)
    }

    // MARK: - R4: Confirmed A/B drifting to unseen aligned C/C rejects stale fingerprint

    @Test
    func confirmedMismatchRejectsWhenBothRolesDriftToUnseenAlignedDirectory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-r4-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        var obsA = makeObservation(pid: 701, paneID: "%1", displayName: "Dev", directory: "/work/a")
        var obsB = makeObservation(pid: 702, paneID: "%2", displayName: "Rev", directory: "/work/b")
        let initial = try await store.reconcile([obsA, obsB])
        let dev = try #require(initial.first { $0.paneID == "%1" })
        let rev = try #require(initial.first { $0.paneID == "%2" })

        var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
        def.bind(dev.target, to: devRole)
        def.bind(rev.target, to: revRole)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)
        let confirmedAB = AgentWorkflowDirectoryCheck.evaluate(definition: saved, instances: initial).fingerprint

        // Both roles move to unseen aligned `/work/c` before submission.
        obsA.workingDirectory = "/work/c"
        obsB.workingDirectory = "/work/c"
        let obsBox = MutexBox([obsA, obsB])
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in obsBox.withLock { $0 } },
            schedule: { _ in },
            now: { now }
        )

        do {
            _ = try await service.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                confirmedDirectoryFingerprint: confirmedAB
            )
            Issue.record("Expected stale A/B confirmation to be rejected when roles moved to unseen C/C")
        } catch let rejection as AgentWorkflowStartRejection {
            let latest = try #require(rejection.directoryMismatch)
            #expect(!latest.requiresConfirmation)
            #expect(latest.distinctDirectories == ["/work/c"])
            #expect(latest.fingerprint != confirmedAB)
            #expect(try await store.snapshot().runs.isEmpty)
        }

        // Starting freshly without stale fingerprint after reviewing C/C succeeds.
        let started = try await service.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        #expect(started.instances.allSatisfy { $0.workingDirectory == "/work/c" })
    }

    // MARK: - R3: Remote CLI legacy-Host preflight fails closed on RPC / pagination errors

    @Test
    func legacyRemoteCLIPreflightFailsClosedOnErrorsAndPreservesIdempotentReplay() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-r3-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let roomIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let roomRef = AgentWorkflowSessionReference(roomIdentity)
        let obsDev = makeObservation(pid: 801, paneID: "%1", displayName: "Dev", directory: "/work/a", sessionID: roomIdentity.sessionID)
        let obsRev = makeObservation(pid: 802, paneID: "%2", displayName: "Rev", directory: "/work/b", sessionID: roomIdentity.sessionID)
        let instances = try await store.reconcile([obsDev, obsRev])
        let dev = try #require(instances.first { $0.paneID == "%1" })
        let rev = try #require(instances.first { $0.paneID == "%2" })

        var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
        def.bind(dev.target, to: devRole)
        def.bind(rev.target, to: revRole)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)

        var (roomDef, rDev, rRev) = makeTwoRoleDefinition(hostID: hostID, name: "Room Flow", scenarioID: "feature")
        roomDef.bind(dev.target, to: rDev)
        roomDef.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: roomRef), for: rRev)
        let savedRoomDef = try await store.saveDefinition(roomDef, expectedRevision: nil)

        let obsBox = MutexBox([obsDev, obsRev])
        let service = AgentWorkflowService(store: store, scan: { _ in obsBox.withLock { $0 } }, schedule: { _ in }, now: { now })
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })
        let peer = try #require(PluginIngressPeer.capture(peerPID: 998, userID: 501) { pid in
            pid == 998 ? .init(processID: 998, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0) : nil
        })
        let expires = ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))

        enum FailureMode: Sendable {
            case none
            case definitionError
            case catalogSecondPageError
            case catalogMissingBoundRole
            case launchCatalogError
            case runLookupTransportError
        }

        let modeBox = MutexBox<FailureMode>(.none)
        let startCount = MutexBox(0)

        let call: @MainActor (UUID, Int, UUID) async -> JSONRPCResponse = { defID, revNum, reqID in
            await WorkflowOperatorCLIService.handle(
                .init(id: "r3", method: "workflow.start", params: [
                    "id": .string(defID.uuidString),
                    "revision": .int(revNum),
                    "request_id": .string(reqID.uuidString),
                    "expires_at": .string(expires),
                ]),
                peer: peer,
                authorizer: authorizer,
                hostLabel: "OldMac",
                resolveHostID: { hostID },
                perform: { command, operatorName in
                    let mode = modeBox.withLock { $0 }
                    switch command.operation {
                    case .run:
                        if mode == .runLookupTransportError {
                            throw CLIRemoteHostBridge.BridgeError(code: "remote_host_error", message: "Transient Relay timeout")
                        }
                    case .definition:
                        if mode == .definitionError {
                            throw CLIRemoteHostBridge.BridgeError(code: "remote_host_error", message: "Definition read timed out")
                        }
                    case let .catalog(offset):
                        if mode == .catalogSecondPageError {
                            if offset == 0 {
                                var partial = AgentWorkflowResponse(hostID: hostID)
                                partial.instances = .init(items: [dev], nextOffset: 1)
                                return partial
                            }
                            throw CLIRemoteHostBridge.BridgeError(code: "remote_host_error", message: "Second catalog page timed out")
                        }
                        if mode == .catalogMissingBoundRole {
                            var response = AgentWorkflowResponse(hostID: hostID)
                            response.instances = .init(items: [dev], nextOffset: nil)
                            return response
                        }
                    case .launchCatalog:
                        if mode == .launchCatalogError {
                            throw CLIRemoteHostBridge.BridgeError(code: "remote_host_error", message: "Launch catalog unavailable")
                        }
                    case .start:
                        startCount.withLock { $0 += 1 }
                    default:
                        break
                    }
                    return try await service.handle(command, operatorName: operatorName)
                },
                supportsStartAttachmentMerge: true,
                supportsStartNotifyOverride: true,
                supportsDirectoryGuard: false,
                remoteHomeDirectory: "/Users/alice"
            )
        }

        // 1. Transient `.run` transport error fails closed with 0 `.start` calls.
        modeBox.withLock { $0 = .runLookupTransportError }
        #expect(await !call(saved.id, saved.revision, UUID()).ok)
        #expect(startCount.withLock { $0 } == 0)

        // 2. `.definition` RPC error fails closed with 0 `.start` calls.
        modeBox.withLock { $0 = .definitionError }
        #expect(await !call(saved.id, saved.revision, UUID()).ok)
        #expect(startCount.withLock { $0 } == 0)

        // 3. `.catalog` page-2 interruption fails closed (does NOT proceed with truncated page 1!).
        modeBox.withLock { $0 = .catalogSecondPageError }
        #expect(await !call(saved.id, saved.revision, UUID()).ok)
        #expect(startCount.withLock { $0 } == 0)

        // 4. `.launchCatalog` failure when `.existingRoom` needs Room directory fails closed with 0 `.start` calls.
        modeBox.withLock { $0 = .launchCatalogError }
        #expect(await !call(savedRoomDef.id, savedRoomDef.revision, UUID()).ok)
        #expect(startCount.withLock { $0 } == 0)

        // 4b. Normal `.catalog` pagination completion missing a bound role fails closed with 0 `.start` calls (R3).
        modeBox.withLock { $0 = .catalogMissingBoundRole }
        #expect(await !call(saved.id, saved.revision, UUID()).ok)
        #expect(startCount.withLock { $0 } == 0)
        #expect(try await store.snapshot().runs.isEmpty)

        // 5. Idempotent replay of an ALREADY started run on a legacy Host succeeds even after a later directory drift!
        var alignedObsRev = obsRev
        alignedObsRev.workingDirectory = "/work/a"
        _ = try await store.reconcile([obsDev, alignedObsRev])
        let replayID = UUID()
        let preExisting = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: replayID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        // Simulate Rev drifting to `/work/b` before the lost-reply retry arrives.
        _ = try await store.reconcile([obsDev, obsRev])
        obsBox.withLock { $0 = [obsDev, obsRev] }
        modeBox.withLock { $0 = .none }
        let replayed = await call(saved.id, saved.revision, replayID)
        #expect(replayed.ok)
        #expect(startCount.withLock { $0 } == 1)
        #expect(try await store.snapshot().runs.map(\.id) == [preExisting.id])
    }

    // MARK: - R6: CLI & Orbie save/validate normalize target directory consistently with Editor

    @Test
    @MainActor
    func cliAndOrbieSaveAndValidateNormalizeWorkingDirectoryWhilePreservingLegacyOmit() async throws {
        let x = try await OrbieManagementTests.Fixture()
        let hostID = x.f.hostID
        let (baseDef, _, _) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature", workingDirectory: "  /work/trimmed-repo  ")

        // Orbie validate + save trims outer whitespace.
        #expect(try await x.call("workflows.validate", ["definition": JSONValue(encoding: baseDef)]).ok)
        #expect(try await x.call("workflows.save", ["definition": JSONValue(encoding: baseDef)]).ok)
        #expect(try await x.workflowStore.snapshot().definitions.first { $0.id == baseDef.id }?.workingDirectory == "/work/trimmed-repo")

        // Orbie save with omitted `workingDirectory` preserves `/work/trimmed-repo` (D1).
        var omitted = baseDef
        omitted.name = "Preserved"
        omitted.workingDirectory = nil
        #expect(try await x.call("workflows.save", ["definition": JSONValue(encoding: omitted), "revision": .int(1)]).ok)
        #expect(try await x.workflowStore.snapshot().definitions.first { $0.id == baseDef.id }?.workingDirectory == "/work/trimmed-repo")

        // Orbie save with explicit blank `"   "` normalizes to `nil` (explicit clear).
        var blank = omitted
        blank.workingDirectory = "   \t  "
        #expect(try await x.call("workflows.validate", ["definition": JSONValue(encoding: blank)]).ok)
        #expect(try await x.call("workflows.save", ["definition": JSONValue(encoding: blank), "revision": .int(2)]).ok)
        #expect(try await x.workflowStore.snapshot().definitions.first { $0.id == baseDef.id }?.workingDirectory == nil)

        // Operator CLI validate + save trims outer whitespace and clears on explicit blank.
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })
        let peer = try #require(PluginIngressPeer.capture(peerPID: 997, userID: 501) { pid in
            pid == 997 ? .init(processID: 997, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0) : nil
        })
        let cliCall: @MainActor (String, [String: JSONValue]) async -> JSONRPCResponse = { method, params in
            await WorkflowOperatorCLIService.handle(
                .init(id: "r6-\(method)", method: method, params: params),
                peer: peer,
                authorizer: authorizer,
                hostLabel: nil,
                resolveHostID: { hostID },
                perform: { command, operatorName in
                    try await x.workflow.handle(command, operatorName: operatorName)
                }
            )
        }

        var cliPadded = blank
        cliPadded.workingDirectory = "  /work/cli-repo  "
        #expect(try await cliCall("workflow.validate", ["definition": JSONValue(encoding: cliPadded)]).ok)
        #expect(try await cliCall("workflow.save", ["definition": JSONValue(encoding: cliPadded), "revision": .int(3)]).ok)
        #expect(try await x.workflowStore.snapshot().definitions.first { $0.id == baseDef.id }?.workingDirectory == "/work/cli-repo")

        var cliBlank = cliPadded
        cliBlank.workingDirectory = "   "
        #expect(try await cliCall("workflow.save", ["definition": JSONValue(encoding: cliBlank), "revision": .int(4)]).ok)
        #expect(try await x.workflowStore.snapshot().definitions.first { $0.id == baseDef.id }?.workingDirectory == nil)
    }

    // MARK: - R1 (Round 2 & 3): Live atomic pane snapshot bypasses stale cache, catches post-scan bound Agent drift & fails closed

    @Test
    @MainActor
    func coordinatorLiveSessionDirectoriesIgnoresStaleTmuxPaneCacheAndFailsClosedOnTmuxError() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-r1-live-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let serverID = "900:1000"
        let devIdentity = WorkspacePaneIdentity(serverID: serverID, sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let roomIdentity = WorkspacePaneIdentity(serverID: serverID, sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let roomRef = AgentWorkflowSessionReference(roomIdentity)

        let makeTmuxLines: @Sendable (String?, String) -> String = { devPath, roomPath in
            let sep = String(PaneInfo.fieldSeparator)
            var rows: [String] = []
            if let devPath {
                rows.append([
                    "%1", "dev-room", "0", "0", "codex", devPath, "120", "40", "1", "", "", "dev", "1",
                    "", "", "", "@1", devIdentity.serverID,
                    devIdentity.sessionID.uuidString, devIdentity.windowID.uuidString, devIdentity.paneID.uuidString,
                    "$1", "", "",
                ].joined(separator: sep))
            }
            rows.append([
                "%2", "room-a", "0", "0", "zsh", roomPath, "120", "40", "1", "", "", "main", "1",
                "", "", "", "@2", roomIdentity.serverID,
                roomIdentity.sessionID.uuidString, roomIdentity.windowID.uuidString, roomIdentity.paneID.uuidString,
                "$2", "", "",
            ].joined(separator: sep))
            return rows.joined(separator: "\n") + "\n"
        }

        enum TmuxReply: Sendable {
            case paths(dev: String?, room: String)
            case fail
        }

        let replyBox = MutexBox<TmuxReply>(.paths(dev: "/work/a", room: "/work/a"))
        let listPanesCalls = MutexBox(0)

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
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    listPanesCalls.withLock { $0 += 1 }
                    switch replyBox.withLock({ $0 }) {
                    case let .paths(devPath, roomPath):
                        return ProcessResult(exitCode: 0, stdout: Data(makeTmuxLines(devPath, roomPath).utf8), stderr: Data())
                    case .fail:
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("tmux read failed".utf8))
                    }
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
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

            // Populate cached `tmuxService.panes` with `/work/a` for both Dev and Room.
            _ = await coordinator.tmuxService.refreshPanes()
            #expect(coordinator.tmuxService.panes.first(where: { $0.workspaceIdentity == roomIdentity })?.currentPath == "/work/a")

            let hostID = UUID()
            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
            let obsDev = AgentWorkflowObservation(
                pluginID: "codex",
                processID: 901,
                processRuntimeID: "rt-901",
                workspacePane: devIdentity,
                paneID: "%1",
                conversationID: "conv-901",
                displayName: "Dev",
                workingDirectory: "/work/a",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let obsRevBound = makeObservation(pid: 902, paneID: "%3", displayName: "Rev", directory: "/work/a", sessionID: devIdentity.sessionID)
            let instances = try await store.reconcile([obsDev, obsRevBound])
            let dev = try #require(instances.first { $0.paneID == "%1" })
            let revBound = try #require(instances.first { $0.paneID == "%3" })

            var (roomDef, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, name: "Live Room Check", scenarioID: "feature")
            roomDef.bind(dev.target, to: devRole)
            roomDef.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: roomRef), for: revRole)
            let savedRoomDef = try await store.saveDefinition(roomDef, expectedRevision: nil)

            var (boundDef, bDev, bRev) = makeTwoRoleDefinition(hostID: hostID, name: "Bound Only", scenarioID: "feature")
            boundDef.bind(dev.target, to: bDev)
            boundDef.bind(revBound.target, to: bRev)
            let savedBoundDef = try await store.saveDefinition(boundDef, expectedRevision: nil)

            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [obsDev, obsRevBound] },
                schedule: { _ in },
                validateAutoCreateRoles: { candidate, live in
                    try await coordinator.validateWorkflowAutoCreateRoles(candidate, instances: live)
                },
                livePaneSnapshot: {
                    try await coordinator.workflowLivePaneSnapshot()
                },
                now: { now }
            )

            // 1. Live tmux Room switches to `/work/b` while `tmuxService.panes` cache STILL shows `/work/a`!
            replyBox.withLock { $0 = .paths(dev: "/work/a", room: "/work/b") }
            #expect(coordinator.tmuxService.panes.first(where: { $0.workspaceIdentity == roomIdentity })?.currentPath == "/work/a")
            let confirmedAB: String
            do {
                _ = try await service.start(
                    definitionID: savedRoomDef.id,
                    expectedRevision: savedRoomDef.revision,
                    requestID: UUID(),
                    authorizationExpiresAt: now.addingTimeInterval(3_600)
                )
                Issue.record("Expected live Room path /work/b to override stale cache /work/a and reject")
                return
            } catch let rejection as AgentWorkflowStartRejection {
                let mismatch = try #require(rejection.directoryMismatch)
                #expect(mismatch.hasCrossRoleMismatch)
                #expect(mismatch.roles.contains { $0.normalizedDirectory == "/work/b" })
                #expect(try await store.snapshot().runs.isEmpty)
                confirmedAB = mismatch.fingerprint
            }

            // 2. R1 Round 3: User confirms A/B, `scan` STILL returns Dev=/work/a,
            //    but live `readWorkspacePanes()` shows Dev drifted to `/work/c` while Room is `/work/b`!
            replyBox.withLock { $0 = .paths(dev: "/work/c", room: "/work/b") }
            do {
                _ = try await service.start(
                    definitionID: savedRoomDef.id,
                    expectedRevision: savedRoomDef.revision,
                    requestID: UUID(),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    confirmedDirectoryFingerprint: confirmedAB
                )
                Issue.record("Expected post-scan bound Agent drift A -> C to reject stale A/B confirmation")
            } catch let rejection as AgentWorkflowStartRejection {
                let mismatch = try #require(rejection.directoryMismatch)
                #expect(mismatch.roles.contains { $0.roleID == devRole && $0.normalizedDirectory == "/work/c" })
                #expect(mismatch.roles.contains { $0.roleID == revRole && $0.normalizedDirectory == "/work/b" })
                #expect(mismatch.fingerprint != confirmedAB)
                #expect(try await store.snapshot().runs.isEmpty)
            }

            // 3. R1 Round 3: Bound Agent pane disappears between `scan` and `readWorkspacePanes()` -> rejects with 0 runs.
            replyBox.withLock { $0 = .paths(dev: nil, room: "/work/b") }
            await #expect(throws: AgentWorkflowStartRejection.self) {
                _ = try await service.start(
                    definitionID: savedRoomDef.id,
                    expectedRevision: savedRoomDef.revision,
                    requestID: UUID(),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    confirmedDirectoryFingerprint: confirmedAB
                )
            }
            #expect(try await store.snapshot().runs.isEmpty)

            // 4. tmux query fails (would `.keep` stale `/work/a` in cache) -> start MUST reject with 0 runs!
            replyBox.withLock { $0 = .fail }
            _ = await coordinator.tmuxService.refreshPanes()
            #expect(coordinator.tmuxService.panes.first(where: { $0.workspaceIdentity == roomIdentity })?.currentPath == "/work/a")
            await #expect(throws: AgentWorkflowStartRejection.self) {
                _ = try await service.start(
                    definitionID: savedRoomDef.id,
                    expectedRevision: savedRoomDef.revision,
                    requestID: UUID(),
                    authorizationExpiresAt: now.addingTimeInterval(3_600)
                )
            }
            #expect(try await store.snapshot().runs.isEmpty)

            // 5. Preserved path: confirmed A/B succeeds when atomic live snapshot matches Dev=/work/a & Room=/work/b.
            replyBox.withLock { $0 = .paths(dev: "/work/a", room: "/work/b") }
            let confirmedRun = try await service.start(
                definitionID: savedRoomDef.id,
                expectedRevision: savedRoomDef.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                confirmedDirectoryFingerprint: confirmedAB
            )
            #expect(confirmedRun.status == .running)
            #expect(confirmedRun.pinnedAutoCreateDirectories?[revRole] == "/work/b")
            _ = try await service.handle(.init(.end(confirmedRun.id, expectedRevision: confirmedRun.revision), expectedHostID: hostID))

            // 6. Preserved path: bound-only workflow succeeds WITHOUT querying tmux Room directories even while tmux fails.
            replyBox.withLock { $0 = .fail }
            let callsBeforeBound = listPanesCalls.withLock { $0 }
            let boundRun = try await service.start(
                definitionID: savedBoundDef.id,
                expectedRevision: savedBoundDef.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            #expect(boundRun.status == .running)
            #expect(listPanesCalls.withLock { $0 } == callsBeforeBound)
        }
    }

    // MARK: - R5 (Round 3): Linked-window Room route selection matches between launchCatalog and Host guard

    @Test
    @MainActor
    func linkedWindowLaunchCatalogMatchesHostGuardAndAllowsConfirmingActualRoomDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-r5-linked-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let serverID = "950:1000"
        let attachedSessionID = UUID()
        let targetRoomID = UUID()
        let devSessionID = UUID()
        let linkedWindowID = UUID()
        let linkedPaneUUID = UUID()
        let secondWindowID = UUID()
        let secondPaneUUID = UUID()
        let devWindowID = UUID()
        let devPaneUUID = UUID()

        let devIdentity = WorkspacePaneIdentity(serverID: serverID, sessionID: devSessionID, windowID: devWindowID, paneID: devPaneUUID)
        let targetRoomRef = AgentWorkflowSessionReference(
            WorkspacePaneIdentity(serverID: serverID, sessionID: targetRoomID, windowID: linkedWindowID, paneID: linkedPaneUUID)
        )

        let sep = String(PaneInfo.fieldSeparator)
        let listPanesOutput = [
            // Target Room's FIRST pane is a linked window (%1) in `/work/b`,
            // followed by its second unlinked pane (%2) in `/work/a`.
            [
                "%1", "target-room", "0", "0", "zsh", "/work/b", "120", "40", "1", "", "", "linked", "1",
                "", "", "", "@1", serverID, targetRoomID.uuidString, linkedWindowID.uuidString, linkedPaneUUID.uuidString,
                "$2", "", "",
            ].joined(separator: sep),
            [
                "%2", "target-room", "1", "0", "zsh", "/work/a", "120", "40", "0", "", "", "extra", "0",
                "", "", "", "@2", serverID, targetRoomID.uuidString, secondWindowID.uuidString, secondPaneUUID.uuidString,
                "$2", "", "",
            ].joined(separator: sep),
            // Attached session ALSO holds physical pane `%1` in `/work/b`, causing UI `tmuxService.panes`
            // to deduplicate `%1` into `attached-other` and leave ONLY `%2` (`/work/a`) for `target-room`.
            [
                "%1", "attached-other", "0", "0", "zsh", "/work/b", "120", "40", "1", "", "", "linked", "1",
                "", "", "", "@1", serverID, attachedSessionID.uuidString, linkedWindowID.uuidString, linkedPaneUUID.uuidString,
                "$1", "", "",
            ].joined(separator: sep),
            [
                "%3", "dev-room", "0", "0", "codex", "/work/a", "120", "40", "1", "", "", "dev", "1",
                "", "", "", "@3", serverID, devSessionID.uuidString, devWindowID.uuidString, devPaneUUID.uuidString,
                "$3", "", "",
            ].joined(separator: sep),
        ].joined(separator: "\n") + "\n"
        let listClientsOutput = "0\(sep)attached-other\n"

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
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-clients") {
                    return ProcessResult(exitCode: 0, stdout: Data(listClientsOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    return ProcessResult(exitCode: 0, stdout: Data(listPanesOutput.utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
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

            // Prove `tmuxService.panes` REALLY deduplicated `%1` into `attached-other`, leaving only `/work/a` for `target-room`.
            _ = await coordinator.tmuxService.refreshPanes()
            #expect(coordinator.tmuxService.panes.first(where: { $0.workspaceIdentity?.sessionID == targetRoomID })?.currentPath == "/work/a")

            // Yet unified `workflowLaunchCatalog` (both `refresh: true` and `refresh: false`) MUST return `/work/b`
            // — matching `workflowLivePaneSnapshot()`!
            let catalogRefresh = try await coordinator.workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: true)
            let catalogDefault = try await coordinator.workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: false)
            #expect(catalogRefresh.sessions.first(where: { $0.identity.sessionID == targetRoomID })?.directory == "/work/b")
            #expect(catalogDefault.sessions.first(where: { $0.identity.sessionID == targetRoomID })?.directory == "/work/b")

            let hostID = UUID()
            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
            let obsDev = AgentWorkflowObservation(
                pluginID: "codex",
                processID: 960,
                processRuntimeID: "rt-960",
                workspacePane: devIdentity,
                paneID: "%3",
                conversationID: "conv-960",
                displayName: "Dev",
                workingDirectory: "/work/a",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let instances = try await store.reconcile([obsDev])
            let dev = try #require(instances.first)

            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, name: "Linked Room Flow", scenarioID: "feature")
            def.bind(dev.target, to: devRole)
            def.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: targetRoomRef), for: revRole)
            let saved = try await store.saveDefinition(def, expectedRevision: nil)

            let service = AgentWorkflowService(
                store: store,
                scan: { _ in [obsDev] },
                schedule: { _ in },
                launchCatalog: { pluginID, providerID, refresh, workingDirectory in
                    try await coordinator.workflowLaunchCatalog(pluginID: pluginID, providerID: providerID, workingDirectory: workingDirectory, refresh: refresh)
                },
                validateAutoCreateRoles: { candidate, live in
                    try await coordinator.validateWorkflowAutoCreateRoles(candidate, instances: live)
                },
                livePaneSnapshot: {
                    try await coordinator.workflowLivePaneSnapshot()
                },
                now: { now }
            )

            // 1. Unconfirmed start rejects with A vs B mismatch.
            let firstResponse = try await service.handle(.init(.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ), expectedHostID: hostID))
            let rejection = try #require(firstResponse.startRejection)
            let hostMismatch = try #require(rejection.directoryMismatch)
            #expect(hostMismatch.requiresConfirmation)
            #expect(hostMismatch.roles.contains { $0.roleID == revRole && $0.normalizedDirectory == "/work/b" })

            // 2. Viewer refreshes `.launchCatalog(refresh: true)` -> gets `/work/b` and computes the EXACT same fingerprint!
            let refreshedCatalog = try #require(try await service.handle(.init(.launchCatalog(pluginID: nil, providerID: nil, refresh: true))).launchCatalog)
            let refreshedSessionDirs = Dictionary(uniqueKeysWithValues: refreshedCatalog.sessions.map {
                (AgentWorkflowSessionReference($0.identity), $0.directory)
            })
            let viewerCheck = AgentWorkflowDirectoryCheck.evaluate(
                definition: saved,
                instances: instances,
                sessionDirectories: refreshedSessionDirs
            )
            #expect(viewerCheck.requiresConfirmation)
            #expect(viewerCheck.fingerprint == hostMismatch.fingerprint)

            // 3. Confirming with the refreshed fingerprint succeeds and pins `/work/b`.
            let secondRunID = UUID()
            let secondResponse = try await service.handle(.init(.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: secondRunID,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                confirmedDirectoryFingerprint: viewerCheck.fingerprint
            ), expectedHostID: hostID))
            #expect(secondResponse.startRejection == nil)
            #expect(secondResponse.run != nil)
            let persisted = try #require(try await store.snapshot().runs.first { $0.id == secondRunID })
            #expect(persisted.pinnedAutoCreateDirectories?[revRole] == "/work/b")
        }
    }

    // MARK: - R7: Ready bound Agent with empty workingDirectory rejected on target/strict workflows

    @Test
    func emptyWorkingDirectoryOnReadyBoundAgentRejectsTargetAndStrictStartWithZeroRuns() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-dir-r7-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)

        let obsEmpty = makeObservation(pid: 951, paneID: "%1", displayName: "Dev", directory: "   ")
        let obsValid = makeObservation(pid: 952, paneID: "%2", displayName: "Rev", directory: "/work/target")
        let instances = try await store.reconcile([obsEmpty, obsValid])
        let dev = try #require(instances.first { $0.paneID == "%1" })
        let rev = try #require(instances.first { $0.paneID == "%2" })

        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [obsEmpty, obsValid] },
            schedule: { _ in },
            now: { now }
        )

        // 1. Target-directory single-role workflow with ready Agent having empty workingDirectory rejects (even with allowDirectoryMismatch).
        let singleRole = UUID()
        let singleNode = AgentWorkflowNode(name: "Run", agentInstanceID: singleRole, input: .init(text: "Work"))
        var targetDef = AgentWorkflowDefinition(
            name: "Target Guard",
            hostID: hostID,
            nodes: [singleNode],
            edges: [],
            entryNodeID: singleNode.id,
            initialInput: .init(text: "Task"),
            participants: [.init(agentInstanceID: singleRole, name: "Developer")],
            workingDirectory: "/work/target"
        )
        targetDef.usesRoles = true
        targetDef.bind(dev.target, to: singleRole)
        let savedTarget = try await store.saveDefinition(targetDef, expectedRevision: nil)
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await service.start(
                definitionID: savedTarget.id,
                expectedRevision: savedTarget.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                allowDirectoryMismatch: true
            )
        }
        #expect(try await store.snapshot().runs.isEmpty)

        // 2. Strict two-role workflow without explicit target directory also rejects empty workingDirectory with 0 runs.
        var (strictDef, sDev, sRev) = makeTwoRoleDefinition(hostID: hostID, name: "Strict Guard", scenarioID: "feature")
        strictDef.bind(dev.target, to: sDev)
        strictDef.bind(rev.target, to: sRev)
        let savedStrict = try await store.saveDefinition(strictDef, expectedRevision: nil)
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await service.start(
                definitionID: savedStrict.id,
                expectedRevision: savedStrict.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
        }
        #expect(try await store.snapshot().runs.isEmpty)

        // 3. Preserved path: non-strict workflow without target directory still starts cleanly.
        var (nonStrictDef, nDev, nRev) = makeTwoRoleDefinition(hostID: hostID, name: "Release Flow", scenarioID: "release")
        nonStrictDef.bind(dev.target, to: nDev)
        nonStrictDef.bind(rev.target, to: nRev)
        let savedNonStrict = try await store.saveDefinition(nonStrictDef, expectedRevision: nil)
        let run = try await service.start(
            definitionID: savedNonStrict.id,
            expectedRevision: savedNonStrict.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        #expect(run.status == .running)
    }
}

final private class MutexBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
